import Foundation
import Testing
@testable import SessionMeshCore

@Suite(.serialized)
struct ModelSpecAndThinkingLevelTests {
    @Test func mcpSchemaAndHandleForkFixEnforceRequiredModelAndThinkingLevel() throws {
        let root = try TestSandbox.makeTempDir(prefix: "mcp-model-req")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)

        let forkSchema = try #require(MCPToolSchemas.definitions.first(where: { ($0["name"] as? String) == "mesh_fork_fix" }))
        let inputSchema = try #require(forkSchema["inputSchema"] as? [String: Any])
        let required = try #require(inputSchema["required"] as? [String])
        #expect(required == ["workspacePath", "model", "thinkingLevel"])
        let props = try #require(inputSchema["properties"] as? [String: [String: Any]])
        let thinkingEnum = try #require(props["thinkingLevel"]?["enum"] as? [String])
        #expect(thinkingEnum == ["low", "medium", "high", "xhigh", "inherit"])

        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("state/jobs.json")),
            worktreesRoot: root.appendingPathComponent("wts"),
            agyExecutable: "/usr/bin/true",
            endpointProvider: { nil }
        )
        let server = MCPServer(
            binaryPath: "/usr/bin/true",
            runner: runner,
            rosterURL: root.appendingPathComponent("state/roster.json"),
            environment: [:],
            brainRoots: []
        )

        // 1. 漏传 model -> isError=true
        let missingModelResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "mesh_fork_fix",
                "arguments": ["workspacePath": repo.path, "goal": "test", "thinkingLevel": "high"]
            ]
        ])
        let res1 = try #require(missingModelResp?["result"] as? [String: Any])
        #expect((res1["isError"] as? Bool) == true)
        let txt1 = ((res1["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(txt1.contains("缺少必需参数 model"))

        // 2. 漏传 thinkingLevel -> isError=true
        let missingThinkingResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": [
                "name": "mesh_fork_fix",
                "arguments": ["workspacePath": repo.path, "goal": "test", "model": "gemini-4-carbon-high"]
            ]
        ])
        let res2 = try #require(missingThinkingResp?["result"] as? [String: Any])
        #expect((res2["isError"] as? Bool) == true)
        let txt2 = ((res2["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(txt2.contains("thinkingLevel"))

        // 3. 空白或非法枚举字符串同样拦截
        for badThinking in ["   ", "invalid-depth-xyz"] {
            let badResp = server.handleMessage([
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": [
                    "name": "mesh_fork_fix",
                    "arguments": ["workspacePath": repo.path, "model": "gemini-4-carbon-high", "thinkingLevel": badThinking]
                ]
            ])
            #expect(((badResp?["result"] as? [String: Any])?["isError"] as? Bool) == true)
        }
    }

    @Test func humanReadableAliasesShouhandSynthesisXHighClampingAndNonEmptyCreateConversationPayload() throws {
        // 1. 家族简写与人类可读名 + 思考深度精准合成为官方无空格模型 ID
        let carbonMed = ModelSpecResolver.resolve(rawModel: "Gemini Carbon", rawThinkingLevel: "medium")
        #expect(carbonMed.model == "gemini-4-carbon-medium")
        #expect(carbonMed.desktopModelId == "gemini-4-carbon-medium")
        #expect(carbonMed.thinkingLevel == "medium")
        #expect(carbonMed.modelLabel == "Gemini Carbon (Medium)")

        // Carbon 与 Claude 收到 xhigh / extra-high / max 自动收敛至 high
        let carbonXHigh = ModelSpecResolver.resolve(rawModel: "Gemini Carbon", rawThinkingLevel: "xhigh")
        #expect(carbonXHigh.model == "gemini-4-carbon-high")
        #expect(carbonXHigh.thinkingLevel == "high")
        #expect(carbonXHigh.modelLabel == "Gemini Carbon (High)")

        let opusExtraHigh = ModelSpecResolver.resolve(rawModel: "Claude Opus 5.5", rawThinkingLevel: "extra-high")
        #expect(opusExtraHigh.model == "claude-opus-5-5-high")
        #expect(opusExtraHigh.thinkingLevel == "high")
        #expect(opusExtraHigh.modelLabel == "Claude Opus 5.5 (High)")

        let sonnetMiddle = ModelSpecResolver.resolve(rawModel: "Claude Sonnet", rawThinkingLevel: "middle")
        #expect(sonnetMiddle.model == "claude-sonnet-5-5-medium")
        #expect(sonnetMiddle.thinkingLevel == "medium")

        // Neon / Helium / Hydrogen 支持 xhigh（注意 Helium 官方 ID 为 gemini-helium-*）
        let neonMax = ModelSpecResolver.resolve(rawModel: "Gemini Neon", rawThinkingLevel: "max")
        #expect(neonMax.model == "gemini-4-neon-xhigh")
        #expect(neonMax.thinkingLevel == "xhigh")

        let heliumXHigh = ModelSpecResolver.resolve(rawModel: "Gemini Helium", rawThinkingLevel: "xhigh")
        #expect(heliumXHigh.model == "gemini-helium-xhigh")
        #expect(heliumXHigh.modelLabel == "Gemini Helium (XHigh)")

        let hydrogenLow = ModelSpecResolver.resolve(rawModel: "Gemini Hydrogen (Low)", rawThinkingLevel: "inherit")
        #expect(hydrogenLow.model == "gemini-4-hydrogen-low")
        #expect(hydrogenLow.thinkingLevel == "low")

        // Orchestrator 别名与复合规格
        let orchNeon = ModelSpecResolver.resolve(rawModel: "Orchestrator (Neon)", rawThinkingLevel: "high")
        #expect(orchNeon.model == "gemini-pro-orchestrator-neon")
        #expect(orchNeon.desktopModelId == "gemini-pro-orchestrator-neon")
        #expect(!orchNeon.desktopModelId.contains(" "))

        let dualHuman = ModelSpecResolver.resolve(
            rawModel: "orchestrator:Gemini Carbon (High)+Gemini Neon (XHigh)",
            rawThinkingLevel: "inherit"
        )
        #expect(dualHuman.model == "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh")
        #expect(dualHuman.desktopModelId == "gemini-pro-orchestrator-neon")
        #expect(dualHuman.thinkingLevel == "high+xhigh")

        // 2. CreateConversation 请求体必须携带合成后的合法非空无空格 model
        let root = try TestSandbox.makeTempDir(prefix: "human-model-ls")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let mockReview = root.appendingPathComponent("mock-rev.py")
        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import json
        print(json.dumps({"event": "result", "result": {"response": json.dumps({"verdict": "APPROVE", "summary": "ok", "findings": []})}}))
        """, to: mockReview)

        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true))
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("state/jobs.json")),
            worktreesRoot: root.appendingPathComponent("wts"),
            agyExecutable: mockReview.path,
            endpointProvider: { endpoint },
            explicitPollInterval: 0.08,
            explicitIdleGraceSeconds: 0.2
        )

        let created = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            title: "人类可读模型合成测试",
            goal: "验证不透传空格",
            model: "Gemini Carbon",
            thinkingLevel: "medium"
        ))
        #expect(created.model == "gemini-4-carbon-medium")
        #expect(created.thinkingLevel == "medium")
        let finished = try #require(runner.executeJob(jobId: created.jobId))
        #expect(finished.state == .readyToMerge)

        let logged = MockConversationServer.readLoggedRequests(from: ls.logURL)
        let createBody = try #require(logged.first(where: { ($0["method"] as? String) == "CreateConversation" })?["body"] as? [String: Any])
        #expect(createBody["model"] as? String == "gemini-4-carbon-medium")
    }

    @Test func inheritExtractsParentSingleAndDualModelsFromTranscriptAndFallsBackToCarbonHighNeverHydrogen() throws {
        let root = try TestSandbox.makeTempDir(prefix: "inherit-transcript")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)

        func writeTranscript(cid: String, lines: [[String: Any]]) throws {
            let dir = brainRoot.appendingPathComponent("\(cid)/.system_generated/logs", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let text = try lines.map { obj -> String in
                let d = try JSONSerialization.data(withJSONObject: obj)
                return String(decoding: d, as: UTF8.self)
            }.joined(separator: "\n") + "\n"
            try text.write(to: dir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
        }

        // 1. 单模父会话继承（旧轮为 hydrogen，最新轮 USER_INPUT 后为 claude-opus-5-5-medium）
        try writeTranscript(cid: "parent-single-01", lines: [
            ["type": "USER_INPUT", "content": "old turn"],
            ["type": "PLANNER_RESPONSE", "model": "gemini-4-hydrogen-low", "content": "old"],
            ["type": "USER_INPUT", "content": "new turn"],
            ["type": "PLANNER_RESPONSE", "model": "claude-opus-5-5-medium", "content": "dispatching fork"]
        ])
        #expect(TranscriptDigest.extractLatestModelSpec(conversationId: "parent-single-01", brainRoots: [brainRoot]) == "claude-opus-5-5-medium")

        // 2. 双模 Orchestrator 父会话继承（同轮出现规划 gemini-4-carbon-high + 执行 gemini-4-neon-xhigh）
        try writeTranscript(cid: "parent-dual-02", lines: [
            ["type": "USER_INPUT", "content": "orchestrated turn"],
            ["type": "PLANNER_RESPONSE", "model": "gemini-4-carbon-high", "content": "planning"],
            ["type": "AGENT_RESPONSE", "model": "gemini-4-neon-xhigh", "content": "executing"]
        ])
        #expect(TranscriptDigest.extractLatestModelSpec(conversationId: "parent-dual-02", brainRoots: [brainRoot]) == "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh")

        // 3. 最新 USER_INPUT 后尚无模型响应 -> 回退尾部最近一条非空 model
        try writeTranscript(cid: "parent-pending-03", lines: [
            ["type": "USER_INPUT", "content": "turn 1"],
            ["type": "PLANNER_RESPONSE", "model": "gemini-helium-xhigh", "content": "done"],
            ["type": "USER_INPUT", "content": "turn 2 just arrived"]
        ])
        #expect(TranscriptDigest.extractLatestModelSpec(conversationId: "parent-pending-03", brainRoots: [brainRoot]) == "gemini-helium-xhigh")

        // 4. 真实通过 ForkFixRunner + Mock LS 验证单模继承、双模继承与无轨迹安全保底均传入非空合法 model，绝不落入默认 Hydrogen
        let mockReview = root.appendingPathComponent("mock-rev.py")
        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import json
        print(json.dumps({"event": "result", "result": {"response": json.dumps({"verdict": "APPROVE", "summary": "ok", "findings": []})}}))
        """, to: mockReview)
        let ls = try MockConversationServer.start(in: root.appendingPathComponent("ls", isDirectory: true))
        defer { AgyStreamParser.terminateProcessTree(rootPid: ls.process.processIdentifier) }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(ls.port)", csrfToken: "tok")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("state/jobs.json")),
            worktreesRoot: root.appendingPathComponent("wts"),
            agyExecutable: mockReview.path,
            endpointProvider: { endpoint },
            brainRoots: [brainRoot],
            explicitPollInterval: 0.08,
            explicitIdleGraceSeconds: 0.2
        )

        let jobSingle = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-single-01",
            goal: "inherit single",
            model: "inherit",
            thinkingLevel: "inherit"
        ))
        #expect(jobSingle.model == "claude-opus-5-5-medium")
        #expect(jobSingle.thinkingLevel == "medium")
        _ = try #require(runner.executeJob(jobId: jobSingle.jobId))

        let jobDual = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-dual-02",
            goal: "inherit dual",
            model: "inherit",
            thinkingLevel: "inherit"
        ))
        #expect(jobDual.model == "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh")
        #expect(jobDual.thinkingLevel == "high+xhigh")
        _ = try #require(runner.executeJob(jobId: jobDual.jobId))

        let jobFallback = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "non-existent-parent",
            goal: "fallback safe carbon",
            model: "inherit",
            thinkingLevel: "inherit"
        ))
        #expect(jobFallback.model == "gemini-4-carbon-high")
        #expect(jobFallback.thinkingLevel == "high")
        _ = try #require(runner.executeJob(jobId: jobFallback.jobId))

        let createModels = MockConversationServer.readLoggedRequests(from: ls.logURL)
            .filter { ($0["method"] as? String) == "CreateConversation" }
            .compactMap { ($0["body"] as? [String: Any])?["model"] as? String }
        #expect(createModels == ["claude-opus-5-5-medium", "gemini-pro-orchestrator-neon", "gemini-4-carbon-high"])
    }

    @Test func fullChainDisplaysModelAndThinkingLevelAcrossNoticePromptReportsPeersCLIAndAssets() throws {
        let root = try TestSandbox.makeTempDir(prefix: "full-chain-model-display")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/jobs.json")
        let rosterURL = root.appendingPathComponent("state/roster.json")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: root.appendingPathComponent("wts"),
            agyExecutable: "/usr/bin/true",
            endpointProvider: { nil }
        )
        let server = MCPServer(
            binaryPath: "/usr/bin/true",
            runner: runner,
            rosterURL: rosterURL,
            environment: [:],
            brainRoots: []
        )

        // 1. MCP 异步派发 orchestrationNotice 与入队进度包含 displayModelSummary
        let forkResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": [
                "name": "mesh_fork_fix",
                "arguments": [
                    "workspacePath": repo.path,
                    "goal": "全链路展示测试",
                    "model": "Gemini Neon",
                    "thinkingLevel": "xhigh",
                    "wait": false
                ]
            ]
        ])
        let forkText = (((forkResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let forkJSON = try #require(JSONSerialization.jsonObject(with: Data(forkText.utf8)) as? [String: Any])
        let job = try MeshJSON.makeDecoder().decode(ForkJobRecord.self, from: Data(forkText.utf8))
        #expect(job.model == "gemini-4-neon-xhigh")
        #expect(job.thinkingLevel == "xhigh")
        #expect(job.displayModelSummary.contains("Gemini Neon (XHigh)"))
        #expect(job.displayModelSummary.contains("gemini-4-neon-xhigh"))
        #expect(job.displayModelSummary.contains("thinking: xhigh"))
        let notice = (forkJSON["orchestrationNotice"] as? String) ?? ""
        #expect(notice.contains(job.displayModelSummary))
        #expect(job.progress.first?.contains(job.displayModelSummary) == true)

        // 2. SpawnTemplate 初始提示词与中英文结案报告头部均显式展示 displayModelSummary
        let prompt = SpawnTemplate.buildForkFixPrompt(job: job, parentDigest: nil)
        #expect(prompt.contains(job.displayModelSummary))

        var zhJob = job
        zhJob.state = .readyToMerge
        zhJob.language = "zh"
        let zhReport = SpawnTemplate.buildParentReportMarkdown(job: zhJob)
        #expect(zhReport.contains("- **模型与思考深度**：\(zhJob.displayModelSummary)"))

        var enJob = job
        enJob.state = .readyToMerge
        enJob.language = "en"
        let enReport = SpawnTemplate.buildParentReportMarkdown(job: enJob)
        #expect(enReport.contains("- **Model & Thinking Level**: \(enJob.displayModelSummary)"))

        // 3. mesh_list_peers 与 mesh_read_peer 均返回完整模型与思考深度
        let listResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 11, "method": "tools/call",
            "params": ["name": "mesh_list_peers", "arguments": ["workspacePath": repo.path]]
        ])
        let listText = (((listResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let listObj = try #require(JSONSerialization.jsonObject(with: Data(listText.utf8)) as? [String: Any])
        let forkItems = try #require(listObj["forkJobs"] as? [[String: Any]])
        let matched = try #require(forkItems.first(where: { ($0["jobId"] as? String) == job.jobId }))
        #expect(matched["model"] as? String == "gemini-4-neon-xhigh")
        #expect(matched["thinkingLevel"] as? String == "xhigh")
        #expect(matched["modelSummary"] as? String == job.displayModelSummary)

        let readResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": ["name": "mesh_read_peer", "arguments": ["targetId": job.jobId]]
        ])
        let readText = (((readResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(readText.contains("模型与思考深度：\(job.displayModelSummary)"))

        // 4. CLI fork-fix 支持 --thinking-level 与 --effort
        let cliRunner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("state/cli-jobs.json")),
            worktreesRoot: root.appendingPathComponent("cli-wts"),
            agyExecutable: "/usr/bin/false",
            endpointProvider: { nil }
        )
        _ = SessionMeshCLI.run(
            arguments: ["fork-fix", "--workspace", repo.path, "--goal", "cli test", "--model", "Gemini Carbon", "--thinking-level", "low", "--wait"],
            environment: [:],
            runner: cliRunner,
            currentDirectoryPath: repo.path
        )
        let cliJob1 = try #require(cliRunner.store.loadAll().first)
        #expect(cliJob1.model == "gemini-4-carbon-low")
        #expect(cliJob1.thinkingLevel == "low")

        let cliRunner2 = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("state/cli-jobs2.json")),
            worktreesRoot: root.appendingPathComponent("cli-wts2"),
            agyExecutable: "/usr/bin/false",
            endpointProvider: { nil }
        )
        _ = SessionMeshCLI.run(
            arguments: ["fork-fix", "--workspace", repo.path, "--goal", "cli effort", "--model", "Claude Sonnet", "--effort", "xhigh", "--wait"],
            environment: [:],
            runner: cliRunner2,
            currentDirectoryPath: repo.path
        )
        let cliJob2 = try #require(cliRunner2.store.loadAll().first)
        #expect(cliJob2.model == "claude-sonnet-5-5-high")
        #expect(cliJob2.thinkingLevel == "high")

        // 5. PluginAssets 与中英文 README 同步写明模型与思考深度规范
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let readmeZh = try String(contentsOf: repoRoot.appendingPathComponent("README.zh-CN.md"), encoding: .utf8)
        let readmeEn = try String(contentsOf: repoRoot.appendingPathComponent("README.md"), encoding: .utf8)
        #expect(PluginAssets.rulesAgentsMarkdown.contains("启用 Fork 必须在请示选项、`mesh_fork_fix` 必填参数与派发通报中显式标明模型与思考深度"))
        #expect(PluginAssets.skillMarkdown.contains("启用 Fork 必须在请示选项、`mesh_fork_fix` 必填参数与派发通报中显式标明模型与思考深度"))
        #expect(readmeZh.contains("显式标明模型与思考深度") && readmeZh.contains("thinkingLevel"))
        #expect(readmeEn.contains("thinkingLevel") && readmeEn.contains("ModelSpecResolver"))
    }
}
