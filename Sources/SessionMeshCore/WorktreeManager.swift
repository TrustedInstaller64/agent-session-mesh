import Foundation

public struct PreparedWorktree: Equatable {
    public let projectRoot: String
    public let worktreePath: String
    public let branchName: String
    public let baseCommit: String
    public let baseBranch: String?
    public let baselineCommit: String
    public let hadDirtyBaseline: Bool
    public let hasRemote: Bool
}

public struct CommitSummary: Equatable {
    public let headCommit: String
    public let diffStat: String
    public let changedFiles: [String]
    public let hasChanges: Bool
}

public struct MergeOutcome: Equatable {
    public let state: ForkJobState
    public let message: String
    public let prUrl: String?
    public let prBranch: String?
    public let patchPath: String?
    public let diffStat: String

    public init(
        state: ForkJobState,
        message: String,
        prUrl: String? = nil,
        prBranch: String? = nil,
        patchPath: String? = nil,
        diffStat: String
    ) {
        self.state = state
        self.message = message
        self.prUrl = prUrl
        self.prBranch = prBranch
        self.patchPath = patchPath
        self.diffStat = diffStat
    }
}

public enum WorktreeError: LocalizedError, Equatable {
    case notAGitRepository(String)
    case gitFailed(String)
    case mergeConflict(String)
    case remoteMissing
    case ghNotAvailable

    public var errorDescription: String? {
        switch self {
        case .notAGitRepository(let path):
            return "目标目录不是 Git 仓库：\(path)"
        case .gitFailed(let detail):
            return "Git 操作失败：\(detail)"
        case .mergeConflict(let detail):
            return "检测到与主工作区存在冲突（主工作区保持原样未修改）：\(detail)"
        case .remoteMissing:
            return "当前仓库未配置 Git 远端（origin），无法创建远程 PR；请使用本地合入（merge）"
        case .ghNotAvailable:
            return "未检测到可用的 gh CLI，请先安装并登录 GitHub CLI"
        }
    }
}

public enum WorktreeManager {
    public static let maxUntrackedFileSize: UInt64 = 10 * 1024 * 1024

    public static func prepareWorktree(
        jobId: String,
        workspacePath: String,
        worktreesRoot: URL = AppPaths.worktreesDirectory
    ) throws -> PreparedWorktree {
        guard Redaction.isSafeIdentifier(jobId) else {
            throw WorktreeError.gitFailed("非法的任务标识：\(jobId)")
        }
        guard ProjectIdentity.isGitRepository(workspacePath) else {
            throw WorktreeError.notAGitRepository(workspacePath)
        }
        let repoRoot = ProjectIdentity.workingTreeRoot(for: workspacePath)
        let projectRoot = ProjectIdentity.projectRoot(for: workspacePath)
        return try withRepositoryLock(repoRoot: repoRoot, worktreesRoot: worktreesRoot) {
            let baseCommit = try runGit(["rev-parse", "HEAD"], in: repoRoot).trimmingCharacters(in: .whitespacesAndNewlines)
            let baseBranch = ProjectIdentity.currentBranch(in: repoRoot)
            let hasRemote = ProjectIdentity.hasGitRemote(in: repoRoot)

            let stashSha = (try? runGit(["stash", "create"], in: repoRoot))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let untracked = listUntrackedFiles(in: repoRoot)
            let deletedTracked = listDeletedTrackedFiles(in: repoRoot)

            let slug = ProjectIdentity.repoSlug(for: projectRoot)
            let branchName = "fix/mesh-\(jobId)"
            try FileManager.default.createDirectory(
                at: worktreesRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let worktreeURL = worktreesRoot.appendingPathComponent("\(slug)-\(jobId)", isDirectory: true)
            if FileManager.default.fileExists(atPath: worktreeURL.path) {
                cleanupWorktree(repoRoot: repoRoot, worktreePath: worktreeURL.path, branchName: branchName, deleteBranch: false, allowedRoot: worktreesRoot)
            }

            do {
                _ = try runGit(["worktree", "add", "-b", branchName, worktreeURL.path, baseCommit], in: repoRoot)

                var copiedAny = false
                if !stashSha.isEmpty {
                    let applyIndex = Shell.run(
                        executable: ProjectIdentity.gitExecutable,
                        arguments: ["-C", worktreeURL.path, "stash", "apply", "--index", stashSha]
                    )
                    if applyIndex?.status != 0 {
                        _ = try runGit(["stash", "apply", stashSha], in: worktreeURL.path)
                    }
                    copiedAny = true
                }
                if copyUntrackedFiles(untracked, from: repoRoot, to: worktreeURL.path) > 0 {
                    copiedAny = true
                }
                if removeDeletedTrackedFiles(deletedTracked, from: repoRoot, in: worktreeURL.path) > 0 {
                    copiedAny = true
                }

                var baselineCommit = baseCommit
                let hadDirtyBaseline: Bool
                if copiedAny {
                    let status = (try? runGit(["status", "--porcelain"], in: worktreeURL.path)) ?? ""
                    if !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        _ = try runGit(["add", "-A"], in: worktreeURL.path)
                        _ = try runGit(
                            commitIdentityArgs(in: worktreeURL.path) + [
                                "commit", "--no-verify", "-m", "chore(mesh): working tree baseline snapshot"
                            ],
                            in: worktreeURL.path
                        )
                        baselineCommit = try runGit(["rev-parse", "HEAD"], in: worktreeURL.path)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        hadDirtyBaseline = true
                    } else {
                        hadDirtyBaseline = false
                    }
                } else {
                    hadDirtyBaseline = false
                }

                return PreparedWorktree(
                    projectRoot: projectRoot,
                    worktreePath: worktreeURL.path,
                    branchName: branchName,
                    baseCommit: baseCommit,
                    baseBranch: baseBranch,
                    baselineCommit: baselineCommit,
                    hadDirtyBaseline: hadDirtyBaseline,
                    hasRemote: hasRemote
                )
            } catch {
                cleanupWorktree(
                    repoRoot: repoRoot,
                    worktreePath: worktreeURL.path,
                    branchName: branchName,
                    deleteBranch: true,
                    allowedRoot: worktreesRoot
                )
                throw error
            }
        }
    }

