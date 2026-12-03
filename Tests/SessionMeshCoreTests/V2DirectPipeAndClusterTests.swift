import Darwin
import Foundation
import Testing
@testable import SessionMeshCore

struct V2DirectPipeAndClusterTests {
    @Test func directPipeConcurrencyHookInjectionMsgIdDedupAndStopContinuation() throws {
        let root = try TestSandbox.makeTempDir(prefix: "v2-pipe-conc")
        defer { try? FileManager.default.removeItem(at: root) }
        let pipesDir = root.appendingPathComponent("pipes", isDirectory: true)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let rosterURL = root.appendingPathComponent("hook-roster.json")
        let logURL = root.appendingPathComponent("errors.log")
        let transcriptURL = root.appendingPathComponent("transcript.jsonl")
        let pipeStore = DirectPipeStore(directoryURL: pipesDir)

        // 1. 8 路并发写入同一会话信箱：验证零丢包、零 JSONL 损坏
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "v2.pipe.concurrent", attributes: .concurrent)
        for idx in 0..<8 {
            group.enter()
            queue.async {
                defer { group.leave() }
                let msg = DirectPipeMessage(
                    msgId: "mp-conc-\(idx)",
                    jobId: "mf-pipe1",
                    fromCid: "fork-cid-1",
                    toCid: "main-cid-1",
                    fromRole: "fork",
                    kind: .question,
                    delivery: .direct,
                    content: "并发技术问题 #\(idx)"
                )
                _ = try? pipeStore.enqueue(msg)
            }
        }
        group.wait()
        let stored = pipeStore.loadMailbox(for: "main-cid-1")
        #expect(stored.count == 8)

        // 2. 模拟引擎 A (SendAgentMessage) 已将 mp-conc-0 写入目标轨迹，PreInvocation 必须自动跳过 mp-conc-0 防止双投
        try "{\"type\":\"SYSTEM_MESSAGE\",\"content\":\"[⚡ MESH-DIRECT-PIPE msgId=mp-conc-0] 并发技术问题 #0\"}\n"
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let preIn = HookInput(
            event: .preInvocation,
            conversationId: "main-cid-1",
            transcriptPath: transcriptURL.path,
            cwd: root.path,
            lastUserInput: "继续"
        )
        let injected = HookHandlers.handle(
            preIn,
            environment: [:],
            rosterURL: rosterURL,
            forkJobsURL: jobsURL,
            pipesDirURL: pipesDir,
            logURL: logURL,
            extraSessions: { [] }
        )
        #expect(injected.contains("injectSteps"))
        #expect(!injected.contains("mp-conc-0"))
        #expect(injected.contains("mp-conc-7"))

        // 3. 第二次 PreInvocation 不再重复注入已消费消息
        let second = HookHandlers.handle(
            preIn,
            environment: [:],
            rosterURL: rosterURL,
            forkJobsURL: jobsURL,
            pipesDirURL: pipesDir,
            logURL: logURL,
            extraSessions: { [] }
        )
        #expect(second == "{}")

        // 4. Stop Hook 检测到未读消息时返回 decision: continue 阻止漏读停机；USER_CANCELED 则直接放行
        _ = try pipeStore.enqueue(DirectPipeMessage(
            msgId: "mp-stop-1",
            jobId: "mf-pipe1",
            fromCid: "fork-cid-1",
            toCid: "main-cid-1",
            fromRole: "fork",
            kind: .sync,
            delivery: .whenIdle,
            content: "补发关键接口变更说明"
        ))
        let stopNormal = HookInput(
            event: .stop,
            conversationId: "main-cid-1",
            cwd: root.path,
            terminationReason: "NO_TOOL_CALL"
        )
        let stopOut = HookHandlers.handle(
            stopNormal,
            environment: [:],
            rosterURL: rosterURL,
            forkJobsURL: jobsURL,
            pipesDirURL: pipesDir,
            logURL: logURL,
            extraSessions: { [] }
        )
        #expect(stopOut.contains("\"decision\":\"continue\""))
        #expect(stopOut.contains("mp-stop-1"))

