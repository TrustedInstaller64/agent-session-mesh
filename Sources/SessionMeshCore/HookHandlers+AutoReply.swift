import Darwin
import Foundation

extension HookHandlers {
    struct ExtractedTurnReply: Equatable {
        let inboundOffset: UInt64
        let inboundTimestamp: Date?
        let inboundMsgId: String?
        let substantiveReply: String
    }

    @discardableResult
    public static func deliverForkTurnCompletionReplyIfNeeded(
        input: HookInput,
        sessionId: String,
        transcriptURL: URL?,
        forkJobsURL: URL = AppPaths.forkJobsFileURL,
        pipeStore: DirectPipeStore,
        endpointConfig: ConversationAPI.EndpointConfig? = nil,
        logURL: URL = AppPaths.errorLogURL,
        now: Date = Date()
    ) -> DirectPipeMessage? {
        if let parent = input.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parent.isEmpty, parent != sessionId {
            return nil
        }
        if let root = input.rootConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty, root != sessionId {
            return nil
        }

        let store = ForkJobStore(fileURL: forkJobsURL)
        let allJobs = store.loadAll()
        if allJobs.contains(where: {
            $0.forkConversationId != sessionId && ($0.descendantConversationIds?.contains(sessionId) == true)
        }) {
            return nil
        }
        let matchingJobs = allJobs
            .filter { $0.forkConversationId == sessionId && $0.conversationArchived != true && $0.state != .canceled }
            .sorted { lhs, rhs in
                if lhs.state.isTerminal != rhs.state.isTerminal {
                    return !lhs.state.isTerminal && rhs.state.isTerminal
                }
                return lhs.updatedAt > rhs.updatedAt
            }
        guard let job = matchingJobs.first,
              let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parentCid.isEmpty,
              parentCid != sessionId else {
            return nil
        }
        guard let transcriptURL,
              let extracted = extractLatestTurnSubstantiveReply(from: transcriptURL) else {
            return nil
        }

        let body = Redaction.sanitizeMultiline(extracted.substantiveReply, maxLength: 1800)
        guard !body.isEmpty else { return nil }
        let autoSig = "auto:\(extracted.inboundMsgId ?? "-")@\(extracted.inboundOffset)#\(simpleDigest(body))"
        if job.lastAutoReplySignature == autoSig {
            return nil
        }

        let parentMailbox = pipeStore.loadMailbox(for: parentCid)
        let forkMailbox = pipeStore.loadMailbox(for: sessionId)
        let inboundPipeMsg: DirectPipeMessage? = extracted.inboundMsgId.flatMap { msgId in
            forkMailbox.first(where: { $0.msgId == msgId })
        }
        let latestMainInboundAt = forkMailbox
            .filter { $0.jobId == job.jobId && ($0.fromRole == "main" || $0.fromRole == "ui") }
            .map(\.createdAt)
            .max()
        let answeredQuestionIds = Set(forkMailbox.compactMap { msg -> String? in
            guard msg.jobId == job.jobId, msg.kind == .answer else { return nil }
            return msg.replyTo
        })
        let inboundRefTime = [inboundPipeMsg?.createdAt, extracted.inboundTimestamp, latestMainInboundAt].compactMap { $0 }.max()

        if let prevSig = job.lastAutoReplySignature, prevSig.hasPrefix("manual:") {
            let manualId = String(prevSig.dropFirst("manual:".count))
            if let manualMsg = parentMailbox.first(where: { $0.msgId == manualId && $0.jobId == job.jobId }),
               !answeredQuestionIds.contains(manualId) {
                var hasNewerInbound = false
                if let inId = extracted.inboundMsgId, !inId.isEmpty,
                   manualMsg.replyTo != inId,
                   let inCreated = inboundRefTime,
                   inCreated > manualMsg.createdAt {
                    hasNewerInbound = true
                } else if extracted.inboundMsgId == nil,
                          let inTs = inboundRefTime,
                          inTs > manualMsg.createdAt.addingTimeInterval(1.0) {
                    hasNewerInbound = true
                }
                if !hasNewerInbound { return nil }
            }
        }

        let forkReplies = parentMailbox.filter {
            $0.jobId == job.jobId
                && $0.fromRole == "fork"
                && $0.isTerminalReport != true
                && !($0.kind == .question && answeredQuestionIds.contains($0.msgId))
        }
        if let inId = extracted.inboundMsgId, !inId.isEmpty {
            if forkReplies.contains(where: { $0.replyTo == inId }) { return nil }
            if let inTime = inboundRefTime, forkReplies.contains(where: { $0.createdAt > inTime }) { return nil }
        } else if let inTime = inboundRefTime {
            if forkReplies.contains(where: { $0.createdAt > inTime }) { return nil }
        } else if extracted.inboundOffset == 0 && !forkReplies.isEmpty {
            return nil
        }

        let externalReviewPending = hasLiveExternalWorker(job: job)
        let stageHeader = "[阶段完成回执：Fork 本轮实现与自测已完成，正由外部编排器执行自动复审]"
        let finalContent = externalReviewPending ? "\(stageHeader)\n\(body)" : body

        var autoMsg = DirectPipeMessage(
            jobId: job.jobId,
            fromCid: sessionId,
            toCid: parentCid,
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            replyTo: extracted.inboundMsgId,
            content: finalContent,
            createdAt: now,
            isTerminalReport: false
        )
        let resolvedConfig = endpointConfig ?? ConversationAPI.EndpointConfig.resolve()
        let sentLS = ConversationAPI.deliverDirectPipeMessage(
            autoMsg,
            displayTitle: "✅ Fork 回合完成回复 (\(job.jobId))",
            config: resolvedConfig,
            timeout: 2.0
        )
        if sentLS {
            autoMsg.deliveredViaLS = true
        }
        do {
            autoMsg = try pipeStore.enqueue(autoMsg)
        } catch {
            appendErrorLog("auto-reply enqueue failed (\(job.jobId)): \(error.localizedDescription)", to: logURL)
            guard sentLS else { return nil }
        }

        let summaryTail = Redaction.sanitizeMultilineTail(extracted.substantiveReply, maxLength: 1000)
        let note = Redaction.clean("⚡ [Stop 自动回传 fork→主] \(body)", maxLength: 160)
        _ = try? store.update(jobId: job.jobId) {
            $0.lastAutoReplySignature = autoSig
            $0.fixSummary = summaryTail
            if !note.isEmpty && $0.progress.last != note {
                $0.progress.append(note)
                if $0.progress.count > 24 { $0.progress = Array($0.progress.suffix(24)) }
            }
        }
        return autoMsg
    }