    public static func commitChangesIfNeeded(
        in worktreePath: String,
        baselineCommit: String,
        jobId: String
    ) throws -> CommitSummary {
        guard Redaction.isSafeIdentifier(jobId) else {
            throw WorktreeError.gitFailed("非法的任务标识：\(jobId)")
        }
        let porcelain = (try? runGit(["status", "--porcelain"], in: worktreePath)) ?? ""
        if !porcelain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try runGit(["add", "-A"], in: worktreePath)
            _ = try runGit(
                commitIdentityArgs(in: worktreePath) + [
                    "commit", "--no-verify", "-m", "fix(mesh): resolve code review findings (\(jobId))"
                ],
                in: worktreePath
            )
        }
        let head = try runGit(["rev-parse", "HEAD"], in: worktreePath).trimmingCharacters(in: .whitespacesAndNewlines)
        let stat = ((try? runGit(["diff", "--stat", baselineCommit, head], in: worktreePath)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filesOut = (try? runGit(["diff", "--name-only", baselineCommit, head], in: worktreePath)) ?? ""
        let files = filesOut.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        return CommitSummary(headCommit: head, diffStat: stat, changedFiles: files, hasChanges: !files.isEmpty)
    }

    public static func exportPatchData(in worktreePath: String, baselineCommit: String) throws -> Data {
        try runGitData(["diff", "--binary", baselineCommit, "HEAD"], in: worktreePath)
    }

    public static func exportPatch(in worktreePath: String, baselineCommit: String) throws -> String {
        String(decoding: try exportPatchData(in: worktreePath, baselineCommit: baselineCommit), as: UTF8.self)
    }

    public static func cleanupWorktree(
        repoRoot: String,
        worktreePath: String,
        branchName: String,
        deleteBranch: Bool,
        allowedRoot: URL? = nil
    ) {
        if !worktreePath.isEmpty {
            _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "worktree", "remove", "--force", worktreePath])
            _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "worktree", "prune"])
            if isSafeWorktreePath(worktreePath, allowedRoot: allowedRoot) {
                try? FileManager.default.removeItem(atPath: worktreePath)
            }
        }
        if deleteBranch, !branchName.isEmpty {
            _ = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", repoRoot, "branch", "-D", branchName])
        }
    }
}
