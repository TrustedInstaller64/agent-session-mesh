import Foundation

extension HookHandlers {
    private struct ProtectedScope {
        let displayWorkspace: String
        let canonicalWorkspace: String
        let rawWorkspace: String
        let displayWorktree: String?
        let allowedWorktrees: [String]
    }

    static func checkForkFileWriteGuard(input: HookInput, toolCall: HookToolCall, owningJob: ForkJobRecord?, forkJobsURL: URL) -> String? {
        let scopes = resolveProtectedScopes(owningJob: owningJob, forkJobsURL: forkJobsURL)
        guard !scopes.isEmpty else { return nil }
        let candidates = toolCall.targetPaths.isEmpty ? [input.effectiveWorkspace].compactMap { $0 }.filter { !$0.isEmpty } : toolCall.targetPaths
        if candidates.isEmpty {
            let hint = scopes.first?.displayWorktree ?? AppPaths.worktreesDirectory.path
            return "[agy-session-mesh] 当前处于隔离 Fork 会话，写操作缺少可核验路径（Fail-Closed 拒绝）；请显式指向隔离 Worktree：\(hint)"
        }
        for targetPath in candidates {
            let resolvedTarget = canonicalPath(targetPath)
            for scope in scopes {
                let inWorkspace = isSameOrSubpath(resolvedTarget, of: scope.canonicalWorkspace)
                let inWorktree = scope.allowedWorktrees.contains { isSameOrSubpath(resolvedTarget, of: $0) }
                if inWorkspace && !inWorktree {
                    let wtHint = scope.displayWorktree ?? AppPaths.worktreesDirectory.path
                    return "[agy-session-mesh] 当前处于隔离 Fork 会话（或其集群子工兵），严禁修改主工作区 \(scope.displayWorkspace) 的文件（命中：\(targetPath)）；请改为修改隔离 Worktree 路径：\(wtHint)"
                }
            }
        }
        return nil
    }

    static func checkForkCommandWriteGuard(input: HookInput, toolCall: HookToolCall, owningJob: ForkJobRecord?, forkJobsURL: URL) -> String? {
        for inv in toolCall.commandInvocations {
            let expanded = expandTildeInCommand(inv.command)
            if matchesForbiddenMeshCLICommand(expanded) {
                return "[agy-session-mesh] Fork 隔离会话禁止通过命令行调用 agy-session-mesh (fork-fix|merge|archive|cancel|install|uninstall)；PR 合入、取消与归档由主分支统一裁决。"
            }
            if let sendDeny = checkForbiddenMeshSendCLICommand(expanded, owningJob: owningJob) {
                return sendDeny
            }
        }
        let scopes = resolveProtectedScopes(owningJob: owningJob, forkJobsURL: forkJobsURL)
        guard !scopes.isEmpty else { return nil }
        if toolCall.commandInvocations.isEmpty {
            if let cwd = input.effectiveWorkspace, !cwd.isEmpty {
                let resolvedCwd = canonicalPath(cwd)
                for scope in scopes where isSameOrSubpath(resolvedCwd, of: scope.canonicalWorkspace) && !scope.allowedWorktrees.contains(where: { isSameOrSubpath(resolvedCwd, of: $0) }) {
                    let wtHint = scope.displayWorktree ?? AppPaths.worktreesDirectory.path
                    return "[agy-session-mesh] 当前处于隔离 Fork 会话，拒绝在主工作区执行无法解析命令参数的命令工具；请在隔离 Worktree（\(wtHint)）内执行。"
                }
            }
            return nil
        }

        for inv in toolCall.commandInvocations {
            let expandedCmd = expandTildeInCommand(inv.command)
            guard containsShellWritePrimitive(expandedCmd) else { continue }
            let baseCwd = (inv.cwd ?? input.effectiveWorkspace).map(canonicalPath)
            let cdTargets = extractCommandDirectories(from: expandedCmd, baseCwd: baseCwd)
            for scope in scopes {
                var masked = expandedCmd
                for wt in scope.allowedWorktrees + [scope.displayWorktree ?? ""] where !wt.isEmpty {
                    masked = masked.replacingOccurrences(of: wt, with: "__ALLOWED_WT__")
                }
                let wtHint = scope.displayWorktree ?? AppPaths.worktreesDirectory.path
                if pathAppearsInCommand(scope.canonicalWorkspace, in: masked) || pathAppearsInCommand(scope.rawWorkspace, in: masked) {
                    return "[agy-session-mesh] 当前处于隔离 Fork 会话，严禁通过命令工具跨目录写入或修改主工作区 \(scope.displayWorkspace)；所有写入命令必须限定在隔离 Worktree：\(wtHint)"
                }
                let enteredMainViaCd = cdTargets.contains { dir in isSameOrSubpath(dir, of: scope.canonicalWorkspace) && !scope.allowedWorktrees.contains(where: { wt in isSameOrSubpath(dir, of: wt) }) }
                if enteredMainViaCd {
                    return "[agy-session-mesh] 当前处于隔离 Fork 会话，严禁 cd / git -C 切入主工作区 \(scope.displayWorkspace) 执行写操作；请改为操作隔离 Worktree：\(wtHint)"
                }
                let enteredAllowedWtFirst = cdTargets.first.map { firstDir in
                    matchesRegex(pattern: "^\\s*cd\\s+", in: expandedCmd) && scope.allowedWorktrees.contains { isSameOrSubpath(firstDir, of: $0) }
                } ?? false
                if let baseCwd, !enteredAllowedWtFirst, isSameOrSubpath(baseCwd, of: scope.canonicalWorkspace), !scope.allowedWorktrees.contains(where: { isSameOrSubpath(baseCwd, of: $0) }) {
                    return "[agy-session-mesh] 当前处于隔离 Fork 会话，检测到命令工作目录位于主工作区 \(scope.displayWorkspace) 且包含写原语；请先 `cd \"\(wtHint)\"` 或传 `cwd: \"\(wtHint)\"`。"
                }
            }
        }
        return nil
    }

