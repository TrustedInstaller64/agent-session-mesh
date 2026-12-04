import Foundation

extension HookHandlers {
    private struct ProtectedScope {
        let displayWorkspace: String
        let canonicalWorkspace: String
        let rawWorkspace: String
        let displayWorktree: String?
        let allowedWorktrees: [String]
    }

    static func checkForkFileWriteGuard(
        input: HookInput,
        toolCall: HookToolCall,
        owningJob: ForkJobRecord?,
        forkJobsURL: URL
    ) -> String? {
        let scopes = resolveProtectedScopes(owningJob: owningJob, forkJobsURL: forkJobsURL)
        guard !scopes.isEmpty else { return nil }

        let candidates = toolCall.targetPaths.isEmpty
            ? [input.effectiveWorkspace].compactMap { $0 }.filter { !$0.isEmpty }
            : toolCall.targetPaths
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

    static func checkForkCommandWriteGuard(
        input: HookInput,
        toolCall: HookToolCall,
        owningJob: ForkJobRecord?,
        forkJobsURL: URL
    ) -> String? {
        let scopes = resolveProtectedScopes(owningJob: owningJob, forkJobsURL: forkJobsURL)
        guard !scopes.isEmpty else { return nil }

        if toolCall.commandInvocations.isEmpty {
            if let cwd = input.effectiveWorkspace, !cwd.isEmpty {
                let resolvedCwd = canonicalPath(cwd)
                for scope in scopes {
                    let inWs = isSameOrSubpath(resolvedCwd, of: scope.canonicalWorkspace)
                    let inWt = scope.allowedWorktrees.contains { isSameOrSubpath(resolvedCwd, of: $0) }
                    if inWs && !inWt {
                        let wtHint = scope.displayWorktree ?? AppPaths.worktreesDirectory.path
                        return "[agy-session-mesh] 当前处于隔离 Fork 会话，拒绝在主工作区执行无法解析命令参数的命令工具；请在隔离 Worktree（\(wtHint)）内执行。"
                    }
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
                for wt in scope.allowedWorktrees where !wt.isEmpty {
                    masked = masked.replacingOccurrences(of: wt, with: "__ALLOWED_WT__")
                }
                if let rawWt = scope.displayWorktree, !rawWt.isEmpty {
                    masked = masked.replacingOccurrences(of: rawWt, with: "__ALLOWED_WT__")
                }

                let referencesMainExplicitly = pathAppearsInCommand(scope.canonicalWorkspace, in: masked)
                    || pathAppearsInCommand(scope.rawWorkspace, in: masked)
                let wtHint = scope.displayWorktree ?? AppPaths.worktreesDirectory.path

                if referencesMainExplicitly {
                    return "[agy-session-mesh] 当前处于隔离 Fork 会话，严禁通过命令工具跨目录写入或修改主工作区 \(scope.displayWorkspace)；所有写入命令必须限定在隔离 Worktree：\(wtHint)"
                }

                let enteredMainViaCd = cdTargets.contains { dir in
                    isSameOrSubpath(dir, of: scope.canonicalWorkspace)
                        && !scope.allowedWorktrees.contains(where: { isSameOrSubpath(dir, of: $0) })
                }
                let enteredAllowedWtFirst: Bool = {
                    guard let firstDir = cdTargets.first else { return false }
                    return scope.allowedWorktrees.contains { isSameOrSubpath(firstDir, of: $0) } && !enteredMainViaCd
                }()

                if enteredMainViaCd {
                    return "[agy-session-mesh] 当前处于隔离 Fork 会话，严禁 cd / git -C 切入主工作区 \(scope.displayWorkspace) 执行写操作；请改为操作隔离 Worktree：\(wtHint)"
                }
                if let baseCwd,
                   !enteredAllowedWtFirst,
                   isSameOrSubpath(baseCwd, of: scope.canonicalWorkspace),
                   !scope.allowedWorktrees.contains(where: { isSameOrSubpath(baseCwd, of: $0) }) {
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
        if target.lowercased() == "parent" { return true }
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
        if let job = owningJob { return [makeScope(for: job)] }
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

    private static func containsShellWritePrimitive(_ cmd: String) -> Bool {
        var stripped = cmd
        for benign in ["2>&1", "1>&2", ">&2", "&>/dev/null", "2>/dev/null", "1>/dev/null", ">/dev/null", "2> /dev/null", "1> /dev/null", "> /dev/null", "->", "=>", ">=", "<="] {
            stripped = stripped.replacingOccurrences(of: benign, with: " ")
        }
        if stripped.contains(">") { return true }
        let patterns = [
            "(?:^|[;&|()\\s])(?:sudo\\s+)?(?:rm|mv|cp|mkdir|rmdir|touch|truncate|dd|install|ln|chmod|chown|patch|tee|rsync)\\b",
            "\\b(?:sed|perl|ruby)\\b[^\\n;|&]*\\s-[A-Za-z]*i\\b",
            "\\bgit\\b(?:\\s+-\\S+(?:\\s+\\S+)?)*\\s+(?:checkout|switch|reset|clean|restore|commit|merge|rebase|cherry-pick|apply|am|stash|pull|push|tag)\\b",
            "\\bgit\\b[^\\n;|&]*\\bbranch\\s+-[dDmM]\\b",
            "\\b(?:python3?|node|ruby|perl|swift)\\b[^\\n]*\\b(?:write_text|write_bytes|writeFileSync|writeFile|appendFile|unlink|remove|rmtree|rmSync|rename|replace|open\\s*\\([^)]*['\"][wa+])",
            "\\bmake\\s+install\\b"
        ]
        return patterns.contains { matchesRegex(pattern: $0, in: stripped) }
    }

    private static func extractCommandDirectories(from cmd: String, baseCwd: String?) -> [String] {
        let patterns = [
            "(?:^|[;&|()\\s])cd\\s+(?:\"([^\"]+)\"|'([^']+)'|([^\\s;&|()]+))",
            "\\bgit\\s+-C\\s+(?:\"([^\"]+)\"|'([^']+)'|([^\\s;&|()]+))"
        ]
        var dirs: [String] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsRange = NSRange(cmd.startIndex..<cmd.endIndex, in: cmd)
            for match in regex.matches(in: cmd, range: nsRange) {
                for g in 1..<match.numberOfRanges {
                    if let r = Range(match.range(at: g), in: cmd) {
                        let raw = String(cmd[r])
                        if raw != "-", let resolved = HookInput.resolveCandidatePath(raw, baseCwd: baseCwd) {
                            dirs.append(canonicalPath(resolved))
                        }
                        break
                    }
                }
            }
        }
        return dirs
    }

    private static func pathAppearsInCommand(_ path: String, in cmd: String) -> Bool {
        guard !path.isEmpty, path != "/" else { return false }
        var searchStart = cmd.startIndex
        while let range = cmd.range(of: path, range: searchStart..<cmd.endIndex) {
            let afterIdx = range.upperBound
            if afterIdx == cmd.endIndex { return true }
            let nextChar = cmd[afterIdx]
            if ["/", " ", "\t", "\n", "\"", "'", ";", "&", "|", ")"].contains(nextChar) {
                return true
            }
            searchStart = afterIdx
        }
        return false
    }

    private static func expandTildeInCommand(_ cmd: String) -> String {
        cmd.replacingOccurrences(of: "~/", with: AppPaths.homeDirectory.path + "/")
    }

    private static func isSameOrSubpath(_ candidate: String, of root: String) -> Bool {
        guard !root.isEmpty else { return false }
        return candidate == root || candidate.hasPrefix(root + "/")
    }

    private static func matchesRegex(pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }
}
