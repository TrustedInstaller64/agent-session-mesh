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

        let runner = ForkFixRunner(
            store: store,
            worktreesRoot: root.appendingPathComponent("wt-root"),
            agyExecutable: "/bin/echo",
            endpointProvider: { nil }
        )
        let pipeStore = runner.pipeStore
        DispatchQueue.global().async {
            for _ in 0..<250 {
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
            waitReplySeconds: 10
        )
        #expect(Date().timeIntervalSince(start) < 10.0)
        #expect(qaOutcome.replyMessage?.content == "统一返回 409 Conflict")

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

        let subWriteMainRaw = """
        {"hookEventName":"PreToolUse","conversationId":"worker-sub-01","parentConversationId":"fork-parent-cid","cwd":"\(mainRepo.path)","toolCall":{"name":"edit_file","args":{"Path":"\(mainRepo.appendingPathComponent("main.swift").path)"}}}
        """
        let subWriteMain = try #require(HookInput(data: Data(subWriteMainRaw.utf8)))
        let denyRes = HookHandlers.handleGuard(subWriteMain, environment: [:], forkJobsURL: jobsURL)
        #expect(denyRes.contains("\"decision\":\"deny\""))
        #expect(denyRes.contains(worktree.path))
        #expect(store.get(jobId: "mf-clust1")?.descendantConversationIds?.contains("worker-sub-01") == true)

        let subWriteWtRaw = """
        {"hookEventName":"PreToolUse","conversationId":"worker-sub-01","cwd":"\(mainRepo.path)","toolCall":{"name":"edit_file","args":{"Path":"\(worktree.appendingPathComponent("main.swift").path)"}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(subWriteWtRaw.utf8))), environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        let verifierRaw = """
        {"hookEventName":"PreToolUse","conversationId":"fork-parent-cid","cwd":"\(mainRepo.path)","toolCall":{"name":"invoke_subagent","args":{"TypeName":"claude-verifier"}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(verifierRaw.utf8))), environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")
    }
}