        _ = try pipeStore.enqueue(DirectPipeMessage(
            msgId: "mp-stop-cancel",
            jobId: "mf-pipe1",
            fromCid: "fork-cid-1",
            toCid: "main-cid-1",
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            content: "取消时不拦截"
        ))
        let stopCanceled = HookInput(
            event: .stop,
            conversationId: "main-cid-1",
            cwd: root.path,
            terminationReason: "USER_CANCELED"
        )
        #expect(HookHandlers.handle(stopCanceled, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] }) == "{}")
    }

    @Test func bidirectionalWaitReplyAndGuardAllowsParentOnlyBlocksThirdParty() throws {
        let root = try TestSandbox.makeTempDir(prefix: "v2-bidir-qa")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let pipesDir = DirectPipeStore.pipesDirectory(for: jobsURL)
        let store = ForkJobStore(fileURL: jobsURL)

        var job = ForkJobRecord(
            jobId: "mf-qa001",
            parentConversationId: "main-parent-cid",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "双向问答测试",
            goal: "验证同步等待"
        )
        job.forkConversationId = "fork-child-cid"
        job.worktreePath = root.appendingPathComponent("wt", isDirectory: true).path
        job.state = .fixing
        _ = try store.upsert(job)

        // 1. PreToolUse 放行 Fork 发往 parent，拒绝发往无关第三方会话
        let allowRaw = """
        {"hookEventName":"PreToolUse","conversationId":"fork-child-cid","cwd":"\(repo.path)","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"mesh_send_peer","Arguments":{"targetId":"parent","kind":"question","message":"错误码规范？"}}}}
        """
        let allowIn = try #require(HookInput(data: Data(allowRaw.utf8)))
        #expect(HookHandlers.handleGuard(allowIn, environment: ["AGY_SESSION_MESH_ROLE": "fork"], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        let denyRaw = """
        {"hookEventName":"PreToolUse","conversationId":"fork-child-cid","cwd":"\(repo.path)","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"mesh_send_peer","Arguments":{"targetId":"unrelated-peer-999","kind":"question","message":"越权探测"}}}}
        """
        let denyIn = try #require(HookInput(data: Data(denyRaw.utf8)))
        #expect(HookHandlers.handleGuard(denyIn, environment: ["AGY_SESSION_MESH_ROLE": "fork"], forkJobsURL: jobsURL).contains("\"decision\":\"deny\""))

        // 2. Fork 同步提问 (waitReplySeconds: 5)，后台线程 120ms 后模拟主分支通过 mesh_send_peer 秒回 answer
        let runner = ForkFixRunner(
            store: store,
            worktreesRoot: root.appendingPathComponent("wt-root"),
            agyExecutable: "/bin/echo",
            endpointProvider: { nil }
        )
        let pipeStore = runner.pipeStore
        DispatchQueue.global().async {
            for _ in 0..<40 {
                let inbox = pipeStore.loadMailbox(for: "main-parent-cid")
                if let q = inbox.first(where: { $0.kind == .question }) {
                    _ = try? runner.sendPeerMessage(
                        targetId: "mf-qa001",
                        message: "统一返回 409 Conflict",
                        callerCid: "main-parent-cid",
                        callerRole: "main",
                        kind: .answer,
                        replyTo: q.msgId
                    )
                    return
                }
                usleep(30_000)
            }
        }

        let start = Date()
        let qaOutcome = try runner.sendPeerMessage(
            targetId: "parent",
            message: "重复提交应该返回什么 HTTP 状态码？",
            callerCid: "fork-child-cid",
            callerRole: "fork",
            kind: .question,
            waitReplySeconds: 5
        )
        #expect(Date().timeIntervalSince(start) < 3.0)
        #expect(qaOutcome.replyMessage?.content == "统一返回 409 Conflict")

        // 已被同步消费的 answer 不应再触发 PreInvocation 重复注入
        let postPre = HookInput(event: .preInvocation, conversationId: "fork-child-cid", cwd: repo.path)
        let postOut = HookHandlers.handle(
            postPre,
            environment: [:],
            rosterURL: root.appendingPathComponent("roster.json"),
            forkJobsURL: jobsURL,
            pipesDirURL: pipesDir,
            extraSessions: { [] }
        )
        #expect(!postOut.contains("统一返回 409 Conflict"))
    }

    @Test func cascadeWriteGuardBlocksClusterDescendantWorkersViaParentChainAndAPICache() throws {
        let root = try TestSandbox.makeTempDir(prefix: "v2-cascade-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let mainRepo = root.appendingPathComponent("main-repo", isDirectory: true)
        let worktree = root.appendingPathComponent("worktrees/wt-1", isDirectory: true)
        try FileManager.default.createDirectory(at: mainRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let store = ForkJobStore(fileURL: jobsURL)

        var job = ForkJobRecord(
            jobId: "mf-clust1",
            parentConversationId: "main-root",
            projectRoot: mainRepo.path,
            workspacePath: mainRepo.path,
            title: "集群测试",
            goal: "验证子工兵级联拦截",
            clusterMode: .ultracode
        )
        job.forkConversationId = "fork-parent-cid"
        job.worktreePath = worktree.path
        job.state = .fixing
        _ = try store.upsert(job)

        // 1. 通过 HookInput.parentConversationId 0ms 拦截子工兵写主工作区，放行写 Worktree 与 claude-verifier
        let subWriteMainRaw = """
        {"hookEventName":"PreToolUse","conversationId":"worker-sub-01","parentConversationId":"fork-parent-cid","cwd":"\(mainRepo.path)","toolCall":{"name":"edit_file","args":{"Path":"\(mainRepo.appendingPathComponent("main.swift").path)"}}}
        """
        let subWriteMain = try #require(HookInput(data: Data(subWriteMainRaw.utf8)))
        let denyRes = HookHandlers.handleGuard(subWriteMain, environment: [:], forkJobsURL: jobsURL)
        #expect(denyRes.contains("\"decision\":\"deny\""))
        #expect(denyRes.contains(worktree.path))

        // 命中后已自动缓存至 descendantConversationIds
        #expect(store.get(jobId: "mf-clust1")?.descendantConversationIds?.contains("worker-sub-01") == true)

        // 改写隔离 Worktree 放行
        let subWriteWtRaw = """
        {"hookEventName":"PreToolUse","conversationId":"worker-sub-01","cwd":"\(mainRepo.path)","toolCall":{"name":"edit_file","args":{"Path":"\(worktree.appendingPathComponent("main.swift").path)"}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(subWriteWtRaw.utf8))), environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        // 放行 ultracode/swarm-team 内部的 claude-verifier，继续拦截 code-reviewer
        let verifierRaw = """
        {"hookEventName":"PreToolUse","conversationId":"fork-parent-cid","cwd":"\(mainRepo.path)","toolCall":{"name":"invoke_subagent","args":{"TypeName":"claude-verifier"}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(verifierRaw.utf8))), environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")
    }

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

        // 验证主工作区已提前删除的同名文件在 applyPatchSafely 下幂等跳过不报错
        let ghost = repo.appendingPathComponent("ghost_legacy.swift")
        try "struct Ghost {}".write(to: ghost, atomically: true, encoding: .utf8)
        try TestSandbox.git(["add", "ghost_legacy.swift"], in: repo)
        try TestSandbox.git(["commit", "-m", "add ghost"], in: repo)

        let prep = try WorktreeManager.prepareWorktree(jobId: "idem1", workspacePath: repo.path, worktreesRoot: wtRoot)
        let wtURL = URL(fileURLWithPath: prep.worktreePath)
        try FileManager.default.removeItem(at: wtURL.appendingPathComponent("ghost_legacy.swift"))
        try "line1\nbuggy_value = 999\nline3\n".write(to: wtURL.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)

        // 主工作区也提前把 ghost_legacy.swift 删掉（未提交脏状态），再合入补丁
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

        // 1. 跨仓库 findings 硬拦截：TeamWorkbench 的审查问题严禁派发给 ReviewWorkbench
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

        // 2. 共享 mcp-serve（无 AGY_SESSION_MESH_JOB_ID / ANTIGRAVITY_CONVERSATION_ID 环境变量）
        //    通过 targetId: "parent" + jobId 精确定位并投递至主分支信箱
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

        // SpawnTemplate 提示词已自动嵌入 jobId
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

        // 3. 单活跃任务省略 jobId 时自动兜底定位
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

        // 4. 多活跃任务且省略 jobId 时明确提示携带 jobId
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

        // 5. 无头防浏览器弹窗环境：BROWSER=/usr/bin/true 且前置 open/xdg-open 可执行空操作垫片
        let noBrowserEnv = Shell.headlessNoBrowserEnvironment()
        #expect(noBrowserEnv["BROWSER"] == "/usr/bin/true")
        #expect((noBrowserEnv["PATH"] ?? "").hasPrefix("/tmp/agy-session-mesh-headless-bin:"))
        #expect(FileManager.default.isExecutableFile(atPath: "/tmp/agy-session-mesh-headless-bin/open"))
        #expect(FileManager.default.isExecutableFile(atPath: "/tmp/agy-session-mesh-headless-bin/xdg-open"))
    }
}
