import Darwin
import Foundation
import Testing
@testable import SessionMeshCore

struct Round2ReviewFixesTests {
    @Test func f1LiveWorkflowSurvivesBeyondSoftCapUntilProcessExitsAndIgnoresSpectators() throws {
        let root = try TestSandbox.makeTempDir(prefix: "r2-f1-live-wf")
        defer { try? FileManager.default.removeItem(at: root) }
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let store = ForkJobStore(fileURL: jobsURL)

        // 1. 旁观命令（tail / cat / grep / agy-session-mesh）绝不误判为存活工作流进程
        let spectatorPS = """
          9001 /usr/bin/tail -f /tmp/brain/fork-cid-f1/transcript.jsonl
          9002 /bin/cat /tmp/wt-f1/app.swift
          9003 /usr/bin/grep fork-cid-f1 /tmp/x.log
          9004 /usr/local/bin/agy-session-mesh run-job --job-id mf-f1
        """
        #expect(!ForkFixRunner.hasLiveWorkflowOrTaskProcess(
            taskIds: ["task-abc-99"],
            forkCid: "fork-cid-f1",
            worktreePath: "/tmp/wt-f1",
            psOutputOverride: spectatorPS
        ))

        let realWorkerPS = spectatorPS + "\n  9050 python3 /Users/u/.gemini/config/skills/ultracode/scripts/ultracode.py fork-cid-f1\n"
        #expect(ForkFixRunner.hasLiveWorkflowOrTaskProcess(
            taskIds: ["task-abc-99"],
            forkCid: "fork-cid-f1",
            worktreePath: "/tmp/wt-f1",
            psOutputOverride: realWorkerPS
        ))

        // 2. 当 timeout=3.0 时 workflowSoftCap = max(0.8, 3.0*0.2) = 0.8s；
        //    模拟真实工作流运行 1.25s（跨越 0.8s 软上限）仍存活，验证绝不在 0.8s 抢跑截断，直到 1.25s 退出后才完成！
        var job = ForkJobRecord(jobId: "mf-f1", projectRoot: root.path, workspacePath: root.path, title: "f1", goal: "g")
        let forkCid = "fork-gui-explicit-001" // 与 MockConversationServer 返回的会话 ID 对齐
        job.forkConversationId = forkCid
        _ = try store.upsert(job)

        let logsDir = brainRoot.appendingPathComponent("\(forkCid)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")
        let initialLines = [
            #"{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"run_workflow","args":{}}]}"#,
            #"{"type":"GENERIC","status":"RUNNING","content":"Workflow running with task id: wf-live-long-01"}"#
        ].joined(separator: "\n") + "\n"
        try initialLines.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true), finalRunState: "RUN_STATE_IDLE")
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }

        let lock = NSLock()
        var workflowAlive = true
        Thread.detachNewThread {
            usleep(1_150_000) // 1.15s > 0.8s workflowSoftCap (4.0 * 0.2)
            let updated = initialLines + #"{"type":"AGENT_RESPONSE","content":"长时 Ultracode 完整收尾 VERDICT: PASS"}"# + "\n"
            try? updated.write(to: transcriptURL, atomically: false, encoding: .utf8)
            usleep(30_000)
            lock.lock()
            workflowAlive = false
            lock.unlock()
        }

        let runner = ForkFixRunner(
            store: store,
            worktreesRoot: wtRoot,
            agyExecutable: "/bin/echo",
            endpointProvider: { nil },
            brainRoots: [brainRoot],
            explicitPollInterval: 0.06,
            explicitIdleGraceSeconds: 0.2
        )
        let start = Date()
        let outcome = runner.waitForExplicitTurn(
            jobId: "mf-f1",
            forkCid: forkCid,
            worktreePath: wtRoot.path,
            config: ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok"),
            timeout: 4.0,
            processLivenessChecker: { ids, _, _ in
                lock.lock()
                defer { lock.unlock() }
                return workflowAlive && ids.contains("wf-live-long-01")
            }
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(outcome == .completed)
        #expect(elapsed >= 1.05) // 证明跨越了 0.8s workflowSoftCap 未抢跑
        #expect(store.get(jobId: "mf-f1")?.fixSummary.contains("VERDICT: PASS") == true)
    }

    @Test func f2RetryPreDeliverOffsetAndMonitorOnlyUserTurnOffsetEliminateTOCTOU() throws {
        let root = try TestSandbox.makeTempDir(prefix: "r2-f2-toctou")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let store = ForkJobStore(fileURL: jobsURL)

        // 1. 验证 monitorOnly 场景：外部已在调用 sendFollowUp 前投递了 USER_INPUT 且 Fork 极速落盘了本轮回复
        let forkCid = "fork-monitor-toctou"
        let logsDir = brainRoot.appendingPathComponent("\(forkCid)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let transcriptURL = logsDir.appendingPathComponent("transcript.jsonl")
        let preWritten = [
            #"{"type":"USER_INPUT","content":"第1轮目标"}"#,
            #"{"type":"AGENT_RESPONSE","content":"第1轮旧结论（不应被重放）"}"#,
            #"{"type":"USER_INPUT","content":"追加指令：请输出新结论"}"#,
            #"{"type":"AGENT_RESPONSE","content":"第2轮在进入waitForExplicitTurn前已极速落盘的新结论"}"#
        ].joined(separator: "\n") + "\n"
        try preWritten.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let offset = try #require(TranscriptDigest.offsetAfterLatestUserTurn(conversationId: forkCid, brainRoots: [brainRoot]))
        let tailText = String(decoding: try Data(contentsOf: transcriptURL).dropFirst(Int(offset)), as: UTF8.self)
        #expect(tailText.contains("第2轮在进入waitForExplicitTurn前已极速落盘的新结论"))
        #expect(!tailText.contains("第1轮旧结论"))

        let prep = try WorktreeManager.prepareWorktree(jobId: "mf-mon-f2", workspacePath: repo.path, worktreesRoot: wtRoot)
        defer { WorktreeManager.cleanupWorktree(repoRoot: repo.path, worktreePath: prep.worktreePath, branchName: prep.branchName, deleteBranch: true, allowedRoot: wtRoot) }
        try "line1\nbuggy_value = 202\nline3\n".write(to: URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)

        var monJob = ForkJobRecord(jobId: "mf-mon-f2", projectRoot: repo.path, workspacePath: repo.path, title: "f2", goal: "g", executionMode: "gui")
        monJob.forkConversationId = forkCid
        monJob.worktreePath = prep.worktreePath
        monJob.baselineCommit = prep.baselineCommit
        monJob.state = .needsAttention
        _ = try store.upsert(monJob)

        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true), finalRunState: "RUN_STATE_IDLE")
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let runner = ForkFixRunner(
            store: store, worktreesRoot: wtRoot, agyExecutable: "/bin/echo",
            endpointProvider: { ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok") },
            brainRoots: [brainRoot], explicitPollInterval: 0.06, explicitIdleGraceSeconds: 0.2
        )
        let res = try runner.sendFollowUp(jobId: "mf-mon-f2", message: "", runReview: false, monitorOnly: true)
        #expect(res.state == .readyToMerge)
        #expect(res.fixSummary.contains("第2轮在进入waitForExplicitTurn前已极速落盘的新结论"))
    }

    @Test func f3CLISubcommandsAndPreToolUseCommandGuardBlockAllForkSelfEscalation() throws {
        let root = try TestSandbox.makeTempDir(prefix: "r2-f3-cli-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wt = root.appendingPathComponent("worktrees/wt-fork-01", isDirectory: true)
        try FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let store = ForkJobStore(fileURL: jobsURL)

        var job = ForkJobRecord(jobId: "mf-cli01", parentConversationId: "main-cid-1", projectRoot: repo.path, workspacePath: repo.path, title: "t", goal: "g", executionMode: "gui")
        job.forkConversationId = "gui-fork-cid-01"
        job.descendantConversationIds = ["gui-subworker-cid-01"]
        job.worktreePath = wt.path
        job.state = .readyToMerge
        _ = try store.upsert(job)

        let runner = ForkFixRunner(store: store, worktreesRoot: root.appendingPathComponent("worktrees"), agyExecutable: "/bin/echo", endpointProvider: { nil })

        // 1. 桌面端 GUI Fork（无 AGY_SESSION_MESH_ROLE，仅凭 cwd 在 worktree 或 ANTIGRAVITY_CONVERSATION_ID 归属）调用特权 CLI 子命令全部返回 1
        for forbiddenArgs in [
            ["fork-fix", "--workspace", repo.path, "--goal", "recurse"],
            ["merge", "--job-id", "mf-cli01", "--strategy", "merge"],
            ["archive", "--job-id", "mf-cli01"],
            ["cancel", "--job-id", "mf-cli01"],
            ["send", "--job-id", "mf-cli01", "--message", "self-followup"]
        ] {
            // 按 worktree cwd 识别拦截
            #expect(SessionMeshCLI.run(arguments: forbiddenArgs, environment: [:], runner: runner, currentDirectoryPath: wt.path) == 1)
            // 按 GUI forkConversationId / descendantConversationId 识别拦截
            #expect(SessionMeshCLI.run(arguments: forbiddenArgs, environment: ["ANTIGRAVITY_CONVERSATION_ID": "gui-fork-cid-01"], runner: runner, currentDirectoryPath: repo.path) == 1)
            #expect(SessionMeshCLI.run(arguments: forbiddenArgs, environment: ["ANTIGRAVITY_CONVERSATION_ID": "gui-subworker-cid-01"], runner: runner, currentDirectoryPath: repo.path) == 1)
        }

        // 2. PreToolUse 命令守卫：即使 cwd 在隔离 worktree 内，也硬拦截 agy-session-mesh merge/fork-fix/archive/cancel；并拦截先写主工作区再 cd worktree 的绕过
        func guardCheck(_ cmd: String, cwd: String) throws -> String {
            let raw = #"{"hookEventName":"PreToolUse","conversationId":"gui-fork-cid-01","cwd":"\#(cwd)","toolCall":{"name":"run_command","args":{"CommandLine":\#(String(decoding: try JSONSerialization.data(withJSONObject: [cmd]), as: UTF8.self).dropFirst().dropLast())}}}"#
            return HookHandlers.handleGuard(try #require(HookInput(data: Data(raw.utf8))), environment: [:], forkJobsURL: jobsURL)
        }
        // 将状态标回活跃 fixing 验证 PreToolUse 拦截
        _ = try store.update(jobId: "mf-cli01") { $0.state = .fixing }
        #expect(try guardCheck("./bin/agy-session-mesh merge --job-id mf-cli01", cwd: wt.path).contains("\"decision\":\"deny\""))
        #expect(try guardCheck("agy-session-mesh fork-fix --workspace .", cwd: wt.path).contains("\"decision\":\"deny\""))
        #expect(try guardCheck("agy-session-mesh cancel --job-id mf-cli01", cwd: wt.path).contains("\"decision\":\"deny\""))
        #expect(try guardCheck("rm -f app.txt && cd \"\(wt.path)\"", cwd: repo.path).contains("\"decision\":\"deny\""))
    }
}
