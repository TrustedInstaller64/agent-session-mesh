import Darwin
import Foundation
import Testing
@testable import SessionMeshCore

struct V2ClusterAndCrossRepoTests {
    @Test func ultracodeSkipsExternalReviewerAndIdempotentPatchIgnoresAlreadyDeletedFiles() throws {
        let root = try TestSandbox.makeTempDir(prefix: "v2-cluster-dedup")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let reviewerPoison = root.appendingPathComponent("reviewer-called.poison")
        let mockAgy = root.appendingPathComponent("mock-agy-uc.py")

        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        if "--agent" in sys.argv and "code-reviewer" in sys.argv:
            Path("\(reviewerPoison.path)").write_text("SHOULD_NOT_CALL", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"response": json.dumps({"verdict": "APPROVE", "summary": "unexpected", "findings": []})}}))
        else:
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 777\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "fc-uc-1", "response": "Ultracode 五阶段闭环完成，VERDICT: PASS"}}))
        """, to: mockAgy)

        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockAgy.path,
            endpointProvider: { nil }
        )
        let created = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "main-cid-uc",
            title: "核心并发重构",
            goal: "将 buggy_value 升级为 777",
            taskKind: .refactor,
            clusterMode: .ultracode,
            acceptanceCriteria: ["所有单测通过"]
        ))
        #expect(created.shouldSkipExternalReview)
        let done = try #require(runner.executeJob(jobId: created.jobId))
        #expect(done.state == .readyToMerge)
        #expect(done.verdict == "APPROVE")
        #expect(done.prBranch == "fix/pr-\(created.jobId)")
        #expect(!FileManager.default.fileExists(atPath: reviewerPoison.path))
        #expect(done.reviewSummary.contains("claude-verifier"))

        let ghost = repo.appendingPathComponent("ghost_legacy.swift")
        try "struct Ghost {}".write(to: ghost, atomically: true, encoding: .utf8)
        try TestSandbox.git(["add", "ghost_legacy.swift"], in: repo)
        try TestSandbox.git(["commit", "-m", "add ghost"], in: repo)

        let prep = try WorktreeManager.prepareWorktree(jobId: "idem1", workspacePath: repo.path, worktreesRoot: wtRoot)
        let wtURL = URL(fileURLWithPath: prep.worktreePath)
        try FileManager.default.removeItem(at: wtURL.appendingPathComponent("ghost_legacy.swift"))
        try "line1\nbuggy_value = 999\nline3\n".write(to: wtURL.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)

        try FileManager.default.removeItem(at: ghost)
        var jobIdem = ForkJobRecord(jobId: "idem1", projectRoot: repo.path, workspacePath: repo.path, title: "idem", goal: "idem")
        jobIdem.worktreePath = prep.worktreePath
        jobIdem.branchName = prep.branchName
        jobIdem.baseCommit = prep.baseCommit
        jobIdem.baseBranch = prep.baseBranch
        jobIdem.baselineCommit = prep.baselineCommit
        jobIdem.hadDirtyBaseline = true

        let outcome = try WorktreeManager.mergeOrPublish(job: jobIdem, strategy: "merge")
        #expect(outcome.state == .merged)
        #expect((try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)).contains("buggy_value = 999"))
    }

    @Test func crossRepoFindingsBlockedSharedMCPParentRoutingAndNoBrowserEnv() throws {
        let root = try TestSandbox.makeTempDir(prefix: "v2-cross-repo-mcp")
        defer { try? FileManager.default.removeItem(at: root) }
        let repoB = try TestSandbox.makeGitRepo(in: root, name: "ReviewWorkbench")
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let rosterURL = root.appendingPathComponent("state/hook-roster.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let store = ForkJobStore(fileURL: jobsURL)
        let runner = ForkFixRunner(
            store: store,
            worktreesRoot: wtRoot,
            agyExecutable: "/bin/echo",
            endpointProvider: { nil }
        )

        var blockedErr = ""
        do {
            _ = try runner.createJob(from: ForkFixRequest(
                workspacePath: repoB.path,
                parentConversationId: "main-parent-1",
                title: "跨仓误派测试",
                findings: [
                    ReviewFindingItem(
                        id: "F1",
                        severity: "critical",
                        title: "异仓文件",
                        file: "TeamWorkbench/Models/Engine/TopologyEngine.swift",
                        line: "12",
                        why: "w",
                        fix: "f"
                    )
                ]
            ))
        } catch {
            blockedErr = error.localizedDescription
        }
        #expect(blockedErr.contains("ReviewWorkbench"))
        #expect(blockedErr.contains("阻断跨仓库创建 Fork"))
        #expect(store.loadAll().isEmpty)

        var job1 = ForkJobRecord(
            jobId: "mf-shared1",
            parentConversationId: "main-shared-parent",
            projectRoot: repoB.path,
            workspacePath: repoB.path,
            title: "共享 MCP 测试1",
            goal: "验证 parent 路由"
        )
        job1.forkConversationId = "fork-shared-cid-1"
        job1.state = .fixing
        _ = try store.upsert(job1)

        let prompt = SpawnTemplate.buildForkFixPrompt(job: job1, parentDigest: nil)
        #expect(prompt.contains(#"targetId: "parent", jobId: "mf-shared1""#))

        let server = MCPServer(
            binaryPath: "/bin/echo",
            runner: runner,
            rosterURL: rosterURL,
            environment: [:],
            brainRoots: []
        )
        let sendWithJobId = server.handleMessage([
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": [
                "name": "mesh_send_peer",
                "arguments": [
                    "targetId": "parent",
                    "jobId": "mf-shared1",
                    "kind": "question",
                    "message": "确认接口规范"
                ]
            ]
        ])
        let respResult1 = sendWithJobId?["result"] as? [String: Any]
        #expect((respResult1?["isError"] as? Bool) != true)
        let inboxAfter1 = runner.pipeStore.loadMailbox(for: "main-shared-parent")
        #expect(inboxAfter1.contains(where: { $0.jobId == "mf-shared1" && $0.content == "确认接口规范" }))

        let sendSingleFallback = server.handleMessage([
            "jsonrpc": "2.0", "id": 11, "method": "tools/call",
            "params": [
                "name": "mesh_send_peer",
                "arguments": [
                    "targetId": "parent",
                    "kind": "sync",
                    "message": "单活跃任务兜底消息"
                ]
            ]
        ])
        let respResult2 = sendSingleFallback?["result"] as? [String: Any]
        #expect((respResult2?["isError"] as? Bool) != true)
        #expect(runner.pipeStore.loadMailbox(for: "main-shared-parent").contains(where: { $0.content == "单活跃任务兜底消息" }))

        var job2 = ForkJobRecord(
            jobId: "mf-shared2",
            parentConversationId: "main-shared-parent",
            projectRoot: repoB.path,
            workspacePath: repoB.path,
            title: "共享 MCP 测试2",
            goal: "并发冲突提示"
        )
        job2.forkConversationId = "fork-shared-cid-2"
        job2.state = .fixing
        _ = try store.upsert(job2)

        let sendAmbiguous = server.handleMessage([
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": [
                "name": "mesh_send_peer",
                "arguments": [
                    "targetId": "parent",
                    "message": "未带 jobId"
                ]
            ]
        ])
        let ambiguousResult = sendAmbiguous?["result"] as? [String: Any]
        let ambiguousText = ((ambiguousResult?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect((ambiguousResult?["isError"] as? Bool) == true)
        #expect(ambiguousText.contains("多个活跃 Fork 任务"))

        let isolatedShim = root.appendingPathComponent("runtime/headless-bin", isDirectory: true)
        let noBrowserEnv = Shell.headlessNoBrowserEnvironment(shimDirectory: isolatedShim)
        #expect(noBrowserEnv["BROWSER"] == "/usr/bin/true")
        #expect(AppPaths.headlessBinDirectory == AppPaths.runtimeRoot.appendingPathComponent("headless-bin", isDirectory: true))
        #expect((noBrowserEnv["PATH"] ?? "").hasPrefix(isolatedShim.path + ":"))
        #expect(FileManager.default.isExecutableFile(atPath: isolatedShim.appendingPathComponent("open").path))
        #expect(FileManager.default.isExecutableFile(atPath: isolatedShim.appendingPathComponent("xdg-open").path))
    }
}
