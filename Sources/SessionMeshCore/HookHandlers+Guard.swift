import Foundation

extension HookHandlers {
    static let writeTools: Set<String> = [
        "write_file",
        "edit_file",
        "create_file",
        "delete_file",
        "replace_file_content",
        "multi_replace_file_content",
        "mcp_agy-fast_fast_apply_edits",
        "apply_edits"
    ]

    static let commandTools: Set<String> = [
        "run_command",
        "run_checks",
        "mcp_agy-fast_fast_run_checks"
    ]

    public static func handleGuard(
        _ input: HookInput,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        forkJobsURL: URL = AppPaths.forkJobsFileURL,
        endpointConfig: ConversationAPI.EndpointConfig? = nil
    ) -> String {
        let allowResponse = encodeJSON(["decision": "allow"])
        guard let tc = input.toolCall else { return allowResponse }
        let targetName = (tc.name == "call_mcp_tool" ? (tc.nestedToolName ?? "") : tc.name).lowercased()

        let owningJob = resolveOwningForkJob(
            input: input,
            environment: environment,
            forkJobsURL: forkJobsURL,
            endpointConfig: endpointConfig,
            includeTerminal: true
        )
        let inFork = owningJob != nil || isForkSession(
            conversationId: input.conversationId,
            cwd: input.effectiveWorkspace,
            environment: environment,
            forkJobsURL: forkJobsURL,
            parentConversationId: input.parentConversationId,
            rootConversationId: input.rootConversationId
        )

        // 0. 拦截主分支对活跃 Fork 设置一次性 schedule 定时器反复轮询（Fork 将通过双擎实时管道自动唤醒主分支）
        if !inFork, targetName == "schedule", !tc.isCronSchedule {
            if let denyReason = checkMainForkPollingSchedule(input: input, toolCall: tc, forkJobsURL: forkJobsURL) {
                return encodeJSON(["decision": "deny", "reason": denyReason])
            }
        }

        // 1. 严禁 Fork 会话及其子工兵调用递归派生、越权合入或越权归档
        for forbidden in ["mesh_fork_fix", "mesh_merge_fork", "mesh_archive_fork"] where targetName.contains(forbidden) {
            guard inFork else { return allowResponse }
            let reason = "[agy-session-mesh] Fork 隔离会话禁止调用 \(forbidden)；请在当前隔离工作树内完成开发与验证，PR 审阅、合入与归档由主分支统一裁决。"
            return encodeJSON(["decision": "deny", "reason": reason])
        }

        // 2. 双向实时管道：允许 Fork 会话调用 mesh_send_peer 仅向绑定的主分支发送消息，严禁无目标或向第三方乱发
        if targetName.contains("mesh_send_peer") {
            guard inFork else { return allowResponse }
            if let denyReason = checkForkPeerSendDenyReason(toolCall: tc, owningJob: owningJob) {
                return encodeJSON(["decision": "deny", "reason": denyReason])
            }
            return allowResponse
        }

        // 3. 拦截 Fork 内部重复启动 code-reviewer；放行 claude-verifier / claude-worker / claude-explore 等集群子智能体
        if targetName == "invoke_subagent",
           tc.subagentType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "code-reviewer" {
            if inFork {
                let reason = "[agy-session-mesh] 外部 Session Mesh 编排器将按集群模式自动统一执行验收或 code-reviewer 二次复审，请勿在 Fork 内部重复启动 code-reviewer 子智能体。"
                return encodeJSON(["decision": "deny", "reason": reason])
            }
        }

        // 4. 主工作区级联写保护（覆盖 Fork 主会话、集群子工兵及 owningJob==nil 保守 Fail-Closed 与命令工具拦截）
        if inFork {
            if writeTools.contains(targetName) || targetName.hasSuffix("apply_edits") {
                if let denyReason = checkForkFileWriteGuard(
                    input: input,
                    toolCall: tc,
                    owningJob: owningJob,
                    forkJobsURL: forkJobsURL
                ) {
                    return encodeJSON(["decision": "deny", "reason": denyReason])
                }
            }
            if commandTools.contains(targetName) || targetName.hasSuffix("run_checks") || !tc.commandInvocations.isEmpty {
                if let denyReason = checkForkCommandWriteGuard(
                    input: input,
                    toolCall: tc,
                    owningJob: owningJob,
                    forkJobsURL: forkJobsURL
                ) {
                    return encodeJSON(["decision": "deny", "reason": denyReason])
                }
            }
        }

        return allowResponse
    }

