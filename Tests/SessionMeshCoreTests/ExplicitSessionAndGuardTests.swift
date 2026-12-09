import Foundation
import Testing
@testable import SessionMeshCore

struct ExplicitSessionAndGuardTests {
    @Test func explicitDesktopSessionEndToEndCreatePollReviewAndMergeWithoutArchive() throws {
        let root = try TestSandbox.makeTempDir(prefix: "explicit-gui-e2e")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)
        let mockReviewAgy = root.appendingPathComponent("mock-review-agy.py")
        let reviewArgsFile = root.appendingPathComponent("review-args.json")

        let reviewScript = """
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        args = sys.argv[1:]
        Path("\(reviewArgsFile.path)").write_text(json.dumps(args, ensure_ascii=False), encoding="utf-8")
        assert "--agent" in args and "code-reviewer" in args
        content = (Path.cwd() / "app.txt").read_text(encoding="utf-8")
        if "99" in content:
            rep = {"verdict": "APPROVE", "summary": "显式会话修改经复审完全正确。", "findings": []}
        else:
            rep = {"verdict": "REQUEST_CHANGES", "summary": "未检测到预期修复", "findings": []}
        print(json.dumps({"event": "result", "result": {"response": json.dumps(rep, ensure_ascii=False)}}))
        """
        try TestSandbox.writeExecutableScript(reviewScript, to: mockReviewAgy)

        let server = try MockConversationServer.start(
            in: root,
            worktreeFixFileName: "app.txt",
            worktreeFixContent: "line1\nbuggy_value = 99\nline3\n",
            brainRoot: brainRoot
        )
        defer { AgyStreamParser.terminateProcessTree(rootPid: server.process.processIdentifier) }

