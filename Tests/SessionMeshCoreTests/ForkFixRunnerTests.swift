import Foundation
import Testing
@testable import SessionMeshCore

struct ForkFixRunnerTests {
    @Test func twoRoundFixAndAutoReReviewStopsAtReadyToMergeThenMerges() throws {
        let root = try TestSandbox.makeTempDir(prefix: "fork-loop")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockAgy = root.appendingPathComponent("mock-agy.py")
        let markerFile = root.appendingPathComponent("resume-seen.txt")

        // Mock agy：第 1 轮修复把 buggy_value 改为 2（留一个 major），复审打回 REQUEST_CHANGES；
        // 第 2 轮收到 --resume fork-cid-001 后改为 42，复审返回 APPROVE！
        let script = """
        #!/usr/bin/env python3
        import json, os, sys
        from pathlib import Path

        args = sys.argv[1:]
        is_review = "--agent" in args and "code-reviewer" in args
        cwd = Path.cwd()
        app_file = cwd / "app.txt"

        if not is_review:
            assert os.environ.get("AGY_CODE_REVIEW_NO_MCP") != "1"
            assert os.environ.get("AGY_SESSION_MESH_ROLE") == "fork"
            assert os.environ.get("AGY_SESSION_MESH_JOB_ID", "").startswith("mf-")
            if "--resume" in args:
                idx = args.index("--resume")
                Path("\(markerFile.path)").write_text(args[idx + 1], encoding="utf-8")
                app_file.write_text("line1\\nbuggy_value = 42\\nline3\\n", encoding="utf-8")
                print(json.dumps({"event": "init", "init": {"conversation_id": "fork-cid-001"}}))
                print(json.dumps({"event": "result", "result": {"response": "第2轮已彻底修复为42"}}))
            else:
                app_file.write_text("line1\\nbuggy_value = 2\\nline3\\n", encoding="utf-8")
                print(json.dumps({"event": "init", "init": {"conversation_id": "fork-cid-001"}}))
                print(json.dumps({"event": "step_update", "step_update": {"step_type": "tool", "state": "ACTIVE", "tool_name": "edit_file"}}))
                print(json.dumps({"event": "result", "result": {"response": "第1轮已初步修改"}}))
        else:
            assert os.environ.get("AGY_CODE_REVIEW_NO_MCP") == "1"
            assert os.environ.get("AGY_SESSION_MESH_JOB_ID", "").startswith("mf-")
            content = app_file.read_text(encoding="utf-8")
            if "42" in content:
                rep = {"verdict": "APPROVE", "summary": "二次复审通过，全部阻塞项已解决。", "findings": []}
            else:
                rep = {
                    "verdict": "REQUEST_CHANGES",
                    "summary": "仍存在 1 项重要问题：值应为 42。",
                    "findings": [{
                        "id": "R1", "severity": "major", "category": "correctness",
                        "title": "常量值不正确", "file": "app.txt", "line": "2",
                        "why": "当前为 2，应改为 42", "fix": "更新为 buggy_value = 42"
                    }]
                }
            print(json.dumps({"event": "result", "result": {"response": json.dumps(rep, ensure_ascii=False)}}))
        """
        try TestSandbox.writeExecutableScript(script, to: mockAgy)

        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockAgy.path
        )
        let req = ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "main-cid-99",
            title: "修复常量问题",
            goal: "将 buggy_value 修复为 42",
            findings: [ReviewFindingItem(id: "F1", severity: "major", title: "错误值", file: "app.txt", line: "2", why: "不是42", fix: "改为42")],
            maxRounds: 2,
            autoMerge: false
        )
        let created = try runner.createJob(from: req)
        let finished = runner.executeJob(jobId: created.jobId)

        #expect(finished?.state == .readyToMerge)
        #expect(finished?.currentRound == 2)
        #expect(finished?.rounds.count == 2)
        #expect(finished?.rounds[0].verdict == "REQUEST_CHANGES")
        #expect(finished?.rounds[1].verdict == "APPROVE")
        #expect(finished?.forkConversationId == "fork-cid-001")
        #expect((try? String(contentsOf: markerFile, encoding: .utf8)) == "fork-cid-001")

        // 默认门禁在 ready_to_merge，主仓库此时仍保持原状
        let mainBeforeMerge = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        #expect(mainBeforeMerge.contains("buggy_value = 1"))

        // 用户确认合入后，主仓库更新为 42 且 Worktree 自动清理
        let merged = try runner.mergeJob(jobId: created.jobId, strategy: "merge")
        #expect(merged.state == .merged)
        let mainAfterMerge = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        #expect(mainAfterMerge.contains("buggy_value = 42"))
        #expect(!FileManager.default.fileExists(atPath: merged.worktreePath))
    }

    @Test func autoMergeTrueCompletesDirectlyToMerged() throws {
        let root = try TestSandbox.makeTempDir(prefix: "fork-automerge")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockAgy = root.appendingPathComponent("mock-agy-fast.py")

        let script = """
        #!/usr/bin/env python3
        import json, os, sys
        from pathlib import Path
        args = sys.argv[1:]
        if "--agent" in args and "code-reviewer" in args:
            assert os.environ.get("AGY_CODE_REVIEW_NO_MCP") == "1"
            rep = {"verdict": "APPROVE", "summary": "ok", "findings": []}
            print(json.dumps({"event": "result", "result": {"response": json.dumps(rep)}}))
        else:
            assert os.environ.get("AGY_CODE_REVIEW_NO_MCP") != "1"
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 88\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "fc-auto", "response": "done"}}))
        """
        try TestSandbox.writeExecutableScript(script, to: mockAgy)

        let runner = ForkFixRunner(store: ForkJobStore(fileURL: jobsURL), worktreesRoot: wtRoot, agyExecutable: mockAgy.path)
        let created = try runner.createJob(from: ForkFixRequest(workspacePath: repo.path, autoMerge: true))
        let result = runner.executeJob(jobId: created.jobId)

        #expect(result?.state == .merged)
        let mainAfter = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        #expect(mainAfter.contains("buggy_value = 88"))
    }
}
