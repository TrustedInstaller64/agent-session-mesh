import Foundation
import Testing
@testable import SessionMeshCore

struct ParentReportAndAntiPollingTests {
    @Test func autoInfersParentConversationIdFromRosterAndReturnsAntiPollingNotice() throws {
        let root = try TestSandbox.makeTempDir(prefix: "infer-parent-mcp")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let projectRoot = ProjectIdentity.projectRoot(for: repo.path)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let rosterURL = root.appendingPathComponent("state/hook-roster.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)

        let now = Date()
        let records: [String: HookSessionRecord] = [
            "fork-worker-1": HookSessionRecord(
                sessionId: "fork-worker-1", projectRoot: projectRoot, workDir: repo.path,
                title: "Fork worker", lastSeen: now, state: .running, isForkWorker: true
            ),
            "main-idle-old": HookSessionRecord(
                sessionId: "main-idle-old", projectRoot: projectRoot, workDir: repo.path,
                title: "Idle main", lastSeen: now.addingTimeInterval(-30), state: .idle, isForkWorker: false
            ),
            "main-running-active": HookSessionRecord(
                sessionId: "main-running-active", projectRoot: projectRoot, workDir: repo.path,
                title: "Active main", lastSeen: now.addingTimeInterval(-2), state: .running, isForkWorker: false
            )
        ]
        try AtomicFile.write(try MeshJSON.makeEncoder(pretty: true).encode(records), to: rosterURL)

        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: "/bin/echo",
            endpointProvider: { nil }
        )
        let server = MCPServer(
            binaryPath: "/usr/bin/true",
            runner: runner,
            rosterURL: rosterURL,
            environment: [:],
            brainRoots: []
        )

        // 1. 不传 parentConversationId 且共享 mcp-serve 无环境变量：自动推断 main-running-active
        let forkResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "mesh_fork_fix",
                "arguments": [
                    "workspacePath": repo.path,
                    "goal": "验证自动推断主会话与反轮询提示",
                    "model": "inherit",
                    "thinkingLevel": "inherit",
                    "wait": false
                ]
            ]
        ])
        let forkText = (((forkResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let decoded = try MeshJSON.makeDecoder().decode(ForkJobRecord.self, from: Data(forkText.utf8))
        #expect(decoded.parentConversationId == "main-running-active")
        #expect(forkText.contains("orchestrationNotice"))
        #expect(forkText.contains("严禁调用 schedule"))

        // 2. mesh_read_peer 读取活跃 Fork 时附带防轮询提示
        let readResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "mesh_read_peer", "arguments": ["targetId": decoded.jobId]]
        ])
        let readText = (((readResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(readText.contains("[防轮询提示]"))
    }

    @Test func terminalNeedsAttentionAndFailedJobsAlwaysEnqueueDirectPipeReportWithoutLS() throws {
        let root = try TestSandbox.makeTempDir(prefix: "dual-engine-report")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let rosterURL = root.appendingPathComponent("state/hook-roster.json")
        let pipesDir = DirectPipeStore.pipesDirectory(for: jobsURL)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let failAgy = root.appendingPathComponent("mock-fail-agy.py")

        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import sys
        sys.stderr.write("simulated hard blocker\\n")
        sys.exit(2)
        """, to: failAgy)

        // endpointProvider 返回 nil 模拟 LS 暂不可达
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: failAgy.path,
            endpointProvider: { nil }
        )
        let created = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "main-parent-offline",
            title: "失败必报验证",
            goal: "验证失败也走管道必达主分支"
        ))
        let done = try #require(runner.executeJob(jobId: created.jobId))
        #expect(done.state == .failed)
        #expect(done.reportedToParentAt != nil)

        // 主会话信箱已持久化收到失败报告，PreInvocation Hook 必注入
        let mailbox = runner.pipeStore.loadMailbox(for: "main-parent-offline")
        #expect(mailbox.count == 1)
        #expect(mailbox[0].content.contains("阻塞 / 待处理结果报告"))
        #expect(mailbox[0].content.contains(created.jobId))

        let preIn = HookInput(event: .preInvocation, conversationId: "main-parent-offline", cwd: repo.path)
        let hookOut = HookHandlers.handle(
            preIn,
            environment: [:],
            rosterURL: rosterURL,
            forkJobsURL: jobsURL,
            pipesDirURL: pipesDir,
            extraSessions: { [] }
        )
        #expect(hookOut.contains("injectSteps"))
        #expect(hookOut.contains(created.jobId))
        #expect(hookOut.contains("Fork 结案结果报告已送达"))
    }

    @Test func explicitTurnSurvivesPlanExecuteHandoffAndReportsToParent() throws {
        let root = try TestSandbox.makeTempDir(prefix: "plan-handoff-turn")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)
        let forkCid = "fork-plan-handoff-01"
        let logsDir = brainRoot.appendingPathComponent("\(forkCid)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")

        let mockReviewAgy = root.appendingPathComponent("mock-review-ok.py")
        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import json
        print(json.dumps({"event": "result", "result": {"response": json.dumps({
            "verdict": "APPROVE", "summary": "ok", "findings": []
        })}}))
        """, to: mockReviewAgy)

        // Mock LS：前 2 次轮询在规划轮调 exit_plan_mode 后返回短暂 RUN_STATE_IDLE；
        // 第 3 次模拟执行轮启动 RUN_STATE_RUNNING 并修改文件；第 4 次真正完成转 RUN_STATE_IDLE
        let lsState = root.appendingPathComponent("ls-state.json")
        let lsPortFile = root.appendingPathComponent("ls-port.txt")
        let lsServer = root.appendingPathComponent("mock-ls-handoff.py")
        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import http.server, json, socketserver, sys
        from pathlib import Path

        port_file, state_file, transcript, wt_root, fork_cid = (
            Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]), sys.argv[5]
        )
        state = {"polls": 0, "sent_agent_msgs": 0}

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args): return
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b"{}"
                if "CreateConversation" in self.path:
                    line = json.dumps({
                        "type": "PLANNER_RESPONSE",
                        "content": "规划完成，移交执行模型",
                        "tool_calls": [{"name": "exit_plan_mode", "args": {"plan": "do edit"}}]
                    }, ensure_ascii=False)
                    transcript.write_text(line + "\\n", encoding="utf-8")
                    out = {"conversationId": fork_cid}
                elif "GetConversation" in self.path:
                    state["polls"] += 1
                    p = state["polls"]
                    if p <= 2:
                        run_state = "RUN_STATE_IDLE"
                    elif p == 3:
                        run_state = "RUN_STATE_RUNNING"
                        for wt in wt_root.glob("*"):
                            app = wt / "app.txt"
                            if app.exists():
                                app.write_text("line1\\nbuggy_value = 321\\nline3\\n", encoding="utf-8")
                        with transcript.open("a", encoding="utf-8") as fh:
                            fh.write(json.dumps({"type": "PLANNER_RESPONSE", "content": "执行轮已完成修改并通过测试"}, ensure_ascii=False) + "\\n")
                    else:
                        run_state = "RUN_STATE_IDLE"
                    out = {"conversation": {"conversationId": fork_cid, "runState": run_state, "updateTime": "2026-12-04T01:00:00Z"}}
                elif "SendAgentMessage" in self.path:
                    state["sent_agent_msgs"] += 1
                    out = {"ok": True}
                else:
                    out = {}
                state_file.write_text(json.dumps(state), encoding="utf-8")
                data = json.dumps(out, ensure_ascii=False).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        class ReusableServer(socketserver.ThreadingTCPServer):
            allow_reuse_address = True

        with ReusableServer(("127.0.0.1", 0), Handler) as srv:
            port_file.write_text(str(srv.server_address[1]), encoding="utf-8")
            srv.serve_forever()
        """, to: lsServer)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", lsServer.path, lsPortFile.path, lsState.path, transcriptURL.path, wtRoot.path, forkCid]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { proc.terminate() }

        var port = ""
        for _ in 0..<50 {
            if let text = try? String(contentsOf: lsPortFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                port = text
                break
            }
            usleep(50_000)
        }
        #expect(!port.isEmpty)

        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(port)", csrfToken: "tok")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockReviewAgy.path,
            endpointProvider: { endpoint },
            brainRoots: [brainRoot],
            explicitPollInterval: 0.12,
            explicitIdleGraceSeconds: 0.3
        )
        let created = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "main-plan-parent",
            title: "Plan 切换保活测试",
            goal: "修改 buggy_value 为 321"
        ))
        let finished = try #require(runner.executeJob(jobId: created.jobId))
        #expect(finished.state == .readyToMerge)
        #expect(finished.changedFiles.contains("app.txt"))
        #expect(finished.reportedToParentAt != nil)
        #expect(runner.pipeStore.loadMailbox(for: "main-plan-parent").contains(where: { $0.jobId == created.jobId }))
    }

    @Test func preToolUseGuardBlocksMainForkPollingTimersButAllowsNormalAndCronSchedules() throws {
        let root = try TestSandbox.makeTempDir(prefix: "guard-anti-poll")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let store = ForkJobStore(fileURL: jobsURL)

        var job = ForkJobRecord(
            jobId: "mf-poll01",
            parentConversationId: "main-cid-poll",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "后台 Fork",
            goal: "测试反轮询"
        )
        job.state = .fixing
        _ = try store.upsert(job)

        // 1. 主分支对活跃 Fork 设一次性轮询 timer -> 必须 deny
        let pollRaw = """
        {"hookEventName":"PreToolUse","conversationId":"main-cid-poll","cwd":"\(repo.path)","toolCall":{"name":"schedule","args":{"DurationSeconds":30,"Prompt":"检查 Fork 任务 mf-poll01 状态并调用 mesh_read_peer"}}}
        """
        let pollOut = HookHandlers.handleGuard(try #require(HookInput(data: Data(pollRaw.utf8))), environment: [:], forkJobsURL: jobsURL)
        #expect(pollOut.contains("\"decision\":\"deny\""))
        #expect(pollOut.contains("mf-poll01"))

        // 2. 与 Fork 无关的普通定时器 -> allow
        let normalRaw = """
        {"hookEventName":"PreToolUse","conversationId":"main-cid-poll","cwd":"\(repo.path)","toolCall":{"name":"schedule","args":{"DurationSeconds":300,"Prompt":"提醒我 5 分钟后开会"}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(normalRaw.utf8))), environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        // 3. 长期周期 cron -> allow
        let cronRaw = """
        {"hookEventName":"PreToolUse","conversationId":"main-cid-poll","cwd":"\(repo.path)","toolCall":{"name":"schedule","args":{"CronExpression":"0 9 * * *","Prompt":"每日巡检 fork 仓库摘要"}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(cronRaw.utf8))), environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")
    }

    @Test func parallelMultiForkWorktreeCreationPRPrepAndSequentialMergeSucceedWithoutGitLockRace() throws {
        let root = try TestSandbox.makeTempDir(prefix: "multi-fork-parallel")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let patchesDir = root.appendingPathComponent("patches", isDirectory: true)

        let taskFiles = ["module_a.txt", "module_b.txt", "module_c.txt", "module_d.txt"]
        for f in taskFiles {
            try "initial-\(f)\n".write(to: repo.appendingPathComponent(f), atomically: true, encoding: .utf8)
        }
        try TestSandbox.git(["add", "-A"], in: repo)
        try TestSandbox.git(["commit", "-m", "add independent modules"], in: repo)

        // 1. 4 路并发对同一仓库执行 prepareWorktree，验证跨进程/线程排他仓库锁零 .git/index.lock 失败
        let lock = NSLock()
        var prepared: [String: PreparedWorktree] = [:]
        var errors: [String] = []
        let prepGroup = DispatchGroup()
        let queue = DispatchQueue(label: "test.multi.fork.parallel", attributes: .concurrent)

        for (idx, _) in taskFiles.enumerated() {
            let jid = "mf-par0000\(idx)"
            prepGroup.enter()
            queue.async {
                defer { prepGroup.leave() }
                do {
                    let wt = try WorktreeManager.prepareWorktree(jobId: jid, workspacePath: repo.path, worktreesRoot: wtRoot)
                    lock.lock()
                    prepared[jid] = wt
                    lock.unlock()
                } catch {
                    lock.lock()
                    errors.append("\(jid): \(error.localizedDescription)")
                    lock.unlock()
                }
            }
        }
        prepGroup.wait()
        #expect(errors.isEmpty)
        #expect(prepared.count == 4)

        // 2. 4 个并行 Fork 各自修改不同模块文件并并发执行 preparePullRequestOnApproval
        var jobs: [ForkJobRecord] = []
        let prGroup = DispatchGroup()
        for (idx, fileName) in taskFiles.enumerated() {
            let jid = "mf-par0000\(idx)"
            guard let wt = prepared[jid] else { continue }
            let targetFile = URL(fileURLWithPath: wt.worktreePath).appendingPathComponent(fileName)
            try "fixed-by-\(jid)\n".write(to: targetFile, atomically: true, encoding: .utf8)

            var job = ForkJobRecord(
                jobId: jid,
                parentConversationId: "main-multi-fork",
                projectRoot: wt.projectRoot,
                workspacePath: repo.path,
                title: "独立修复 \(fileName)",
                goal: "修复 \(fileName)"
            )
            job.worktreePath = wt.worktreePath
            job.branchName = wt.branchName
            job.baseCommit = wt.baseCommit
            job.baseBranch = wt.baseBranch
            job.baselineCommit = wt.baselineCommit
            job.hadDirtyBaseline = wt.hadDirtyBaseline
            jobs.append(job)
        }

        var prOutcomes: [String: MergeOutcome] = [:]
        for job in jobs {
            prGroup.enter()
            queue.async {
                defer { prGroup.leave() }
                do {
                    let out = try WorktreeManager.preparePullRequestOnApproval(job: job, patchesDir: patchesDir)
                    lock.lock()
                    prOutcomes[job.jobId] = out
                    lock.unlock()
                } catch {
                    lock.lock()
                    errors.append("pr-\(job.jobId): \(error.localizedDescription)")
                    lock.unlock()
                }
            }
        }
        prGroup.wait()
        #expect(errors.isEmpty)
        #expect(prOutcomes.count == 4)

        // 3. 逐一合入主分支：4 个并行 Fork 的不同文件改动全部干净合入且互不冲突
        for var job in jobs {
            job.prBranch = prOutcomes[job.jobId]?.prBranch
            let merged = try WorktreeManager.mergeOrPublish(job: job, strategy: "merge", patchesDir: patchesDir)
            #expect(merged.state == .merged)
        }
        for (idx, fileName) in taskFiles.enumerated() {
            let content = try String(contentsOf: repo.appendingPathComponent(fileName), encoding: .utf8)
            #expect(content.contains("fixed-by-mf-par0000\(idx)"))
        }

        // 4. 校验内置规则/技能资产包含中立的单/多 Fork 自主选择说明且名册上限已扩容
        #expect(Roster.maxForks >= 8)
        #expect(PluginAssets.rulesAgentsMarkdown.contains("单 Fork 或多 Fork 自主选择（保持中立）"))
        #expect(PluginAssets.skillMarkdown.contains("中立自主选择派生单个 Fork 或针对不同任务并行派生多个独立 Fork"))
    }
}
