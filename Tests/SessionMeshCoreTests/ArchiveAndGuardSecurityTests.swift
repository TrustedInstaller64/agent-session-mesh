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

    @Test func forkReplyRetainOrArchiveDecisionFlowLiveWorkerProtectionAndAssetSync() throws {
        // 1. DirectPipeStore.formatHookInjection：结案报告、普通 sync/answer 回复、阶段完成回执三分支
        let termMsg = DirectPipeMessage(
            msgId: "mp-term-1",
            jobId: "mf-dec-01",
            fromCid: "cid-fork-1",
            toCid: "cid-main-1",
            fromRole: "fork",
            kind: .sync,
            content: "【🌿 Fork 分支修复与 Pull Request 结果报告】\n已完成修复",
            isTerminalReport: true
        )
        let termFmt = DirectPipeStore.formatHookInjection([termMsg])
        #expect(termFmt.contains("Fork 结案结果报告已送达"))
        #expect(termFmt.contains("【固定决策流程】"))
        #expect(termFmt.contains("保留该 Fork") && termFmt.contains("归档该 Fork"))
        #expect(termFmt.contains("archiveConversation: true"))
        #expect(termFmt.contains("mesh_archive_fork(jobId: \"mf-dec-01\", force: true)"))

        let syncMsg = DirectPipeMessage(
            msgId: "mp-sync-1",
            jobId: "mf-dec-01",
            fromCid: "cid-fork-1",
            toCid: "cid-main-1",
            fromRole: "fork",
            kind: .sync,
            content: "已完成只读统计：ReviewWorkbench 共 34 个 Swift 文件。"
        )
        let ansMsg = DirectPipeMessage(
            msgId: "mp-ans-1",
            jobId: "mf-dec-01",
            fromCid: "cid-fork-1",
            toCid: "cid-main-1",
            fromRole: "fork",
            kind: .answer,
            replyTo: "mp-q-0",
            content: "run_tests.sh 总行数为 101 行。"
        )
        for fmt in [DirectPipeStore.formatHookInjection([syncMsg]), DirectPipeStore.formatHookInjection([ansMsg])] {
            #expect(!fmt.contains("Fork 结案结果报告已送达"))
            #expect(fmt.contains("[来自 Fork 实时回复（jobId=mf-dec-01）：【固定决策流程】主会话收到每次 Fork 回复后必须在当轮显式评估并决定"))
            #expect(fmt.contains("(1) 保留该 Fork") && fmt.contains("(2) 归档该 Fork"))
            #expect(fmt.contains("mesh_archive_fork(jobId: \"mf-dec-01\", force: true)"))
            #expect(fmt.contains("mesh_merge_fork(jobId: \"mf-dec-01\", strategy: \"merge\", archiveConversation: true)"))
        }

        let stageMsg = DirectPipeMessage(
            msgId: "mp-stg-1",
            jobId: "mf-dec-01",
            fromCid: "cid-fork-1",
            toCid: "cid-main-1",
            fromRole: "fork",
            kind: .sync,
            content: "  [阶段完成回执：Fork 本轮实现与自测已完成，正由外部编排器执行自动复审]\n单测全绿"
        )
        let stageFmt = DirectPipeStore.formatHookInjection([stageMsg])
        #expect(stageFmt == "[⚡ MESH-DIRECT-PIPE msgId=mp-stg-1 from=fork:mf-dec-01 kind=sync]\n[阶段完成回执：Fork 本轮实现与自测已完成，正由外部编排器执行自动复审]\n单测全绿\n[来自 Fork 阶段完成回执（jobId=mf-dec-01）：外部编排器正执行自动复审，当前暂保留该 Fork 等待终局报告；严禁设置定时器轮询]")
        #expect(!stageFmt.contains("Fork 结案结果报告已送达") && !stageFmt.contains("【固定决策流程】"))

        // 2. SpawnTemplate.buildParentReportMarkdown：中英文 × 4 种状态（merged / attention-failed / prCreated / readyToMerge）
        func makeReportJob(state: ForkJobState, lang: String) -> ForkJobRecord {
            var j = ForkJobRecord(jobId: "mf-rpt", projectRoot: "/tmp/p", workspacePath: "/tmp/p", title: "t", goal: "g", language: lang)
            j.state = state
            if state == .prCreated { j.prUrl = "https://example.com/pr/1" }
            return j
        }

        let zhMerged = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .merged, lang: "zh"))
        #expect(zhMerged.contains("已自动合入") && zhMerged.contains("请勿再次调用 `mesh_merge_fork`") && zhMerged.contains("必决保留或归档") && zhMerged.contains("mesh_archive_fork(jobId: \"mf-rpt\")"))

        let zhFailed = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .failed, lang: "zh"))
        #expect(zhFailed.contains("必决保留或归档") && zhFailed.contains("保留该 Fork") && zhFailed.contains("force: true") && zhFailed.contains("cancel --job-id mf-rpt --archive"))

        let zhPR = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .prCreated, lang: "zh"))
        #expect(zhPR.contains("必决保留或归档") && zhPR.contains("mesh_archive_fork(jobId: \"mf-rpt\")") && zhPR.contains("保留该 Fork"))

        let zhReady = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .readyToMerge, lang: "zh"))
        #expect(zhReady.contains("必决保留或归档") && zhReady.contains("mesh_merge_fork(jobId: \"mf-rpt\", strategy: \"merge\", archiveConversation: true)") && zhReady.contains("archiveConversation: false"))

        let enMerged = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .merged, lang: "en"))
        #expect(enMerged.contains("Retain/Archive Decision Required") && enMerged.contains("Do NOT call `mesh_merge_fork` again") && enMerged.contains("mesh_archive_fork(jobId: \"mf-rpt\")"))

        let enFailed = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .needsAttention, lang: "en"))
        #expect(enFailed.contains("Retain/Archive Decision Required") && enFailed.contains("**retain**") && enFailed.contains("**archive**") && enFailed.contains("force: true") && enFailed.contains("cancel --job-id mf-rpt --archive"))

        let enPR = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .prCreated, lang: "en"))
        #expect(enPR.contains("Retain/Archive Decision Required") && enPR.contains("**archive**") && enPR.contains("**retain**") && enPR.contains("mesh_archive_fork(jobId: \"mf-rpt\")"))

        let enReady = SpawnTemplate.buildParentReportMarkdown(job: makeReportJob(state: .readyToMerge, lang: "en"))
        #expect(enReady.contains("Retain/Archive Decision Required") && enReady.contains("mesh_merge_fork(jobId: \"mf-rpt\", strategy: \"merge\", archiveConversation: true)") && enReady.contains("archiveConversation: false"))

        // 3. Roster.policyLine 全局保留/归档必决策略
        #expect(Roster.policyLine.contains("; on every Fork reply, Main MUST explicitly decide in that turn whether to retain the Fork (pending follow-up/unmerged edits) or archive it via mesh_merge_fork(archiveConversation:true) / mesh_archive_fork"))

        // 4. ForkFixActions+Archive.swift 存活外部 worker 防护与 MCPToolSchemas 描述
        let root = try TestSandbox.makeTempDir(prefix: "f7-live-worker-archive-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let store = ForkJobStore(fileURL: root.appendingPathComponent("state/fork-jobs.json"))
        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true))
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok")
        let runner = ForkFixRunner(store: store, worktreesRoot: root.appendingPathComponent("wts"), agyExecutable: "/bin/echo", endpointProvider: { endpoint })

        var liveWorkerJob = ForkJobRecord(
            jobId: "mf-live-w",
            parentConversationId: "cid-main-live",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "lw",
            goal: "g",
            executionMode: "gui"
        )
        liveWorkerJob.forkConversationId = "cid-live-worker"
        liveWorkerJob.state = .fixing
        liveWorkerJob.workerPid = ProcessInfo.processInfo.processIdentifier
        liveWorkerJob.childPid = ProcessInfo.processInfo.processIdentifier
        _ = try store.upsert(liveWorkerJob)

        #expect(HookHandlers.hasLiveExternalWorker(job: liveWorkerJob) == true)

        // F2 回归：外部编排器存活期间 Fork 主动手调 mesh_send_peer(sync/answer) 自动标记阶段回执并在 Hook 侧输出暂保留等复审指引
        _ = try runner.sendPeerMessage(
            targetId: "parent",
            message: "已完成本轮实现与单测",
            callerCid: "cid-live-worker",
            callerRole: "fork",
            callerJobId: "mf-live-w",
            kind: .sync
        )
        let liveSyncStored = try #require(runner.pipeStore.loadMailbox(for: "cid-main-live").last)
        #expect(liveSyncStored.content.hasPrefix("[阶段完成回执："))
        #expect(DirectPipeStore.formatHookInjection([liveSyncStored]).contains("当前暂保留该 Fork 等待终局报告"))
        #expect(!DirectPipeStore.formatHookInjection([liveSyncStored]).contains("【固定决策流程】"))

        _ = try runner.sendPeerMessage(
            targetId: "parent",
            message: "确认接口签名一致",
            callerCid: "cid-live-worker",
            callerRole: "fork",
            callerJobId: "mf-live-w",
            kind: .answer,
            replyTo: "mp-q-live"
        )
        let liveAnsStored = try #require(runner.pipeStore.loadMailbox(for: "cid-main-live").last)
        let liveAnsHookFmt = DirectPipeStore.formatHookInjection([liveAnsStored], liveWorkerJobIds: ["mf-live-w"])
        #expect(liveAnsHookFmt.contains("当前暂保留该 Fork 等待终局报告") && !liveAnsHookFmt.contains("【固定决策流程】"))

        do {
            _ = try runner.archiveForkConversation(jobId: "mf-live-w", force: false)
            Issue.record("Expected !force on active job to throw")
        } catch {
            #expect(error.localizedDescription.contains("force: true"))
        }
        do {
            _ = try runner.archiveForkConversation(jobId: "mf-live-w", force: true)
            Issue.record("Expected force: true with live external workerPid to throw")
        } catch {
            #expect(error.localizedDescription.contains("存活的外部编排进程"))
        }

        let mainServer = MCPServer(binaryPath: "/bin/echo", runner: runner, rosterURL: root.appendingPathComponent("state/roster.json"), environment: [:], brainRoots: [])
        let blockedMCP = mainServer.handleMessage([
            "jsonrpc": "2.0", "id": 31, "method": "tools/call",
            "params": ["name": "mesh_archive_fork", "arguments": ["jobId": "mf-live-w", "force": true]]
        ])
        #expect(((blockedMCP?["result"] as? [String: Any])?["isError"] as? Bool) == true)
        #expect(store.get(jobId: "mf-live-w")?.conversationArchived != true)

        // F1 回归：当后台无存活外部编排进程（残留死 PID 的桌面端已完结分支）时，!force 仍拒绝，force: true 放行并收敛为 .canceled 且清空残留 PID
        _ = try store.update(jobId: "mf-live-w") {
            $0.workerPid = 999_999
            $0.childPid = 999_998
        }
        #expect(throws: Error.self) { _ = try runner.archiveForkConversation(jobId: "mf-live-w", force: false) }
        let archivedIdleGUI = try runner.archiveForkConversation(jobId: "mf-live-w", force: true)
        #expect(archivedIdleGUI.conversationArchived == true)
        #expect(archivedIdleGUI.state == .canceled)
        #expect(archivedIdleGUI.workerPid == nil && archivedIdleGUI.childPid == nil)

        // F1 回归：已归档的非终态任务（readyToMerge + force: true）不滞留 Roster.activeForks，也不干扰终态未归档续跑分支或后续新 Fork 的 parent 路由
        var archivedReady = ForkJobRecord(
            jobId: "mf-rdy-arc",
            parentConversationId: "cid-old-parent",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "old-rdy",
            goal: "g",
            executionMode: "gui"
        )
        archivedReady.forkConversationId = "cid-rdy-arc"
        archivedReady.state = .readyToMerge
        let sharedWt = root.appendingPathComponent("wts/shared-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedWt, withIntermediateDirectories: true)
        archivedReady.worktreePath = sharedWt.path
        _ = try store.upsert(archivedReady)
        _ = try runner.archiveForkConversation(jobId: "mf-rdy-arc", force: true)
        #expect(Roster.activeForks(from: store.loadAll(), projectRoot: repo.path).isEmpty)

        var failedCont = ForkJobRecord(
            jobId: "mf-failed-cont",
            parentConversationId: "cid-cont-parent",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "cont",
            goal: "g",
            executionMode: "gui"
        )
        failedCont.forkConversationId = "cid-failed-cont"
        failedCont.state = .failed
        failedCont.worktreePath = sharedWt.path
        _ = try store.upsert(failedCont)

        let contSend = try runner.sendPeerMessage(targetId: "parent", message: "终态未归档续跑汇报", kind: .sync)
        #expect(contSend.jobId == "mf-failed-cont" && contSend.toCid == "cid-cont-parent")

        let guardOwned = HookHandlers.resolveOwningForkJob(
            input: HookInput(event: .preToolUse, conversationId: "subagent-in-wt", cwd: sharedWt.path),
            environment: [:],
            forkJobsURL: root.appendingPathComponent("state/fork-jobs.json")
        )
        #expect(guardOwned?.jobId == "mf-failed-cont")

        var newActive = ForkJobRecord(
            jobId: "mf-new-act",
            parentConversationId: "cid-new-parent",
            projectRoot: repo.path,
            workspacePath: repo.path,
            title: "new",
            goal: "g",
            executionMode: "gui"
        )
        newActive.forkConversationId = "cid-new-act"
        newActive.state = .fixing
        _ = try store.upsert(newActive)
        #expect(Roster.activeForks(from: store.loadAll(), projectRoot: repo.path).map(\.jobId) == ["mf-new-act"])
        let newActSend = try runner.sendPeerMessage(targetId: "parent", message: "新活跃分支无 jobId 兜底汇报", kind: .sync)
        #expect(newActSend.jobId == "mf-new-act" && newActSend.toCid == "cid-new-parent")

        let mergeSchema = try #require(MCPToolSchemas.definitions.first(where: { ($0["name"] as? String) == "mesh_merge_fork" }))
        let archiveSchema = try #require(MCPToolSchemas.definitions.first(where: { ($0["name"] as? String) == "mesh_archive_fork" }))
        #expect(((mergeSchema["description"] as? String) ?? "").contains("archiveConversation: true"))
        #expect(((archiveSchema["description"] as? String) ?? "").contains("force: true"))

        // 5. PluginAssets.swift、rules/AGENTS.md、skills/session-mesh/SKILL.md 逐字节一致与 < 300 行红线
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let rulesText = try String(contentsOf: repoRoot.appendingPathComponent("rules/AGENTS.md"), encoding: .utf8)
        let skillText = try String(contentsOf: repoRoot.appendingPathComponent("skills/session-mesh/SKILL.md"), encoding: .utf8)
        #expect(rulesText.contains("主分支收到 Fork 回复后的保留/归档必决机制（写死全流程）"))
        #expect(skillText.contains("主分支收到 Fork 回复后的保留/归档必决机制（写死全流程）"))
        #expect(rulesText == PluginAssets.rulesAgentsMarkdown)
        #expect(skillText == PluginAssets.skillMarkdown)

        let coreDir = repoRoot.appendingPathComponent("Sources/SessionMeshCore", isDirectory: true)
        let swiftFiles = try FileManager.default.contentsOfDirectory(at: coreDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!swiftFiles.isEmpty)
        for fileURL in swiftFiles {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let lineCount = content.components(separatedBy: "\n").count - (content.hasSuffix("\n") ? 1 : 0)
            #expect(lineCount < 300, "源文件 \(fileURL.lastPathComponent) 行数为 \(lineCount)，超出 < 300 行红线")
        }
    }
}