    static func checkMainForkPollingSchedule(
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
            let jobParent = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cid.isEmpty {
                if jobParent == cid { return true }
                if jobParent.isEmpty, let targetRoot, canonicalPath(job.projectRoot) == targetRoot { return true }
                return false
            }
            if let targetRoot, jobParent.isEmpty, canonicalPath(job.projectRoot) == targetRoot { return true }
            return false
        }
        guard !relevant.isEmpty else { return nil }

        let mentionsJobId = relevant.contains { lowerPrompt.contains($0.jobId.lowercased()) }
            || matchesRegex(pattern: "\\bmf-[a-z0-9]{4,}\\b", in: lowerPrompt)
        let mentionsMeshTool = lowerPrompt.contains("mesh_read_peer")
            || lowerPrompt.contains("mesh_list_peers")
            || lowerPrompt.contains("session-mesh")
            || lowerPrompt.contains("agy-session-mesh")
            || lowerPrompt.contains("fork-jobs")
        let mentionsCombinedForkPoll = isCombinedForkPollingIntent(lowerPrompt)
        guard mentionsJobId || mentionsMeshTool || mentionsCombinedForkPoll else { return nil }

        let ids = relevant.map(\.jobId).joined(separator: ", ")
        return "[agy-session-mesh] 已拦截轮询定时器：活跃 Fork 任务（\(ids)）正在后台执行，遇到问题或完成验收后将通过内部实时管道自动唤醒本会话，无需设置 schedule 定时器反复读取。请直接向用户说明已派发 Fork 并立即结束当前回合等待自动唤醒（若在 run_workflow 脚本内需同步等待结果，请直接使用 mesh_fork_fix(wait: true)）。"
    }

    static func isAllowedForkPeerSend(toolCall: HookToolCall, owningJob: ForkJobRecord?) -> Bool {
        checkForkPeerSendDenyReason(toolCall: toolCall, owningJob: owningJob) == nil
    }

    static func checkForkPeerSendDenyReason(toolCall: HookToolCall, owningJob: ForkJobRecord?) -> String? {
        guard let target = toolCall.peerTargetId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty else {
            return "[agy-session-mesh] Fork 会话调用 mesh_send_peer 缺少 targetId（请传 targetId: \"parent\"）；禁止省略目标。"
        }
        if let explicitJobId = toolCall.peerJobId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitJobId.isEmpty,
           explicitJobId.lowercased() != "parent" {
            guard let job = owningJob else {
                return "[agy-session-mesh] 当前 Fork 会话未匹配到已登记任务记录，无法校验 jobId=\"\(explicitJobId)\"，已拒绝调用 mesh_send_peer。"
            }
            guard explicitJobId == job.jobId else {
                return "[agy-session-mesh] Fork 会话调用 mesh_send_peer 传入的 jobId (\(explicitJobId)) 与当前绑定任务 (\(job.jobId)) 冲突，禁止跨任务伪造。"
            }
        }
        if target.lowercased() == "parent" { return nil }
        guard let job = owningJob else {
            return "[agy-session-mesh] Fork 会话调用 mesh_send_peer 仅允许发往绑定的主分支（请传 targetId: \"parent\"）；当前未能核验非 parent 目标（\(target)）。"
        }
        if let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parentCid.isEmpty,
           target == parentCid {
            return nil
        }
        if target == job.jobId,
           let kind = toolCall.peerKind?.lowercased(),
           ["question", "answer", "sync"].contains(kind) {
            return nil
        }
        return "[agy-session-mesh] Fork 会话（\(job.jobId)）调用 mesh_send_peer 仅允许发往绑定的主分支（请传 targetId: \"parent\"）；禁止向无关第三方会话（\(target)）发送消息。"
    }

    private static func resolveProtectedScopes(owningJob: ForkJobRecord?, forkJobsURL: URL) -> [ProtectedScope] {
        let globalWtRoot = canonicalPath(AppPaths.worktreesDirectory.path)
        let rawGlobalWtRoot = URL(fileURLWithPath: AppPaths.worktreesDirectory.path).standardizedFileURL.path
        func makeScope(for job: ForkJobRecord, extraWts: [String] = []) -> ProtectedScope {
            var allowed = [globalWtRoot, rawGlobalWtRoot] + extraWts
            if !job.worktreePath.isEmpty {
                allowed.append(canonicalPath(job.worktreePath))
                allowed.append(URL(fileURLWithPath: job.worktreePath).standardizedFileURL.path)
            }
            return ProtectedScope(
                displayWorkspace: job.workspacePath,
                canonicalWorkspace: canonicalPath(job.workspacePath),
                rawWorkspace: URL(fileURLWithPath: job.workspacePath).standardizedFileURL.path,
                displayWorktree: job.worktreePath.isEmpty ? nil : job.worktreePath,
                allowedWorktrees: allowed
            )
        }
        if let job = owningJob,
           (!job.state.isTerminal || (job.state != .merged && job.state != .canceled && !job.worktreePath.isEmpty && FileManager.default.fileExists(atPath: job.worktreePath))) {
            return [makeScope(for: job)]
        }
        let nonTerminal = ForkJobStore(fileURL: forkJobsURL).loadAll().filter { !$0.state.isTerminal && !$0.workspacePath.isEmpty }
        let sharedWts = nonTerminal.flatMap { $0.worktreePath.isEmpty ? [] : [canonicalPath($0.worktreePath), URL(fileURLWithPath: $0.worktreePath).standardizedFileURL.path] }
        return nonTerminal.map { makeScope(for: $0, extraWts: sharedWts) }
    }

    private static func isCombinedForkPollingIntent(_ lowerPrompt: String) -> Bool {
        guard lowerPrompt.contains("fork") else { return false }
        if matchesRegex(pattern: "\\b(?:github|gitlab|bitbucket|upstream)\\s+fork\\b", in: lowerPrompt) {
            return false
        }
        let pollKeywords = [
            "poll", "status", "progress", "state", "finished", "completed", "ready_to_merge",
            "轮询", "状态", "进度", "是否完成", "跑完", "结案", "验收", "复审", "合入"
        ]
        return pollKeywords.contains { lowerPrompt.contains($0) }
    }

    static func isSameOrSubpath(_ candidate: String, of root: String) -> Bool {
        guard !root.isEmpty else { return false }
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    static func matchesRegex(pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }
}
