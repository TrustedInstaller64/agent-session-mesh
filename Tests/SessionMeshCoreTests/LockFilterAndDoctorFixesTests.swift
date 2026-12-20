import Foundation
import SQLite3
import Testing
@testable import SessionMeshCore

struct LockFilterAndDoctorFixesTests {
    private static func createSummariesDB(
        at dbURL: URL,
        rows: [(cid: String, agentName: String, parentCid: String, depth: Int32)]
    ) throws {
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var rawDB: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db = rawDB else {
            if let rawDB { sqlite3_close(rawDB) }
            throw WorktreeError.gitFailed("无法创建测试 SQLite 数据库")
        }
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            agent_name TEXT NOT NULL DEFAULT '',
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            nesting_depth INTEGER NOT NULL DEFAULT 0
        );
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            throw WorktreeError.gitFailed("建表失败")
        }
        let sql = "INSERT INTO conversation_summaries (conversation_id, agent_name, parent_conversation_id, nesting_depth) VALUES (?1, ?2, ?3, ?4);"
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw WorktreeError.gitFailed("INSERT prepare 失败")
            }
            defer { sqlite3_finalize(stmt) }
            _ = row.cid.withCString { sqlite3_bind_text(stmt, 1, $0, -1, transient) }
            _ = row.agentName.withCString { sqlite3_bind_text(stmt, 2, $0, -1, transient) }
            _ = row.parentCid.withCString { sqlite3_bind_text(stmt, 3, $0, -1, transient) }
            sqlite3_bind_int(stmt, 4, row.depth)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw WorktreeError.gitFailed("INSERT step 失败") }
        }
    }

    @Test func parallelPreparePROnSlowFailingRemoteNeverHitsLockTimeoutAndFallsBackLocally() throws {
        let root = try TestSandbox.makeTempDir(prefix: "pr-lock-narrow")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let wtRoot = root.appendingPathComponent("custom-worktrees", isDirectory: true)
        let patchesDir = root.appendingPathComponent("patches", isDirectory: true)
        let barrierDir = root.appendingPathComponent("push-barrier", isDirectory: true)
        try FileManager.default.createDirectory(at: barrierDir, withIntermediateDirectories: true)

        let bareOrigin = root.appendingPathComponent("origin.git", isDirectory: true)
        try FileManager.default.createDirectory(at: bareOrigin, withIntermediateDirectories: true)
        try TestSandbox.git(["init", "--bare"], in: bareOrigin)
        let preReceive = bareOrigin.appendingPathComponent("hooks/pre-receive")
        let preReceiveScript = """
        #!/bin/sh
        touch "\(barrierDir.path)/active-$$"
        i=0
        while [ "$i" -lt 70 ]; do
            count=$(ls -1 "\(barrierDir.path)" 2>/dev/null | wc -l)
            if [ "$count" -ge 3 ]; then break; fi
            sleep 0.05
            i=$((i + 1))
        done
        echo "simulated remote push rejection" >&2
        exit 1
        """
        try TestSandbox.writeExecutableScript(preReceiveScript, to: preReceive)
        try TestSandbox.git(["remote", "add", "origin", bareOrigin.path], in: repo)
        try "dirty baseline note\n".write(to: repo.appendingPathComponent("dirty-local.txt"), atomically: true, encoding: .utf8)

        let fakeGh = root.appendingPathComponent("fake-gh.sh")
        try TestSandbox.writeExecutableScript("#!/bin/sh\necho 'https://github.com/example/repo/pull/99'\n", to: fakeGh)

        var jobs: [ForkJobRecord] = []
        for idx in 0..<4 {
            let jid = "mf-slowpr0\(idx)"
            let prep = try WorktreeManager.prepareWorktree(jobId: jid, workspacePath: repo.path, worktreesRoot: wtRoot)
            #expect(prep.hadDirtyBaseline)
            try "change-\(jid)\n".write(to: URL(fileURLWithPath: prep.worktreePath).appendingPathComponent("slice-\(idx).txt"), atomically: true, encoding: .utf8)
            var job = ForkJobRecord(jobId: jid, parentConversationId: "main-pr-lock", projectRoot: prep.projectRoot, workspacePath: repo.path, title: jid, goal: "g")
            job.worktreePath = prep.worktreePath
            job.branchName = prep.branchName
            job.baseCommit = prep.baseCommit
            job.baseBranch = prep.baseBranch
            job.baselineCommit = prep.baselineCommit
            job.hadDirtyBaseline = prep.hadDirtyBaseline
            jobs.append(job)
        }

        // 若远端 push 仍持有仓库排他锁，第 1 路在 pre-receive 栅栏等待 2s 会导致后续并发路在 lockTimeout=0.5s 触发 lockTimeout
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.pr.parallel", attributes: .concurrent)
        let lock = NSLock()
        var outcomes: [String: MergeOutcome] = [:]
        var errors: [String] = []
        for job in jobs {
            group.enter()
            queue.async {
                defer { group.leave() }
                do {
                    let out = try WorktreeManager.preparePullRequestOnApproval(
                        job: job, patchesDir: patchesDir, ghExecutable: fakeGh.path, lockTimeout: 2.0, remoteTimeout: 8.0
                    )
                    lock.lock(); outcomes[job.jobId] = out; lock.unlock()
                } catch {
                    lock.lock(); errors.append("\(job.jobId): \(error.localizedDescription)"); lock.unlock()
                }
            }
        }
        group.wait()
        #expect(errors.isEmpty && outcomes.count == 4)
        let overlapCount = (try? FileManager.default.contentsOfDirectory(atPath: barrierDir.path).count) ?? 0
        #expect(overlapCount >= 3)

        for job in jobs {
            let out = try #require(outcomes[job.jobId])
            #expect(out.state == .readyToMerge && out.prUrl == nil && out.prBranch == "fix/pr-\(job.jobId)")
            #expect(FileManager.default.fileExists(atPath: try #require(out.patchPath)))
            #expect(!(try TestSandbox.git(["rev-parse", "--verify", "fix/pr-\(job.jobId)"], in: repo)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: wtRoot.appendingPathComponent(".pr-\(job.jobId)").path))
            #expect(!FileManager.default.fileExists(atPath: wtRoot.appendingPathComponent(".local-pr-\(job.jobId)").path))
        }

        // 验证远端 gh pr create 超时（remoteTimeout: 0.3s）同样降级本地 PR 分支，且多路并行 cancelJob 加锁清理无残留
        try FileManager.default.removeItem(at: preReceive)
        let hangingGh = root.appendingPathComponent("hanging-gh.sh")
        try TestSandbox.writeExecutableScript("#!/bin/sh\nsleep 5\nexit 0\n", to: hangingGh)
        try "extra\n".write(to: URL(fileURLWithPath: jobs[0].worktreePath).appendingPathComponent("timeout.txt"), atomically: true, encoding: .utf8)
        let timeoutOut = try WorktreeManager.preparePullRequestOnApproval(
            job: jobs[0], patchesDir: patchesDir, ghExecutable: hangingGh.path, lockTimeout: 2.0, remoteTimeout: 0.3
        )
        #expect(timeoutOut.state == .readyToMerge && timeoutOut.prBranch == "fix/pr-\(jobs[0].jobId)")

        let store = ForkJobStore(fileURL: root.appendingPathComponent("state/fork-jobs.json"))
        for job in jobs { _ = try store.upsert(job) }
        let runner = ForkFixRunner(store: store, worktreesRoot: wtRoot, agyExecutable: "/bin/echo", endpointProvider: { nil })
        var cancelErrors: [String] = []
        let cancelGroup = DispatchGroup()
        for job in jobs {
            cancelGroup.enter()
            queue.async {
                defer { cancelGroup.leave() }
                do { _ = try runner.cancelJob(jobId: job.jobId) } catch {
                    lock.lock(); cancelErrors.append(error.localizedDescription); lock.unlock()
                }
            }
        }
        cancelGroup.wait()
        #expect(cancelErrors.isEmpty)
        for job in jobs { #expect(!FileManager.default.fileExists(atPath: job.worktreePath) && store.get(jobId: job.jobId)?.state == .canceled) }
    }

    @Test func workflowAgentFilterBlocksDBAndFingerprintInternalAgentsWhilePreservingRealMainSessions() throws {
        let root = try TestSandbox.makeTempDir(prefix: "wf-agent-filter")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let dbURL = root.appendingPathComponent("conversations/conversation_summaries.db")
        let teamHome = root.appendingPathComponent("team-home", isDirectory: true)
        let rosterURL = root.appendingPathComponent("state/hook-roster.json")
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let logURL = root.appendingPathComponent("logs/errors.log")
        let now = Date()

        try Self.createSummariesDB(at: dbURL, rows: [
            (cid: "main-real-1", agentName: "", parentCid: "", depth: 0),
            (cid: "main-real-2", agentName: "", parentCid: "", depth: 0),
            (cid: "wf-db-worker", agentName: "claude-worker", parentCid: "", depth: 0),
            (cid: "cli-db-reviewer", agentName: "code-reviewer", parentCid: "", depth: 0),
            (cid: "sub-db-nested", agentName: "", parentCid: "main-real-1", depth: 1)
        ])

        #expect(!WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "main-real-1", environment: [:], summariesDBURL: dbURL, teamHome: teamHome))
        #expect(!WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "main-real-2", environment: ["AGY_SUMMARIES_DB_PATH": dbURL.path], teamHome: teamHome))
        #expect(WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "wf-db-worker", environment: [:], summariesDBURL: dbURL, teamHome: teamHome))
        #expect(WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "cli-db-reviewer", environment: ["AGY_SUMMARIES_DB_PATH": dbURL.path], teamHome: teamHome))
        #expect(WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "sub-db-nested", environment: [:], summariesDBURL: dbURL, teamHome: teamHome))

        let emptyDB = root.appendingPathComponent("missing.db")
        for prefix in WorkflowAgentFilter.workflowPromptPrefixes {
            #expect(WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "u", title: "\(prefix)x", environment: [:], summariesDBURL: emptyDB, teamHome: teamHome))
            #expect(WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "u", lastUserInput: " \n\(prefix)y", environment: [:], summariesDBURL: emptyDB, teamHome: teamHome))
        }
        #expect(WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "no-mcp", environment: ["AGY_CODE_REVIEW_NO_MCP": "1"], summariesDBURL: emptyDB, teamHome: teamHome))

        let ucDir = teamHome.appendingPathComponent("ultracode", isDirectory: true)
        try FileManager.default.createDirectory(at: ucDir, withIntermediateDirectories: true)
        let snapObj: [String: Any] = ["status": "running", "conversationId": "main-real-1", "workspace": repo.path, "heartbeatAt": Int64(now.timeIntervalSince1970 * 1000)]
        try JSONSerialization.data(withJSONObject: snapObj).write(to: ucDir.appendingPathComponent("latest-main-real-1.json"))

        #expect(WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "unflushed-slice", lastUserInput: "Task\n[Workspace Boundary] \(repo.path)", environment: [:], summariesDBURL: emptyDB, teamHome: teamHome, workspacePath: repo.path, now: now))
        #expect(!WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "main-real-1", lastUserInput: "[Workspace Boundary]", environment: [:], summariesDBURL: emptyDB, teamHome: teamHome, workspacePath: repo.path, now: now))
        #expect(!WorkflowAgentFilter.isInternalWorkflowOrSubagent(conversationId: "main-real-2", lastUserInput: "普通用户提问", environment: [:], summariesDBURL: emptyDB, teamHome: teamHome, workspacePath: repo.path, now: now))

        let env = ["AGY_SUMMARIES_DB_PATH": dbURL.path, "AGY_TEAM_HOME": teamHome.path]
        #expect(HookHandlers.handle(HookInput(event: .sessionStart, conversationId: "main-real-1", cwd: repo.path, lastUserInput: "主任务 1"), now: now, environment: env, rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, summariesDBURL: dbURL, teamHome: teamHome, extraSessions: { [] }) == "{}")
        #expect(HookHandlers.handle(HookInput(event: .sessionStart, conversationId: "wf-db-worker", cwd: repo.path, lastUserInput: "普通标题但DB命中"), now: now, environment: env, rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, summariesDBURL: dbURL, teamHome: teamHome, extraSessions: { [] }) == "{}")
        #expect(HookHandlers.handle(HookInput(event: .sessionStart, conversationId: "wf-unflushed-plan", cwd: repo.path, lastUserInput: "Perspective A (Minimal Surgical): keep diff small"), now: now, environment: env, rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, summariesDBURL: dbURL, teamHome: teamHome, extraSessions: { [] }) == "{}")

        let outMain2 = HookHandlers.handle(HookInput(event: .sessionStart, conversationId: "main-real-2", cwd: repo.path, lastUserInput: "主任务 2"), now: now, environment: env, rosterURL: rosterURL, forkJobsURL: jobsURL, logURL: logURL, summariesDBURL: dbURL, teamHome: teamHome, extraSessions: { [] })
        #expect(outMain2.contains("main-real-1") && !outMain2.contains("wf-db-worker") && !outMain2.contains("wf-unflushed-plan"))

        let storedMap = try MeshJSON.makeDecoder().decode([String: HookSessionRecord].self, from: Data(contentsOf: rosterURL))
        #expect(Set(storedMap.keys) == ["main-real-1", "main-real-2"])

        let projectRoot = ProjectIdentity.projectRoot(for: repo.path)
        let lsSessions = [
            Session(id: "main-real-1", title: "主任务 1", state: .running, lastSeen: now, projectRoot: projectRoot, workDir: repo.path),
            Session(id: "wf-db-worker", title: "内部工兵", state: .running, lastSeen: now, projectRoot: projectRoot, workDir: repo.path),
            Session(id: "wf-unflushed-ver", title: "You are the stateful adversarial verifier for `/ultracode`.", state: .running, lastSeen: now, projectRoot: projectRoot, workDir: repo.path)
        ]
        #expect(Roster.peers(from: lsSessions, projectRoot: projectRoot, excluding: "main-real-2", now: now, environment: env, summariesDBURL: dbURL, teamHome: teamHome).map(\.id) == ["main-real-1"])

        var pollutedRoster = storedMap
        pollutedRoster["main-real-2"]?.state = .idle
        pollutedRoster["cli-db-reviewer"] = HookSessionRecord(sessionId: "cli-db-reviewer", projectRoot: projectRoot, workDir: repo.path, title: "审查", lastSeen: now, state: .running, isForkWorker: false)
        try AtomicFile.write(MeshJSON.makeEncoder(pretty: true).encode(pollutedRoster), to: rosterURL)

        let runner = ForkFixRunner(store: ForkJobStore(fileURL: jobsURL), worktreesRoot: root.appendingPathComponent("wt"), agyExecutable: "/bin/echo", endpointProvider: { nil })
        let server = MCPServer(binaryPath: "/bin/echo", runner: runner, rosterURL: rosterURL, environment: env, brainRoots: [])
        #expect(MCPTools.inferCallingMainConversationId(workspacePath: repo.path, server: server, now: now) == "main-real-1")
    }

    @Test func doctorDetectsRulesAgentsAndSkillMarkdownDrift() throws {
        let root = try TestSandbox.makeTempDir(prefix: "doctor-asset-drift")
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeBin = root.appendingPathComponent("src-bin")
        try TestSandbox.writeExecutableScript("#!/bin/sh\necho ok\n", to: fakeBin)
        let runtimeRoot = root.appendingPathComponent("runtime", isDirectory: true)
        let runtimeBin = runtimeRoot.appendingPathComponent("bin/agy-session-mesh")
        let pluginDir = root.appendingPathComponent("plugin", isDirectory: true)

        let installer = Installer(scope: .user, binarySource: fakeBin, runtimeBinaryURL: runtimeBin, pluginDirectory: pluginDir, backupRoot: runtimeRoot.appendingPathComponent("backup", isDirectory: true))
        _ = try installer.install(mode: .apply)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtimeRoot.path)
        let docEnv = Doctor.Environment(runtimeRoot: runtimeRoot, runtimeBinaryURL: runtimeBin, pluginDirectory: pluginDir, referenceBinaryURL: fakeBin)
        #expect(!Doctor.hasFailure(Doctor.run(environment: docEnv)))

        let rulesURL = pluginDir.appendingPathComponent("rules/AGENTS.md")
        try "# outdated rules\n".write(to: rulesURL, atomically: true, encoding: .utf8)
        let rulesCheck = try #require(Doctor.run(environment: docEnv).first(where: { $0.name == "Artifact SHA-256" }))
        #expect(rulesCheck.status == .failure && rulesCheck.detail.contains("rules/AGENTS.md") && rulesCheck.detail.contains("make install"))

        try Data(PluginAssets.rulesAgentsMarkdown.utf8).write(to: rulesURL)
        try "# drifted skill\n".write(to: pluginDir.appendingPathComponent("skills/session-mesh/SKILL.md"), atomically: true, encoding: .utf8)
        let skillCheck = try #require(Doctor.run(environment: docEnv).first(where: { $0.name == "Artifact SHA-256" }))
        #expect(skillCheck.status == .failure && skillCheck.detail.contains("skills/session-mesh/SKILL.md") && skillCheck.detail.contains("make install"))

        _ = try installer.install(mode: .apply)
        #expect(!Doctor.hasFailure(Doctor.run(environment: docEnv)))
    }
}
