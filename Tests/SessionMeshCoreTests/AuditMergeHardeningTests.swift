import Foundation
import Testing
@testable import SessionMeshCore

struct AuditMergeHardeningTests {
    @Test func workflowRealTaskIdSoftTimeoutAndInstantPlanHandoffClear() throws {
        let root = try TestSandbox.makeTempDir(prefix: "audit-wf-handoff")
        defer { try? FileManager.default.removeItem(at: root) }
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("fork-jobs.json")),
            worktreesRoot: root.appendingPathComponent("worktrees", isDirectory: true),
            agyExecutable: "/bin/echo",
            endpointProvider: { nil },
            brainRoots: [brainRoot],
            explicitPollInterval: 0.06,
            explicitIdleGraceSeconds: 0.2
        )

        var sawText = false
        var subagents: [String: Date] = [:]
        var tasks: [String: Date] = [:]
        var workflows: [String: Date] = [:]
        var launchUntil: Date? = nil
        var handoffUntil: Date? = nil
        var sawIdleHandoff = false

        func feed(_ dict: [String: Any]) throws {
            let d = try JSONSerialization.data(withJSONObject: dict)
            runner.processTranscriptLine(
                d, jobId: "mf-t1", sawPlannerText: &sawText, pendingSubagents: &subagents,
                pendingTasks: &tasks, pendingWorkflows: &workflows,
                pendingWorkflowLaunchUntil: &launchUntil, phaseHandoffUntil: &handoffUntil,
                sawIdleDuringHandoff: &sawIdleHandoff, phaseHandoffGrace: 12.0
            )
        }

        // 1. C9-P0-01 + SM-P1-01: 真实 Task id 主键、无 wf-<ts> 孤儿键、无 removeAll() 误删并发 workflow
        try feed(["type": "PLANNER_RESPONSE", "tool_calls": [["name": "run_workflow", "args": ["Script": "pass"]]]])
        #expect(workflows.isEmpty && launchUntil != nil)
        try feed(["type": "GENERIC", "status": "RUNNING", "content": "Tool is running with task id: cid/wf-task-1"])
        #expect(workflows.keys.contains("cid/wf-task-1") && launchUntil == nil)
        try feed(["type": "GENERIC", "status": "RUNNING", "content": "Workflow running with task id: cid/wf-task-2"])
        #expect(workflows.count == 2)
        try feed(["type": "SYSTEM_MESSAGE", "content": "Task id \"cid/wf-task-1\" finished with result: ok"])
        #expect(!workflows.keys.contains("cid/wf-task-1") && workflows.keys.contains("cid/wf-task-2"))

        // 2. C9-P1-02: exit_plan_mode 后遇实质输出立即清零 phaseHandoffUntil
        try feed(["type": "PLANNER_RESPONSE", "content": "规划大纲", "tool_calls": [["name": "exit_plan_mode", "args": ["plan": "p"]]]])
        #expect(handoffUntil != nil)
        sawIdleHandoff = true
        try feed(["type": "AGENT_RESPONSE", "content": "已完成全部修改与验证"])
        #expect(handoffUntil == nil && !sawIdleHandoff && sawText)

        // 3. waitForExplicitTurn 同批 handoff + 孤儿 workflow 软超时探活快速收敛（不锁死 1800s / 15s）
        let forkCid = "fork-fast-batch-01"
        let logsDir = brainRoot.appendingPathComponent("\(forkCid)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let batchLines = [
            #"{"type":"PLANNER_RESPONSE","content":"plan","tool_calls":[{"name":"exit_plan_mode","args":{}}]}"#,
            #"{"type":"GENERIC","status":"RUNNING","content":"Workflow running with task id: orphan-dead-wf-99"}"#,
            #"{"type":"AGENT_RESPONSE","content":"执行轮极速完成"}"#
        ].joined(separator: "\n") + "\n"
        try batchLines.write(to: logsDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true), finalRunState: "RUN_STATE_IDLE")
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let start = Date()
        let outcome = runner.waitForExplicitTurn(
            jobId: "mf-t1", forkCid: forkCid, worktreePath: root.path,
            config: ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok"), timeout: 12.0
        )
        #expect(outcome == .completed && Date().timeIntervalSince(start) < 3.0)
    }

    @Test func peerInferenceRejectsAmbiguousOrIdleAndSubagentsNeverFloodRoster() throws {
        let root = try TestSandbox.makeTempDir(prefix: "audit-peer-roster")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let projectRoot = ProjectIdentity.projectRoot(for: repo.path)
        let rosterURL = root.appendingPathComponent("hook-roster.json")
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let store = ForkJobStore(fileURL: jobsURL)
        let now = Date()

        _ = HookHandlers.handle(HookInput(event: .sessionStart, conversationId: "main-peer-1", cwd: repo.path, lastUserInput: "主任务 1"), now: now, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, extraSessions: { [] })
        for idx in 0..<10 {
            let sub = HookInput(event: .sessionStart, conversationId: "ultracode-sub-\(idx)", cwd: repo.path, lastUserInput: "子代理 \(idx)", parentConversationId: "main-peer-1")
            _ = HookHandlers.handle(sub, now: now.addingTimeInterval(Double(idx)), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, extraSessions: { [] })
        }
        let storedRoster = try MeshJSON.makeDecoder().decode([String: HookSessionRecord].self, from: Data(contentsOf: rosterURL))
        #expect(storedRoster.keys.sorted() == ["main-peer-1"])

        var rootCache: [String: String] = [:]
        let parsedSub = try #require(ConversationAPI.parseConversation([
            "conversationId": "ls-sub-01", "title": "Subagent", "runState": "RUN_STATE_RUNNING",
            "metadata": ["parentConversationId": "main-peer-1", "workspaceUris": ["file://\(repo.path)"]]
        ], now: now, rootCache: &rootCache))
        #expect(parsedSub.parentSessionId == "main-peer-1")
        #expect(Roster.peers(from: [parsedSub], projectRoot: projectRoot, excluding: "other", now: now).isEmpty)

        var knownFork = ForkJobRecord(jobId: "mf-known1", projectRoot: projectRoot, workspacePath: repo.path, title: "t", goal: "g")
        knownFork.forkConversationId = "cid-known-fork"
        knownFork.descendantConversationIds = ["cid-known-desc"]
        knownFork.worktreePath = wtRoot.appendingPathComponent("wt-k1").path
        _ = try store.upsert(knownFork)

        let runner = ForkFixRunner(store: store, worktreesRoot: wtRoot, agyExecutable: "/bin/echo", endpointProvider: { nil })
        let server = MCPServer(binaryPath: "/bin/echo", runner: runner, rosterURL: rosterURL, environment: [:], brainRoots: [])

        let singleRunningMap: [String: HookSessionRecord] = [
            "main-peer-1": HookSessionRecord(sessionId: "main-peer-1", projectRoot: projectRoot, workDir: repo.path, title: "M1", lastSeen: now, state: .running, isForkWorker: false),
            "cid-known-fork": HookSessionRecord(sessionId: "cid-known-fork", projectRoot: projectRoot, workDir: repo.path, title: "FK", lastSeen: now, state: .running, isForkWorker: false),
            "wt-sess": HookSessionRecord(sessionId: "wt-sess", projectRoot: projectRoot, workDir: wtRoot.appendingPathComponent("wt-x").path, title: "WT", lastSeen: now, state: .running, isForkWorker: false)
        ]
        try AtomicFile.write(try MeshJSON.makeEncoder().encode(singleRunningMap), to: rosterURL)
        #expect(MCPTools.inferCallingMainConversationId(workspacePath: repo.path, server: server, now: now) == "main-peer-1")

        var ambiguousMap = singleRunningMap
        ambiguousMap["main-peer-2"] = HookSessionRecord(sessionId: "main-peer-2", projectRoot: projectRoot, workDir: repo.path, title: "M2", lastSeen: now, state: .running, isForkWorker: false)
        try AtomicFile.write(try MeshJSON.makeEncoder().encode(ambiguousMap), to: rosterURL)
        #expect(MCPTools.inferCallingMainConversationId(workspacePath: repo.path, server: server, now: now) == nil)

        let idleOnly: [String: HookSessionRecord] = ["m-idle": HookSessionRecord(sessionId: "m-idle", projectRoot: projectRoot, workDir: repo.path, title: "I", lastSeen: now, state: .idle, isForkWorker: false)]
        try AtomicFile.write(try MeshJSON.makeEncoder().encode(idleOnly), to: rosterURL)
        #expect(MCPTools.inferCallingMainConversationId(workspacePath: repo.path, server: server, now: now) == nil)
    }

    @Test func builtInVerifierFailClosedPriorityCompactJSONAndTailPreservation() throws {
        let root = try TestSandbox.makeTempDir(prefix: "audit-verifier-gate")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)
        let store = ForkJobStore(fileURL: root.appendingPathComponent("jobs.json"))
        let runner = ForkFixRunner(store: store, worktreesRoot: wtRoot, agyExecutable: "/bin/echo", endpointProvider: { nil }, brainRoots: [brainRoot])

        func evalGate(summary: String, transcriptAssistant: String? = nil) throws -> ParsedReviewReport {
            var job = try runner.createJob(from: ForkFixRequest(workspacePath: repo.path, goal: "g", clusterMode: .ultracode))
            let prep = try WorktreeManager.prepareWorktree(jobId: job.jobId, workspacePath: repo.path, worktreesRoot: wtRoot)
            job.worktreePath = prep.worktreePath
            job.baselineCommit = prep.baselineCommit
            job.fixSummary = Redaction.sanitizeMultilineTail(summary, maxLength: 1000)
            if let text = transcriptAssistant {
                let fcid = "cid-\(job.jobId)"
                job.forkConversationId = fcid
                let dir = brainRoot.appendingPathComponent("\(fcid)/.system_generated/logs", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let line = try JSONSerialization.data(withJSONObject: ["type": "AGENT_RESPONSE", "content": text])
                try (String(decoding: line, as: UTF8.self) + "\n").write(to: dir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
            }
            _ = try store.upsert(job)
            defer { WorktreeManager.cleanupWorktree(repoRoot: repo.path, worktreePath: prep.worktreePath, branchName: prep.branchName, deleteBranch: true, allowedRoot: wtRoot) }
            return try runner.evaluateBuiltInVerifierPhase(job: &job, round: 1)
        }

        #expect(try !evalGate(summary: "").isApproved)
        #expect(try !evalGate(summary: "所有测试看起来都已经修改好了，请查收").isApproved)
        #expect(try !evalGate(summary: "模块 A VERDICT: PASS\n最终回归结果 VERDICT: FAIL").isApproved)
        #expect(try !evalGate(summary: #"{"stage":"verify","final_verdict":"FAIL"}"#).isApproved)
        #expect(try !evalGate(summary: #"{"stage":"verify","final_verdict":"PARTIAL"}"#).isApproved)
        let longPrefix = String(repeating: "详细验证过程记录行。\n", count: 220)
        #expect(try evalGate(summary: longPrefix + "\nVERDICT: PASS", transcriptAssistant: longPrefix + "\nVERDICT: PASS").isApproved)
    }

    @Test func commandWriteGuardOwningJobNilFailClosedAndScheduleGuardScoping() throws {
        let root = try TestSandbox.makeTempDir(prefix: "audit-guard-cmd-sched")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root, name: "MainRepo")
        let wt = root.appendingPathComponent("worktrees/wt-01", isDirectory: true)
        try FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        var job = ForkJobRecord(jobId: "mf-sec01", parentConversationId: "cid-owner", projectRoot: repo.path, workspacePath: repo.path, title: "t", goal: "g")
        job.forkConversationId = "cid-fork-01"
        job.worktreePath = wt.path
        job.state = .fixing
        _ = try ForkJobStore(fileURL: jobsURL).upsert(job)

        let repoHooks = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("hooks.json"), encoding: .utf8)
        #expect(repoHooks == PluginAssets.hooksJSON && PluginAssets.hooksJSON.contains("run_command"))

        func guardDecision(_ raw: String, env: [String: String] = [:]) throws -> String {
            HookHandlers.handleGuard(try #require(HookInput(data: Data(raw.utf8))), environment: env, forkJobsURL: jobsURL)
        }

        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"orphan-sub","cwd":"\#(repo.path)","toolCall":{"name":"write_file","args":{"Path":"\#(repo.appendingPathComponent("hack.swift").path)"}}}"#, env: ["AGY_SESSION_MESH_ROLE": "fork"]).contains("\"decision\":\"deny\""))
        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"cid-fork-01","cwd":"\#(repo.path)","toolCall":{"name":"run_command","args":{"CommandLine":"rm -f app.txt"}}}"#).contains("\"decision\":\"deny\""))
        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"cid-fork-01","cwd":"\#(wt.path)","toolCall":{"name":"mcp_agy-fast_fast_run_checks","args":{"cwd":"\#(wt.path)","commands":[{"command":"echo bad > \"\#(repo.appendingPathComponent("app.txt").path)\""}]}}}"#).contains("\"decision\":\"deny\""))
        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"cid-fork-01","cwd":"\#(repo.path)","toolCall":{"name":"run_command","args":{"CommandLine":"cd \"\#(wt.path)\" && swift test && echo ok > build.log"}}}"#) == "{\"decision\":\"allow\"}")

        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"cid-unrelated","cwd":"\#(repo.path)","toolCall":{"name":"schedule","args":{"durationSeconds":30,"prompt":"检查 fork 状态"}}}"#) == "{\"decision\":\"allow\"}")
        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"cid-owner","cwd":"\#(repo.path)","toolCall":{"name":"schedule","args":{"durationSeconds":600,"prompt":"Remind me to sync upstream github fork later"}}}"#) == "{\"decision\":\"allow\"}")
        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"cid-owner","cwd":"\#(repo.path)","toolCall":{"name":"schedule","args":{"cronExpression":"0 9 * * *","prompt":"每日检查 mf-sec01 状态"}}}"#) == "{\"decision\":\"allow\"}")
        #expect(try guardDecision(#"{"hookEventName":"PreToolUse","conversationId":"cid-owner","cwd":"\#(repo.path)","toolCall":{"name":"schedule","args":{"durationSeconds":20,"prompt":"轮询 Fork 分支修复进度"}}}"#).contains("\"decision\":\"deny\""))
    }

    @Test func dualEngineDedupMergedFailedReportsFollowUpCatchDynamicRetryAndDoctorSHA256() throws {
        let root = try TestSandbox.makeTempDir(prefix: "audit-pipe-report-doc")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let store = ForkJobStore(fileURL: jobsURL)

        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true), acceptAgentMessages: true)
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok")
        let runner = ForkFixRunner(store: store, worktreesRoot: wtRoot, agyExecutable: "/usr/bin/false", endpointProvider: { endpoint })

        var mergedJob = ForkJobRecord(jobId: "mf-mrg1", parentConversationId: "parent-m1", projectRoot: repo.path, workspacePath: repo.path, title: "t", goal: "g")
        mergedJob.state = .merged
        mergedJob.currentRound = 1
        _ = try store.upsert(mergedJob)

        let mrgMd = SpawnTemplate.buildParentReportMarkdown(job: mergedJob)
        #expect(mrgMd.contains("已自动合入") && mrgMd.contains("请勿再次调用 `mesh_merge_fork`"))

        var failedJob = ForkJobRecord(jobId: "mf-fail1", parentConversationId: "parent-m1", projectRoot: repo.path, workspacePath: repo.path, title: "t", goal: "g")
        failedJob.state = .failed
        failedJob.worktreePath = wtRoot.appendingPathComponent("wt-f1").path
        let failMd = SpawnTemplate.buildParentReportMarkdown(job: failedJob)
        #expect(failMd.contains("隔离分支状态") && !failMd.contains("待合入 Pull Request 分支"))

        _ = runner.notifyParentIfPossible(jobId: "mf-mrg1", force: true)
        _ = runner.notifyParentIfPossible(jobId: "mf-mrg1", force: true)
        let mbox = runner.pipeStore.loadMailbox(for: "parent-m1")
        #expect(mbox.count == 1 && mbox[0].deliveredViaLS && mbox[0].deliveredViaHookAt == nil)
        #expect(runner.pipeStore.consumePendingForHook(toCid: "parent-m1", includeWhenIdle: true).isEmpty)

        let interimSync = DirectPipeMessage(jobId: "mf-mrg1", fromCid: "f1", toCid: "parent-m1", fromRole: "fork", kind: .sync, content: "Fork 分支已完成接口定义，正在跑单测")
        #expect(!DirectPipeStore.formatHookInjection([interimSync]).contains("Fork 结案结果报告已送达"))

        // sendFollowUp 内部复审异常抛错落入 do/catch -> failJob 必达通知父会话
        let prep = try WorktreeManager.prepareWorktree(jobId: "mf-fup-err", workspacePath: repo.path, worktreesRoot: wtRoot)
        defer { WorktreeManager.cleanupWorktree(repoRoot: repo.path, worktreePath: prep.worktreePath, branchName: prep.branchName, deleteBranch: true, allowedRoot: wtRoot) }
        var errJob = ForkJobRecord(jobId: "mf-fup-err", parentConversationId: "parent-err", projectRoot: repo.path, workspacePath: repo.path, title: "t", goal: "g")
        errJob.worktreePath = prep.worktreePath
        errJob.baselineCommit = prep.baselineCommit
        errJob.state = .needsAttention
        _ = try store.upsert(errJob)
        let badAgy = root.appendingPathComponent("bad-review.py")
        try TestSandbox.writeExecutableScript("#!/usr/bin/env python3\nimport json\nprint(json.dumps({'event':'result','result':{'response':'not-a-review-json'}}))\n", to: badAgy)
        let errRunner = ForkFixRunner(store: store, worktreesRoot: wtRoot, agyExecutable: badAgy.path, endpointProvider: { nil })
        let caughtFollowUp = try errRunner.sendFollowUp(jobId: "mf-fup-err", message: "retry", runReview: true)
        #expect(caughtFollowUp.state == .failed && caughtFollowUp.reportedToParentAt != nil)
        #expect(!errRunner.pipeStore.loadMailbox(for: "parent-err").isEmpty)

        let ucRetry = SpawnTemplate.buildRetryPrompt(round: 2, blockingItems: [], reviewSummary: "missing pass", clusterMode: .ultracode)
        #expect(ucRetry.contains("claude-verifier") && ucRetry.contains("VERDICT: PASS") && !ucRetry.contains("code-reviewer"))
        #expect(PluginAssets.pluginJSON.contains("five-mode") && PluginAssets.rulesAgentsMarkdown.contains("五模集群"))

        let fakeBin = root.appendingPathComponent("src-bin")
        try TestSandbox.writeExecutableScript("#!/bin/sh\necho v1\n", to: fakeBin)
        let rtRoot = root.appendingPathComponent("rt", isDirectory: true)
        let rtBin = rtRoot.appendingPathComponent("bin/agy-session-mesh")
        let plugDir = root.appendingPathComponent("plug", isDirectory: true)
        let installer = Installer(scope: .user, binarySource: fakeBin, runtimeBinaryURL: rtBin, pluginDirectory: plugDir, backupRoot: rtRoot.appendingPathComponent("bak"))
        _ = try installer.install(mode: .apply)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rtRoot.path)

        #expect(!Doctor.hasFailure(Doctor.run(environment: Doctor.Environment(runtimeRoot: rtRoot, runtimeBinaryURL: rtBin, pluginDirectory: plugDir, referenceBinaryURL: fakeBin))))
        try "{\"agy-session-mesh\":{}}".write(to: plugDir.appendingPathComponent("hooks.json"), atomically: true, encoding: .utf8)
        #expect(Doctor.hasFailure(Doctor.run(environment: Doctor.Environment(runtimeRoot: rtRoot, runtimeBinaryURL: rtBin, pluginDirectory: plugDir, referenceBinaryURL: fakeBin))))
    }
}
