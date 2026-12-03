import Foundation
import Testing
@testable import SessionMeshCore

struct WorktreeManagerTests {
    @Test func cleanRepoForkFixAndDirectMerge() throws {
        let root = try TestSandbox.makeTempDir(prefix: "wt-clean")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)

        let prep = try WorktreeManager.prepareWorktree(jobId: "clean1", workspacePath: repo.path, worktreesRoot: wtRoot)
        #expect(!prep.hadDirtyBaseline)
        #expect(prep.baseBranch == "main")
        #expect(ProjectIdentity.projectRoot(for: prep.worktreePath) == ProjectIdentity.projectRoot(for: repo.path))

        // 在隔离 Worktree 修改 app.txt，验证主仓库不受影响
        let wtFile = URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("app.txt")
        try "line1\nbuggy_value = 42\nline3\n".write(to: wtFile, atomically: true, encoding: .utf8)
        let mainBefore = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        #expect(mainBefore.contains("buggy_value = 1"))

        var job = ForkJobRecord(jobId: "clean1", projectRoot: prep.projectRoot, workspacePath: repo.path, title: "fix", goal: "fix")
        job.worktreePath = prep.worktreePath
        job.branchName = prep.branchName
        job.baseCommit = prep.baseCommit
        job.baseBranch = prep.baseBranch
        job.baselineCommit = prep.baselineCommit
        job.hadDirtyBaseline = prep.hadDirtyBaseline

        let outcome = try WorktreeManager.mergeOrPublish(job: job, strategy: "merge")
        #expect(outcome.state == .merged)
        let mainAfter = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        #expect(mainAfter.contains("buggy_value = 42"))
        #expect(!FileManager.default.fileExists(atPath: prep.worktreePath))
    }

    @Test func dirtyRepoLosslessSnapshotAndThreeWayPatchMerge() throws {
        let root = try TestSandbox.makeTempDir(prefix: "wt-dirty")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)

        // 在主仓库制造：已暂存修改 + 未暂存修改 + 未追踪文件
        try "readme\nstaged change\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try TestSandbox.git(["add", "README.md"], in: repo)
        try "line1\nbuggy_value = 1\nline3\nunstaged local note\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try "untracked feature = broken\n".write(to: repo.appendingPathComponent("extra.txt"), atomically: true, encoding: .utf8)

        let mainStatusBefore = try TestSandbox.git(["status", "--porcelain"], in: repo)
        let prep = try WorktreeManager.prepareWorktree(jobId: "dirty1", workspacePath: repo.path, worktreesRoot: wtRoot)
        let mainStatusAfterPrep = try TestSandbox.git(["status", "--porcelain"], in: repo)

        // 主仓库工作区和暂存区必须 100% 纹丝不动
        #expect(mainStatusBefore == mainStatusAfterPrep)
        #expect(prep.hadDirtyBaseline)

        // 隔离 Worktree 必须完整继承未追踪文件与脏改动
        let wtExtra = URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("extra.txt")
        let wtApp = URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("app.txt")
        #expect((try String(contentsOf: wtExtra, encoding: .utf8)).contains("broken"))
        #expect((try String(contentsOf: wtApp, encoding: .utf8)).contains("unstaged local note"))

        // Fork 修复 app.txt 的第 2 行与 extra.txt，不动主仓库其他未提交改动
        try "line1\nbuggy_value = 99\nline3\nunstaged local note\n".write(to: wtApp, atomically: true, encoding: .utf8)
        try "untracked feature = fixed\n".write(to: wtExtra, atomically: true, encoding: .utf8)

        var job = ForkJobRecord(jobId: "dirty1", projectRoot: prep.projectRoot, workspacePath: repo.path, title: "dirty fix", goal: "fix")
        job.worktreePath = prep.worktreePath
        job.branchName = prep.branchName
        job.baseCommit = prep.baseCommit
        job.baseBranch = prep.baseBranch
        job.baselineCommit = prep.baselineCommit
        job.hadDirtyBaseline = prep.hadDirtyBaseline

        let outcome = try WorktreeManager.mergeOrPublish(job: job, strategy: "merge")
        #expect(outcome.state == .merged)

        let mergedApp = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        let mergedExtra = try String(contentsOf: repo.appendingPathComponent("extra.txt"), encoding: .utf8)
        let mergedReadme = try String(contentsOf: repo.appendingPathComponent("README.md"), encoding: .utf8)
        #expect(mergedApp.contains("buggy_value = 99"))
        #expect(mergedApp.contains("unstaged local note"))
        #expect(mergedExtra.contains("fixed"))
        #expect(mergedReadme.contains("staged change"))
        #expect(!FileManager.default.fileExists(atPath: prep.worktreePath))
    }

    @Test func concurrentSameLineEditTriggersCleanConflictAbort() throws {
        let root = try TestSandbox.makeTempDir(prefix: "wt-conflict")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)

        let prep = try WorktreeManager.prepareWorktree(jobId: "conf1", workspacePath: repo.path, worktreesRoot: wtRoot)
        let wtApp = URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("app.txt")
        try "line1\nbuggy_value = 200\nline3\n".write(to: wtApp, atomically: true, encoding: .utf8)

        // 主会话并发修改了同一行且未提交
        let mainApp = repo.appendingPathComponent("app.txt")
        let mainManualContent = "line1\nbuggy_value = 777\nline3\n"
        try mainManualContent.write(to: mainApp, atomically: true, encoding: .utf8)

        var job = ForkJobRecord(jobId: "conf1", projectRoot: prep.projectRoot, workspacePath: repo.path, title: "conf", goal: "fix")
        job.worktreePath = prep.worktreePath
        job.branchName = prep.branchName
        job.baseCommit = prep.baseCommit
        job.baseBranch = prep.baseBranch
        job.baselineCommit = prep.baselineCommit
        job.hadDirtyBaseline = prep.hadDirtyBaseline

        var caughtConflict = false
        do {
            _ = try WorktreeManager.mergeOrPublish(job: job, strategy: "merge")
        } catch WorktreeError.mergeConflict {
            caughtConflict = true
        }
        #expect(caughtConflict)
        // 主工作区必须保持原样不被冲突标记污染，且 Worktree 保留供人工检查
        let mainAfter = try String(contentsOf: mainApp, encoding: .utf8)
        #expect(mainAfter == mainManualContent)
        #expect(FileManager.default.fileExists(atPath: prep.worktreePath))
    }
}
