import Foundation

extension ForkFixRunner {
    func processTranscriptLine(
        _ lineData: Data,
        jobId: String,
        sawPlannerText: inout Bool,
        pendingSubagents: inout [String: Date],
        pendingTasks: inout [String: Date],
        pendingWorkflows: inout [String: Date],
        pendingWorkflowLaunchUntil: inout Date?,
        phaseHandoffUntil: inout Date?,
        sawIdleDuringHandoff: inout Bool,
        phaseHandoffGrace: TimeInterval = 15.0
    ) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return }
        let type = (obj["type"] as? String) ?? ""
        let status = ((obj["status"] as? String) ?? "").uppercased()
        let contentText = (obj["content"] as? String) ?? ""

        if type == "GENERIC" {
            let extractedTaskId = Self.extractRealTaskId(from: contentText, jsonObject: obj)
            let mentionsWorkflow = contentText.lowercased().contains("workflow")
            if status == "RUNNING" {
                if let taskId = extractedTaskId {
                    if pendingWorkflowLaunchUntil != nil || mentionsWorkflow {
                        pendingWorkflows[taskId] = Date()
                        pendingWorkflowLaunchUntil = nil
                    } else {
                        pendingTasks[taskId] = Date()
                    }
                }
            } else if ["DONE", "COMPLETED", "FAILED", "ERROR", "CANCELED", "CANCELLED"].contains(status) {
                pendingWorkflowLaunchUntil = nil
                if let taskId = extractedTaskId {
                    pendingTasks.removeValue(forKey: taskId)
                    pendingWorkflows.removeValue(forKey: taskId)
                } else {
                    Self.removeMatchingWorkflowEntries(&pendingWorkflows, in: contentText, allowSingleFallback: mentionsWorkflow)
                }
            }
            if contentText.contains("Created the following subagent:"),
               let subCid = Self.firstMatch(pattern: "\"conversationId\"\\s*:\\s*\"([^\"]+)\"", in: contentText) {
                pendingSubagents[subCid] = Date()
                store.appendProgress(jobId: jobId, message: "等待子智能体（\(subCid.prefix(8))）完成执行…")
            }
            return
        }

        if type == "SYSTEM_MESSAGE" {
            if let doneTask = Self.extractCompletedTaskId(from: contentText) {
                pendingTasks.removeValue(forKey: doneTask)
                pendingWorkflows.removeValue(forKey: doneTask)
                if pendingWorkflows.isEmpty { pendingWorkflowLaunchUntil = nil }
            } else if contentText.lowercased().contains("workflow")
                        && (contentText.contains("finished") || contentText.contains("completed") || contentText.contains("failed")) {
                pendingWorkflowLaunchUntil = nil
                Self.removeMatchingWorkflowEntries(&pendingWorkflows, in: contentText, allowSingleFallback: true)
            }
            if let senderId = Self.firstMatch(pattern: "sender=([A-Za-z0-9_-]{8,})", in: contentText) {
                pendingSubagents.removeValue(forKey: senderId)
            }
            if let idleId = Self.firstMatch(pattern: "Subagent ([A-Za-z0-9_-]{8,}) has gone idle", in: contentText) {
                pendingSubagents.removeValue(forKey: idleId)
            }
            return
        }

        guard type == "PLANNER_RESPONSE" || type == "AGENT_RESPONSE" else { return }

        let rawToolCalls = (obj["tool_calls"] as? [[String: Any]]) ?? (obj["toolCalls"] as? [[String: Any]]) ?? []
        var sawPhaseHandoffTool = false
        var sawSubstantiveTool = false
        for call in rawToolCalls {
            let fnObj = call["function"] as? [String: Any]
            let toolName = (call["name"] as? String)
                ?? (call["tool_name"] as? String)
                ?? (call["toolName"] as? String)
                ?? (fnObj?["name"] as? String)
                ?? ""
            guard !toolName.isEmpty else { continue }
            let params = extractToolCallParams(from: call) ?? extractToolCallParams(from: fnObj)
            if toolName == "exit_plan_mode" || toolName == "enter_plan_mode" {
                sawPhaseHandoffTool = true
                phaseHandoffUntil = Date().addingTimeInterval(max(1.0, phaseHandoffGrace))
                sawIdleDuringHandoff = false
                sawPlannerText = false
                store.appendProgress(jobId: jobId, message: "阶段切换（\(toolName)），等待下一执行轮启动…")
            } else {
                sawSubstantiveTool = true
                if toolName == "run_workflow" {
                    if let explicitTaskId = (params?["taskId"] as? String) ?? (params?["task_id"] as? String),
                       !explicitTaskId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        pendingWorkflows[explicitTaskId.trimmingCharacters(in: .whitespacesAndNewlines)] = Date()
                    } else {
                        let launchGrace = min(10.0, max(phaseHandoffGrace * 0.4, 1.5))
                        pendingWorkflowLaunchUntil = Date().addingTimeInterval(launchGrace)
                    }
                    store.appendProgress(jobId: jobId, message: "启动后台工作流（run_workflow）…")
                } else if toolName == "run_command",
                          let cmd = (params?["CommandLine"] as? String) ?? (params?["command"] as? String),
                          !cmd.isEmpty {
                    store.appendProgress(jobId: jobId, message: "$ \(Redaction.clean(cmd, maxLength: 60))")
                } else {
                    store.appendProgress(jobId: jobId, message: "调用 \(toolName)")
                }
            }
        }

        let trimmedContent = ((obj["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSubstantiveText = !trimmedContent.isEmpty && !Self.isTransientInterimMessage(trimmedContent)

        if !sawPhaseHandoffTool && (sawSubstantiveTool || hasSubstantiveText) {
            phaseHandoffUntil = nil
            sawIdleDuringHandoff = false
        }

        if !trimmedContent.isEmpty {
            if !sawPhaseHandoffTool {
                sawPlannerText = true
            }
            _ = try? store.update(jobId: jobId) {
                if Self.isTransientInterimMessage(trimmedContent) && !$0.fixSummary.isEmpty { return }
                $0.fixSummary = Redaction.sanitizeMultilineTail(trimmedContent, maxLength: 1000)
            }
        }
    }

    static func extractRealTaskId(from text: String, jsonObject: [String: Any]? = nil) -> String? {
        for key in ["taskId", "task_id", "workflowId", "workflow_id"] {
            if let val = (jsonObject?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return val
            }
        }
        if let r = text.range(of: "with task id: ") {
            let id = String(text[r.upperBound...].prefix(while: { !$0.isNewline && !$0.isWhitespace && $0 != "\"" && $0 != "'" }))
            if !id.isEmpty { return id }
        }
        for pattern in [
            "Task id \"([^\"]+)\"",
            "\"taskId\"\\s*:\\s*\"([^\"]+)\"",
            "\"workflowId\"\\s*:\\s*\"([^\"]+)\"",
            "(?i)workflow[\\s_-]*id\\s*[:=]\\s*\"?([A-Za-z0-9_-]{4,})\"?"
        ] {
            if let hit = firstMatch(pattern: pattern, in: text), !hit.isEmpty {
                return hit
            }
        }
        return nil
    }

    static func extractCompletedTaskId(from text: String) -> String? {
        for pattern in [
            "Task id \"([^\"]+)\"\\s+(?:finished|completed|failed|terminated|canceled|cancelled)",
            "(?i)workflow(?:\\s+id)?\\s+\"([^\"]+)\"\\s+(?:finished|completed|failed)",
            "(?i)workflow\\s+([A-Za-z0-9_-]{6,})\\s+(?:finished|completed|failed)"
        ] {
            if let hit = firstMatch(pattern: pattern, in: text), !hit.isEmpty {
                return hit
            }
        }
        return nil
    }

    private static func removeMatchingWorkflowEntries(
        _ pendingWorkflows: inout [String: Date],
        in text: String,
        allowSingleFallback: Bool
    ) {
        let matchedKeys = pendingWorkflows.keys.filter { !$0.isEmpty && text.contains($0) }
        if !matchedKeys.isEmpty {
            for key in matchedKeys { pendingWorkflows.removeValue(forKey: key) }
        } else if allowSingleFallback && pendingWorkflows.count == 1, let onlyKey = pendingWorkflows.keys.first {
            pendingWorkflows.removeValue(forKey: onlyKey)
        }
    }

    static func isTransientInterimMessage(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("本次属一次性任务，无需沉淀") && trimmed.count < 180 { return true }
        if (trimmed.contains("正在等待") || trimmed.contains("等待执行完成")) && trimmed.count < 140 { return true }
        return false
    }

    static func firstMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: nsRange),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    func extractToolCallParams(from container: [String: Any]?) -> [String: Any]? {
        guard let container else { return nil }
        for key in ["args", "arguments", "input", "parameters"] {
            if let dict = container[key] as? [String: Any] { return dict }
            if let jsonStr = container[key] as? String,
               let data = jsonStr.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return parsed
            }
        }
        return nil
    }
}
