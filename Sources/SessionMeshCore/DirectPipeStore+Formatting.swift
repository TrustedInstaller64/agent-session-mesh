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

    public static func formatHookInjection(_ messages: [DirectPipeMessage]) -> String {
        messages.map { msg in
            let replyTag = (msg.replyTo?.isEmpty == false) ? " replyTo=\(msg.replyTo!)" : ""
            let header = "[⚡ MESH-DIRECT-PIPE msgId=\(msg.msgId) from=\(msg.fromRole):\(msg.jobId) kind=\(msg.kind.rawValue)\(replyTag)]"
            let guidance: String
            if msg.fromRole == "fork" && msg.kind == .question {
                guidance = "[请按智能分级自治协议立即通过 mesh_send_peer(targetId: \"\(msg.jobId)\", kind: \"answer\", replyTo: \"\(msg.msgId)\", message: \"...\") 秒回或请示用户后答复]"
            } else if msg.fromRole == "fork" && msg.kind == .sync && (msg.isTerminalReport == true || hasTerminalReportHeader(msg.content)) {
                guidance = "[Fork 结案结果报告已送达，请立即按报告指引核验合入或处理阻塞]"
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
