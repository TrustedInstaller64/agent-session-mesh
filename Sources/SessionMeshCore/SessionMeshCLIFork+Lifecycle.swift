import Foundation

extension SessionMeshCLI {
    static func isForkCaller(
        environment env: [String: String],
        cwd: String,
        runner: ForkFixRunner,
        checkDefaultWorktreesRoot: Bool = true
    ) -> Bool {
        if env["AGY_SESSION_MESH_ROLE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "fork" {
            return true
        }
        let envJobId = (env["AGY_SESSION_MESH_JOB_ID"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !envJobId.isEmpty {
            return true
        }
        let allJobs = runner.store.loadAll()
        let cidCandidates = [
            env["ANTIGRAVITY_CONVERSATION_ID"],
            env["ANTIGRAVITY_PARENT_CONVERSATION_ID"],
            env["ANTIGRAVITY_ROOT_CONVERSATION_ID"]
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for cid in cidCandidates {
            if allJobs.contains(where: {
                $0.forkConversationId == cid || ($0.descendantConversationIds?.contains(cid) == true)
            }) {
                return true
            }
        }
        if !cwd.isEmpty {
            let resolvedCwd = HookHandlers.canonicalPath(cwd)
            var roots = [HookHandlers.canonicalPath(runner.worktreesRoot.path)]
            if checkDefaultWorktreesRoot {
                roots.append(HookHandlers.canonicalPath(AppPaths.worktreesDirectory.path))
            }
            roots.append(contentsOf: allJobs.filter {
                !$0.state.isTerminal || (!$0.worktreePath.isEmpty && FileManager.default.fileExists(atPath: $0.worktreePath))
            }.compactMap {
                $0.worktreePath.isEmpty ? nil : HookHandlers.canonicalPath($0.worktreePath)
            })
            if roots.contains(where: { !$0.isEmpty && (resolvedCwd == $0 || resolvedCwd.hasPrefix($0 + "/")) }) {
                return true
            }
        }
        return false
    }

    static func resolveOwningForkJob(
        environment env: [String: String],
        cwd: String,
        runner: ForkFixRunner
    ) -> ForkJobRecord? {
        let envJobId = (env["AGY_SESSION_MESH_JOB_ID"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !envJobId.isEmpty {
            return runner.store.get(jobId: envJobId)
        }
        let allJobs = runner.store.loadAll()
        guard !allJobs.isEmpty else { return nil }
        let unarchFirst: (ForkJobRecord, ForkJobRecord) -> Bool = {
            ($0.conversationArchived != true) != ($1.conversationArchived != true) ? ($0.conversationArchived != true) : ($0.updatedAt > $1.updatedAt)
        }
        let nonTerminal = allJobs.filter { !$0.state.isTerminal }.sorted(by: unarchFirst)
        let terminal = allJobs.filter { $0.state.isTerminal }.sorted(by: unarchFirst)
        let cidCandidates = [
            env["ANTIGRAVITY_CONVERSATION_ID"],
            env["ANTIGRAVITY_PARENT_CONVERSATION_ID"],
            env["ANTIGRAVITY_ROOT_CONVERSATION_ID"]
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for pool in [nonTerminal, terminal] where !pool.isEmpty {
            for cid in cidCandidates {
                if let hit = pool.first(where: {
                    $0.forkConversationId == cid || ($0.descendantConversationIds?.contains(cid) == true)
                }) {
                    return hit
                }
            }
        }
        if !cwd.isEmpty {
            let resolvedCwd = HookHandlers.canonicalPath(cwd)
            for (pool, requireExists) in [(nonTerminal, false), (terminal, true)] where !pool.isEmpty {
                let byWorktree = pool.filter { job in
                    guard !job.worktreePath.isEmpty else { return false }
                    if requireExists && !FileManager.default.fileExists(atPath: job.worktreePath) { return false }
                    let wt = HookHandlers.canonicalPath(job.worktreePath)
                    return !wt.isEmpty && (resolvedCwd == wt || resolvedCwd.hasPrefix(wt + "/"))
                }
                if let first = byWorktree.first { return first }
            }
        }
        if let selfCid = cidCandidates.first, let config = runner.endpointProvider() {
            let ancestors = ConversationAPI.resolveAncestorChain(conversationId: selfCid, maxDepth: 3, config: config, timeout: 0.8)
            for pool in [nonTerminal, terminal] where !pool.isEmpty {
                for anc in ancestors {
                    if let hit = pool.first(where: {
                        $0.forkConversationId == anc || ($0.descendantConversationIds?.contains(anc) == true)
                    }) {
                        return hit
                    }
                }
            }
        }
        let resolvedCwd = cwd.isEmpty ? "" : HookHandlers.canonicalPath(cwd)
        let wtRoots = [HookHandlers.canonicalPath(runner.worktreesRoot.path), HookHandlers.canonicalPath(AppPaths.worktreesDirectory.path)]
        let inUnmatchedWorktree = !resolvedCwd.isEmpty && wtRoots.contains(where: { !$0.isEmpty && (resolvedCwd == $0 || resolvedCwd.hasPrefix($0 + "/")) })
        guard !inUnmatchedWorktree else { return nil }

        func matchesWorkspace(_ job: ForkJobRecord) -> Bool {
            guard !resolvedCwd.isEmpty else { return true }
            let ws = HookHandlers.canonicalPath(job.workspacePath)
            let root = HookHandlers.canonicalPath(job.projectRoot)
            return HookHandlers.isSameOrSubpath(resolvedCwd, of: ws) || HookHandlers.isSameOrSubpath(resolvedCwd, of: root)
        }

        let nonTerminalBound = nonTerminal.filter {
            $0.conversationArchived != true && ($0.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) && matchesWorkspace($0)
        }
        if nonTerminalBound.count == 1 { return nonTerminalBound[0] }
        if nonTerminalBound.isEmpty {
            let unarchivedLive = terminal.filter {
                $0.conversationArchived != true
                    && ($0.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    && !$0.worktreePath.isEmpty
                    && FileManager.default.fileExists(atPath: $0.worktreePath)
                    && matchesWorkspace($0)
            }
            if unarchivedLive.count == 1 { return unarchivedLive[0] }
        }
        return nil
    }

    static func runMerge(
        _ args: [String],
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath,
        runner customRunner: ForkFixRunner? = nil
    ) -> Int32 {
        let activeRunner = customRunner ?? ForkFixRunner()
        if isForkCaller(environment: env, cwd: cwd, runner: activeRunner, checkDefaultWorktreesRoot: customRunner == nil) {
            writeErr("Fork 隔离会话禁止调用 merge")
            return 1
        }
        let flags = parseFlags(args)
        guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
            writeErr("缺少 --job-id")
            return 1
        }
        do {
            let result = try activeRunner.mergeJob(
                jobId: jobId,
                strategy: flags.values["strategy"] ?? "auto",
                prTitle: flags.values["pr-title"],
                prBody: flags.values["pr-body"],
                baseBranch: flags.values["base-branch"],
                keepWorktree: flags.booleans.contains("keep-worktree"),
                force: flags.booleans.contains("force"),
                archiveConversation: flags.booleans.contains("archive")
            )
            printJSON(result)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    static func runArchive(
        _ args: [String],
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath,
        runner customRunner: ForkFixRunner? = nil
    ) -> Int32 {
        let activeRunner = customRunner ?? ForkFixRunner()
        if isForkCaller(environment: env, cwd: cwd, runner: activeRunner, checkDefaultWorktreesRoot: customRunner == nil) {
            writeErr("Fork 隔离会话禁止调用 archive")
            return 1
        }
        let flags = parseFlags(args)
        do {
            if flags.booleans.contains("all-completed") {
                let batch = try activeRunner.archiveCompletedForkConversations(
                    workspacePath: flags.values["workspace"],
                    parentConversationId: flags.values["cid"]
                )
                printJSON(batch)
                return 0
            }
            guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
                writeErr("缺少 --job-id（或使用 --all-completed）")
                return 1
            }
            let archived = try activeRunner.archiveForkConversation(
                jobId: jobId,
                force: flags.booleans.contains("force")
            )
            printJSON(archived)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    static func runCancel(
        _ args: [String],
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath,
        runner customRunner: ForkFixRunner? = nil
    ) -> Int32 {
        let activeRunner = customRunner ?? ForkFixRunner()
        if isForkCaller(environment: env, cwd: cwd, runner: activeRunner, checkDefaultWorktreesRoot: customRunner == nil) {
            writeErr("Fork 隔离会话禁止调用 cancel")
            return 1
        }
        let flags = parseFlags(args)
        guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
            writeErr("缺少 --job-id")
            return 1
        }
        do {
            let result = try activeRunner.cancelJob(
                jobId: jobId,
                archiveConversation: flags.booleans.contains("archive")
            )
            printJSON(result)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    static func runStatus(_ args: [String], store customStore: ForkJobStore? = nil) -> Int32 {
        let flags = parseFlags(args)
        let store = customStore ?? ForkJobStore()
        if let jobId = flags.values["job-id"], !jobId.isEmpty {
            guard let job = store.get(jobId: jobId) else {
                writeErr("未找到任务：\(jobId)")
                return 1
            }
            printJSON(job)
            return 0
        }
        if flags.values["cid"] != nil || flags.values["workspace"] != nil {
            let job = store.latest(parentConversationId: flags.values["cid"], workspacePath: flags.values["workspace"])
            if let job {
                printJSON(job)
            } else {
                print("null")
            }
            return 0
        }
        printJSON(store.loadAll())
        return 0
    }

    static func runNotifyParent(_ args: [String], runner customRunner: ForkFixRunner? = nil) -> Int32 {
        let flags = parseFlags(args)
        guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
            writeErr("缺少 --job-id")
            return 1
        }
        do {
            let outcome = try (customRunner ?? ForkFixRunner()).buildAndMarkParentReport(
                jobId: jobId,
                markReported: flags.booleans.contains("mark-reported"),
                sendViaLS: flags.booleans.contains("send-ls")
            )
            struct ReportDTO: Encodable {
                let jobId: String
                let parentConversationId: String?
                let sentViaLS: Bool
                let markdown: String
                let job: ForkJobRecord
            }
            printJSON(ReportDTO(
                jobId: outcome.job.jobId,
                parentConversationId: outcome.job.parentConversationId,
                sentViaLS: outcome.sentViaLS,
                markdown: outcome.markdown,
                job: outcome.job
            ))
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }
}
