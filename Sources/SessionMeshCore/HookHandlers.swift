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
}

public enum HookHandlers {
    public static let storeRetention: TimeInterval = 24 * 60 * 60
    public static let maxStoredSessions = 256
    public static let logRotationThreshold: UInt64 = 256 * 1024
    private static let nonContinuableStopReasons: Set<String> = [
        "USER_CANCELED",
        "ERROR",
        "MAX_INVOCATIONS",
        "MAX_FORCED_INVOCATIONS",
        "MAX_TOKEN_BUDGET_EXCEEDED"
    ]

    public static func readInput(from handle: FileHandle = .standardInput) -> HookInput? {
        HookInput(data: handle.readDataToEndOfFile())
    }

    public static func handle(
        _ input: HookInput,
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        rosterURL: URL = AppPaths.rosterFileURL,
        forkJobsURL: URL = AppPaths.forkJobsFileURL,
        pipesDirURL: URL? = nil,
        logURL: URL = AppPaths.errorLogURL,
        endpointConfig: ConversationAPI.EndpointConfig? = nil,
        extraSessions: (() -> [Session])? = nil
    ) -> String {
        if input.event == .preToolUse {
            return handleGuard(
                input,
                environment: environment,
                forkJobsURL: forkJobsURL,
                endpointConfig: endpointConfig
            )
        }
        if environment["AGY_CODE_REVIEW_NO_MCP"] == "1" {
            return "{}"
        }
        guard let sessionId = input.conversationId, !sessionId.isEmpty else {
            return "{}"
        }
        if case .unknown = input.event {
            return "{}"
        }

        let resolvedPipesDir = pipesDirURL ?? DirectPipeStore.pipesDirectory(for: forkJobsURL)
        let pipeStore = DirectPipeStore(directoryURL: resolvedPipesDir)
        let transcriptURL: URL? = {
            if let tp = input.transcriptPath?.trimmingCharacters(in: .whitespacesAndNewlines), !tp.isEmpty {
                return URL(fileURLWithPath: tp)
            }
            return TranscriptDigest.locateTranscript(conversationId: sessionId)
        }()

        let workDir = input.effectiveWorkspace ?? ""
        let isFork = isForkSession(
            conversationId: sessionId,
            cwd: workDir.isEmpty ? nil : workDir,
            environment: environment,
            forkJobsURL: forkJobsURL,
            parentConversationId: input.parentConversationId,
            rootConversationId: input.rootConversationId
        )

        var previousDigest: String?
        var records: [String: HookSessionRecord] = [:]
        if !workDir.isEmpty {
            let projectRoot = ProjectIdentity.projectRoot(for: workDir)
            let nextState: SessionState = (input.event == .stop) ? .idle : .running
            let titleCandidate = deriveTitle(input: input)
            records = updateRosterStore(at: rosterURL, logURL: logURL, now: now) { store in
                let existing = store[sessionId]
                previousDigest = existing?.lastInjectedDigest
                let title = titleCandidate.isEmpty ? (existing?.title ?? "") : titleCandidate
                if existing == nil && title.isEmpty && !isFork { return }
                store[sessionId] = HookSessionRecord(
                    sessionId: sessionId,
                    projectRoot: projectRoot,
                    workDir: workDir,
                    title: Redaction.clean(title),
                    lastSeen: now,
                    state: nextState,
                    isForkWorker: isFork || (existing?.isForkWorker ?? false),
                    lastInjectedDigest: existing?.lastInjectedDigest
                )
            }
        }

        if input.event == .stop {
            let reasonKey = (input.terminationReason ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !nonContinuableStopReasons.contains(reasonKey) {
                let pending = pipeStore.consumePendingForHook(
                    toCid: sessionId,
                    includeWhenIdle: true,
                    transcriptURL: transcriptURL,
                    now: now
                )
                if !pending.isEmpty {
                    let body = DirectPipeStore.formatHookInjection(pending)
                    return encodeJSON([
                        "decision": "continue",
                        "reason": "[⚡ MESH-DIRECT-PIPE] 收到对端未读实时消息，请处理或回复后再结束：\n\n\(body)"
                    ])
                }
            }
            return "{}"
        }

        guard input.event == .sessionStart || input.event == .preInvocation else {
            return "{}"
        }

        let pipeMessages = pipeStore.consumePendingForHook(
            toCid: sessionId,
            includeWhenIdle: input.event == .sessionStart,
            transcriptURL: transcriptURL,
            now: now
        )
        let pipeText = pipeMessages.isEmpty ? "" : DirectPipeStore.formatHookInjection(pipeMessages)

        var rosterText = ""
        if !workDir.isEmpty {
            let projectRoot = ProjectIdentity.projectRoot(for: workDir)
            var mergedById: [String: Session] = [:]
            for rec in records.values where !rec.title.isEmpty || rec.isForkWorker {
                mergedById[rec.sessionId] = Session(
                    id: rec.sessionId,
                    title: rec.title,
                    state: rec.state,
                    lastSeen: rec.lastSeen,
                    projectRoot: rec.projectRoot,
                    workDir: rec.workDir,
                    isForkWorker: rec.isForkWorker
                )
            }
            let external = extraSessions?() ?? ConversationAPI.listConversations(now: now)
            for ext in external where mergedById[ext.id] == nil {
                mergedById[ext.id] = ext
            }
            let peers = Roster.peers(from: Array(mergedById.values), projectRoot: projectRoot, excluding: sessionId, now: now)
            let jobs = ForkJobStore(fileURL: forkJobsURL).loadAll()
            let forks = Roster.activeForks(from: jobs, projectRoot: projectRoot)
            let candidate = Roster.formatContext(projectRoot: projectRoot, peers: peers, forks: forks)
            if !candidate.isEmpty {
                let stableKey = Roster.stableDigestInput(projectRoot: projectRoot, peers: peers, forks: forks)
                let digest = simpleDigest(stableKey)
                if input.event == .sessionStart || previousDigest != digest {
                    rosterText = candidate
                    _ = updateRosterStore(at: rosterURL, logURL: logURL, now: now) { store in
                        store[sessionId]?.lastInjectedDigest = digest
                    }
                }
            }
        }

        var steps: [[String: Any]] = []
        if !rosterText.isEmpty {
            steps.append(["systemMessage": ["systemMessage": rosterText]])
        }
        if !pipeText.isEmpty {
            steps.append(["systemMessage": ["systemMessage": pipeText]])
        }
        guard !steps.isEmpty else { return "{}" }
        return encodeJSON(["injectSteps": steps, "terminationBehavior": ""])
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

    private static func updateRosterStore(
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
                store = store.filter { now.timeIntervalSince($0.value.lastSeen) <= storeRetention }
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

    private static func deriveTitle(input: HookInput) -> String {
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

    private static func simpleDigest(_ text: String) -> String {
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
