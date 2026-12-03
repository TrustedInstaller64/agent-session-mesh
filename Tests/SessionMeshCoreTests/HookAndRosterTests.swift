import Foundation
import Testing
@testable import SessionMeshCore

struct HookAndRosterTests {
    @Test func hookInputDecodesAntigravityCamelCaseAndToolCall() {
        let raw = """
        {
          "hookEventName": "PreToolUse",
          "conversationId": "conv-123",
          "workspacePaths": ["/tmp/demo"],
          "cwd": "/tmp/demo",
          "lastUserInput": "fix bug",
          "invocationNum": 2,
          "toolCall": {
            "id": "tc-1",
            "name": "call_mcp_tool",
            "args": { "ServerName": "mesh", "ToolName": "mesh_fork_fix" }
          }
        }
        """
        let input = HookInput(data: Data(raw.utf8))
        #expect(input?.event == .preToolUse)
        #expect(input?.conversationId == "conv-123")
        #expect(input?.cwd == "/tmp/demo")
        #expect(input?.toolCall?.name == "call_mcp_tool")
        #expect(input?.toolCall?.nestedToolName == "mesh_fork_fix")
    }

    @Test func preToolUseBlocksRecursiveForkFixInsideForkSessionOnly() throws {
        let root = try TestSandbox.makeTempDir(prefix: "hook-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let jobsURL = root.appendingPathComponent("fork-jobs.json")

        let input = HookInput(
            event: .preToolUse,
            conversationId: "conv-main",
            cwd: "/tmp/main-repo",
            toolCall: HookToolCall(name: "mcp_agy-session-mesh_mesh_mesh_fork_fix")
        )

        // 主会话应放行
        let mainDecision = HookHandlers.handle(input, environment: [:], forkJobsURL: jobsURL)
        #expect(mainDecision == "{\"decision\":\"allow\"}")

        // Fork 子会话应硬拒绝
        let forkDecision = HookHandlers.handle(
            input,
            environment: ["AGY_SESSION_MESH_ROLE": "fork"],
            forkJobsURL: jobsURL
        )
        #expect(forkDecision.contains("\"decision\":\"deny\""))
        #expect(forkDecision.contains("mesh_fork_fix"))

        // Fork 会话调用其他工具应放行
        let readInput = HookInput(
            event: .preToolUse,
            conversationId: "conv-fork",
            cwd: "/tmp/main-repo",
            toolCall: HookToolCall(name: "read_file")
        )
        let allowRead = HookHandlers.handle(
            readInput,
            environment: ["AGY_SESSION_MESH_ROLE": "fork"],
            forkJobsURL: jobsURL
        )
        #expect(allowRead == "{\"decision\":\"allow\"}")
    }

    @Test func sessionStartInjectsRosterOnlyWhenPeersOrForksExist() throws {
        let root = try TestSandbox.makeTempDir(prefix: "hook-roster")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let rosterURL = root.appendingPathComponent("hook-roster.json")
        let jobsURL = root.appendingPathComponent("fork-jobs.json")
        let logURL = root.appendingPathComponent("errors.log")

        // 单个会话无 Peer 且无 Fork：返回空 {} 零 Token 注入
        let firstInput = HookInput(event: .sessionStart, conversationId: "s-1", cwd: repo.path, lastUserInput: "主会话任务")
        let out1 = HookHandlers.handle(firstInput, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        #expect(out1 == "{}")

        // 第二个同项目会话启动：应通过 injectSteps 收到 [mesh-roster] 与 s-1
        let secondInput = HookInput(event: .sessionStart, conversationId: "s-2", cwd: repo.path, lastUserInput: "协同任务")
        let out2 = HookHandlers.handle(secondInput, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        #expect(out2.contains("injectSteps"))
        #expect(out2.contains("[mesh-roster]"))
        #expect(out2.contains("s-1"))

        // 同一会话 PreInvocation 若名册未变化则去重静默
        let promptSame = HookInput(event: .preInvocation, conversationId: "s-2", cwd: repo.path, lastUserInput: "继续")
        let outSame = HookHandlers.handle(promptSame, environment: [:], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        #expect(outSame == "{}")

        // AGY_CODE_REVIEW_NO_MCP=1 时强制静默
        let silent = HookHandlers.handle(secondInput, environment: ["AGY_CODE_REVIEW_NO_MCP": "1"], rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, extraSessions: { [] })
        #expect(silent == "{}")
    }

    @Test func redactionScrubsSecretsAndControlCharacters() {
        let raw = "token gho_1234567890abcdef123456 and Bearer eyJhbGciOiJIUzI1NiJ9.payload\u{0007}"
        let cleaned = Redaction.sanitize(raw, maxLength: 120)
        #expect(!cleaned.contains("gho_123456"))
        #expect(!cleaned.contains("eyJhbGci"))
        #expect(cleaned.contains("[REDACTED]"))
    }
}
