import Foundation
import Testing
@testable import SessionMeshCore

struct AuditHardeningTests {
    @Test func reviewReportCalibrationRejectsRequestChangesAndMissingVerdict() {
        let rcNoBlocking = ParsedReviewReport(
            verdict: "REQUEST_CHANGES",
            summary: "需修改",
            findings: [ReviewFindingItem(id: "M1", severity: "minor", title: "细节", file: "a.swift", line: "1", why: "w", fix: "f")]
        )
        #expect(!rcNoBlocking.isApproved)

        let approveWithMajor = ParsedReviewReport(
            verdict: "APPROVE",
            summary: "矛盾",
            findings: [ReviewFindingItem(id: "C1", severity: "major", title: "严重", file: "a.swift", line: "1", why: "w", fix: "f")]
        )
        #expect(!approveWithMajor.isApproved)

        let commentClean = ParsedReviewReport(verdict: "COMMENT", summary: "ok", findings: [])
        #expect(commentClean.isApproved)

        // 缺少显式合法 verdict 字段的任意 JSON 必须返回 nil
        #expect(AgyStreamParser.extractReviewReport(from: "{\"findings\":[]}") == nil)
        #expect(AgyStreamParser.extractReviewReport(from: "{\"verdict\":\"UNKNOWN\",\"findings\":[]}") == nil)
        #expect(AgyStreamParser.extractReviewReport(from: "{\"verdict\":\"APPROVE\",\"summary\":\"ok\",\"findings\":[]}")?.isApproved == true)
    }

    @Test func forkJobStoreLatestEnforcesConversationIsolation() throws {
        let root = try TestSandbox.makeTempDir(prefix: "store-iso")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ForkJobStore(fileURL: root.appendingPathComponent("fork-jobs.json"))

        let jobA = ForkJobRecord(
            jobId: "mf-aaaa1111",
            parentConversationId: "cid-A",
            projectRoot: "/tmp/repo",
            workspacePath: "/tmp/repo",
            title: "A",
            goal: "A"
        )
        _ = try store.upsert(jobA)

        #expect(store.latest(parentConversationId: "cid-A", workspacePath: "/tmp/repo")?.jobId == "mf-aaaa1111")
        // cid-B 绝不可错拿到 cid-A 的同仓库任务
        #expect(store.latest(parentConversationId: "cid-B", workspacePath: "/tmp/repo") == nil)
    }

    @Test func preToolUseGuardRunsEvenUnderNoMcpAndBlocksMergeAndSendInFork() throws {
        let root = try TestSandbox.makeTempDir(prefix: "guard-nomcp")
        defer { try? FileManager.default.removeItem(at: root) }
        let jobsURL = root.appendingPathComponent("fork-jobs.json")

        for tool in ["mesh_fork_fix", "mesh_merge_fork", "mesh_send_peer"] {
            let raw = """
            {"hookEventName":"PreToolUse","conversationId":"conv-f","cwd":"/tmp/r","toolCall":{"name":"call_mcp_tool","arguments":{"tool_name":"\(tool)"}}}
            """
            let input = try #require(HookInput(data: Data(raw.utf8)))
            let res = HookHandlers.handle(
                input,
                environment: ["AGY_SESSION_MESH_ROLE": "fork", "AGY_CODE_REVIEW_NO_MCP": "1"],
                forkJobsURL: jobsURL
            )
            #expect(res.contains("\"decision\":\"deny\""))
            #expect(res.contains(tool))
        }
    }

    @Test func untitledSubagentsAreExcludedFromRosterAndDigestIgnoresTimestamp() throws {
        let root = try TestSandbox.makeTempDir(prefix: "roster-filter")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let rosterURL = root.appendingPathComponent("hook-roster.json")
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let logURL = root.appendingPathComponent("errors.log")

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // 无标题子智能体不应写入名册
        let sub = HookInput(event: .sessionStart, conversationId: "sub-1", cwd: repo.path, lastUserInput: "")
        _ = HookHandlers.handle(sub, now: t0, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })

        let main1 = HookInput(event: .sessionStart, conversationId: "main-1", cwd: repo.path, lastUserInput: "主任务")
        let out1 = HookHandlers.handle(main1, now: t0.addingTimeInterval(5), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        #expect(out1 == "{}") // sub-1 被过滤，无其他有效 peer

        let main2 = HookInput(event: .sessionStart, conversationId: "main-2", cwd: repo.path, lastUserInput: "协作任务")
        let out2 = HookHandlers.handle(main2, now: t0.addingTimeInterval(10), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        #expect(out2.contains("main-1"))
        #expect(!out2.contains("sub-1"))

        // 即使 main-1 过 20 秒心跳更新了 lastSeen，只要状态与标题未变，main-2 的 PreInvocation 去重应静默
        _ = HookHandlers.handle(main1, now: t0.addingTimeInterval(30), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        let main2Prompt = HookInput(event: .preInvocation, conversationId: "main-2", cwd: repo.path, lastUserInput: "继续")
        let outDedup = HookHandlers.handle(main2Prompt, now: t0.addingTimeInterval(35), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        #expect(outDedup == "{}")
    }

    @Test func cliFlagParsingAndModelNormalizationAndStrategyWhitelist() throws {
        let parsed = SessionMeshCLI.parseFlags(["--wait", "--message", "--fix-now", "--force", "--monitor-only", "--job-id=mf-123"])
        #expect(parsed.booleans.contains("wait"))
        #expect(parsed.booleans.contains("force"))
        #expect(parsed.booleans.contains("monitor-only"))
        #expect(parsed.values["message"] == "--fix-now")
        #expect(parsed.values["job-id"] == "mf-123")

        let runner = ForkFixRunner()
        #expect(runner.normalizeModel("orchestrator:gemini-4-carbon-high") == "orchestrator:gemini-4-carbon-high")
        #expect(runner.normalizeModel("orchestrator:claude-opus-5-5-high") == "orchestrator:claude-opus-5-5-high")
        #expect(runner.normalizeModel("orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh") == "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh")
        #expect(runner.normalizeModel("orchestrator:gemini-4-carbon-high+default") == nil)
        #expect(ConversationAPI.resolveDesktopModelId(from: "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh") == "gemini-pro-orchestrator-neon")
        #expect(runner.cliModelArguments(for: "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh", forReview: false) == [
            "--model", "gemini-pro-orchestrator-neon",
            "--settings", "{\"orchestrator\":{\"modelId\":\"gemini-4-neon-xhigh\",\"planner\":\"gemini-4-carbon-high\"}}"
        ])
        #expect(runner.cliModelArguments(for: "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh", forReview: true) == ["--model", "gemini-4-carbon-high"])
        #expect(runner.normalizeModel("orchestrator:default") == nil)
        #expect(runner.normalizeModel("orchestrator:") == nil)
        #expect(runner.normalizeModel("orchestrator:inherit") == nil)
        #expect(runner.normalizeModel("follow") == nil)
        #expect(runner.normalizeModel("inherit") == nil)

        // 非法 strategy 必须抛错
        let fakeJob = ForkJobRecord(jobId: "mf-bad1", projectRoot: "/tmp", workspacePath: "/tmp", title: "t", goal: "g")
        var caughtStrategyErr = false
        do {
            _ = try WorktreeManager.mergeOrPublish(job: fakeJob, strategy: "invalid_mode")
        } catch {
            caughtStrategyErr = true
        }
        #expect(caughtStrategyErr)

        // clean 不应重复转义引号
        let quoteText = "say \"hi\""
        #expect(Redaction.clean(Redaction.clean(quoteText)) == quoteText)
    }

    @Test func trackedDeletionsSyncAutoCreatePRAndParentInternalNotification() throws {
        let root = try TestSandbox.makeTempDir(prefix: "pr-and-del")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")

        // 1. 验证主工作区未提交的已追踪删除文件不会在隔离 Worktree 复活
        let obsolete = repo.appendingPathComponent("obsolete.swift")
        try "struct Legacy {}".write(to: obsolete, atomically: true, encoding: .utf8)
        try TestSandbox.git(["add", "obsolete.swift"], in: repo)
        try TestSandbox.git(["commit", "-m", "add obsolete"], in: repo)
        try FileManager.default.removeItem(at: obsolete) // 未暂存直接删除已追踪文件

        let prep = try WorktreeManager.prepareWorktree(jobId: "del1", workspacePath: repo.path, worktreesRoot: wtRoot)
        let wtObsolete = URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("obsolete.swift")
        #expect(!FileManager.default.fileExists(atPath: wtObsolete.path))
        WorktreeManager.cleanupWorktree(repoRoot: repo.path, worktreePath: prep.worktreePath, branchName: prep.branchName, deleteBranch: true, allowedRoot: wtRoot)

        // 2. 验证 Fork 子会话调用 invoke_subagent(code-reviewer) 被拦截，以及过渡短句过滤
        let guardRaw = """
        {"hookEventName":"PreToolUse","conversationId":"conv-f","cwd":"/tmp/r","toolCall":{"name":"invoke_subagent","args":{"TypeName":"code-reviewer"}}}
        """
        let guardIn = try #require(HookInput(data: Data(guardRaw.utf8)))
        let guardOut = HookHandlers.handle(guardIn, environment: ["AGY_SESSION_MESH_ROLE": "fork"], forkJobsURL: jobsURL)
        #expect(guardOut.contains("\"decision\":\"deny\""))
        #expect(ForkFixRunner.isTransientInterimMessage("本次属一次性任务，无需沉淀。正在等待 `code-reviewer` 子智能体完成二次复审。"))
        #expect(!ForkFixRunner.isTransientInterimMessage("已在隔离工作树完成 F1-F13 修复并通过全部 42 项单测。"))

        // 3. 验证 autoCreatePR=true 自动创建本地 PR 分支 fix/pr-<jobId> 并通过内部管道 SendAgentMessage 回报父会话
        let portFile = root.appendingPathComponent("ls-port.txt")
        let msgFile = root.appendingPathComponent("received-msg.json")
        let lsPy = root.appendingPathComponent("mock-ls.py")
        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import http.server, json, socketserver, sys
        from pathlib import Path
        PORT_F, MSG_F = Path(sys.argv[1]), Path(sys.argv[2])
        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(n).decode("utf-8")) if n else {}
                if self.path.endswith("/SendAgentMessage"):
                    MSG_F.write_text(json.dumps(body, ensure_ascii=False), encoding="utf-8")
                    out = b"{}"
                    self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(out)
                else:
                    self.send_response(404); self.end_headers()
        with socketserver.TCPServer(("127.0.0.1", 0), H) as s:
            PORT_F.write_text(str(s.server_address[1]), encoding="utf-8")
            s.serve_forever()
        """, to: lsPy)

        let lsProc = Process()
        lsProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        lsProc.arguments = ["python3", lsPy.path, portFile.path, msgFile.path]
        try lsProc.run()
        defer { lsProc.terminate() }

        var port = 0
        for _ in 0..<40 {
            if let s = try? String(contentsOf: portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let p = Int(s), p > 0 { port = p; break }
            usleep(50_000)
        }
        #expect(port > 0)

        let mockAgy = root.appendingPathComponent("mock-agy-pr.py")
        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        if "--agent" in sys.argv and "code-reviewer" in sys.argv:
            print(json.dumps({"event": "result", "result": {"response": json.dumps({"verdict": "APPROVE", "summary": "PR复审通过", "findings": []})}}))
        else:
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 512\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "fc-pr-1", "response": "已完成修复并验证通过"}}))
        """, to: mockAgy)

        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockAgy.path,
            endpointProvider: { ConversationAPI.EndpointConfig(address: "127.0.0.1:\(port)", csrfToken: "tok") }
        )
        let job = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-main-123",
            title: "自动提PR验证",
            goal: "改为512",
            autoMerge: false,
            autoCreatePR: true
        ))
        let done = try #require(runner.executeJob(jobId: job.jobId))
        #expect(done.state == .readyToMerge)
        #expect(done.prBranch == "fix/pr-\(job.jobId)")
        #expect(done.reportedToParentAt != nil)

        let branches = try TestSandbox.git(["branch", "--list", "fix/pr-\(job.jobId)"], in: repo)
        #expect(branches.contains("fix/pr-\(job.jobId)"))
        let sentPayload = try String(contentsOf: msgFile, encoding: .utf8)
        #expect(sentPayload.contains("parent-main-123"))
        #expect(sentPayload.contains("fix/pr-\(job.jobId)"))
    }
}
