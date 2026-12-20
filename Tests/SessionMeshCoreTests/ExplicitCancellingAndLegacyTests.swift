import Darwin
import Foundation
import Testing
@testable import SessionMeshCore

struct ExplicitCancellingAndLegacyTests {
    @Test func legacyForkJobsJSONDecodesWithNewOptionalFieldsNilAndProcessTreeTerminatesCleanly() throws {
        let legacyJSON = """
        [
          {
            "autoMerge": false,
            "baseCommit": "abc123",
            "baselineCommit": "abc123",
            "branchName": "fix/mesh-mf-legacy",
            "changedFiles": [],
            "createdAt": "2026-12-01T10:00:00Z",
            "currentRound": 1,
            "diffStat": "",
            "findings": [],
            "fixSummary": "",
            "goal": "legacy goal",
            "hadDirtyBaseline": false,
            "hasRemote": false,
            "jobId": "mf-legacy",
            "language": "zh",
            "maxRounds": 2,
            "note": "",
            "progress": [],
            "projectRoot": "/tmp/repo",
            "reviewSummary": "",
            "rounds": [],
            "state": "ready_to_merge",
            "title": "legacy",
            "updatedAt": "2026-12-01T10:00:00Z",
            "workspacePath": "/tmp/repo",
            "worktreePath": "/tmp/wt"
          }
        ]
        """
        let decoded = try MeshJSON.makeDecoder().decode([ForkJobRecord].self, from: Data(legacyJSON.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].projectId == nil)
        #expect(decoded[0].executionMode == nil)
        #expect(decoded[0].thinkingLevel == nil)
        #expect(decoded[0].modelLabel == nil)
        #expect(decoded[0].childPid == nil)
        #expect(decoded[0].conversationArchived == nil)
        #expect(decoded[0].conversationArchivedAt == nil)

        let root = try TestSandbox.makeTempDir(prefix: "proc-tree")
        defer { try? FileManager.default.removeItem(at: root) }
        let childPidFile = root.appendingPathComponent("child.pid")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 30 & echo $! > \"\(childPidFile.path)\"; wait"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        var childPid: Int32 = 0
        for _ in 0..<40 {
            if let text = try? String(contentsOf: childPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int32(text), parsed > 1 {
                childPid = parsed
                break
            }
            usleep(50_000)
        }
        #expect(childPid > 1)
        AgyStreamParser.terminateProcessTree(rootPid: proc.processIdentifier)
        proc.waitUntilExit()
        usleep(100_000)
        #expect(Darwin.kill(childPid, 0) != 0)
    }

    @Test func explicitDesktopCancellingSkipsReviewAndKeepsWorktreeOnInitialAndMonitorOnlyFollowUp() throws {
        let root = try TestSandbox.makeTempDir(prefix: "explicit-cancelling-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockAgy = root.appendingPathComponent("mock-agy-must-not-run.py")
        let agyCalledMarker = root.appendingPathComponent("agy-called.marker")

        let forbiddenAgyScript = """
        #!/usr/bin/env python3
        import json
        from pathlib import Path
        Path("\(agyCalledMarker.path)").write_text("CALLED", encoding="utf-8")
        rep = {"verdict": "APPROVE", "summary": "should not run", "findings": []}
        print(json.dumps({"event": "result", "result": {"response": json.dumps(rep)}}))
        """
        try TestSandbox.writeExecutableScript(forbiddenAgyScript, to: mockAgy)

        let cancelServer1 = try MockConversationServer.start(
            in: root.appendingPathComponent("srv-cancel-1", isDirectory: true),
            finalRunState: "RUN_STATE_CANCELLING"
        )
        defer { AgyStreamParser.terminateProcessTree(rootPid: cancelServer1.process.processIdentifier) }

        let runner1 = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockAgy.path,
            endpointProvider: { ConversationAPI.EndpointConfig(address: "127.0.0.1:\(cancelServer1.port)", csrfToken: "tok") },
            explicitPollInterval: 0.08,
            explicitIdleGraceSeconds: 0.2
        )
        let created = try runner1.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-main-cid-001",
            title: "首轮手动中止测试",
            goal: "验证 CANCELLING 拦截"
        ))
        let abortedInitial = try #require(runner1.executeJob(jobId: created.jobId))
        #expect(abortedInitial.state == .needsAttention)
        #expect(abortedInitial.executionMode == "gui")
        #expect(abortedInitial.rounds.isEmpty)
        #expect(abortedInitial.progress.contains(where: {
            $0.contains("桌面端显式 Fork 会话已被手动中止，已跳过自动复审并保留隔离 Worktree 待确认")
        }))
        #expect(!FileManager.default.fileExists(atPath: agyCalledMarker.path))
        #expect(FileManager.default.fileExists(atPath: abortedInitial.worktreePath))

        let wtURL = URL(fileURLWithPath: abortedInitial.worktreePath)
        try "line1\nbuggy_value = partial_unverified\nline3\n".write(
            to: wtURL.appendingPathComponent("app.txt"),
            atomically: true,
            encoding: .utf8
        )

        let cancelServer2 = try MockConversationServer.start(
            in: root.appendingPathComponent("srv-cancel-2", isDirectory: true),
            finalRunState: "RUN_STATE_CANCELLING"
        )
        defer { AgyStreamParser.terminateProcessTree(rootPid: cancelServer2.process.processIdentifier) }

        let runner2 = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockAgy.path,
            endpointProvider: { ConversationAPI.EndpointConfig(address: "127.0.0.1:\(cancelServer2.port)", csrfToken: "tok") },
            explicitPollInterval: 0.08,
            explicitIdleGraceSeconds: 0.2
        )
        let abortedFollowUp = try runner2.sendFollowUp(
            jobId: created.jobId,
            message: "",
            runReview: false,
            monitorOnly: true
        )
        #expect(abortedFollowUp.state == .needsAttention)
        #expect(abortedFollowUp.rounds.isEmpty)
        #expect(abortedFollowUp.progress.contains(where: {
            $0.contains("桌面端显式 Fork 会话追加轮次已被手动中止，已跳过自动复审并保留隔离 Worktree 待确认")
        }))
        #expect(!FileManager.default.fileExists(atPath: agyCalledMarker.path))
        #expect(FileManager.default.fileExists(atPath: abortedFollowUp.worktreePath))
        let porcelain = try TestSandbox.git(["status", "--porcelain"], in: wtURL)
        #expect(porcelain.contains("app.txt"))
    }
}
