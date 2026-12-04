import Foundation

extension HookHandlers {
    private static let writeTools: Set<String> = [
        "write_file",
        "edit_file",
        "create_file",
        "delete_file",
        "replace_file_content",
        "multi_replace_file_content",
        "mcp_agy-fast_fast_apply_edits",
        "apply_edits"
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

        let owningJob = resolveOwningActiveForkJob(
            input: input,
            environment: environment,
            forkJobsURL: forkJobsURL,
            endpointConfig: endpointConfig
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
            if isAllowedForkPeerSend(toolCall: tc, owningJob: owningJob) {
                return allowResponse
            }
            let reason = "[agy-session-mesh] Fork 会话调用 mesh_send_peer 仅允许发往绑定的主分支（请传 targetId: \"parent\"）；禁止省略目标或向无关第三方会话发送消息。"
            return encodeJSON(["decision": "deny", "reason": reason])
        }

        // 3. 拦截 Fork 内部重复启动 code-reviewer；放行 claude-verifier / claude-worker / claude-explore 等集群子智能体
        if targetName == "invoke_subagent",
           tc.subagentType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "code-reviewer" {
            if inFork {
                let reason = "[agy-session-mesh] 外部 Session Mesh 编排器将按集群模式自动统一执行验收或 code-reviewer 二次复审，请勿在 Fork 内部重复启动 code-reviewer 子智能体。"
                return encodeJSON(["decision": "deny", "reason": reason])
            }
        }

        // 4. 主工作区级联写保护（覆盖 Fork 主会话与所有集群派生子工兵）
        if writeTools.contains(targetName) || targetName.hasSuffix("apply_edits") {
            guard !tc.targetPaths.isEmpty,
                  let job = owningJob,
                  !job.worktreePath.isEmpty else {
                return allowResponse
            }
            let resolvedWorkspace = canonicalPath(job.workspacePath)
            let resolvedWorktree = canonicalPath(job.worktreePath)
            for targetPath in tc.targetPaths {
                let resolvedTarget = canonicalPath(targetPath)
                let inWorkspace = (resolvedTarget == resolvedWorkspace)
                    || resolvedTarget.hasPrefix(resolvedWorkspace + "/")
                let inWorktree = (resolvedTarget == resolvedWorktree)
                    || resolvedTarget.hasPrefix(resolvedWorktree + "/")
                if inWorkspace && !inWorktree {
                    let reason = "[agy-session-mesh] 当前处于隔离 Fork 会话（或其集群子工兵），严禁修改主工作区 \(job.workspacePath) 的文件（命中：\(targetPath)）；请改为修改隔离 Worktree 路径：\(job.worktreePath)"
                    return encodeJSON(["decision": "deny", "reason": reason])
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
        let store = ForkJobStore(fileURL: forkJobsURL)
        let activeJobs = store.loadAll().filter { !$0.state.isTerminal }
        guard !activeJobs.isEmpty else { return nil }

        let cid = input.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parentCid = input.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rootCid = input.rootConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let envJobId = environment["AGY_SESSION_MESH_JOB_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !envJobId.isEmpty, let byEnv = activeJobs.first(where: { $0.jobId == envJobId }) {
            return byEnv
        }
        if !cid.isEmpty {
            if let direct = activeJobs.first(where: { $0.forkConversationId == cid }) {
                return direct
            }
            if let cached = activeJobs.first(where: { $0.descendantConversationIds?.contains(cid) == true }) {
                return cached
            }
        }
        for ancestor in [parentCid, rootCid] where !ancestor.isEmpty {
            if let hit = activeJobs.first(where: {
                $0.forkConversationId == ancestor || ($0.descendantConversationIds?.contains(ancestor) == true)
            }) {
                cacheDescendant(cid: cid, into: hit.jobId, store: store)
                return hit
            }
        }
        if let cwd = input.effectiveWorkspace, !cwd.isEmpty {
            let resolvedCwd = canonicalPath(cwd)
            if let byCwd = activeJobs.first(where: {
                guard !$0.worktreePath.isEmpty else { return false }
                let wt = canonicalPath($0.worktreePath)
                return resolvedCwd == wt || resolvedCwd.hasPrefix(wt + "/")
            }) {
                cacheDescendant(cid: cid, into: byCwd.jobId, store: store)
                return byCwd
            }
        }
        if !cid.isEmpty, let config = endpointConfig ?? ConversationAPI.EndpointConfig.resolve() {
            let ancestors = ConversationAPI.resolveAncestorChain(conversationId: cid, maxDepth: 3, config: config, timeout: 0.8)
            for anc in ancestors {
                if let hit = activeJobs.first(where: {
                    $0.forkConversationId == anc || ($0.descendantConversationIds?.contains(anc) == true)
                }) {
                    cacheDescendant(cid: cid, into: hit.jobId, store: store)
                    return hit
                }
            }
        }
        return nil
    }

    private static func checkMainForkPollingSchedule(
        input: HookInput,
        toolCall: HookToolCall,
        forkJobsURL: URL
    ) -> String? {
        guard let rawPrompt = toolCall.schedulePrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPrompt.isEmpty else {
            return nil
        }
        let lowerPrompt = rawPrompt.lowercased()
        let activeJobs = ForkJobStore(fileURL: forkJobsURL).loadAll().filter { $0.state.isActive }
        guard !activeJobs.isEmpty else { return nil }

        let cid = input.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetRoot = input.effectiveWorkspace.map { canonicalPath(ProjectIdentity.projectRoot(for: $0)) }
        let relevant = activeJobs.filter { job in
            if !cid.isEmpty && job.parentConversationId == cid { return true }
            if let targetRoot, canonicalPath(job.projectRoot) == targetRoot { return true }
            return false
        }
        guard !relevant.isEmpty else { return nil }

        let mentionsJobId = relevant.contains { lowerPrompt.contains($0.jobId.lowercased()) }
        let mentionsForkPolling = lowerPrompt.contains("mf-")
            || lowerPrompt.contains("fork")
            || lowerPrompt.contains("mesh_read_peer")
            || lowerPrompt.contains("mesh_list_peers")
        guard mentionsJobId || mentionsForkPolling else { return nil }

        let ids = relevant.map(\.jobId).joined(separator: ", ")
        return "[agy-session-mesh] 已拦截轮询定时器：活跃 Fork 任务（\(ids)）正在后台执行，遇到问题或完成验收后将通过内部实时管道自动唤醒本会话，无需设置 schedule 定时器反复读取。请直接向用户说明已派发 Fork 并立即结束当前回合等待自动唤醒（若在 run_workflow 脚本内需同步等待结果，请直接使用 mesh_fork_fix(wait: true)）。"
    }

    private static func isAllowedForkPeerSend(toolCall: HookToolCall, owningJob: ForkJobRecord?) -> Bool {
        guard let target = toolCall.peerTargetId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty else {
            return false
        }
        if let explicitJobId = toolCall.peerJobId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitJobId.isEmpty,
           explicitJobId.lowercased() != "parent" {
            guard let job = owningJob, explicitJobId == job.jobId else {
                return false
            }
        }
        if target.lowercased() == "parent" {
            return true
        }
        guard let job = owningJob else { return false }
        if let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parentCid.isEmpty,
           target == parentCid {
            return true
        }
        if target == job.jobId,
           let kind = toolCall.peerKind?.lowercased(),
           ["question", "answer", "sync"].contains(kind) {
            return true
        }
        return false
    }

    private static func cacheDescendant(cid: String, into jobId: String, store: ForkJobStore) {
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

    private static func canonicalPath(_ rawPath: String) -> String {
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
