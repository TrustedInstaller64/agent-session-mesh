import Foundation
import Testing
@testable import SessionMeshCore

struct ExplicitGuardAndEndpointTests {
    @Test func preToolUseProtectsMainWorkspaceForActiveForkAndAllowsWorktreeAndNormalSessions() throws {
        let root = try TestSandbox.makeTempDir(prefix: "write-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let mainRepo = root.appendingPathComponent("main-repo", isDirectory: true)
        let worktree = root.appendingPathComponent("worktrees/repo-mf-1234", isDirectory: true)
        try FileManager.default.createDirectory(at: mainRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let store = ForkJobStore(fileURL: jobsURL)

        var activeJob = ForkJobRecord(
            jobId: "mf-guard01",
            parentConversationId: "main-cid",
            projectRoot: mainRepo.path,
            workspacePath: mainRepo.path,
            title: "guard test",
            goal: "guard test"
        )
        activeJob.forkConversationId = "fork-active-cid"
        activeJob.worktreePath = worktree.path
        activeJob.state = .fixing
        _ = try store.upsert(activeJob)

        let editMainRaw = """
        {
          "hookEventName": "PreToolUse",
          "conversationId": "fork-active-cid",
          "cwd": "\(mainRepo.path)",
          "toolCall": {
            "name": "edit_file",
            "args": { "Path": "\(mainRepo.appendingPathComponent("app.txt").path)" }
          }
        }
        """
        let editMainInput = try #require(HookInput(data: Data(editMainRaw.utf8)))
        let editMainRes = HookHandlers.handleGuard(editMainInput, environment: [:], forkJobsURL: jobsURL)
        let editMainJSON = try #require(JSONSerialization.jsonObject(with: Data(editMainRes.utf8)) as? [String: Any])
        #expect(editMainJSON["decision"] as? String == "deny")
        let editMainReason = (editMainJSON["reason"] as? String) ?? ""
        #expect(editMainReason.contains("严禁修改主工作区"))
        #expect(editMainReason.contains(worktree.path))

        let fastApplyMainRaw = """
        {
          "hookEventName": "PreToolUse",
          "conversationId": "fork-active-cid",
          "cwd": "\(mainRepo.path)",
          "toolCall": {
            "name": "mcp_agy-fast_fast_apply_edits",
            "args": {
              "cwd": "\(mainRepo.path)",
              "edits": [{ "path": "subdir/new_uncreated.swift", "hunks": [] }]
            }
          }
        }
        """
        let fastMainInput = try #require(HookInput(data: Data(fastApplyMainRaw.utf8)))
        let fastMainRes = HookHandlers.handleGuard(fastMainInput, environment: [:], forkJobsURL: jobsURL)
        #expect(fastMainRes.contains("\"decision\":\"deny\""))

        let editWorktreeRaw = """
        {
          "hookEventName": "PreToolUse",
          "conversationId": "fork-active-cid",
          "cwd": "\(mainRepo.path)",
          "toolCall": {
            "name": "edit_file",
            "args": { "Path": "\(worktree.appendingPathComponent("new_dir/app.txt").path)" }
          }
        }
        """
        let editWtInput = try #require(HookInput(data: Data(editWorktreeRaw.utf8)))
        #expect(HookHandlers.handleGuard(editWtInput, environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        let fastWorktreeRaw = """
        {
          "hookEventName": "PreToolUse",
          "conversationId": "fork-active-cid",
          "cwd": "\(mainRepo.path)",
          "toolCall": {
            "name": "mcp_agy-fast_fast_apply_edits",
            "args": {
              "cwd": "\(worktree.path)",
              "edits": [{ "path": "Sources/New.swift", "create": "ok" }]
            }
          }
        }
        """
        let fastWtInput = try #require(HookInput(data: Data(fastWorktreeRaw.utf8)))
        #expect(HookHandlers.handleGuard(fastWtInput, environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        let normalRaw = """
        {
          "hookEventName": "PreToolUse",
          "conversationId": "normal-main-cid",
          "cwd": "\(mainRepo.path)",
          "toolCall": {
            "name": "edit_file",
            "args": { "Path": "\(mainRepo.appendingPathComponent("app.txt").path)" }
          }
        }
        """
        let normalInput = try #require(HookInput(data: Data(normalRaw.utf8)))
        #expect(HookHandlers.handleGuard(normalInput, environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")

        _ = try store.update(jobId: "mf-guard01") { $0.state = .merged }
        #expect(HookHandlers.handleGuard(editMainInput, environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")
    }

    @Test func modelSpecArgumentsAndDesktopModelResolution() {
        let runner = ForkFixRunner()

        let fixClaudeArgs = runner.cliModelArguments(for: "orchestrator:claude-opus-5-5-high", forReview: false)
        #expect(fixClaudeArgs == [
            "--model", "gemini-pro-orchestrator",
            "--settings", "{\"orchestrator\":{\"planner\":\"claude-opus-5-5-high\"}}"
        ])
        let reviewClaudeArgs = runner.cliModelArguments(for: "orchestrator:claude-opus-5-5-high", forReview: true)
        #expect(reviewClaudeArgs == ["--model", "claude-opus-5-5-high"])

        #expect(runner.cliModelArguments(for: "orchestrator:gemini-4-neon-high", forReview: false).prefix(2) == ["--model", "gemini-pro-orchestrator-neon"])
        #expect(runner.cliModelArguments(for: "orchestrator:gemini-4-argon-high", forReview: false).prefix(2) == ["--model", "gemini-pro-orchestrator-argon"])

        #expect(runner.cliModelArguments(for: "claude-sonnet-4-5", forReview: false) == ["--model", "claude-sonnet-4-5"])
        #expect(runner.cliModelArguments(for: "follow", forReview: false).isEmpty)
        #expect(runner.cliModelArguments(for: "orchestrator:default", forReview: false).isEmpty)

        #expect(ConversationAPI.resolveDesktopModelId(from: nil) == nil)
        #expect(ConversationAPI.resolveDesktopModelId(from: "inherit") == nil)
        #expect(ConversationAPI.resolveDesktopModelId(from: "follow") == nil)
        #expect(ConversationAPI.resolveDesktopModelId(from: "orchestrator:default") == nil)
        #expect(ConversationAPI.resolveDesktopModelId(from: "orchestrator:gemini-4-neon-high") == "gemini-pro-orchestrator-neon")
        #expect(ConversationAPI.resolveDesktopModelId(from: "orchestrator:gemini-4-carbon-high") == "gemini-pro-orchestrator")
        #expect(ConversationAPI.resolveDesktopModelId(from: "orchestrator:gemini-4-argon-high") == "gemini-pro-orchestrator-argon")
        #expect(ConversationAPI.resolveDesktopModelId(from: "orchestrator:claude-opus-5-5-high") == "claude-opus-5-5-high")
        #expect(ConversationAPI.resolveDesktopModelId(from: "claude-sonnet-4-5") == "claude-sonnet-4-5")
    }

    @Test func endpointPersistRespectsIsolationAndProtectsReachableHubCache() throws {
        let root = try TestSandbox.makeTempDir(prefix: "endpoint-cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let cacheURL = root.appendingPathComponent("ls-endpoint.json")

        ConversationAPI.EndpointConfig.persistIfPresent(
            from: [
                "ANTIGRAVITY_LS_ADDRESS": "127.0.0.1:49991",
                "ANTIGRAVITY_CSRF_TOKEN": "bad-token",
                "AGY_CODE_REVIEW_NO_MCP": "1"
            ],
            to: cacheURL
        )
        #expect(!FileManager.default.fileExists(atPath: cacheURL.path))

        ConversationAPI.EndpointConfig.persistIfPresent(
            from: [
                "ANTIGRAVITY_LS_ADDRESS": "127.0.0.1:49992",
                "ANTIGRAVITY_CSRF_TOKEN": "bad-fork-token",
                "AGY_SESSION_MESH_ROLE": "fork"
            ],
            to: cacheURL
        )
        #expect(!FileManager.default.fileExists(atPath: cacheURL.path))

        let hubServer = try MockConversationServer.start(in: root)
        defer { AgyStreamParser.terminateProcessTree(rootPid: hubServer.process.processIdentifier) }
        let hubAddr = "127.0.0.1:\(hubServer.port)"

        ConversationAPI.EndpointConfig.persistIfPresent(
            from: [
                "ANTIGRAVITY_LS_ADDRESS": hubAddr,
                "ANTIGRAVITY_CSRF_TOKEN": "hub-token",
                "ANTIGRAVITY_LS_VERSION": "2.36-hub"
            ],
            to: cacheURL
        )
        let loadedHub = try #require(ConversationAPI.EndpointConfig.loadCached(from: cacheURL))
        #expect(loadedHub.address == hubAddr)
        #expect(loadedHub.csrfToken == "hub-token")
        #expect(loadedHub.lsVersion == "2.36-hub")

        ConversationAPI.EndpointConfig.persistIfPresent(
            from: [
                "ANTIGRAVITY_LS_ADDRESS": "127.0.0.1:59999",
                "ANTIGRAVITY_CSRF_TOKEN": "cli-temp-token",
                "ANTIGRAVITY_LS_VERSION": "1.5.0-cli"
            ],
            to: cacheURL
        )
        let stillHub = try #require(ConversationAPI.EndpointConfig.loadCached(from: cacheURL))
        #expect(stillHub.address == hubAddr)
        #expect(stillHub.csrfToken == "hub-token")

        let resolvedInCLI = ConversationAPI.EndpointConfig.resolve(
            env: [
                "ANTIGRAVITY_LS_ADDRESS": "127.0.0.1:59999",
                "ANTIGRAVITY_CSRF_TOKEN": "cli-temp-token",
                "ANTIGRAVITY_LS_VERSION": "1.5.0-cli"
            ],
            fileURL: cacheURL
        )
        #expect(resolvedInCLI?.address == hubAddr)

        let resolvedInNewHub = ConversationAPI.EndpointConfig.resolve(
            env: [
                "ANTIGRAVITY_LS_ADDRESS": "127.0.0.1:51111",
                "ANTIGRAVITY_CSRF_TOKEN": "new-hub-token",
                "ANTIGRAVITY_LS_VERSION": "2.37-hub"
            ],
            fileURL: cacheURL
        )
        #expect(resolvedInNewHub?.address == "127.0.0.1:51111")
    }
}
