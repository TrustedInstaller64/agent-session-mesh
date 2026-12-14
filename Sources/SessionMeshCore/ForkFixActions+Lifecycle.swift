import Foundation

extension ForkFixRunner {
    public func mergeJob(
        jobId: String,
        strategy: String = "auto",
        prTitle: String? = nil,
        prBody: String? = nil,
        baseBranch: String? = nil,
        keepWorktree: Bool = false,
        force: Bool = false,
        archiveConversation: Bool = false
    ) throws -> ForkJobRecord {
        Shell.enableDatalessMaterialization()
        guard let job = store.get(jobId: jobId) else {
            throw WorktreeError.gitFailed("未找到 Fork 任务：\(jobId)")
        }
        if !force && job.state != .readyToMerge && job.state != .needsAttention && job.state != .prCreated {
            throw WorktreeError.gitFailed("任务当前状态为 \(job.state.rawValue)，尚未就绪合入（需验收通过后合入或指定 force）")
        }
        let outcome = try WorktreeManager.mergeOrPublish(
            job: job,
            strategy: strategy,
            prTitle: prTitle,
            prBody: prBody,
            baseBranch: baseBranch,
            keepWorktree: keepWorktree,
            patchesDir: patchesDirectoryURL
        )
        var archivedNow = false
        if (archiveConversation || job.executionMode != "gui"),
           outcome.state == .merged || outcome.state == .prCreated {
            archivedNow = archiveJobConversationsIfPossible(job: job)
        }
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        return try store.update(jobId: jobId) {
            $0.state = outcome.state
            $0.diffStat = outcome.diffStat.isEmpty ? $0.diffStat : outcome.diffStat
            $0.prUrl = outcome.prUrl ?? $0.prUrl
            $0.prBranch = outcome.prBranch ?? $0.prBranch
            $0.patchPath = outcome.patchPath ?? $0.patchPath
            if archivedNow {
                $0.conversationArchived = true
                $0.conversationArchivedAt = now
            }
            $0.error = nil
            $0.workerPid = nil
            $0.childPid = nil
            $0.progress.append(outcome.message)
        } ?? job
    }

    public func cancelJob(
        jobId: String,
        archiveConversation: Bool = false
    ) throws -> ForkJobRecord {
        guard let job = store.get(jobId: jobId) else {
            throw WorktreeError.gitFailed("未找到 Fork 任务：\(jobId)")
        }
        _ = try store.update(jobId: jobId) { $0.state = .canceled }
        if let childPid = job.childPid, childPid > 1 {
            AgyStreamParser.terminateProcessTree(rootPid: childPid)
        }
        if let workerPid = job.workerPid, workerPid > 1 {
            AgyStreamParser.terminateProcessTree(rootPid: workerPid)
        }
        var archivedNow = false
        if archiveConversation || job.executionMode != "gui" {
            archivedNow = archiveJobConversationsIfPossible(job: job)
        }
        if !job.worktreePath.isEmpty {
            let repoRoot = ProjectIdentity.workingTreeRoot(for: job.workspacePath)
            _ = try? WorktreeManager.withRepositoryLock(repoRoot: repoRoot, worktreesRoot: worktreesRoot) {
                WorktreeManager.cleanupWorktree(
                    repoRoot: repoRoot,
                    worktreePath: job.worktreePath,
                    branchName: job.branchName,
                    deleteBranch: true,
                    allowedRoot: worktreesRoot
                )
            }
        }
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        return try store.update(jobId: jobId) {
            $0.state = .canceled
            if archivedNow {
                $0.conversationArchived = true
                $0.conversationArchivedAt = now
            }
            $0.workerPid = nil
            $0.childPid = nil
            $0.progress.append("任务已取消并清理隔离 Worktree")
        } ?? job
    }

    func prepareWorktreeIfNeeded(_ job: ForkJobRecord) throws -> ForkJobRecord {
        if !job.worktreePath.isEmpty, FileManager.default.fileExists(atPath: job.worktreePath) {
            return job
        }
        _ = try store.update(jobId: job.jobId) { $0.state = .preparingWorktree }
        store.appendProgress(jobId: job.jobId, message: "正在创建无损脏树快照与隔离 Worktree…")
        let prep = try WorktreeManager.prepareWorktree(
            jobId: job.jobId,
            workspacePath: job.workspacePath,
            worktreesRoot: worktreesRoot
        )
        return try store.update(jobId: job.jobId) {
            $0.worktreePath = prep.worktreePath
            $0.branchName = prep.branchName
            $0.baseCommit = prep.baseCommit
            $0.baseBranch = prep.baseBranch
            $0.baselineCommit = prep.baselineCommit
            $0.hadDirtyBaseline = prep.hadDirtyBaseline
            $0.hasRemote = prep.hasRemote
            $0.progress.append("隔离分支就绪：\(prep.branchName)")
        } ?? job
    }

    public func cliModelArguments(for spec: String?, forReview: Bool) -> [String] {
        guard let normalized = normalizeModel(spec) else { return [] }
        if normalized.lowercased().hasPrefix("orchestrator:") {
            let body = String(normalized.dropFirst("orchestrator:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return [] }
            if body.contains("+") {
                let parts = body.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
                let planner = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let executor = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !planner.isEmpty, !executor.isEmpty else { return [] }
                if forReview { return ["--model", planner] }
                let execLower = executor.lowercased()
                let orchId = (execLower.contains("neon") || execLower.contains("hydrogen")) ? "gemini-pro-orchestrator-neon"
                    : (execLower.contains("argon") ? "gemini-pro-orchestrator-argon" : "gemini-pro-orchestrator")
                let settingsObj: [String: Any] = ["orchestrator": ["planner": planner, "modelId": executor]]
                let settingsJSON = (try? JSONSerialization.data(withJSONObject: settingsObj, options: [.sortedKeys]))
                    .flatMap { String(data: $0, encoding: .utf8) }
                    ?? "{\"orchestrator\":{\"modelId\":\"\(Redaction.escape(executor))\",\"planner\":\"\(Redaction.escape(planner))\"}}"
                return ["--model", orchId, "--settings", settingsJSON]
            }
            let planner = body
            if forReview { return ["--model", planner] }
            let lower = planner.lowercased()
            let orchId = lower.contains("neon") ? "gemini-pro-orchestrator-neon"
                : (lower.contains("argon") ? "gemini-pro-orchestrator-argon" : "gemini-pro-orchestrator")
            let settingsObj: [String: Any] = ["orchestrator": ["planner": planner]]
            let settingsJSON = (try? JSONSerialization.data(withJSONObject: settingsObj, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? "{\"orchestrator\":{\"planner\":\"\(Redaction.escape(planner))\"}}"
            return ["--model", orchId, "--settings", settingsJSON]
        }
        return ["--model", normalized]
    }

    public func normalizeModel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let invalid: Set<String> = ["", "default", "inherit", "auto", "follow"]
        if trimmed.isEmpty || lower == "inherit" || lower == "auto" || lower == "follow" { return nil }
        if lower.hasPrefix("orchestrator:") {
            let body = String(trimmed.dropFirst("orchestrator:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.contains("+") {
                let parts = body.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
                let planner = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let executor = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                if invalid.contains(planner.lowercased()) || invalid.contains(executor.lowercased()) { return nil }
                return "orchestrator:\(planner)+\(executor)"
            }
            if invalid.contains(body.lowercased()) { return nil }
            return "orchestrator:\(body)"
        }
        return trimmed
    }
}
