import Foundation

extension WorktreeManager {
    private static let allowedStrategies: Set<String> = ["auto", "merge", "pr", "patch"]

    public static func mergeOrPublish(
        job: ForkJobRecord,
        strategy: String = "auto",
        prTitle: String? = nil,
        prBody: String? = nil,
        baseBranch: String? = nil,
        keepWorktree: Bool = false,
        patchesDir: URL? = nil,
        ghExecutable: String? = nil,
        lockTimeout: TimeInterval = 30.0,
        remoteTimeout: TimeInterval = defaultRemoteTimeout
    ) throws -> MergeOutcome {
        guard Redaction.isSafeIdentifier(job.jobId) else {
            throw WorktreeError.gitFailed("非法的任务标识：\(job.jobId)")
        }
        let mode = strategy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedStrategies.contains(mode) else {
            throw WorktreeError.gitFailed("不支持的合入策略：\(strategy)（仅支持 auto | merge | pr | patch）")
        }

        let repoRoot = ProjectIdentity.workingTreeRoot(for: job.workspacePath)
        let lockRoot = repositoryLockRoot(for: job.worktreePath)

        if mode == "pr" {
            let summary: CommitSummary? = try withRepositoryLock(repoRoot: repoRoot, worktreesRoot: lockRoot, timeout: lockTimeout) {
                let committed = try commitChangesIfNeeded(
                    in: job.worktreePath,
                    baselineCommit: job.baselineCommit,
                    jobId: job.jobId
                )
                if !committed.hasChanges {
                    if !keepWorktree {
                        cleanupWorktree(repoRoot: repoRoot, worktreePath: job.worktreePath, branchName: job.branchName, deleteBranch: true, allowedRoot: lockRoot)
                    }
                    return nil
                }
                return committed
            }
            guard let summary else {
                return MergeOutcome(
                    state: .merged,
                    message: "Fork 分支无新增代码改动，已自动清理临时 Worktree。",
                    prUrl: nil,
                    patchPath: nil,
                    diffStat: ""
                )
            }
            return try publishPullRequest(
                job: job,
                repoRoot: repoRoot,
                lockRoot: lockRoot,
                summary: summary,
                prTitle: prTitle,
                prBody: prBody,
                baseBranch: baseBranch,
                keepWorktree: keepWorktree,
                ghExecutable: ghExecutable,
                lockTimeout: lockTimeout,
                remoteTimeout: remoteTimeout
            )
        }

        return try withRepositoryLock(repoRoot: repoRoot, worktreesRoot: lockRoot, timeout: lockTimeout) {
            let summary = try commitChangesIfNeeded(
                in: job.worktreePath,
                baselineCommit: job.baselineCommit,
                jobId: job.jobId
            )
            guard summary.hasChanges else {
                if !keepWorktree {
                    cleanupWorktree(repoRoot: repoRoot, worktreePath: job.worktreePath, branchName: job.branchName, deleteBranch: true, allowedRoot: lockRoot)
                }
                return MergeOutcome(
                    state: .merged,
                    message: "Fork 分支无新增代码改动，已自动清理临时 Worktree。",
                    prUrl: nil,
                    patchPath: nil,
                    diffStat: ""
                )
            }

            if mode == "patch" {
                let patchData = try exportPatchData(in: job.worktreePath, baselineCommit: job.baselineCommit)
                let patchURL = (patchesDir ?? AppPaths.patchesDirectory).appendingPathComponent("\(job.jobId).patch")
                try AtomicFile.write(patchData, to: patchURL)
                return MergeOutcome(
                    state: .readyToMerge,
                    message: "已导出增量补丁：\(patchURL.path)",
                    prUrl: nil,
                    patchPath: patchURL.path,
                    diffStat: summary.diffStat
                )
            }

            let mainStatus = ((try? runGit(["status", "--porcelain"], in: repoRoot)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let currentMainBranch = ProjectIdentity.currentBranch(in: repoRoot)
            let canDirectMerge = !job.hadDirtyBaseline
                && mainStatus.isEmpty
                && currentMainBranch != nil
                && currentMainBranch == job.baseBranch

            if canDirectMerge {
                let res = Shell.run(
                    executable: ProjectIdentity.gitExecutable,
                    arguments: ["-C", repoRoot] + commitIdentityArgs(in: repoRoot) + [
                        "merge", "--no-ff", "--no-verify",
                        "-m", "Merge branch '\(job.branchName)' (agy-session-mesh)",
                        job.branchName
                    ]
                )
                if res?.status != 0 {
                    _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "merge", "--abort"])
                    throw WorktreeError.mergeConflict(res?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? "git merge 失败")
                }
            } else {
                try applyPatchSafely(job: job, repoRoot: repoRoot, mainIsClean: mainStatus.isEmpty)
            }

            if !keepWorktree {
                cleanupWorktree(repoRoot: repoRoot, worktreePath: job.worktreePath, branchName: job.branchName, deleteBranch: true, allowedRoot: lockRoot)
                if let prBr = job.prBranch, !prBr.isEmpty, prBr != currentMainBranch {
                    _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "branch", "-D", prBr])
                }
            }
            return MergeOutcome(
                state: .merged,
                message: canDirectMerge ? "已干净合入主分支并回收隔离 Worktree。" : "已通过无损补丁合入主工作区并回收隔离 Worktree。",
                prUrl: nil,
                prBranch: job.prBranch,
                patchPath: nil,
                diffStat: summary.diffStat
            )
        }
    }

    static func applyPatchSafely(job: ForkJobRecord, repoRoot: String, mainIsClean: Bool) throws {
        let patchData = try exportPatchData(in: job.worktreePath, baselineCommit: job.baselineCommit)
        let parsed = inspectPatchPaths(patchData: patchData, repoRoot: repoRoot)
        if !parsed.allPaths.isEmpty && parsed.alreadyDeletedInMain.count == parsed.allPaths.count {
            return
        }
        let excludeArgs = parsed.alreadyDeletedInMain.map { "--exclude=\($0)" }

        let directCheck = Shell.runData(
            executable: ProjectIdentity.gitExecutable,
            arguments: ["-C", repoRoot, "apply", "--check"] + excludeArgs + ["-"],
            stdinData: patchData
        )
        if directCheck?.status == 0 {
            _ = try runGitData(["apply"] + excludeArgs + ["-"], in: repoRoot, stdinData: patchData)
            return
        }

        if mainIsClean {
            let threeWayCheck = Shell.runData(
                executable: ProjectIdentity.gitExecutable,
                arguments: ["-C", repoRoot, "apply", "--check", "--3way"] + excludeArgs + ["-"],
                stdinData: patchData
            )
            if threeWayCheck?.status == 0 {
                _ = try runGitData(["apply", "--3way"] + excludeArgs + ["-"], in: repoRoot, stdinData: patchData)
                return
            }
            let err = threeWayCheck?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !err.isEmpty {
                throw WorktreeError.mergeConflict(err)
            }
        }

        let err = directCheck?.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "补丁无法无冲突合入（主工作区已保持原样）"
        throw WorktreeError.mergeConflict(err.isEmpty ? "补丁无法无冲突合入" : err)
    }

    /// 扫描补丁中待删除文件，若主工作区已提前删除该文件则列入幂等 --exclude 清单，避免 git apply 误报 No such file。
    static func inspectPatchPaths(
        patchData: Data,
        repoRoot: String
    ) -> (allPaths: [String], alreadyDeletedInMain: [String]) {
        let text = String(decoding: patchData, as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var allPaths: [String] = []
        var deletedPaths: [String] = []
        var currentPath: String?
        let fm = FileManager.default

        for line in lines {
            if line.hasPrefix("diff --git ") {
                currentPath = extractPatchRelPath(from: line)
                if let p = currentPath, !allPaths.contains(p) {
                    allPaths.append(p)
                }
            } else if line.hasPrefix("deleted file mode "), let rel = currentPath {
                let target = URL(fileURLWithPath: repoRoot).appendingPathComponent(rel).path
                if !fm.fileExists(atPath: target), !deletedPaths.contains(rel) {
                    deletedPaths.append(rel)
                }
            }
        }
        return (allPaths, deletedPaths)
    }

    private static func extractPatchRelPath(from diffHeader: String) -> String? {
        guard let marker = diffHeader.range(of: " b/") else { return nil }
        var rel = String(diffHeader[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if rel.hasPrefix("\"") && rel.hasSuffix("\"") && rel.count >= 2 {
            rel = String(rel.dropFirst().dropLast())
        }
        if rel.hasPrefix("b/") { rel = String(rel.dropFirst(2)) }
        guard !rel.isEmpty, !rel.contains(".."), !rel.hasPrefix("/") else { return nil }
        return rel
    }
}