        let endpoint = ConversationAPI.EndpointConfig(
            address: "127.0.0.1:\(server.port)",
            csrfToken: "mock-csrf-token",
            lsVersion: "desktop-hub-2.36"
        )
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockReviewAgy.path,
            endpointProvider: { endpoint },
            brainRoots: [brainRoot],
            explicitPollInterval: 0.1,
            explicitIdleGraceSeconds: 0.3
        )

        let req = ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-main-cid-001",
            title: "显式会话修复测试",
            goal: "将 buggy_value 修改为 99",
            findings: [
                ReviewFindingItem(id: "F1", severity: "major", title: "数值错误", file: "app.txt", line: "2", why: "应为99", fix: "改为99")
            ],
            model: "orchestrator:gemini-4-carbon-high",
            maxRounds: 2,
            autoMerge: false,
            modelLabel: "Gemini 4 Carbon (Orchestrator)"
        )
        let created = try runner.createJob(from: req)
        #expect(created.model == "orchestrator:gemini-4-carbon-high")
        #expect(created.modelLabel == "Gemini 4 Carbon (Orchestrator)")

        let finished = try #require(runner.executeJob(jobId: created.jobId))
        #expect(finished.state == .readyToMerge)
        #expect(finished.executionMode == "gui")
        #expect(finished.forkConversationId == "fork-gui-explicit-001")
        #expect(finished.projectId == "proj-desktop-777")
        #expect(finished.verdict == "APPROVE")
        #expect(finished.fixSummary.contains("已在隔离 Worktree 完成显式会话修复"))
        #expect(finished.progress.contains(where: { $0.contains("调用 edit_file") }))
        #expect(finished.progress.contains(where: { $0.contains("$ swift test") }))

        let requests = MockConversationServer.readLoggedRequests(from: server.logURL)
        let createReq = try #require(requests.first(where: { ($0["method"] as? String) == "CreateConversation" }))
        let createBody = try #require(createReq["body"] as? [String: Any])
        #expect(createBody["projectId"] as? String == "proj-desktop-777")
        #expect((createBody["title"] as? String)?.contains("🌿 [Fork \(created.jobId)]") == true)
        #expect(createBody["model"] as? String == "gemini-pro-orchestrator")
        #expect(createBody["parentConversationId"] == nil)
        let tags = (createBody["tags"] as? [String]) ?? []
        #expect(tags.contains("session-mesh"))
        #expect(tags.contains("fork-fix"))
        #expect(tags.contains("job:\(created.jobId)"))
        let promptArr = createBody["prompt"] as? [[String: Any]]
        let promptText = promptArr?.first?["text"] as? String ?? ""
        #expect(promptText.contains(finished.worktreePath))
        #expect(promptText.contains(finished.workspacePath))

        let reviewArgsData = try Data(contentsOf: reviewArgsFile)
        let reviewArgs = try #require(JSONSerialization.jsonObject(with: reviewArgsData) as? [String])
        let modelFlagIdx = try #require(reviewArgs.firstIndex(of: "--model"))
        #expect(reviewArgs[modelFlagIdx + 1] == "gemini-4-carbon-high")

        let merged = try runner.mergeJob(jobId: created.jobId, strategy: "merge")
        #expect(merged.state == .merged)
        #expect(merged.conversationArchived != true)
        let mainContent = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        #expect(mainContent.contains("buggy_value = 99"))

        let allRequestsAfterMerge = MockConversationServer.readLoggedRequests(from: server.logURL)
        let archiveCalls = allRequestsAfterMerge.filter { ($0["method"] as? String) == "UpdateConversation" }
        #expect(archiveCalls.isEmpty)
    }

    @Test func explicitDesktopMonitorOnlyFollowUpCommitsAndReReviews() throws {
        let root = try TestSandbox.makeTempDir(prefix: "explicit-monitor-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockReviewAgy = root.appendingPathComponent("mock-review-monitor.py")

        let reviewScript = """
        #!/usr/bin/env python3
        import json
        from pathlib import Path
        content = (Path.cwd() / "app.txt").read_text(encoding="utf-8")
        if "2026" in content:
            rep = {"verdict": "APPROVE", "summary": "追加修复复审通过", "findings": []}
        else:
            rep = {
                "verdict": "REQUEST_CHANGES",
                "summary": "还需将值更新为 2026",
                "findings": [{
                    "id": "R1", "severity": "major", "category": "correctness",
                    "title": "未达到 2026", "file": "app.txt", "line": "2",
                    "why": "当前不是 2026", "fix": "更新为 2026"
                }]
            }
        print(json.dumps({"event": "result", "result": {"response": json.dumps(rep, ensure_ascii=False)}}))
        """
        try TestSandbox.writeExecutableScript(reviewScript, to: mockReviewAgy)

        let server = try MockConversationServer.start(
            in: root,
            worktreeFixFileName: "app.txt",
            worktreeFixContent: "line1\nbuggy_value = 50\nline3\n"
        )
        defer { AgyStreamParser.terminateProcessTree(rootPid: server.process.processIdentifier) }

        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(server.port)", csrfToken: "tok")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockReviewAgy.path,
            endpointProvider: { endpoint },
            explicitPollInterval: 0.1,
            explicitIdleGraceSeconds: 0.3
        )

        let created = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-main-cid-001",
            title: "追加监控测试",
            goal: "改为 2026"
        ))
        let firstRound = try #require(runner.executeJob(jobId: created.jobId))
        #expect(firstRound.state == .needsAttention)
        #expect(firstRound.executionMode == "gui")
        #expect(firstRound.progress.contains(where: { $0.contains("请在显式 Fork 会话或下方继续追加修复") }))

        let wtApp = URL(fileURLWithPath: firstRound.worktreePath).appendingPathComponent("app.txt")
        try "line1\nbuggy_value = 2026\nline3\n".write(to: wtApp, atomically: true, encoding: .utf8)

        let server2 = try MockConversationServer.start(
            in: root.appendingPathComponent("srv2", isDirectory: true),
            worktreeFixFileName: "app.txt",
            worktreeFixContent: "line1\nbuggy_value = 2026\nline3\n"
        )
        defer { AgyStreamParser.terminateProcessTree(rootPid: server2.process.processIdentifier) }
        let runner2 = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockReviewAgy.path,
            endpointProvider: { ConversationAPI.EndpointConfig(address: "127.0.0.1:\(server2.port)", csrfToken: "tok") },
            explicitPollInterval: 0.1,
            explicitIdleGraceSeconds: 0.3
        )
        let followUp = try runner2.sendFollowUp(jobId: created.jobId, message: "", runReview: true, monitorOnly: true)
        #expect(followUp.state == .readyToMerge)
        #expect(followUp.verdict == "APPROVE")
        #expect(followUp.rounds.count == 2)
    }

    @Test func explicitDesktopUnavailableFallsBackSmoothlyToCLIMode() throws {
        let root = try TestSandbox.makeTempDir(prefix: "explicit-fallback-cli")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockAgy = root.appendingPathComponent("mock-agy.py")

        let script = """
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        args = sys.argv[1:]
        if "--agent" in args and "code-reviewer" in args:
            rep = {"verdict": "APPROVE", "summary": "fallback ok", "findings": []}
            print(json.dumps({"event": "result", "result": {"response": json.dumps(rep)}}))
        else:
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 55\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "cli-fallback-01", "response": "cli done"}}))
        """
        try TestSandbox.writeExecutableScript(script, to: mockAgy)

        let server = try MockConversationServer.start(in: root, failCreate: true)
        defer { AgyStreamParser.terminateProcessTree(rootPid: server.process.processIdentifier) }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(server.port)", csrfToken: "tok")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockAgy.path,
            endpointProvider: { endpoint }
        )
        let created = try runner.createJob(from: ForkFixRequest(workspacePath: repo.path, goal: "fallback test"))
        let finished = try #require(runner.executeJob(jobId: created.jobId))
        #expect(finished.state == .readyToMerge)
        #expect(finished.executionMode == "cli")
        #expect(finished.forkConversationId == "cli-fallback-01")
        #expect(finished.progress.contains(where: { $0.contains("自动回退后台 CLI 模式") }))
    }
}
