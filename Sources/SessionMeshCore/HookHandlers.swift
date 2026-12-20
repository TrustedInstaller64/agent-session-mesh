import Foundation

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
        summariesDBURL: URL? = nil,
        teamHome: URL? = nil,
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
        let allJobs = ForkJobStore(fileURL: forkJobsURL).loadAll()
        let liveWorkerJobIds = Set(allJobs.filter { hasLiveExternalWorker(job: $0) }.map(\.jobId))
        let titleCandidate = deriveTitle(input: input)
        let parentSessionId = resolveParentSessionId(input: input, sessionId: sessionId, jobs: allJobs)
        let isInternalAgent = WorkflowAgentFilter.isInternalWorkflowOrSubagent(
            conversationId: sessionId,
            title: titleCandidate,
            lastUserInput: input.lastUserInput,
            environment: environment,
            summariesDBURL: summariesDBURL,
            teamHome: teamHome,
            workspacePath: workDir.isEmpty ? nil : workDir,
            now: now
        )
        let isSubagent = (parentSessionId != nil) || isInternalAgent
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
            records = updateRosterStore(at: rosterURL, logURL: logURL, now: now) { store in
                if isSubagent {
                    store.removeValue(forKey: sessionId)
                    return
                }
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
                    lastInjectedDigest: existing?.lastInjectedDigest,
                    parentSessionId: parentSessionId ?? existing?.parentSessionId
                )
            }
        } else if isSubagent, FileManager.default.fileExists(atPath: rosterURL.path) {
            _ = updateRosterStore(at: rosterURL, logURL: logURL, now: now) { store in
                store.removeValue(forKey: sessionId)
            }
        }

        if input.event == .stop {
            let reasonKey = (input.terminationReason ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if !nonContinuableStopReasons.contains(reasonKey) {
                let pending = pipeStore.consumePendingForHook(
                    toCid: sessionId,
                    includeWhenIdle: true,
                    waitForLSWindowOnStop: true,
                    transcriptURL: transcriptURL,
                    now: now
                )
                if !pending.isEmpty {
                    let body = DirectPipeStore.formatHookInjection(pending, liveWorkerJobIds: liveWorkerJobIds)
                    return encodeJSON([
                        "decision": "continue",
                        "reason": "[⚡ MESH-DIRECT-PIPE] 收到对端未读实时消息，请处理或回复后再结束：\n\n\(body)"
                    ])
                }
                deliverForkTurnCompletionReplyIfNeeded(
                    input: input,
                    sessionId: sessionId,
                    transcriptURL: transcriptURL,
                    forkJobsURL: forkJobsURL,
                    pipeStore: pipeStore,
                    endpointConfig: endpointConfig,
                    logURL: logURL,
                    now: now
                )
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
        let pipeText = pipeMessages.isEmpty ? "" : DirectPipeStore.formatHookInjection(pipeMessages, liveWorkerJobIds: liveWorkerJobIds)

        var rosterText = ""
        if !workDir.isEmpty && !isSubagent {
            let projectRoot = ProjectIdentity.projectRoot(for: workDir)
            let excludedIds = Self.knownNonMainSessionIds(from: allJobs)
            var mergedById: [String: Session] = [:]
            for rec in records.values where (!rec.title.isEmpty || rec.isForkWorker) && !excludedIds.contains(rec.sessionId) {
                mergedById[rec.sessionId] = Session(
                    id: rec.sessionId,
                    title: rec.title,
                    state: rec.state,
                    lastSeen: rec.lastSeen,
                    projectRoot: rec.projectRoot,
                    workDir: rec.workDir,
                    parentSessionId: rec.parentSessionId,
                    isForkWorker: rec.isForkWorker
                )
            }
            let external = extraSessions?() ?? ConversationAPI.listConversations(config: endpointConfig ?? ConversationAPI.EndpointConfig.resolve(), now: now)
            for ext in external where mergedById[ext.id] == nil && !excludedIds.contains(ext.id) {
                mergedById[ext.id] = ext
            }
            let peers = Roster.peers(
                from: Array(mergedById.values),
                projectRoot: projectRoot,
                excluding: sessionId,
                now: now,
                environment: environment,
                summariesDBURL: summariesDBURL,
                teamHome: teamHome
            )
            let forks = Roster.activeForks(from: allJobs, projectRoot: projectRoot)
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
}
