import Foundation

extension DirectPipeStore {
    public func recentMessages(
        forJobId jobId: String,
        involvedCids: [String],
        limit: Int = 8
    ) -> [DirectPipeMessage] {
        var seen: Set<String> = []
        var merged: [DirectPipeMessage] = []
        for cid in Set(involvedCids) where !cid.isEmpty {
            for msg in loadMailbox(for: cid) where msg.jobId == jobId && !seen.contains(msg.msgId) {
                seen.insert(msg.msgId)
                merged.append(msg)
            }
        }
        merged.sort { $0.createdAt < $1.createdAt }
        return Array(merged.suffix(max(1, limit)))
    }

    public static func formatHookInjection(
        _ messages: [DirectPipeMessage],
        liveWorkerJobIds: Set<String> = []
    ) -> String {
        messages.map { msg in
            let replyTag = (msg.replyTo?.isEmpty == false) ? " replyTo=\(msg.replyTo!)" : ""
            let header = "[⚡ MESH-DIRECT-PIPE msgId=\(msg.msgId) from=\(msg.fromRole):\(msg.jobId) kind=\(msg.kind.rawValue)\(replyTag)]"
            let guidance: String
            if msg.fromRole == "fork" && msg.kind == .question {
                guidance = "[请按智能分级自治协议立即通过 mesh_send_peer(targetId: \"\(msg.jobId)\", kind: \"answer\", replyTo: \"\(msg.msgId)\", message: \"...\") 秒回或请示用户后答复]"
            } else if msg.fromRole == "fork" && msg.kind == .sync && (msg.isTerminalReport == true || hasTerminalReportHeader(msg.content)) {
                guidance = "[Fork 结案结果报告已送达：【固定决策流程】请立即按报告指引核验合入或处理阻塞，并在当轮显式决定：(1) 保留该 Fork（仍有返工/后续任务或未合入改动），或 (2) 归档该 Fork（合入时传 archiveConversation: true，或调用 mesh_archive_fork(jobId: \"\(msg.jobId)\", force: true) 收起分支对话），并在回复用户时说明保留或归档决定！]"
            } else if msg.fromRole == "fork" && (msg.kind == .sync || msg.kind == .answer) {
                let isStageReceipt = msg.content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[阶段完成回执：")
                    || liveWorkerJobIds.contains(msg.jobId)
                if isStageReceipt {
                    guidance = "[来自 Fork 阶段完成回执（jobId=\(msg.jobId)）：外部编排器正执行自动复审，当前暂保留该 Fork 等待终局报告；严禁设置定时器轮询]"
                } else {
                    guidance = "[来自 Fork 实时回复（jobId=\(msg.jobId)）：【固定决策流程】主会话收到每次 Fork 回复后必须在当轮显式评估并决定：(1) 保留该 Fork（仍有后续追问/返工，或隔离 Worktree 含未合入有效改动），或 (2) 归档该 Fork（任务已闭环无需继续保留时调用 mesh_archive_fork(jobId: \"\(msg.jobId)\", force: true)；如需合入主分支则调用 mesh_merge_fork(jobId: \"\(msg.jobId)\", strategy: \"merge\", archiveConversation: true)），并在回复用户时说明保留或归档决定！]"
                }
            } else if msg.fromRole == "main" || msg.fromRole == "ui" {
                guidance = "[来自主分支实时直达消息（jobId=\(msg.jobId), msgId=\(msg.msgId)）：请在当前隔离 Worktree 中立即执行；【固定流程】本轮执行完毕结束前，必须调用 mesh_send_peer(targetId: \"parent\", jobId: \"\(msg.jobId)\", kind: \"sync\", delivery: \"direct\", replyTo: \"\(msg.msgId)\", message: \"<精炼结果摘要>\") 主动向主会话回复！]"
            } else {
                guidance = "[来自 Session Mesh 实时直达管道消息]"
            }
            return "\(header)\n\(Redaction.sanitizeMultiline(msg.content, maxLength: 1800))\n\(guidance)"
        }.joined(separator: "\n\n")
    }

    public static func hasTerminalReportHeader(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "【🌿 Fork 分支",
            "【⚠️ Fork 分支",
            "【✅ Fork 分支",
            "[🌿 Fork Execution",
            "[⚠️ Fork Execution",
            "[✅ Fork Execution"
        ]
        return prefixes.contains { trimmed.hasPrefix($0) }
    }
}
