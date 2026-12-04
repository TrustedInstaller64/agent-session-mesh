import Foundation

extension ForkFixRunner {
    func processTranscriptLine(
        _ lineData: Data,
        jobId: String,
        sawPlannerText: inout Bool,
        pendingSubagents: inout [String: Date],
        pendingTasks: inout [String: Date],
        pendingWorkflows: inout [String: Date],
        phaseHandoffUntil: inout Date?,
        phaseHandoffGrace: TimeInterval = 15.0
    ) {
        guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return }
        let type = (obj["type"] as? String) ?? ""
        let status = (obj["status"] as? String) ?? ""
        let contentText = (obj["content"] as? String) ?? ""

        if type == "GENERIC" {
            if status == "RUNNING", let r = contentText.range(of: "with task id: ") {
                let taskId = String(contentText[r.upperBound...].prefix(while: { !$0.isNewline && !$0.isWhitespace }))
                if !taskId.isEmpty { pendingTasks[taskId] = Date() }
            }
            if status == "RUNNING", contentText.lowercased().contains("workflow") {
                let wfId = Self.firstMatch(pattern: "workflow[^A-Za-z0-9_-]*([A-Za-z0-9_-]{6,})", in: contentText) ?? "wf-active"
                pendingWorkflows[wfId] = Date()
            } else if status == "DONE", contentText.lowercased().contains("workflow") {
                pendingWorkflows.removeAll()
            }
            if contentText.contains("Created the following subagent:"),
               let subCid = Self.firstMatch(pattern: "\"conversationId\"\\s*:\\s*\"([^\"]+)\"", in: contentText) {
                pendingSubagents[subCid] = Date()
                store.appendProgress(jobId: jobId, message: "等待子智能体（\(subCid.prefix(8))）完成执行…")
            }
            return
        }

        if type == "SYSTEM_MESSAGE" {
            if let doneTask = Self.firstMatch(pattern: "Task id \"([^\"]+)\" finished", in: contentText) {
                pendingTasks.removeValue(forKey: doneTask)
                pendingWorkflows.removeValue(forKey: doneTask)
            }
            if contentText.contains("Workflow") && (contentText.contains("finished") || contentText.contains("completed") || contentText.contains("failed")) {
                pendingWorkflows.removeAll()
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
        for call in rawToolCalls {
            let fnObj = call["function"] as? [String: Any]
            let toolName = (call["name"] as? String) ?? (call["tool_name"] as? String) ?? (call["toolName"] as? String) ?? (fnObj?["name"] as? String) ?? ""
            guard !toolName.isEmpty else { continue }
            let params = extractToolCallParams(from: call) ?? extractToolCallParams(from: fnObj)
            if toolName == "exit_plan_mode" || toolName == "enter_plan_mode" {
                sawPhaseHandoffTool = true
                phaseHandoffUntil = Date().addingTimeInterval(max(1.0, phaseHandoffGrace))
                sawPlannerText = false
                store.appendProgress(jobId: jobId, message: "阶段切换（\(toolName)），等待下一执行轮启动…")
            } else if toolName == "run_workflow" {
                pendingWorkflows["wf-\(Date().timeIntervalSince1970)"] = Date()
                store.appendProgress(jobId: jobId, message: "启动后台工作流（run_workflow）…")
            } else if toolName == "run_command",
                      let cmd = (params?["CommandLine"] as? String) ?? (params?["command"] as? String),
                      !cmd.isEmpty {
                store.appendProgress(jobId: jobId, message: "$ \(Redaction.clean(cmd, maxLength: 60))")
            } else {
                store.appendProgress(jobId: jobId, message: "调用 \(toolName)")
            }
        }

        if let content = obj["content"] as? String {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if !sawPhaseHandoffTool {
                    sawPlannerText = true
                }
                _ = try? store.update(jobId: jobId) {
                    if Self.isTransientInterimMessage(trimmed) && !$0.fixSummary.isEmpty { return }
                    $0.fixSummary = Redaction.sanitizeMultiline(trimmed, maxLength: 1000)
                }
            }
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
