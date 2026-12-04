import Darwin
import Foundation

public enum DirectPipeMessageKind: String, Codable, Equatable {
    case directive = "directive"
    case question = "question"
    case answer = "answer"
    case sync = "sync"
}

public enum DirectPipeDelivery: String, Codable, Equatable {
    case direct = "direct"
    case whenIdle = "when_idle"
}

public struct DirectPipeMessage: Codable, Equatable {
    public var msgId: String
    public var jobId: String
    public var fromCid: String
    public var toCid: String
    public var fromRole: String
    public var kind: DirectPipeMessageKind
    public var delivery: DirectPipeDelivery
    public var replyTo: String?
    public var content: String
    public var createdAt: Date
    public var deliveredViaLS: Bool
    public var deliveredViaHookAt: Date?
    public var isTerminalReport: Bool?

    public init(
        msgId: String = "mp-\(String(UUID().uuidString.prefix(8)).lowercased())",
        jobId: String,
        fromCid: String,
        toCid: String,
        fromRole: String,
        kind: DirectPipeMessageKind,
        delivery: DirectPipeDelivery = .direct,
        replyTo: String? = nil,
        content: String,
        createdAt: Date = Date(),
        deliveredViaLS: Bool = false,
        deliveredViaHookAt: Date? = nil,
        isTerminalReport: Bool? = nil
    ) {
        self.msgId = msgId
        self.jobId = jobId
        self.fromCid = fromCid
        self.toCid = toCid
        self.fromRole = fromRole
        self.kind = kind
        self.delivery = delivery
        self.replyTo = replyTo
        self.content = content
        self.createdAt = createdAt
        self.deliveredViaLS = deliveredViaLS
        self.deliveredViaHookAt = deliveredViaHookAt
        self.isTerminalReport = isTerminalReport
    }
}

public struct DirectPipeStore {
    public static let maxMessagesPerMailbox = 100
    public static let transcriptTailBytes: UInt64 = 64 * 1024

    public let directoryURL: URL

    public init(directoryURL: URL = AppPaths.pipesDirectory) {
        self.directoryURL = directoryURL
    }

    public static func pipesDirectory(for jobsFileURL: URL) -> URL {
        jobsFileURL.deletingLastPathComponent().appendingPathComponent("pipes", isDirectory: true)
    }

    public func mailboxURL(for conversationId: String) -> URL? {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Redaction.isSafeIdentifier(clean) else { return nil }
        return directoryURL.appendingPathComponent("\(clean).jsonl")
    }

    @discardableResult
    public func enqueue(_ message: DirectPipeMessage) throws -> DirectPipeMessage {
        guard let url = mailboxURL(for: message.toCid) else {
            throw WorktreeError.gitFailed("非法的目标会话 ID：\(message.toCid)")
        }
        return try FileLock.withExclusiveLock(at: url) {
            var list = readUnlocked(at: url)
            if let existing = list.first(where: { $0.msgId == message.msgId }) {
                return existing
            }
            list.append(message)
            if list.count > Self.maxMessagesPerMailbox {
                list = Array(list.suffix(Self.maxMessagesPerMailbox))
            }
            try writeUnlocked(list, to: url)
            return message
        }
    }

    public func markDeliveredViaLS(toCid: String, msgId: String, now: Date = Date()) {
        guard let url = mailboxURL(for: toCid) else { return }
        _ = try? FileLock.withExclusiveLock(at: url) {
            var list = readUnlocked(at: url)
            guard let idx = list.firstIndex(where: { $0.msgId == msgId }) else { return }
            list[idx].deliveredViaLS = true
            if list[idx].deliveredViaHookAt == nil {
                list[idx].deliveredViaHookAt = now
            }
            try writeUnlocked(list, to: url)
        }
    }

    public func loadMailbox(for conversationId: String) -> [DirectPipeMessage] {
        guard let url = mailboxURL(for: conversationId),
              FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        return (try? FileLock.withExclusiveLock(at: url) { readUnlocked(at: url) }) ?? []
    }

    public func consumePendingForHook(
        toCid: String,
        includeWhenIdle: Bool,
        transcriptURL: URL? = nil,
        now: Date = Date()
    ) -> [DirectPipeMessage] {
        guard let url = mailboxURL(for: toCid),
              FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        let transcriptTail = transcriptURL.flatMap { Self.readTailUTF8(of: $0) } ?? ""
        return (try? FileLock.withExclusiveLock(at: url) {
            var list = readUnlocked(at: url)
            var toInject: [DirectPipeMessage] = []
            var mutated = false
            for idx in list.indices {
                guard !list[idx].deliveredViaLS, list[idx].deliveredViaHookAt == nil else { continue }
                if !includeWhenIdle && list[idx].delivery == .whenIdle {
                    continue
                }
                if !transcriptTail.isEmpty && transcriptTail.contains(list[idx].msgId) {
                    list[idx].deliveredViaHookAt = now
                    mutated = true
                    continue
                }
                list[idx].deliveredViaHookAt = now
                toInject.append(list[idx])
                mutated = true
            }
            if mutated {
                try writeUnlocked(list, to: url)
            }
            return toInject
        }) ?? []
    }

    public func findAndConsumeReply(
        toCid: String,
        replyToMsgId: String,
        now: Date = Date()
    ) -> DirectPipeMessage? {
        guard let url = mailboxURL(for: toCid),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try? FileLock.withExclusiveLock(at: url) {
            var list = readUnlocked(at: url)
            guard let idx = list.lastIndex(where: {
                $0.kind == .answer && $0.replyTo == replyToMsgId
            }) else {
                return nil
            }
            if list[idx].deliveredViaHookAt == nil {
                list[idx].deliveredViaHookAt = now
                try writeUnlocked(list, to: url)
            }
            return list[idx]
        }
    }

    public func waitForReply(
        toCid: String,
        replyToMsgId: String,
        timeoutSeconds: Int,
        pollInterval: TimeInterval = 0.15,
        shouldAbort: (() -> Bool)? = nil
    ) -> DirectPipeMessage? {
        let clamped = max(0, min(timeoutSeconds, 300))
        guard clamped > 0 else { return nil }
        let deadline = Date().addingTimeInterval(TimeInterval(clamped))
        while true {
            if let hit = findAndConsumeReply(toCid: toCid, replyToMsgId: replyToMsgId) {
                return hit
            }
            if shouldAbort?() == true || Date() >= deadline {
                return nil
            }
            let remaining = deadline.timeIntervalSinceNow
            let slice = min(max(0.02, pollInterval), max(0.02, remaining))
            usleep(useconds_t(slice * 1_000_000))
        }
    }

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
                guidance = "[来自主分支实时直达消息，请在当前隔离 Worktree 中立即按此调整或继续执行]"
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

    private func readUnlocked(at url: URL) -> [DirectPipeMessage] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let dec = MeshJSON.makeDecoder()
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? dec.decode(DirectPipeMessage.self, from: data)
        }
    }

    private func writeUnlocked(_ messages: [DirectPipeMessage], to url: URL) throws {
        let enc = MeshJSON.makeEncoder(pretty: false)
        var lines: [String] = []
        lines.reserveCapacity(messages.count)
        for msg in messages {
            let data = try enc.encode(msg)
            if let s = String(data: data, encoding: .utf8) {
                lines.append(s)
            }
        }
        let body = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        try AtomicFile.write(Data(body.utf8), to: url, filePermissions: 0o600, directoryPermissions: 0o700)
    }

    private static func readTailUTF8(of fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let offset = fileSize > transcriptTailBytes ? fileSize - transcriptTailBytes : 0
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
