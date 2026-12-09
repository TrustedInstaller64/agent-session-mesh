import Foundation

extension WorktreeManager {
    /// 复审/验收通过后自动准备 Pull Request：有 GitHub 远端且 gh 就绪时推送并创建远端 PR；无远端时生成本地 PR 分支 fix/pr-<jobId> 与标准补丁供主分支审阅合入。
    public static func preparePullRequestOnApproval(
        job: ForkJobRecord,
        prTitle: String? = nil,
        prBody: String? = nil,
        baseBranch: String? = nil,
        patchesDir: URL? = nil
    ) throws -> MergeOutcome {
        let repoRoot = ProjectIdentity.workingTreeRoot(for: job.workspacePath)
        let summary = try commitChangesIfNeeded(
            in: job.worktreePath,
            baselineCommit: job.baselineCommit,
            jobId: job.jobId
        )
        guard summary.hasChanges else {
            return MergeOutcome(
                state: .readyToMerge,
                message: "验收通过（无新增源码差异）。",
                prUrl: nil,
                prBranch: job.branchName,
                patchPath: nil,
                diffStat: ""
            )
        }

        if ProjectIdentity.hasGitRemote(in: repoRoot),
           Shell.resolveExecutable(candidates: ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"], fallbackName: "gh") != nil {
            do {
                return try publishPullRequest(
                    job: job,
                    repoRoot: repoRoot,
                    summary: summary,
                    prTitle: prTitle,
                    prBody: prBody,
                    baseBranch: baseBranch,
                    keepWorktree: true
                )
            } catch {
                // 远端网络或仓库权限不可达时优雅降级为本地 PR 分支 + 补丁包
            }
        }

        let patchData = try exportPatchData(in: job.worktreePath, baselineCommit: job.baselineCommit)
        let patchURL = (patchesDir ?? AppPaths.patchesDirectory).appendingPathComponent("\(job.jobId).patch")
        try AtomicFile.write(patchData, to: patchURL)

        let localPRBranch = "fix/pr-\(job.jobId)"
        if !job.hadDirtyBaseline {
            _ = Shell.run(
                executable: ProjectIdentity.gitExecutable,
                arguments: ["-C", repoRoot, "branch", "-f", localPRBranch, summary.headCommit]
            )
        } else {
            let tmpDir = AppPaths.worktreesDirectory.appendingPathComponent(".local-pr-\(job.jobId)", isDirectory: true)
            _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "worktree", "remove", "--force", tmpDir.path])
            _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "branch", "-D", localPRBranch])
            var createdClean = false
            if (try? runGit(["worktree", "add", "-b", localPRBranch, tmpDir.path, job.baseCommit], in: repoRoot)) != nil {
                defer {
                    cleanupWorktree(repoRoot: repoRoot, worktreePath: tmpDir.path, branchName: localPRBranch, deleteBranch: false)
                }
                if (try? runGitData(["apply", "--check", "-"], in: tmpDir.path, stdinData: patchData)) != nil,
                   (try? runGitData(["apply", "-"], in: tmpDir.path, stdinData: patchData)) != nil,
                   (try? runGit(["add", "-A"], in: tmpDir.path)) != nil,
                   (try? runGit(
                       commitIdentityArgs(in: tmpDir.path) + [
                           "commit", "--no-verify", "-m", "fix(mesh): resolve fork task (\(job.jobId))"
                       ],
                       in: tmpDir.path
                   )) != nil {
                    createdClean = true
                }
            }
            if !createdClean {
                _ = Shell.run(
                    executable: ProjectIdentity.gitExecutable,
                    arguments: ["-C", repoRoot, "branch", "-f", localPRBranch, summary.headCommit]
                )
            }
        }

        let targetBase = baseBranch ?? job.baseBranch ?? "main"
        return MergeOutcome(
            state: .readyToMerge,
            message: "✓ 已生成本地待合入 PR 分支 \(localPRBranch) -> \(targetBase)（已附增量补丁交由主分支终审合入）",
            prUrl: nil,
            prBranch: localPRBranch,
            patchPath: patchURL.path,
            diffStat: summary.diffStat
        )
    }

    static func publishPullRequest(
        job: ForkJobRecord,
        repoRoot: String,
        summary: CommitSummary,
        prTitle: String?,
        prBody: String?,
        baseBranch: String?,
        keepWorktree: Bool
    ) throws -> MergeOutcome {
        guard ProjectIdentity.hasGitRemote(in: repoRoot) else { throw WorktreeError.remoteMissing }
        guard let gh = Shell.resolveExecutable(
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
            let tmpDir = AppPaths.worktreesDirectory.appendingPathComponent(".pr-\(job.jobId)", isDirectory: true)
            tempCleanDir = tmpDir
            _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "worktree", "remove", "--force", tmpDir.path])
            _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "branch", "-D", cleanBranch])
            _ = try runGit(["worktree", "add", "-b", cleanBranch, tmpDir.path, job.baseCommit], in: repoRoot)
            do {
                _ = try runGitData(["apply", "--check", "-"], in: tmpDir.path, stdinData: patchData)
                _ = try runGitData(["apply", "-"], in: tmpDir.path, stdinData: patchData)
                _ = try runGit(["add", "-A"], in: tmpDir.path)
                _ = try runGit(
                    commitIdentityArgs(in: tmpDir.path) + [
                        "commit", "--no-verify", "-m", "fix(mesh): resolve fork task (\(job.jobId))"
                    ],
                    in: tmpDir.path
                )
                _ = try runGit(["push", "-u", "origin", cleanBranch], in: tmpDir.path)
            } catch {
                cleanupWorktree(repoRoot: repoRoot, worktreePath: tmpDir.path, branchName: cleanBranch, deleteBranch: true)
                throw error
            }
            pushBranch = cleanBranch
        } else {
            _ = try runGit(["push", "-u", "origin", job.branchName], in: job.worktreePath)
            pushBranch = job.branchName
        }
        defer {
            if let tmp = tempCleanDir {
                cleanupWorktree(repoRoot: repoRoot, worktreePath: tmp.path, branchName: pushBranch, deleteBranch: false)
            }
        }

        let title = (prTitle?.isEmpty == false)
            ? prTitle!
            : "fix(mesh): \(Redaction.clean(job.title, maxLength: 64))"
        let body = (prBody?.isEmpty == false)
            ? prBody!
            : "## Fork 自动执行与验收报告\n\n- 任务 ID：`\(job.jobId)` · 集群模式：`\(job.effectiveClusterMode.rawValue)`\n- 验收结论：`\(job.verdict ?? "APPROVE")`\n- 执行摘要：\(job.fixSummary)\n\n```text\n\(summary.diffStat)\n```"
        var args = ["pr", "create", "--head", pushBranch, "--title", title, "--body", body]
        if let base = baseBranch ?? job.baseBranch, !base.isEmpty {
            args.append(contentsOf: ["--base", base])
        }
        let prRes = Shell.run(executable: gh, arguments: args, in: tempCleanDir?.path ?? job.worktreePath)
        guard let prRes, prRes.status == 0 else {
            let err = prRes?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? "gh pr create 失败"
            throw WorktreeError.gitFailed(err)
        }
        let prUrl = prRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keepWorktree {
            cleanupWorktree(repoRoot: repoRoot, worktreePath: job.worktreePath, branchName: job.branchName, deleteBranch: job.hadDirtyBaseline)
        }
        return MergeOutcome(
            state: .prCreated,
            message: "已推送分支并创建 PR：\(prUrl)",
            prUrl: prUrl,
            prBranch: pushBranch,
            patchPath: nil,
            diffStat: summary.diffStat
        )
    }
}
