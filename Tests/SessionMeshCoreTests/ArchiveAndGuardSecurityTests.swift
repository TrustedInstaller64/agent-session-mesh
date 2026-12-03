import Foundation
import Testing
@testable import SessionMeshCore

struct ArchiveAndGuardSecurityTests {
    @Test func spoofedJobIdBlockedInGuardMCPAndMessagingAndCLISendForwardsJobId() throws {
        let root = try TestSandbox.makeTempDir(prefix: "f4-f5-spoof-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let rosterURL = root.appendingPathComponent("state/roster.json")
        let store = ForkJobStore(fileURL: jobsURL)

        var jobA = ForkJobRecord(jobId: "mf-fork-aaa", parentConversationId: "parent-a", projectRoot: repo.path, workspacePath: repo.path, title: "A", goal: "A")
        jobA.forkConversationId = "cid-fork-a"
        jobA.state = .fixing
        _ = try store.upsert(jobA)

        var jobVictim = ForkJobRecord(jobId: "mf-victim-bbb", parentConversationId: "parent-b", projectRoot: repo.path, workspacePath: repo.path, title: "B", goal: "B")
        jobVictim.forkConversationId = "cid-fork-b"
        jobVictim.state = .readyToMerge // 非活跃但非终态
        _ = try store.upsert(jobVictim)

        // 1. PreToolUse：Fork A 伪造 jobId=mf-victim-bbb 被拒，传自身 jobId=mf-fork-aaa 放行；Fork 调 mesh_archive_fork 被拒
        let spoofGuardRaw = """
        {"hookEventName":"PreToolUse","conversationId":"cid-fork-a","cwd":"\(repo.path)","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"mesh_send_peer","Arguments":{"targetId":"parent","jobId":"mf-victim-bbb","message":"spoof"}}}}
        """
        let spoofIn = try #require(HookInput(data: Data(spoofGuardRaw.utf8)))
        #expect(spoofIn.toolCall?.peerJobId == "mf-victim-bbb")
        #expect(HookHandlers.handleGuard(spoofIn, environment: [:], forkJobsURL: jobsURL).contains("\"decision\":\"deny\""))

        let validGuardRaw = """
        {"hookEventName":"PreToolUse","conversationId":"cid-fork-a","cwd":"\(repo.path)","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"mesh_send_peer","Arguments":{"targetId":"parent","jobId":"mf-fork-aaa","message":"legit"}}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(validGuardRaw.utf8))), environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        let archiveGuardRaw = """
        {"hookEventName":"PreToolUse","conversationId":"cid-fork-a","cwd":"\(repo.path)","toolCall":{"name":"mcp_agy-session-mesh_mesh_mesh_archive_fork","args":{"jobId":"mf-victim-bbb"}}}
        """
        #expect(HookHandlers.handleGuard(try #require(HookInput(data: Data(archiveGuardRaw.utf8))), environment: [:], forkJobsURL: jobsURL).contains("\"decision\":\"deny\""))

        let runner = ForkFixRunner(store: store, worktreesRoot: root.appendingPathComponent("wts"), agyExecutable: "/bin/echo", endpointProvider: { nil })

        // 2. MCPTools：AGY_SESSION_MESH_JOB_ID 受信任优先，传入冲突 jobId 直接报错拒绝
        let envBoundServer = MCPServer(
            binaryPath: "/bin/echo",
            runner: runner,
            rosterURL: rosterURL,
            environment: ["AGY_SESSION_MESH_ROLE": "fork", "AGY_SESSION_MESH_JOB_ID": "mf-fork-aaa"],
            brainRoots: []
        )
        let conflictResp = envBoundServer.handleMessage([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "mesh_send_peer", "arguments": ["targetId": "parent", "jobId": "mf-victim-bbb", "message": "hijack"]]
        ])
        #expect(((conflictResp?["result"] as? [String: Any])?["isError"] as? Bool) == true)
        #expect(runner.pipeStore.loadMailbox(for: "parent-b").isEmpty)

        // 3. sendPeerMessage：拒绝非 fork role 传 parent、拒绝未登记 callerCid 盲落入兜底、拒绝多非终态任务（fixing + readyToMerge）盲路由
        #expect(throws: Error.self) {
            _ = try runner.sendPeerMessage(targetId: "parent", message: "m", callerRole: "main")
        }
        #expect(throws: Error.self) {
            _ = try runner.sendPeerMessage(targetId: "parent", message: "m", callerCid: "unregistered-main-cid")
        }
        #expect(throws: Error.self) {
            _ = try runner.sendPeerMessage(targetId: "parent", message: "m", callerCid: "cid-fork-a", callerJobId: "mf-victim-bbb")
        }
        #expect(throws: Error.self) {
            // jobA(fixing) + jobVictim(readyToMerge) 共 2 个非终态任务，绝不可仅按 isActive 盲路由到 jobA
            _ = try runner.sendPeerMessage(targetId: "parent", message: "blind")
        }

        // 4. F5：CLI send --target-id parent --job-id <id> 透传至 callerJobId 精确送达
        let cliCode = SessionMeshCLI.run(
            arguments: ["send", "--target-id", "parent", "--job-id", "mf-victim-bbb", "--kind", "sync", "--message", "cli-direct-ok"],
            environment: [:],
            runner: runner
        )
        #expect(cliCode == 0)
        #expect(runner.pipeStore.loadMailbox(for: "parent-b").contains(where: { $0.content == "cli-direct-ok" }))
    }

    @Test func archiveSingleBatchMergeCancelMCPAndCLIEndToEnd() throws {
        let root = try TestSandbox.makeTempDir(prefix: "f6-archive-e2e")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let rosterURL = root.appendingPathComponent("state/roster.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let store = ForkJobStore(fileURL: jobsURL)

        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true))
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok")
        let runner = ForkFixRunner(store: store, worktreesRoot: wtRoot, agyExecutable: "/bin/echo", endpointProvider: { endpoint })

        func readArchivedIds() throws -> [String] {
            guard FileManager.default.fileExists(atPath: ls.stateURL.path) else { return [] }
            let data = try Data(contentsOf: ls.stateURL)
            let obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (obj["archived_ids"] as? [String]) ?? []
        }

        // 1. 活跃态任务在 !force 时拒绝归档；readyToMerge 在 !force 拒绝、force: true 放行并连带归档子会话且二次调用幂等
        var active = ForkJobRecord(jobId: "mf-act", projectRoot: repo.path, workspacePath: repo.path, title: "act", goal: "g", executionMode: "gui")
        active.forkConversationId = "cid-act"
        active.state = .fixing
        _ = try store.upsert(active)
        #expect(throws: Error.self) { _ = try runner.archiveForkConversation(jobId: "mf-act", force: false) }

        var ready = ForkJobRecord(jobId: "mf-rdy", projectRoot: repo.path, workspacePath: repo.path, title: "rdy", goal: "g", executionMode: "gui")
        ready.forkConversationId = "cid-rdy"
        ready.descendantConversationIds = ["cid-rdy-sub1", "cid-rdy-sub2"]
        ready.state = .readyToMerge
        _ = try store.upsert(ready)
        #expect(throws: Error.self) { _ = try runner.archiveForkConversation(jobId: "mf-rdy", force: false) }

        let forced = try runner.archiveForkConversation(jobId: "cid-rdy", force: true) // 同时验证按 forkConversationId 查找
        #expect(forced.conversationArchived == true)
        #expect(forced.conversationArchivedAt != nil)
        let archivedAfterForce = try readArchivedIds()
        #expect(archivedAfterForce.contains("cid-rdy"))
        #expect(archivedAfterForce.contains("cid-rdy-sub1"))
        #expect(archivedAfterForce.contains("cid-rdy-sub2"))

        let countBeforeIdem = archivedAfterForce.count
        let idempotent = try runner.archiveForkConversation(jobId: "mf-rdy", force: true)
        #expect(idempotent.conversationArchivedAt == forced.conversationArchivedAt)
        #expect((try readArchivedIds()).count == countBeforeIdem)

        // 2. MCP mesh_merge_fork(archiveConversation: true) 对显式 GUI Fork 执行合入并同步归档
        let prep = try WorktreeManager.prepareWorktree(jobId: "mf-guimerge", workspacePath: repo.path, worktreesRoot: wtRoot)
        try "line1\nbuggy_value = 808\nline3\n".write(
            to: URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("app.txt"),
            atomically: true,
            encoding: .utf8
        )
        _ = try WorktreeManager.commitChangesIfNeeded(in: prep.worktreePath, baselineCommit: prep.baselineCommit, jobId: "mf-guimerge")
        var guiMergeJob = ForkJobRecord(jobId: "mf-guimerge", projectRoot: repo.path, workspacePath: repo.path, title: "gm", goal: "g", executionMode: "gui")
        guiMergeJob.forkConversationId = "cid-gui-merge"
        guiMergeJob.worktreePath = prep.worktreePath
        guiMergeJob.branchName = prep.branchName
        guiMergeJob.baseCommit = prep.baseCommit
        guiMergeJob.baseBranch = prep.baseBranch
        guiMergeJob.baselineCommit = prep.baselineCommit
        guiMergeJob.state = .readyToMerge
        _ = try store.upsert(guiMergeJob)

        let mainServer = MCPServer(binaryPath: "/bin/echo", runner: runner, rosterURL: rosterURL, environment: [:], brainRoots: [])
        let mergeResp = mainServer.handleMessage([
            "jsonrpc": "2.0", "id": 20, "method": "tools/call",
            "params": ["name": "mesh_merge_fork", "arguments": ["jobId": "mf-guimerge", "strategy": "merge", "archiveConversation": true]]
        ])
        #expect(((mergeResp?["result"] as? [String: Any])?["isError"] as? Bool) != true)
        #expect(store.get(jobId: "mf-guimerge")?.conversationArchived == true)
        #expect((try readArchivedIds()).contains("cid-gui-merge"))

        // 3. CLI cancel --archive 归档显式 GUI 任务，MCP mesh_archive_fork(allCompleted: true) 批量归档剩余已结案任务且拦截 Fork 越权
        var toCancel = ForkJobRecord(jobId: "mf-cancel-arc", projectRoot: repo.path, workspacePath: repo.path, title: "c", goal: "g", executionMode: "gui")
        toCancel.forkConversationId = "cid-cancel-gui"
        toCancel.state = .fixing
        _ = try store.upsert(toCancel)
        #expect(SessionMeshCLI.run(arguments: ["cancel", "--job-id", "mf-cancel-arc", "--archive"], runner: runner) == 0)
        #expect(store.get(jobId: "mf-cancel-arc")?.conversationArchived == true)
        #expect((try readArchivedIds()).contains("cid-cancel-gui"))

        var done1 = ForkJobRecord(jobId: "mf-done1", projectRoot: repo.path, workspacePath: repo.path, title: "d1", goal: "g", executionMode: "gui")
        done1.forkConversationId = "cid-done-1"
        done1.state = .merged
        _ = try store.upsert(done1)

        var done2 = ForkJobRecord(jobId: "mf-done2", projectRoot: repo.path, workspacePath: repo.path, title: "d2", goal: "g", executionMode: "gui")
        done2.forkConversationId = "cid-done-2"
        done2.state = .failed
        _ = try store.upsert(done2)

        // Fork 角色调用 mesh_archive_fork 及 CLI archive 均被拒绝
        let forkServer = MCPServer(binaryPath: "/bin/echo", runner: runner, rosterURL: rosterURL, environment: ["AGY_SESSION_MESH_ROLE": "fork"], brainRoots: [])
        let forkDeny = forkServer.handleMessage([
            "jsonrpc": "2.0", "id": 21, "method": "tools/call",
            "params": ["name": "mesh_archive_fork", "arguments": ["jobId": "mf-done1"]]
        ])
        #expect(((forkDeny?["result"] as? [String: Any])?["isError"] as? Bool) == true)
        #expect(SessionMeshCLI.run(arguments: ["archive", "--job-id", "mf-done1"], environment: ["AGY_SESSION_MESH_ROLE": "fork"], runner: runner) == 1)

        // 主会话通过 CLI 单条归档 mf-done1，再通过 MCP allCompleted 批量归档剩余已完成项（自动跳过已归档，忽略活跃 mf-act）
        #expect(SessionMeshCLI.run(arguments: ["archive", "--job-id", "mf-done1"], environment: [:], runner: runner) == 0)
        #expect(store.get(jobId: "mf-done1")?.conversationArchived == true)

        let batchResp = mainServer.handleMessage([
            "jsonrpc": "2.0", "id": 22, "method": "tools/call",
            "params": ["name": "mesh_archive_fork", "arguments": ["allCompleted": true, "workspacePath": repo.path]]
        ])
        let batchText = (((batchResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let batchDecoded = try MeshJSON.makeDecoder().decode(ArchiveForkBatchOutcome.self, from: Data(batchText.utf8))
        #expect(batchDecoded.archivedCount == 1)
        #expect(batchDecoded.archivedJobIds == ["mf-done2"])
        #expect(batchDecoded.skippedAlreadyArchivedCount >= 3)
        #expect(store.get(jobId: "mf-act")?.conversationArchived != true)

        // mesh_list_peers 返回 forkConversationId 与 conversationArchived 字段
        let listResp = mainServer.handleMessage([
            "jsonrpc": "2.0", "id": 23, "method": "tools/call",
            "params": ["name": "mesh_list_peers", "arguments": ["workspacePath": repo.path]]
        ])
        let listText = (((listResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(listText.contains("\"forkConversationId\""))
        #expect(listText.contains("\"conversationArchived\" : true"))
    }
}
