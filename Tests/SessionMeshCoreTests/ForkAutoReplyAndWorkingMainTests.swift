import Darwin
import Foundation
import Testing
@testable import SessionMeshCore

struct ForkAutoReplyAndWorkingMainTests {
    @Test func ar1FailedUnarchivedForkAllowedInPreToolUseGuardCLISendAndWriteProtection() throws {
        let root = try TestSandbox.makeTempDir(prefix: "ar1-failed-fork-send")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtFailed = root.appendingPathComponent("worktrees/repo-mf-87676c75", isDirectory: true)
        let wtOther = root.appendingPathComponent("worktrees/repo-mf-other999", isDirectory: true)
        try FileManager.default.createDirectory(at: wtFailed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtOther, withIntermediateDirectories: true)

        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let store = ForkJobStore(fileURL: jobsURL)

        var failedJob = ForkJobRecord(
            jobId: "mf-87676c75",
            parentConversationId: "main-parent-ar1",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "未归档终态任务",
            goal: "核查分支状态",
            executionMode: "gui"
        )
        failedJob.forkConversationId = "baa45b8a-fork-cid"
        failedJob.descendantConversationIds = ["sub-worker-ar1"]
        failedJob.worktreePath = wtFailed.path
        failedJob.state = .failed
        failedJob.conversationArchived = false
        _ = try store.upsert(failedJob)

        var otherJob = ForkJobRecord(
            jobId: "mf-other999",
            parentConversationId: "main-other-parent",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "其他任务",
            goal: "隔离校验",
            executionMode: "gui"
        )
        otherJob.forkConversationId = "other-fork-cid"
        otherJob.worktreePath = wtOther.path
        otherJob.state = .failed
        otherJob.conversationArchived = true
        _ = try store.upsert(otherJob)

        func guardEval(_ rawJSON: String, env: [String: String] = [:]) throws -> String {
            let input = try #require(HookInput(data: Data(rawJSON.utf8)))
            return HookHandlers.handleGuard(input, environment: env, forkJobsURL: jobsURL)
        }

        // 1. PreToolUse mesh_send_peer：.failed 未归档 Fork 传 targetId:"parent", jobId:"mf-87676c75" 100% 放行
        let allowDirectRaw = """
        {"hookEventName":"PreToolUse","conversationId":"baa45b8a-fork-cid","cwd":"\(wtFailed.path)","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"mesh_send_peer","Arguments":{"targetId":"parent","jobId":"mf-87676c75","kind":"sync","message":"核查完毕"}}}}
        """
        #expect(try guardEval(allowDirectRaw) == "{\"decision\":\"allow\"}")

        // 子工兵会话与直接发往绑定 parentCid 同样放行
        let allowSubRaw = """
        {"hookEventName":"PreToolUse","conversationId":"sub-worker-ar1","cwd":"\(repo.path)","toolCall":{"name":"mcp_agy-session-mesh_mesh_mesh_send_peer","args":{"targetId":"main-parent-ar1","jobId":"mf-87676c75","kind":"sync","message":"子工兵汇总"}}}
        """
        #expect(try guardEval(allowSubRaw) == "{\"decision\":\"allow\"}")

        // 跨任务伪造 jobId 或发往无关第三方仍严格拦截并返回细化原因
        let spoofJobRaw = """
        {"hookEventName":"PreToolUse","conversationId":"baa45b8a-fork-cid","cwd":"\(wtFailed.path)","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"mesh_send_peer","Arguments":{"targetId":"parent","jobId":"mf-other999","message":"spoof"}}}}
        """
        let spoofOut = try guardEval(spoofJobRaw)
        #expect(spoofOut.contains("\"decision\":\"deny\"") && spoofOut.contains("mf-87676c75"))

        let thirdPartyRaw = """
        {"hookEventName":"PreToolUse","conversationId":"baa45b8a-fork-cid","cwd":"\(wtFailed.path)","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"mesh_send_peer","Arguments":{"targetId":"unrelated-cid","jobId":"mf-87676c75","message":"leak"}}}}
        """
        #expect(try guardEval(thirdPartyRaw).contains("\"decision\":\"deny\""))

        // 2. PreToolUse CLI send 守卫与存在磁盘 worktreePath 的写保护
        let cliSendAllowRaw = """
        {"hookEventName":"PreToolUse","conversationId":"baa45b8a-fork-cid","cwd":"\(wtFailed.path)","toolCall":{"name":"run_command","args":{"CommandLine":"agy-session-mesh send --target-id parent --job-id mf-87676c75 --kind sync --message ok"}}}
        """
        #expect(try guardEval(cliSendAllowRaw) == "{\"decision\":\"allow\"}")

        let cliSendDenyRaw = """
        {"hookEventName":"PreToolUse","conversationId":"baa45b8a-fork-cid","cwd":"\(wtFailed.path)","toolCall":{"name":"run_command","args":{"CommandLine":"agy-session-mesh send --target-id parent --job-id mf-other999 --kind sync --message bad"}}}
        """
        #expect(try guardEval(cliSendDenyRaw).contains("\"decision\":\"deny\""))

        let writeMainDenyRaw = """
        {"hookEventName":"PreToolUse","conversationId":"baa45b8a-fork-cid","cwd":"\(wtFailed.path)","toolCall":{"name":"write_file","args":{"Path":"\(repo.appendingPathComponent("app.txt").path)"}}}
        """
        #expect(try guardEval(writeMainDenyRaw).contains("\"decision\":\"deny\""))

        let writeWtAllowRaw = """
        {"hookEventName":"PreToolUse","conversationId":"baa45b8a-fork-cid","cwd":"\(wtFailed.path)","toolCall":{"name":"write_file","args":{"Path":"\(wtFailed.appendingPathComponent("app.txt").path)"}}}
        """
        #expect(try guardEval(writeWtAllowRaw) == "{\"decision\":\"allow\"}")

        // 3. CLI send --target-id parent（凭存活 worktree cwd 或 ANTIGRAVITY_CONVERSATION_ID）与无非终态唯一未归档任务自动命中
        let runner = ForkFixRunner(
            store: store,
            worktreesRoot: root.appendingPathComponent("worktrees"),
            agyExecutable: "/bin/echo",
            endpointProvider: { nil }
        )
        #expect(SessionMeshCLI.run(
            arguments: ["send", "--target-id", "parent", "--kind", "sync", "--message", "cli-wt-failed-ok"],
            environment: [:],
            runner: runner,
            currentDirectoryPath: wtFailed.path
        ) == 0)
        #expect(SessionMeshCLI.run(
            arguments: ["send", "--target-id", "parent", "--job-id", "mf-87676c75", "--kind", "sync", "--message", "cli-cid-failed-ok"],
            environment: ["ANTIGRAVITY_CONVERSATION_ID": "baa45b8a-fork-cid"],
            runner: runner,
            currentDirectoryPath: repo.path
        ) == 0)

        let fallbackOutcome = try runner.sendPeerMessage(
            targetId: "parent",
            message: "mcp-parent-only-unarchived-fallback",
            kind: .sync
        )
        #expect(fallbackOutcome.ok && fallbackOutcome.jobId == "mf-87676c75")
        let inbox = runner.pipeStore.loadMailbox(for: "main-parent-ar1")
        #expect(inbox.count == 3)
        #expect(inbox.map(\.content) == ["cli-wt-failed-ok", "cli-cid-failed-ok", "mcp-parent-only-unarchived-fallback"])
    }

    @Test func ar2StopHookAutoRepliesForTopLevelForkWithNoiseFilteringWorkerYieldAndDualIdempotency() throws {
        let root = try TestSandbox.makeTempDir(prefix: "ar2-stop-autoreply")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wt = root.appendingPathComponent("worktrees/repo-mf-ar2", isDirectory: true)
        try FileManager.default.createDirectory(at: wt, withIntermediateDirectories: true)

        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let rosterURL = root.appendingPathComponent("state/roster.json")
        let pipesDir = DirectPipeStore.pipesDirectory(for: jobsURL)
        let logURL = root.appendingPathComponent("state/errors.log")
        let transcriptURL = root.appendingPathComponent("fork-transcript.jsonl")
        let store = ForkJobStore(fileURL: jobsURL)

        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true), acceptAgentMessages: true)
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok")
        let runner = ForkFixRunner(store: store, worktreesRoot: root.appendingPathComponent("worktrees"), agyExecutable: "/bin/echo", endpointProvider: { endpoint })

        var job = ForkJobRecord(
            jobId: "mf-ar2-01",
            parentConversationId: "main-parent-ar2",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "自动回复测试",
            goal: "完成后主动回复主会话",
            executionMode: "gui"
        )
        job.forkConversationId = "fork-top-ar2"
        job.descendantConversationIds = ["fork-sub-ar2"]
        job.worktreePath = wt.path
        job.state = .failed
        job.conversationArchived = false
        _ = try store.upsert(job)

        func writeTranscript(_ entries: [[String: Any]]) throws {
            let lines = try entries.map { obj -> String in
                let data = try JSONSerialization.data(withJSONObject: obj)
                return String(decoding: data, as: UTF8.self)
            }
            try (lines.joined(separator: "\n") + "\n").write(to: transcriptURL, atomically: true, encoding: .utf8)
        }

        // 1. 主会话向未归档 .failed Fork 发送实时指令（产生入站 msgId）
        let t0 = Date(timeIntervalSince1970: 1_796_000_000)
        let mainSend = try runner.sendPeerMessage(
            targetId: "mf-ar2-01",
            message: "请只读核查当前分支与最大 Swift 文件行数",
            callerCid: "main-parent-ar2",
            callerRole: "main",
            kind: .directive
        )
        try writeTranscript([
            ["type": "USER_INPUT", "content": "旧轮次初始任务"],
            ["type": "AGENT_RESPONSE", "content": "旧轮次结论（不应被发送）"],
            ["type": "SYSTEM_MESSAGE", "content": "[⚡ MESH-DIRECT-PIPE msgId=\(mainSend.msgId) from=main:mf-ar2-01 kind=directive]\n请只读核查当前分支与最大 Swift 文件行数"],
            ["type": "PLANNER_RESPONSE", "content": "核查完成：当前分支 fix/mesh-mf-ar2-01，最大 Swift 文件 292 行，新增回归单测 220 行。"],
            ["type": "AGENT_RESPONSE", "content": "本次属一次性任务，无需沉淀。"]
        ])

        // 1a. 子代理（descendant / parentConversationId）与异常终止 USER_CANCELED 均不触发自动回复
        let subStop = HookInput(event: .stop, conversationId: "fork-sub-ar2", transcriptPath: transcriptURL.path, cwd: wt.path, terminationReason: "NO_TOOL_CALL", parentConversationId: "fork-top-ar2")
        #expect(HookHandlers.handle(subStop, now: t0, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, endpointConfig: endpoint, extraSessions: { [] }) == "{}")
        #expect(runner.pipeStore.loadMailbox(for: "main-parent-ar2").isEmpty)

        let cancelStop = HookInput(event: .stop, conversationId: "fork-top-ar2", transcriptPath: transcriptURL.path, cwd: wt.path, terminationReason: "USER_CANCELED")
        #expect(HookHandlers.handle(cancelStop, now: t0, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, endpointConfig: endpoint, extraSessions: { [] }) == "{}")
        #expect(runner.pipeStore.loadMailbox(for: "main-parent-ar2").isEmpty)

        // 1b. 存活外部 workerPid (kill(pid,0)==0 && state.isActive) 时：全场景保底写死不跳过，自动附阶段完成回执前缀且 isTerminalReport == false
        _ = try store.update(jobId: "mf-ar2-01") {
            $0.state = .fixing
            $0.workerPid = ProcessInfo.processInfo.processIdentifier
        }
        let topStop = HookInput(event: .stop, conversationId: "fork-top-ar2", transcriptPath: transcriptURL.path, cwd: wt.path, terminationReason: "NO_TOOL_CALL")
        #expect(HookHandlers.handle(topStop, now: t0, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, endpointConfig: endpoint, extraSessions: { [] }) == "{}")

        let mboxAfterStage = runner.pipeStore.loadMailbox(for: "main-parent-ar2")
        #expect(mboxAfterStage.count == 1)
        #expect(mboxAfterStage[0].kind == .sync && mboxAfterStage[0].delivery == .direct)
        #expect(mboxAfterStage[0].isTerminalReport == false)
        #expect(mboxAfterStage[0].replyTo == mainSend.msgId)
        #expect(mboxAfterStage[0].deliveredViaLS && mboxAfterStage[0].deliveredViaHookAt == nil)
        #expect(mboxAfterStage[0].content.hasPrefix("[阶段完成回执：Fork 本轮实现与自测已完成，正由外部编排器执行自动复审]"))
        #expect(mboxAfterStage[0].content.contains("最大 Swift 文件 292 行"))
        #expect(!mboxAfterStage[0].content.contains("无需沉淀"))
        let updatedAfterStage = try #require(store.get(jobId: "mf-ar2-01"))
        #expect(updatedAfterStage.lastAutoReplySignature?.hasPrefix("auto:") == true)
        #expect(updatedAfterStage.fixSummary.contains("最大 Swift 文件 292 行"))

        // 2. 即使随后外部 workerPid 退出且状态转为 .failed，同一轮二次重复触发 Stop Hook 仍严格幂等不重复双发
        _ = try store.update(jobId: "mf-ar2-01") {
            $0.state = .failed
            $0.workerPid = nil
        }
        #expect(HookHandlers.handle(topStop, now: t0.addingTimeInterval(2), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, endpointConfig: endpoint, extraSessions: { [] }) == "{}")
        #expect(runner.pipeStore.loadMailbox(for: "main-parent-ar2").count == 1)

        // 3. 主→Fork 发送第 2 轮指令重置 lastAutoReplySignature = nil；Fork 本轮手动调用 mesh_send_peer 后进入 Stop 严格不双发
        let mainSendR2 = try runner.sendPeerMessage(
            targetId: "mf-ar2-01",
            message: "第 2 轮：请手动通过 mesh_send_peer 回复",
            callerCid: "main-parent-ar2",
            callerRole: "main",
            kind: .directive
        )
        #expect(store.get(jobId: "mf-ar2-01")?.lastAutoReplySignature == nil)
        // 先消费掉 Fork 自身信箱里的入站消息模拟已开始执行本轮（避免 Fork Stop 因自身未读消息返回 continue）
        _ = runner.pipeStore.consumePendingForHook(toCid: "fork-top-ar2", includeWhenIdle: true, now: t0.addingTimeInterval(10))

        _ = try runner.sendPeerMessage(
            targetId: "parent",
            message: "第 2 轮已由 Fork 手动调用 mesh_send_peer 汇报",
            callerCid: "fork-top-ar2",
            callerRole: "fork",
            callerJobId: "mf-ar2-01",
            kind: .sync
        )
        #expect(runner.pipeStore.loadMailbox(for: "main-parent-ar2").count == 2)

        try writeTranscript([
            ["type": "SYSTEM_MESSAGE", "content": "[⚡ MESH-DIRECT-PIPE msgId=\(mainSendR2.msgId) from=main:mf-ar2-01 kind=directive]\n第 2 轮"],
            ["type": "AGENT_RESPONSE", "content": "第 2 轮收尾总结文本"]
        ])
        #expect(HookHandlers.handle(topStop, now: t0.addingTimeInterval(11), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, endpointConfig: endpoint, extraSessions: { [] }) == "{}")
        #expect(runner.pipeStore.loadMailbox(for: "main-parent-ar2").count == 2)

        // 4. 主→Fork 发送第 3 轮指令，Fork 未手调 mesh_send_peer -> 再次自动主动回复主会话
        let mainSendR3 = try runner.sendPeerMessage(
            targetId: "mf-ar2-01",
            message: "第 3 轮：直接回答无需手调工具",
            callerCid: "main-parent-ar2",
            callerRole: "main",
            kind: .directive
        )
        _ = runner.pipeStore.consumePendingForHook(toCid: "fork-top-ar2", includeWhenIdle: true, now: t0.addingTimeInterval(20))
        try writeTranscript([
            ["type": "SYSTEM_MESSAGE", "content": "[⚡ MESH-DIRECT-PIPE msgId=\(mainSendR3.msgId) from=main:mf-ar2-01 kind=directive]\n第 3 轮"],
            ["type": "AGENT_RESPONSE", "content": "Extension Token Usage Tracking Accuracy 修复已完成并通过 6/6 单测。\n本次属一次性任务，无需沉淀。"]
        ])
        #expect(HookHandlers.handle(topStop, now: t0.addingTimeInterval(21), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, endpointConfig: endpoint, extraSessions: { [] }) == "{}")
        let mboxAfterR3 = runner.pipeStore.loadMailbox(for: "main-parent-ar2")
        #expect(mboxAfterR3.count == 3)
        #expect(mboxAfterR3.last?.replyTo == mainSendR3.msgId)
        #expect(mboxAfterR3.last?.isTerminalReport == false)
        #expect(mboxAfterR3.last?.content == "Extension Token Usage Tracking Accuracy 修复已完成并通过 6/6 单测。")

        // 5. 验证出厂 Prompt、重试模板与主→Fork 实时管道尾注写死强制主动回复 SOP
        let spawnPrompt = SpawnTemplate.buildForkFixPrompt(job: job, parentDigest: nil)
        #expect(spawnPrompt.contains("mesh_send_peer(targetId: \"parent\", jobId: \"mf-ar2-01\", kind: \"sync\", delivery: \"direct\""))
        let retryPrompt = SpawnTemplate.buildRetryPrompt(round: 2, blockingItems: [], reviewSummary: "待修", clusterMode: .single, jobId: "mf-ar2-01")
        #expect(retryPrompt.contains("mesh_send_peer(targetId: \"parent\", jobId: \"mf-ar2-01\", kind: \"sync\", delivery: \"direct\""))
        let formattedInbound = DirectPipeStore.formatHookInjection([
            DirectPipeMessage(msgId: "mp-dir-check", jobId: "mf-ar2-01", fromCid: "main-parent-ar2", toCid: "fork-top-ar2", fromRole: "main", kind: .directive, content: "执行核查")
        ])
        #expect(formattedInbound.contains("【固定流程】本轮执行完毕结束前，必须调用 mesh_send_peer(targetId: \"parent\", jobId: \"mf-ar2-01\", kind: \"sync\", delivery: \"direct\", replyTo: \"mp-dir-check\""))

        // 6. 验证中途 question 经本地管道获 answer（未写入 transcript）后，本轮最终完成 Stop 仍能正常自动回传（F3 回归）
        let qOut = try runner.sendPeerMessage(
            targetId: "parent",
            message: "中途请示：返回码用什么？",
            callerCid: "fork-top-ar2",
            callerRole: "fork",
            callerJobId: "mf-ar2-01",
            kind: .question
        )
        _ = try runner.sendPeerMessage(
            targetId: "mf-ar2-01",
            message: "返回 200",
            callerCid: "main-parent-ar2",
            callerRole: "main",
            kind: .answer,
            replyTo: qOut.msgId
        )
        _ = runner.pipeStore.findAndConsumeReply(toCid: "fork-top-ar2", replyToMsgId: qOut.msgId, now: Date())
        try writeTranscript([
            ["type": "USER_INPUT", "content": "第 4 轮初始目标（中途同步问答未落入 transcript）"],
            ["type": "AGENT_RESPONSE", "content": "已按 200 返回码完成全部实现与自测。"]
        ])
        #expect(HookHandlers.handle(topStop, now: Date().addingTimeInterval(2), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, endpointConfig: endpoint, extraSessions: { [] }) == "{}")
        #expect(runner.pipeStore.loadMailbox(for: "main-parent-ar2").last?.content == "已按 200 返回码完成全部实现与自测。")
    }

    @Test func ar3WorkingMainSessionZeroDuplicateWhenInTranscriptAnd3sFallbackOnPreInvocationAndStop() throws {
        let root = try TestSandbox.makeTempDir(prefix: "ar3-working-main-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let rosterURL = root.appendingPathComponent("roster.json")
        let pipesDir = root.appendingPathComponent("pipes", isDirectory: true)
        let logURL = root.appendingPathComponent("errors.log")
        let mainTranscriptURL = root.appendingPathComponent("main-transcript.jsonl")
        let pipeStore = DirectPipeStore(directoryURL: pipesDir)

        let t0 = Date(timeIntervalSince1970: 1_796_100_000)

        // (A) LS 已返回 200 (deliveredViaLS=true, deliveredViaHookAt=nil)：< 3.0s 时不抢跑注入，落入 transcript 后永久标记零双投
        let msgDelivered = DirectPipeMessage(
            msgId: "mp-ar3-ok",
            jobId: "mf-ar3",
            fromCid: "fork-ar3",
            toCid: "main-working-cid",
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            content: "LS 已正常送达的消息",
            createdAt: t0,
            deliveredViaLS: true,
            deliveredViaHookAt: nil
        )
        _ = try pipeStore.enqueue(msgDelivered)
        try "{\"type\":\"USER_INPUT\",\"content\":\"主会话正在执行其他工作\"}\n"
            .write(to: mainTranscriptURL, atomically: true, encoding: .utf8)

        let mainPre = HookInput(
            event: .preInvocation,
            conversationId: "main-working-cid",
            transcriptPath: mainTranscriptURL.path,
            cwd: root.path,
            lastUserInput: "主会话工作中"
        )
        // t0 + 1.2s (< 3.0s)：跳过不双投，且 deliveredViaHookAt 仍保持 nil 等待验证
        #expect(HookHandlers.handle(mainPre, now: t0.addingTimeInterval(1.2), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] }) == "{}")
        #expect(pipeStore.loadMailbox(for: "main-working-cid").first(where: { $0.msgId == "mp-ar3-ok" })?.deliveredViaHookAt == nil)

        // 模拟 LS 已将消息写入主会话 transcript，t0 + 5.0s (>= 3.0s) 进入下一步 PreInvocation -> 标记 deliveredViaHookAt 且零双投
        try "{\"type\":\"SYSTEM_MESSAGE\",\"content\":\"[⚡ MESH-DIRECT-PIPE msgId=mp-ar3-ok from=fork:mf-ar3 kind=sync] LS 已正常送达的消息\"}\n"
            .write(to: mainTranscriptURL, atomically: true, encoding: .utf8)
        #expect(HookHandlers.handle(mainPre, now: t0.addingTimeInterval(5.0), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] }) == "{}")
        #expect(pipeStore.loadMailbox(for: "main-working-cid").first(where: { $0.msgId == "mp-ar3-ok" })?.deliveredViaHookAt != nil)

        // (B) 工作态主会话下 LS 吞信/延迟：>= 3.0s 仍未出现在 transcript，下一步 PreInvocation 自动补投兜底
        let msgPreFallback = DirectPipeMessage(
            msgId: "mp-ar3-pre-fb",
            jobId: "mf-ar3",
            fromCid: "fork-ar3",
            toCid: "main-working-cid",
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            content: "PreInvocation 3秒兜底补投消息",
            createdAt: t0.addingTimeInterval(10),
            deliveredViaLS: true,
            deliveredViaHookAt: nil
        )
        _ = try pipeStore.enqueue(msgPreFallback)
        #expect(HookHandlers.handle(mainPre, now: t0.addingTimeInterval(11.5), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] }) == "{}")
        let preFallbackOut = HookHandlers.handle(mainPre, now: t0.addingTimeInterval(13.1), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] })
        #expect(preFallbackOut.contains("injectSteps") && preFallbackOut.contains("mp-ar3-pre-fb") && preFallbackOut.contains("PreInvocation 3秒兜底补投消息"))
        #expect(HookHandlers.handle(mainPre, now: t0.addingTimeInterval(14.0), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] }) == "{}")

        // (C) 工作态主会话即将结束回合进入 Stop Hook：
        //     1) 即使 age < 3.0s（如仅 1.0s）且 LS 吞信未写入 transcript，Stop 短暂复检窗口届满后立即返回 decision:"continue" 唤醒主会话（消除 <3s 停机漏收盲区 F2）；
        //     2) 若复检窗口内 LS 写入了 transcript，则零双投返回 "{}"。
        let msgStopLateLS = DirectPipeMessage(
            msgId: "mp-ar3-stop-latels",
            jobId: "mf-ar3",
            fromCid: "fork-ar3",
            toCid: "main-working-cid",
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            content: "Stop 窗口内延迟落入轨迹消息",
            createdAt: t0.addingTimeInterval(20),
            deliveredViaLS: true,
            deliveredViaHookAt: nil
        )
        _ = try pipeStore.enqueue(msgStopLateLS)
        Thread.detachNewThread {
            usleep(120_000)
            let appended = "{\"type\":\"SYSTEM_MESSAGE\",\"content\":\"[⚡ MESH-DIRECT-PIPE msgId=mp-ar3-stop-latels] ok\"}\n"
            if let existing = try? String(contentsOf: mainTranscriptURL, encoding: .utf8) {
                try? (existing + appended).write(to: mainTranscriptURL, atomically: true, encoding: .utf8)
            }
        }
        let mainStop = HookInput(
            event: .stop,
            conversationId: "main-working-cid",
            transcriptPath: mainTranscriptURL.path,
            cwd: root.path,
            terminationReason: "NO_TOOL_CALL"
        )
        #expect(HookHandlers.handle(mainStop, now: t0.addingTimeInterval(20.5), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] }) == "{}")
        #expect(pipeStore.loadMailbox(for: "main-working-cid").first(where: { $0.msgId == "mp-ar3-stop-latels" })?.deliveredViaHookAt != nil)

        let msgStopFallback = DirectPipeMessage(
            msgId: "mp-ar3-stop-fb",
            jobId: "mf-ar3",
            fromCid: "fork-ar3",
            toCid: "main-working-cid",
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            content: "Stop Hook 窗口内防休眠兜底唤醒消息",
            createdAt: t0.addingTimeInterval(22.2),
            deliveredViaLS: true,
            deliveredViaHookAt: nil
        )
        _ = try pipeStore.enqueue(msgStopFallback)
        let stopFallbackOut = HookHandlers.handle(mainStop, now: t0.addingTimeInterval(24.0), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] })
        #expect(stopFallbackOut.contains("\"decision\":\"continue\"") && stopFallbackOut.contains("mp-ar3-stop-fb") && stopFallbackOut.contains("Stop Hook 窗口内防休眠兜底唤醒消息"))
        #expect(HookHandlers.handle(mainStop, now: t0.addingTimeInterval(24.5), environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, pipesDirURL: pipesDir, logURL: logURL, extraSessions: { [] }) == "{}")

        // (D) 守护 Sources/SessionMeshCore/*.swift 全部严格 < 300 行红线
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let coreDir = repoRoot.appendingPathComponent("Sources/SessionMeshCore", isDirectory: true)
        let swiftFiles = try FileManager.default.contentsOfDirectory(at: coreDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!swiftFiles.isEmpty)
        for fileURL in swiftFiles {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let lineCount = content.components(separatedBy: "\n").count - (content.hasSuffix("\n") ? 1 : 0)
            #expect(lineCount < 300, "源文件 \(fileURL.lastPathComponent) 行数为 \(lineCount)，超出 < 300 行红线")
        }

        // (E) 守护 PluginAssets 与 rules/AGENTS.md、skills/session-mesh/SKILL.md 三处逐字节同步
        let repoRules = try String(contentsOf: repoRoot.appendingPathComponent("rules/AGENTS.md"), encoding: .utf8)
        let repoSkill = try String(contentsOf: repoRoot.appendingPathComponent("skills/session-mesh/SKILL.md"), encoding: .utf8)
        #expect(repoRules == PluginAssets.rulesAgentsMarkdown)
        #expect(repoSkill == PluginAssets.skillMarkdown)
    }
}