    static func hasLiveExternalWorker(job: ForkJobRecord) -> Bool {
        guard job.state.isActive else { return false }
        for pid in [job.workerPid, job.childPid].compactMap({ $0 }) where pid > 1 {
            if Darwin.kill(pid, 0) == 0 || errno == EPERM { return true }
        }
        return false
    }

    static func extractLatestTurnSubstantiveReply(from transcriptURL: URL) -> ExtractedTurnReply? {
        guard FileManager.default.fileExists(atPath: transcriptURL.path),
              let handle = try? FileHandle(forReadingFrom: transcriptURL) else {
            return nil
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return nil }
        let seekStart = fileSize > TranscriptDigest.tailByteLimit ? (fileSize - TranscriptDigest.tailByteLimit) : 0
        try? handle.seek(toOffset: seekStart)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }

        var cursor = data.startIndex
        if seekStart > 0, let firstNL = data.firstIndex(of: 0x0A) {
            cursor = data.index(after: firstNL)
        }

        var hasInbound = false
        var inboundOffset: UInt64 = 0
        var inboundMsgId: String?
        var inboundTimestamp: Date?
        var candidates: [String] = []
        var endedInPlanHandoff = false

        while cursor < data.endIndex {
            let lineOffset = seekStart + UInt64(data.distance(from: data.startIndex, to: cursor))
            let lineEnd = data[cursor...].firstIndex(of: 0x0A) ?? data.endIndex
            let slice = data[cursor..<lineEnd]
            let nextCursor = lineEnd < data.endIndex ? data.index(after: lineEnd) : data.endIndex
            if !slice.isEmpty,
               let obj = try? JSONSerialization.jsonObject(with: Data(slice)) as? [String: Any] {
                let type = (obj["type"] as? String) ?? ""
                let content = (obj["content"] as? String) ?? ""
                let isPipeInbound = (type == "SYSTEM_MESSAGE" && content.contains("MESH-DIRECT-PIPE") && !content.contains("from=fork:"))
                if type == "USER_INPUT" || isPipeInbound {
                    hasInbound = true
                    inboundOffset = lineOffset
                    inboundMsgId = extractInboundPipeMsgId(from: content)
                    inboundTimestamp = parseTranscriptTimestamp(obj: obj, content: content)
                    candidates.removeAll()
                    endedInPlanHandoff = false
                } else if (hasInbound || seekStart == 0) && (type == "PLANNER_RESPONSE" || type == "AGENT_RESPONSE") {
                    let calls = (obj["tool_calls"] as? [[String: Any]]) ?? (obj["toolCalls"] as? [[String: Any]]) ?? []
                    let hasPlanHandoff = calls.contains { call in
                        let fn = (call["function"] as? [String: Any])?["name"] as? String
                        let name = (call["name"] as? String) ?? (call["tool_name"] as? String) ?? (call["toolName"] as? String) ?? fn ?? ""
                        return name == "exit_plan_mode" || name == "enter_plan_mode"
                    }
                    if hasPlanHandoff {
                        endedInPlanHandoff = true
                    } else {
                        if !calls.isEmpty { endedInPlanHandoff = false }
                        let cleaned = cleanSubstantiveReplyText(content)
                        if !cleaned.isEmpty {
                            endedInPlanHandoff = false
                            candidates.append(cleaned)
                        }
                    }
                }
            }
            cursor = nextCursor
        }

