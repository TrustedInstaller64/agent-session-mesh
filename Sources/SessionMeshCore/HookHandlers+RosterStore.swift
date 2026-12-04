import Darwin
import Foundation

public struct HookSessionRecord: Codable, Equatable {
    public var sessionId: String
    public var projectRoot: String
    public var workDir: String?
    public var title: String
    public var lastSeen: Date
    public var state: SessionState
    public var isForkWorker: Bool
    public var lastInjectedDigest: String?
    public var parentSessionId: String?

    public init(
        sessionId: String,
        projectRoot: String,
        workDir: String? = nil,
        title: String,
        lastSeen: Date,
        state: SessionState,
        isForkWorker: Bool,
        lastInjectedDigest: String? = nil,
        parentSessionId: String? = nil
    ) {
        self.sessionId = sessionId
        self.projectRoot = projectRoot
        self.workDir = workDir
        self.title = title
        self.lastSeen = lastSeen
        self.state = state
        self.isForkWorker = isForkWorker
        self.lastInjectedDigest = lastInjectedDigest
        self.parentSessionId = parentSessionId
    }
}

extension HookHandlers {
    static func resolveParentSessionId(
        input: HookInput,
        sessionId: String,
        jobs: [ForkJobRecord]
    ) -> String? {
        if let parent = input.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parent.isEmpty,
           parent != sessionId {
            return parent
        }
        if let root = input.rootConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty,
           root != sessionId {
            return root
        }
        if let owner = jobs.first(where: { $0.descendantConversationIds?.contains(sessionId) == true }) {
            return owner.forkConversationId ?? owner.jobId
        }
        return nil
    }

    static func knownNonMainSessionIds(from jobs: [ForkJobRecord]) -> Set<String> {
        var ids = Set<String>()
        for job in jobs {
            if let fcid = job.forkConversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !fcid.isEmpty {
                ids.insert(fcid)
            }
            for desc in job.descendantConversationIds ?? [] {
                let clean = desc.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { ids.insert(clean) }
            }
        }
        return ids
    }

    public static func appendErrorLog(_ message: String, to logURL: URL = AppPaths.errorLogURL) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(Redaction.clean(message, maxLength: 300))\n"
        guard let data = line.data(using: .utf8) else { return }
        _ = try? FileLock.withExclusiveLock(at: logURL) {
            rotateLogIfNeeded(logURL)
            let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd >= 0 {
                data.withUnsafeBytes { buf in _ = Darwin.write(fd, buf.baseAddress, buf.count) }
                close(fd)
            }
        }
    }

    static func updateRosterStore(
        at url: URL,
        logURL: URL,
        now: Date,
        mutate: (inout [String: HookSessionRecord]) -> Void
    ) -> [String: HookSessionRecord] {
        do {
            return try FileLock.withExclusiveLock(at: url) {
                var store: [String: HookSessionRecord] = [:]
                if let data = try? Data(contentsOf: url),
                   let decoded = try? MeshJSON.makeDecoder().decode([String: HookSessionRecord].self, from: data) {
                    store = decoded
                }
                mutate(&store)
                store = store.filter {
                    let hasParent = !($0.value.parentSessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    return !hasParent && now.timeIntervalSince($0.value.lastSeen) <= storeRetention
                }
                if store.count > maxStoredSessions {
                    let top = store.sorted { $0.value.lastSeen > $1.value.lastSeen }.prefix(maxStoredSessions)
                    store = Dictionary(uniqueKeysWithValues: top.map { ($0.key, $0.value) })
                }
                let encoded = try MeshJSON.makeEncoder(pretty: true).encode(store)
                try AtomicFile.write(encoded, to: url)
                return store
            }
        } catch {
            appendErrorLog("roster store update failed: \(error.localizedDescription)", to: logURL)
            return [:]
        }
    }

    static func deriveTitle(input: HookInput) -> String {
        if let text = input.lastUserInput?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return Redaction.clean(text, maxLength: Redaction.maxTitleLength)
        }
        return ""
    }

    static func encodeJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func simpleDigest(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    private static func rotateLogIfNeeded(_ url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size >= logRotationThreshold else { return }
        let rotated = URL(fileURLWithPath: url.path + ".1")
        try? FileManager.default.removeItem(at: rotated)
        try? FileManager.default.moveItem(at: url, to: rotated)
    }
}