    public static func isForkSession(
        conversationId: String?,
        cwd: String?,
        environment: [String: String],
        forkJobsURL: URL,
        parentConversationId: String? = nil,
        rootConversationId: String? = nil
    ) -> Bool {
        if environment["AGY_SESSION_MESH_ROLE"] == "fork" {
            return true
        }
        if let cwd, !cwd.isEmpty {
            let resolvedCwd = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            let worktreesRoot = AppPaths.worktreesDirectory.resolvingSymlinksInPath().path
            if resolvedCwd == worktreesRoot || resolvedCwd.hasPrefix(worktreesRoot + "/") {
                return true
            }
        }
        let store = ForkJobStore(fileURL: forkJobsURL)
        let jobs = store.loadAll()
        let idsToCheck = [conversationId, parentConversationId, rootConversationId]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for id in idsToCheck {
            if jobs.contains(where: { $0.forkConversationId == id || ($0.descendantConversationIds?.contains(id) == true) }) {
                return true
            }
        }
        return false
    }

    public static func resolveOwningActiveForkJob(
        input: HookInput,
        environment: [String: String],
        forkJobsURL: URL,
        endpointConfig: ConversationAPI.EndpointConfig? = nil
    ) -> ForkJobRecord? {
        resolveOwningForkJob(
            input: input,
            environment: environment,
            forkJobsURL: forkJobsURL,
            endpointConfig: endpointConfig,
            includeTerminal: false
        )
    }

