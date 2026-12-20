import Foundation

extension WorktreeManager {
    public static let defaultRemoteTimeout: TimeInterval = 60.0

    /// 复审/验收通过后自动准备 Pull Request：有 GitHub 远端且 gh 就绪时在锁外推送并创建远端 PR；无远端或远端失败/超时时重新短暂获锁生成本地 PR 分支 fix/pr-<jobId> 与标准补丁供主分支审阅合入。
    public static func preparePullRequestOnApproval(
        job: ForkJobRecord,
        prTitle: String? = nil,
        prBody: String? = nil,
        baseBranch: String? = nil,
        patchesDir: URL? = nil,
        ghExecutable: String? = nil,
        lockTimeout: TimeInterval = 30.0,
        remoteTimeout: TimeInterval = defaultRemoteTimeout
    ) throws -> MergeOutcome {
        let repoRoot = ProjectIdentity.workingTreeRoot(for: job.workspacePath)
        let lockRoot = repositoryLockRoot(for: job.worktreePath)
        let summary = try withRepositoryLock(repoRoot: repoRoot, worktreesRoot: lockRoot, timeout: lockTimeout) {
            try commitChangesIfNeeded(in: job.worktreePath, baselineCommit: job.baselineCommit, jobId: job.jobId)
        }
        guard summary.hasChanges else {
            return MergeOutcome(state: .readyToMerge, message: "验收通过（无新增源码差异）。", prUrl: nil, prBranch: job.branchName, patchPath: nil, diffStat: "")
        }

        let resolvedGh = ghExecutable ?? Shell.resolveExecutable(
            envKey: "AGY_SESSION_MESH_GH_BIN",
            candidates: ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"],
            fallbackName: "gh"
        )
        if ProjectIdentity.hasGitRemote(in: repoRoot), let resolvedGh {
            do {
                return try publishPullRequest(
                    job: job, repoRoot: repoRoot, lockRoot: lockRoot, summary: summary,
                    prTitle: prTitle, prBody: prBody, baseBranch: baseBranch, keepWorktree: true,
                    ghExecutable: resolvedGh, lockTimeout: lockTimeout, remoteTimeout: remoteTimeout
                )
            } catch {
                return try buildLocalPullRequestFallback(
                    job: job, repoRoot: repoRoot, lockRoot: lockRoot, summary: summary,
                    baseBranch: baseBranch, patchesDir: patchesDir, lockTimeout: lockTimeout
                )
            }
        }
        return try buildLocalPullRequestFallback(
            job: job, repoRoot: repoRoot, lockRoot: lockRoot, summary: summary,
            baseBranch: baseBranch, patchesDir: patchesDir, lockTimeout: lockTimeout
        )
    }