        guard !endedInPlanHandoff, let last = candidates.last, !last.isEmpty else {
            return nil
        }
        return ExtractedTurnReply(
            inboundOffset: inboundOffset,
            inboundTimestamp: inboundTimestamp,
            inboundMsgId: inboundMsgId,
            substantiveReply: last
        )
    }

    static func cleanSubstantiveReplyText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var lines = trimmed.components(separatedBy: "\n")
        while let last = lines.last {
            let tail = last.trimmingCharacters(in: .whitespacesAndNewlines)
            if tail.isEmpty || isExitNoiseOrInterimReply(tail) {
                lines.removeLast()
            } else {
                break
            }
        }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return isExitNoiseOrInterimReply(joined) ? "" : joined
    }

    static func isExitNoiseOrInterimReply(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if ForkFixRunner.isTransientInterimMessage(trimmed) { return true }
        guard !trimmed.contains("\n"), trimmed.count < 140 else { return false }
        if trimmed.contains("无需沉淀") && (trimmed.hasPrefix("本次") || trimmed.hasPrefix("属于一次性") || trimmed.count < 32) {
            return true
        }
        if trimmed.contains("静默挂起") && trimmed.contains("等待") {
            return true
        }
        return false
    }

    private static func extractInboundPipeMsgId(from content: String) -> String? {
        ForkFixRunner.firstMatch(pattern: "\\bmsgId=([A-Za-z0-9_-]{4,})", in: content)
    }

    private static func parseTranscriptTimestamp(obj: [String: Any], content: String) -> Date? {
        let iso = ISO8601DateFormatter()
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for key in ["timestamp", "createdAt", "created_at", "time"] {
            if let s = obj[key] as? String, let d = isoFrac.date(from: s) ?? iso.date(from: s) {
                return d
            }
        }
        if let raw = ForkFixRunner.firstMatch(pattern: "\\btimestamp=([0-9T:\\.\\-+Z]{19,35})", in: content) {
            return isoFrac.date(from: raw) ?? iso.date(from: raw)
        }
        return nil
    }
}
