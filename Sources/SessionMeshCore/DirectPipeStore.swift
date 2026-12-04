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
    public static let transcriptTailBytes: UInt64 = 128 * 1024
    public static let lsDeliveryFallbackDelay: TimeInterval = 3.0
    public static let maxStopLSGraceWait: TimeInterval = 2.0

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
        waitForLSWindowOnStop: Bool = false,
        maxStopWaitSeconds: TimeInterval = Self.maxStopLSGraceWait,
        transcriptURL: URL? = nil,
        now: Date = Date()
    ) -> [DirectPipeMessage] {
        guard let url = mailboxURL(for: toCid),
              FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        var transcriptTail = transcriptURL.flatMap { Self.readTailUTF8(of: $0) } ?? ""
        if waitForLSWindowOnStop {
            let snapshot = loadMailbox(for: toCid)
            let pendingInWindow = snapshot.filter { msg in
                guard msg.deliveredViaHookAt == nil, msg.deliveredViaLS else { return false }
                if !includeWhenIdle && msg.delivery == .whenIdle { return false }
                if !transcriptTail.isEmpty && transcriptTail.contains(msg.msgId) { return false }
                return now.timeIntervalSince(msg.createdAt) < Self.lsDeliveryFallbackDelay
            }
            if !pendingInWindow.isEmpty, let transcriptURL {
                let maxRemaining = pendingInWindow.map {
                    Self.lsDeliveryFallbackDelay - max(0, now.timeIntervalSince($0.createdAt))
                }.max() ?? 0
                let waitBudget = min(max(0, maxRemaining), max(0, maxStopWaitSeconds))
                if waitBudget > 0 {
                    let deadline = Date().addingTimeInterval(waitBudget)
                    while Date() < deadline {
                        let slice = min(0.1, max(0.01, deadline.timeIntervalSinceNow))
                        usleep(useconds_t(slice * 1_000_000))
                        transcriptTail = Self.readTailUTF8(of: transcriptURL) ?? ""
                        if !transcriptTail.isEmpty && pendingInWindow.allSatisfy({ transcriptTail.contains($0.msgId) }) {
                            break
                        }
                    }
                }
            }
        }
        return (try? FileLock.withExclusiveLock(at: url) {
            var list = readUnlocked(at: url)
            if let transcriptURL {
                transcriptTail = Self.readTailUTF8(of: transcriptURL) ?? transcriptTail
            }
            var toInject: [DirectPipeMessage] = []
            var mutated = false
            for idx in list.indices {
                guard list[idx].deliveredViaHookAt == nil else { continue }
                if !transcriptTail.isEmpty && transcriptTail.contains(list[idx].msgId) {
                    list[idx].deliveredViaHookAt = now
                    mutated = true
                    continue
                }
                if !includeWhenIdle && list[idx].delivery == .whenIdle {
                    continue
                }
                if list[idx].deliveredViaLS && !waitForLSWindowOnStop && now.timeIntervalSince(list[idx].createdAt) < Self.lsDeliveryFallbackDelay {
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