    private static func buildLocalPullRequestFallback(
        job: ForkJobRecord,
        repoRoot: String,
        lockRoot: URL,
        summary: CommitSummary,
        baseBranch: String?,
        patchesDir: URL?,
        lockTimeout: TimeInterval
    ) throws -> MergeOutcome {
        let patchData = try exportPatchData(in: job.worktreePath, baselineCommit: job.baselineCommit)
        let patchURL = (patchesDir ?? AppPaths.patchesDirectory).appendingPathComponent("\(job.jobId).patch")
        try AtomicFile.write(patchData, to: patchURL)

        let localPRBranch = "fix/pr-\(job.jobId)"
        try withRepositoryLock(repoRoot: repoRoot, worktreesRoot: lockRoot, timeout: lockTimeout) {
            if !job.hadDirtyBaseline {
                _ = try runGit(["branch", "-f", localPRBranch, summary.headCommit], in: repoRoot)
            } else {
                let tmpDir = lockRoot.appendingPathComponent(".local-pr-\(job.jobId)", isDirectory: true)
                _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "worktree", "remove", "--force", tmpDir.path])
                _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "branch", "-D", localPRBranch])
                var createdClean = false
                if (try? runGit(["worktree", "add", "-b", localPRBranch, tmpDir.path, job.baseCommit], in: repoRoot)) != nil {
                    defer {
                        cleanupWorktree(repoRoot: repoRoot, worktreePath: tmpDir.path, branchName: localPRBranch, deleteBranch: false, allowedRoot: lockRoot)
                    }
                    if (try? runGitData(["apply", "--check", "-"], in: tmpDir.path, stdinData: patchData)) != nil,
                       (try? runGitData(["apply", "-"], in: tmpDir.path, stdinData: patchData)) != nil,
                       (try? runGit(["add", "-A"], in: tmpDir.path)) != nil,
                       (try? runGit(commitIdentityArgs(in: tmpDir.path) + ["commit", "--no-verify", "-m", "fix(mesh): resolve fork task (\(job.jobId))"], in: tmpDir.path)) != nil {
                        createdClean = true
                    }
                }
                if !createdClean {
                    _ = try runGit(["branch", "-f", localPRBranch, summary.headCommit], in: repoRoot)
                }
            }
        }

        let targetBase = baseBranch ?? job.baseBranch ?? "main"
        return MergeOutcome(
            state: .readyToMerge,
            message: "✓ 已生成本地待合入 PR 分支 \(localPRBranch) -> \(targetBase)（已附增量补丁交由主分支终审合入）",
            prUrl: nil, prBranch: localPRBranch, patchPath: patchURL.path, diffStat: summary.diffStat
        )
    }

    static func publishPullRequest(
        job: ForkJobRecord,
        repoRoot: String,
        lockRoot: URL,
        summary: CommitSummary,
        prTitle: String?,
        prBody: String?,
        baseBranch: String?,
        keepWorktree: Bool,
        ghExecutable: String? = nil,
        lockTimeout: TimeInterval = 30.0,
        remoteTimeout: TimeInterval = defaultRemoteTimeout
    ) throws -> MergeOutcome {
        guard ProjectIdentity.hasGitRemote(in: repoRoot) else { throw WorktreeError.remoteMissing }
        guard let gh = ghExecutable ?? Shell.resolveExecutable(
            envKey: "AGY_SESSION_MESH_GH_BIN",
            candidates: ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"],
            fallbackName: "gh"
        ) else {
            throw WorktreeError.ghNotAvailable
        }

        let pushBranch: String
        var tempCleanDir: URL?
        if job.hadDirtyBaseline {
            let cleanBranch = "fix/pr-\(job.jobId)"
            let patchData = try exportPatchData(in: job.worktreePath, baselineCommit: job.baselineCommit)
            let tmpDir = lockRoot.appendingPathComponent(".pr-\(job.jobId)", isDirectory: true)
            try withRepositoryLock(repoRoot: repoRoot, worktreesRoot: lockRoot, timeout: lockTimeout) {
                _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "worktree", "remove", "--force", tmpDir.path])
                _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "branch", "-D", cleanBranch])
                _ = try runGit(["worktree", "add", "-b", cleanBranch, tmpDir.path, job.baseCommit], in: repoRoot)
                do {
                    _ = try runGitData(["apply", "--check", "-"], in: tmpDir.path, stdinData: patchData)
                    _ = try runGitData(["apply", "-"], in: tmpDir.path, stdinData: patchData)
                    _ = try runGit(["add", "-A"], in: tmpDir.path)
                    _ = try runGit(commitIdentityArgs(in: tmpDir.path) + ["commit", "--no-verify", "-m", "fix(mesh): resolve fork task (\(job.jobId))"], in: tmpDir.path)
                } catch {
                    cleanupWorktree(repoRoot: repoRoot, worktreePath: tmpDir.path, branchName: cleanBranch, deleteBranch: true, allowedRoot: lockRoot)
                    throw error
                }
            }
            tempCleanDir = tmpDir
            pushBranch = cleanBranch
        } else {
            pushBranch = job.branchName
        }

        let pushDir = tempCleanDir?.path ?? job.worktreePath
        let prUrl: String
        do {
            _ = try runGit(["-c", "core.packedRefsTimeout=5000", "push", "origin", pushBranch], in: pushDir, timeout: remoteTimeout)
            let title = (prTitle?.isEmpty == false) ? prTitle! : "fix(mesh): \(Redaction.clean(job.title, maxLength: 64))"
            let body = (prBody?.isEmpty == false)
                ? prBody!
                : "## Fork 自动执行与验收报告\n\n- 任务 ID：`\(job.jobId)` · 集群模式：`\(job.effectiveClusterMode.rawValue)`\n- 验收结论：`\(job.verdict ?? "APPROVE")`\n- 执行摘要：\(job.fixSummary)\n\n```text\n\(summary.diffStat)\n```"
            var args = ["pr", "create", "--head", pushBranch, "--title", title, "--body", body]
            if let base = baseBranch ?? job.baseBranch, !base.isEmpty { args.append(contentsOf: ["--base", base]) }
            let prRes = Shell.run(executable: gh, arguments: args, in: pushDir, timeout: remoteTimeout)
            if prRes?.timedOut == true { throw WorktreeError.gitFailed("gh pr create 执行超时") }
            guard let prRes, prRes.status == 0 else {
                let err = prRes?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? "gh pr create 失败"
                throw WorktreeError.gitFailed(err.isEmpty ? "gh pr create 失败" : err)
            }
            prUrl = prRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            if let tmp = tempCleanDir {
                _ = try? withRepositoryLock(repoRoot: repoRoot, worktreesRoot: lockRoot, timeout: lockTimeout) {
                    cleanupWorktree(repoRoot: repoRoot, worktreePath: tmp.path, branchName: pushBranch, deleteBranch: true, allowedRoot: lockRoot)
                }
            }
            throw error
        }

        if tempCleanDir != nil || !keepWorktree {
            try withRepositoryLock(repoRoot: repoRoot, worktreesRoot: lockRoot, timeout: lockTimeout) {
                if let tmp = tempCleanDir {
                    cleanupWorktree(repoRoot: repoRoot, worktreePath: tmp.path, branchName: pushBranch, deleteBranch: false, allowedRoot: lockRoot)
                }
                if !keepWorktree {
                    cleanupWorktree(repoRoot: repoRoot, worktreePath: job.worktreePath, branchName: job.branchName, deleteBranch: job.hadDirtyBaseline, allowedRoot: lockRoot)
                }
            }
        }
        return MergeOutcome(state: .prCreated, message: "已推送分支并创建 PR：\(prUrl)", prUrl: prUrl, prBranch: pushBranch, patchPath: nil, diffStat: summary.diffStat)
    }
}