    public static func resolveOwningForkJob(
        input: HookInput,
        environment: [String: String],
        forkJobsURL: URL,
        endpointConfig: ConversationAPI.EndpointConfig? = nil,
        includeTerminal: Bool = true
    ) -> ForkJobRecord? {
        let store = ForkJobStore(fileURL: forkJobsURL)
        let allJobs = store.loadAll()
        guard !allJobs.isEmpty else { return nil }

        let cid = input.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parentCid = input.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rootCid = input.rootConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let envJobId = environment["AGY_SESSION_MESH_JOB_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedCwd = input.effectiveWorkspace.flatMap { $0.isEmpty ? nil : canonicalPath($0) }
        var cachedAncestors: [String]?

        func ancestorsIfNeeded() -> [String] {
            if let cachedAncestors { return cachedAncestors }
            guard !cid.isEmpty,
                  !allJobs.contains(where: { $0.forkConversationId == cid || ($0.descendantConversationIds?.contains(cid) == true) }),
                  let config = endpointConfig ?? ConversationAPI.EndpointConfig.resolve() else {
                cachedAncestors = []
                return []
            }
            let fetched = ConversationAPI.resolveAncestorChain(conversationId: cid, maxDepth: 3, config: config, timeout: 0.8)
            cachedAncestors = fetched
            return fetched
        }

        func match(in pool: [ForkJobRecord], requireLiveWorktree: Bool) -> ForkJobRecord? {
            guard !pool.isEmpty else { return nil }
            if !envJobId.isEmpty, let byEnv = pool.first(where: { $0.jobId == envJobId }) {
                return byEnv
            }
            if !cid.isEmpty {
                if let direct = pool.first(where: { $0.forkConversationId == cid }) { return direct }
                if let cached = pool.first(where: { $0.descendantConversationIds?.contains(cid) == true }) { return cached }
            }
            for ancestor in [parentCid, rootCid] where !ancestor.isEmpty {
                if let hit = pool.first(where: {
                    $0.forkConversationId == ancestor || ($0.descendantConversationIds?.contains(ancestor) == true)
                }) {
                    cacheDescendant(cid: cid, into: hit.jobId, store: store)
                    return hit
                }
            }
            if let resolvedCwd {
                if let byCwd = pool.first(where: { job in
                    guard !job.worktreePath.isEmpty else { return false }
                    if requireLiveWorktree && !FileManager.default.fileExists(atPath: job.worktreePath) { return false }
                    let wt = canonicalPath(job.worktreePath)
                    return resolvedCwd == wt || resolvedCwd.hasPrefix(wt + "/")
                }) {
                    cacheDescendant(cid: cid, into: byCwd.jobId, store: store)
                    return byCwd
                }
            }
            for anc in ancestorsIfNeeded() {
                if let hit = pool.first(where: {
                    $0.forkConversationId == anc || ($0.descendantConversationIds?.contains(anc) == true)
                }) {
                    cacheDescendant(cid: cid, into: hit.jobId, store: store)
                    return hit
                }
            }
            return nil
        }

        let unarchFirst: (ForkJobRecord, ForkJobRecord) -> Bool = { lhs, rhs in
            let lUnarch = (lhs.conversationArchived != true)
            let rUnarch = (rhs.conversationArchived != true)
            if lUnarch != rUnarch { return lUnarch && !rUnarch }
            return lhs.updatedAt > rhs.updatedAt
        }
        let nonTerminalUnarch = allJobs.filter { !$0.state.isTerminal && $0.conversationArchived != true }.sorted(by: unarchFirst)
        if let activeHit = match(in: nonTerminalUnarch, requireLiveWorktree: false) {
            return activeHit
        }
        if includeTerminal {
            let terminalUnarch = allJobs.filter { $0.state.isTerminal && $0.conversationArchived != true }.sorted(by: unarchFirst)
            if let termHit = match(in: terminalUnarch, requireLiveWorktree: true) {
                return termHit
            }
        }
        let nonTerminalArch = allJobs.filter { !$0.state.isTerminal && $0.conversationArchived == true }.sorted(by: unarchFirst)
        if let archHit = match(in: nonTerminalArch, requireLiveWorktree: false) {
            return archHit
        }
        guard includeTerminal else { return nil }
        let terminalArch = allJobs.filter { $0.state.isTerminal && $0.conversationArchived == true }.sorted(by: unarchFirst)
        return match(in: terminalArch, requireLiveWorktree: true)
    }

    static func cacheDescendant(cid: String, into jobId: String, store: ForkJobStore) {
        guard !cid.isEmpty else { return }
        _ = try? store.update(jobId: jobId) { job in
            if job.forkConversationId == cid { return }
            var list = job.descendantConversationIds ?? []
            if !list.contains(cid) {
                list.append(cid)
                if list.count > 64 { list = Array(list.suffix(64)) }
                job.descendantConversationIds = list
            }
        }
    }

    static func canonicalPath(_ rawPath: String) -> String {
        let fm = FileManager.default
        let expanded: String
        if rawPath == "~" {
            expanded = AppPaths.homeDirectory.path
        } else if rawPath.hasPrefix("~/") {
            expanded = AppPaths.homeDirectory.path + "/" + String(rawPath.dropFirst(2))
        } else {
            expanded = rawPath
        }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL
        if fm.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().path
        }
        var missingComponents: [String] = []
        var cursor = standardized
        while cursor.path != "/" && !cursor.path.isEmpty && !fm.fileExists(atPath: cursor.path) {
            missingComponents.append(cursor.lastPathComponent)
            cursor = cursor.deletingLastPathComponent()
        }
        var resolved = cursor.resolvingSymlinksInPath()
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }
}
