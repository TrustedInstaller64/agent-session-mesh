import Foundation
import Testing
@testable import SessionMeshCore

struct MCPAndInstallerTests {
    @Test func mcpServerExposesFiveToolsAndRespectsNoMcpEnv() throws {
        let root = try TestSandbox.makeTempDir(prefix: "mcp-test")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let rosterURL = root.appendingPathComponent("state/hook-roster.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockAgy = root.appendingPathComponent("mock-agy.py")

        let script = """
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        args = sys.argv[1:]
        if "--agent" in args and "code-reviewer" in args:
            print(json.dumps({"event": "result", "result": {"response": json.dumps({"verdict": "APPROVE", "summary": "passed", "findings": []})}}))
        else:
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 7\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "fc-mcp", "response": "fixed via mcp"}}))
        """
        try TestSandbox.writeExecutableScript(script, to: mockAgy)

        let runner = ForkFixRunner(store: ForkJobStore(fileURL: jobsURL), worktreesRoot: wtRoot, agyExecutable: mockAgy.path)
        let server = MCPServer(binaryPath: "/bin/echo", runner: runner, rosterURL: rosterURL, environment: [:], brainRoots: [])

        // 1. initialize & tools/list
        let listResp = server.handleMessage(["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let tools = ((listResp?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        #expect(names == ["mesh_list_peers", "mesh_read_peer", "mesh_fork_fix", "mesh_send_peer", "mesh_merge_fork", "mesh_archive_fork"])

        // 2. AGY_CODE_REVIEW_NO_MCP=1 返回空工具列表
        let noopServer = MCPServer(binaryPath: "/bin/echo", runner: runner, rosterURL: rosterURL, environment: ["AGY_CODE_REVIEW_NO_MCP": "1"])
        let noopList = noopServer.handleMessage(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let noopTools = ((noopList?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        #expect(noopTools.isEmpty)

        // 3. mesh_fork_fix (wait: true) -> mesh_read_peer -> mesh_merge_fork
        let forkResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": [
                "name": "mesh_fork_fix",
                "arguments": [
                    "workspacePath": repo.path,
                    "goal": "fix",
                    "model": "gemini-4-carbon-high",
                    "thinkingLevel": "high",
                    "wait": true
                ]
            ]
        ])
        let forkText = (((forkResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        let decodedJob = try MeshJSON.makeDecoder().decode(ForkJobRecord.self, from: Data(forkText.utf8))
        #expect(decodedJob.state == .readyToMerge)

        let readResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "mesh_read_peer", "arguments": ["targetId": decodedJob.jobId]]
        ])
        let readText = (((readResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(readText.contains("ready_to_merge"))
        #expect(readText.contains("APPROVE"))

        let mergeResp = server.handleMessage([
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "mesh_merge_fork", "arguments": ["jobId": decodedJob.jobId, "strategy": "merge"]]
        ])
        let mergeText = (((mergeResp?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(mergeText.contains("\"merged\""))
        #expect((try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)).contains("buggy_value = 7"))
    }

    @Test func installerDryRunInstallCheckDoctorAndUninstall() throws {
        let root = try TestSandbox.makeTempDir(prefix: "installer-test")
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeBin = root.appendingPathComponent("src-bin")
        try TestSandbox.writeExecutableScript("#!/bin/sh\necho ok\n", to: fakeBin)

        let runtimeRoot = root.appendingPathComponent("runtime", isDirectory: true)
        let runtimeBin = runtimeRoot.appendingPathComponent("bin/agy-session-mesh")
        let pluginDir = root.appendingPathComponent("plugins/agy-session-mesh", isDirectory: true)
        let backupDir = runtimeRoot.appendingPathComponent("backup", isDirectory: true)

        let installer = Installer(
            scope: .user,
            binarySource: fakeBin,
            runtimeBinaryURL: runtimeBin,
            pluginDirectory: pluginDir,
            backupRoot: backupDir
        )

        let dry = try installer.install(mode: .dryRun)
        #expect(!dry.isInstalled)
        #expect(!FileManager.default.fileExists(atPath: pluginDir.path))

        let applied = try installer.install(mode: .apply)
        #expect(applied.isInstalled)
        #expect(FileManager.default.isExecutableFile(atPath: runtimeBin.path))
        #expect(FileManager.default.isExecutableFile(atPath: pluginDir.appendingPathComponent("bin/agy-session-mesh").path))
        #expect(FileManager.default.fileExists(atPath: pluginDir.appendingPathComponent("plugin.json").path))

        let checked = try installer.install(mode: .check)
        #expect(checked.isInstalled)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeRoot.path)
        let checks = Doctor.run(environment: Doctor.Environment(
            runtimeRoot: runtimeRoot,
            runtimeBinaryURL: runtimeBin,
            pluginDirectory: pluginDir
        ))
        #expect(!Doctor.hasFailure(checks))

        let removed = try installer.uninstall(mode: .apply)
        #expect(!removed.isInstalled)
        #expect(!FileManager.default.fileExists(atPath: pluginDir.path))
    }
}
