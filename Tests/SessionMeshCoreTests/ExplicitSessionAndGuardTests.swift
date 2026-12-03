import Darwin
import Foundation
import Testing
@testable import SessionMeshCore

struct ExplicitSessionAndGuardTests {
    private static func startMockConversationServer(
        in root: URL,
        worktreeFixFileName: String = "app.txt",
        worktreeFixContent: String = "line1\nbuggy_value = 99\nline3\n",
        brainRoot: URL? = nil,
        failCreate: Bool = false,
        finalRunState: String = "RUN_STATE_IDLE"
    ) throws -> (process: Process, port: Int, logURL: URL, stateURL: URL) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let portFile = root.appendingPathComponent("mock-ls-port.txt")
        let logURL = root.appendingPathComponent("mock-ls-requests.jsonl")
        let stateURL = root.appendingPathComponent("mock-ls-state.json")
        let serverScript = root.appendingPathComponent("mock-ls-server.py")

        let brainPathLiteral = brainRoot?.path ?? ""
        let script = """
        #!/usr/bin/env python3
        import http.server
        import json
        import os
        import re
        import socketserver
        import sys
        from pathlib import Path

        PORT_FILE = Path(sys.argv[1])
        LOG_FILE = Path(sys.argv[2])
        STATE_FILE = Path(sys.argv[3])
        BRAIN_ROOT = Path(sys.argv[4]) if sys.argv[4] else None
        FAIL_CREATE = (sys.argv[5] == "1")
        FIX_FILE = sys.argv[6]
        FIX_CONTENT = sys.argv[7]
        FINAL_RUN_STATE = sys.argv[8]

        STATE = {
            "fork_cid": "fork-gui-explicit-001",
            "parent_cid": "parent-main-cid-001",
            "parent_project_id": "proj-desktop-777",
            "get_polls": 0,
            "worktree_path": None,
            "archived_ids": [],
            "update_seq": 1,
        }

        def save_state():
            STATE_FILE.write_text(json.dumps(STATE, ensure_ascii=False), encoding="utf-8")

        def append_log(entry):
            with LOG_FILE.open("a", encoding="utf-8") as f:
                f.write(json.dumps(entry, ensure_ascii=False) + "\\n")

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b"{}"
                try:
                    body = json.loads(raw.decode("utf-8"))
                except Exception:
                    body = {}
                method = self.path.rsplit("/", 1)[-1]
                append_log({
                    "method": method,
                    "csrf": self.headers.get("x-antigravity-csrf-token", ""),
                    "body": body,
                })

                if method == "ListConversations":
                    self._send_json(200, {
                        "conversations": [
                            {
                                "id": STATE["parent_cid"],
                                "metadata": {"projectId": STATE["parent_project_id"]},
                                "runState": "RUN_STATE_IDLE"
                            }
                        ]
                    })
                    return

                if method == "CreateConversation":
                    if FAIL_CREATE:
                        self._send_json(503, {"error": "unavailable"})
                        return
                    prompt_items = body.get("prompt") or []
                    prompt_text = prompt_items[0].get("text", "") if prompt_items and isinstance(prompt_items[0], dict) else ""
                    m = re.search(r"隔离工作树绝对路径\\*\\*：`([^`]+)`", prompt_text)
                    if m:
                        STATE["worktree_path"] = m.group(1)
                    STATE["get_polls"] = 0
                    save_state()
                    self._send_json(200, {
                        "conversation": {
                            "id": STATE["fork_cid"],
                            "metadata": {"projectId": body.get("projectId")}
                        }
                    })
                    return

                if method == "GetConversation":
                    cid = body.get("conversationId", "")
                    if cid == STATE["parent_cid"]:
                        self._send_json(200, {
                            "conversation": {
                                "id": cid,
                                "metadata": {"projectId": STATE["parent_project_id"]},
                                "state": {
                                    "runState": "RUN_STATE_IDLE",
                                    "updateTime": "2026-12-01T10:00:00Z"
                                }
                            }
                        })
                        return

                    STATE["get_polls"] += 1
                    poll = STATE["get_polls"]
                    wt = STATE.get("worktree_path")
                    if poll == 1:
                        if BRAIN_ROOT is not None:
                            tpath = BRAIN_ROOT / cid / ".system_generated/logs/transcript.jsonl"
                            tpath.parent.mkdir(parents=True, exist_ok=True)
                            with tpath.open("a", encoding="utf-8") as tf:
                                tf.write(json.dumps({
                                    "type": "PLANNER_RESPONSE",
                                    "tool_calls": [
                                        {"name": "edit_file", "args": {"Path": f"{wt}/{FIX_FILE}"}},
                                        {"name": "run_command", "args": {"CommandLine": "swift test"}}
                                    ],
                                    "content": ""
                                }, ensure_ascii=False) + "\\n")
                        save_state()
                        self._send_json(200, {
                            "conversation": {
                                "id": cid,
                                "metadata": {"projectId": STATE["parent_project_id"]},
                                "state": {
                                    "runState": "RUN_STATE_RUNNING",
                                    "updateTime": "2026-12-01T10:00:05Z"
                                }
                            }
                        })
                        return

                    if FINAL_RUN_STATE == "RUN_STATE_CANCELLING":
                        STATE["update_seq"] += 1
                        save_state()
                        self._send_json(200, {
                            "conversation": {
                                "id": cid,
                                "metadata": {"projectId": STATE["parent_project_id"]},
                                "state": {
                                    "runState": "RUN_STATE_CANCELLING",
                                    "updateTime": f"2026-12-01T10:00:{10 + STATE['update_seq']:02d}Z"
                                }
                            }
                        })
                        return

                    if wt:
                        target = Path(wt) / FIX_FILE
                        target.write_text(FIX_CONTENT, encoding="utf-8")
                    if BRAIN_ROOT is not None:
                        tpath = BRAIN_ROOT / cid / ".system_generated/logs/transcript.jsonl"
                        tpath.parent.mkdir(parents=True, exist_ok=True)
                        with tpath.open("a", encoding="utf-8") as tf:
                            tf.write(json.dumps({
                                "type": "PLANNER_RESPONSE",
                                "content": "已在隔离 Worktree 完成显式会话修复并通过自测。"
                            }, ensure_ascii=False) + "\\n")
                    STATE["update_seq"] += 1
                    save_state()
                    self._send_json(200, {
                        "conversation": {
                            "id": cid,
                            "metadata": {"projectId": STATE["parent_project_id"]},
                            "state": {
                                "runState": "RUN_STATE_IDLE",
                                "updateTime": f"2026-12-01T10:00:{10 + STATE['update_seq']:02d}Z"
                            }
                        }
                    })
                    return

                if method == "UpdateConversation":
                    ann = body.get("annotations") or {}
                    if ann.get("archived") is True:
                        STATE["archived_ids"].append(body.get("conversationId"))
                        save_state()
                    self._send_json(200, {"ok": True})
                    return

                self._send_json(404, {"error": f"unknown method {method}"})

            def _send_json(self, code, obj):
                data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        class ReusableServer(socketserver.ThreadingTCPServer):
            allow_reuse_address = True

        with ReusableServer(("127.0.0.1", 0), Handler) as httpd:
            port = httpd.server_address[1]
            PORT_FILE.write_text(str(port), encoding="utf-8")
            httpd.serve_forever()
        """
        try TestSandbox.writeExecutableScript(script, to: serverScript)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3",
            serverScript.path,
            portFile.path,
            logURL.path,
            stateURL.path,
            brainPathLiteral,
            failCreate ? "1" : "0",
            worktreeFixFileName,
            worktreeFixContent,
            finalRunState
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()

        var port = 0
        for _ in 0..<50 {
            if let text = try? String(contentsOf: portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int(text), parsed > 0 {
                port = parsed
                break
            }
            usleep(50_000)
        }
        guard port > 0 else {
            process.terminate()
            throw WorktreeError.gitFailed("Mock ConversationService 启动超时")
        }
        return (process, port, logURL, stateURL)
    }

    private static func readLoggedRequests(from url: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }

    @Test func explicitDesktopSessionEndToEndCreatePollReviewAndMergeWithoutArchive() throws {
        let root = try TestSandbox.makeTempDir(prefix: "explicit-gui-e2e")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let brainRoot = root.appendingPathComponent("brain", isDirectory: true)
        let mockReviewAgy = root.appendingPathComponent("mock-review-agy.py")
        let reviewArgsFile = root.appendingPathComponent("review-args.json")

        let reviewScript = """
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        args = sys.argv[1:]
        Path("\(reviewArgsFile.path)").write_text(json.dumps(args, ensure_ascii=False), encoding="utf-8")
        assert "--agent" in args and "code-reviewer" in args
        content = (Path.cwd() / "app.txt").read_text(encoding="utf-8")
        if "99" in content:
            rep = {"verdict": "APPROVE", "summary": "显式会话修改经复审完全正确。", "findings": []}
        else:
            rep = {"verdict": "REQUEST_CHANGES", "summary": "未检测到预期修复", "findings": []}
        print(json.dumps({"event": "result", "result": {"response": json.dumps(rep, ensure_ascii=False)}}))
        """
        try TestSandbox.writeExecutableScript(reviewScript, to: mockReviewAgy)

        let server = try Self.startMockConversationServer(
            in: root,
            worktreeFixFileName: "app.txt",
            worktreeFixContent: "line1\nbuggy_value = 99\nline3\n",
            brainRoot: brainRoot
        )
        defer {
            AgyStreamParser.terminateProcessTree(rootPid: server.process.processIdentifier)
        }

        let endpoint = ConversationAPI.EndpointConfig(
            address: "127.0.0.1:\(server.port)",
            csrfToken: "mock-csrf-token",
            lsVersion: "desktop-hub-2.36"
        )
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockReviewAgy.path,
            endpointProvider: { endpoint },
            brainRoots: [brainRoot],
            explicitPollInterval: 0.1,
            explicitIdleGraceSeconds: 0.3
        )

        let req = ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-main-cid-001",
            title: "显式会话修复测试",
            goal: "将 buggy_value 修改为 99",
            findings: [
                ReviewFindingItem(id: "F1", severity: "major", title: "数值错误", file: "app.txt", line: "2", why: "应为99", fix: "改为99")
            ],
            model: "orchestrator:gemini-4-carbon-high",
            maxRounds: 2,
            autoMerge: false,
            modelLabel: "Gemini 4 Carbon (Orchestrator)"
        )
        let created = try runner.createJob(from: req)
        #expect(created.model == "orchestrator:gemini-4-carbon-high")
        #expect(created.modelLabel == "Gemini 4 Carbon (Orchestrator)")

        let finished = try #require(runner.executeJob(jobId: created.jobId))
        #expect(finished.state == .readyToMerge)
        #expect(finished.executionMode == "gui")
        #expect(finished.forkConversationId == "fork-gui-explicit-001")
        #expect(finished.projectId == "proj-desktop-777")
        #expect(finished.verdict == "APPROVE")
        #expect(finished.fixSummary.contains("已在隔离 Worktree 完成显式会话修复"))
        #expect(finished.progress.contains(where: { $0.contains("调用 edit_file") }))
        #expect(finished.progress.contains(where: { $0.contains("$ swift test") }))

        // 验证 CreateConversation 请求体契约：顶层 projectId/title/model/tags/prompt 且严禁含 parentConversationId
        let requests = Self.readLoggedRequests(from: server.logURL)
        let createReq = try #require(requests.first(where: { ($0["method"] as? String) == "CreateConversation" }))
        let createBody = try #require(createReq["body"] as? [String: Any])
        #expect(createBody["projectId"] as? String == "proj-desktop-777")
        #expect((createBody["title"] as? String)?.contains("🌿 [Fork \(created.jobId)]") == true)
        #expect(createBody["model"] as? String == "gemini-pro-orchestrator")
        #expect(createBody["parentConversationId"] == nil)
        let tags = (createBody["tags"] as? [String]) ?? []
        #expect(tags.contains("session-mesh"))
        #expect(tags.contains("fork-fix"))
        #expect(tags.contains("job:\(created.jobId)"))
        let promptArr = createBody["prompt"] as? [[String: Any]]
        let promptText = promptArr?.first?["text"] as? String ?? ""
        #expect(promptText.contains(finished.worktreePath))
        #expect(promptText.contains(finished.workspacePath))

        // 验证复审阶段传给 code-reviewer 的模型为 planner（而非带 orchestrator: 前缀）
        let reviewArgsData = try Data(contentsOf: reviewArgsFile)
        let reviewArgs = try #require(JSONSerialization.jsonObject(with: reviewArgsData) as? [String])
        let modelFlagIdx = try #require(reviewArgs.firstIndex(of: "--model"))
        #expect(reviewArgs[modelFlagIdx + 1] == "gemini-4-carbon-high")

        // 合入主仓库，并验证 gui 显式会话未被误调用 UpdateConversation(archived: true)
        let merged = try runner.mergeJob(jobId: created.jobId, strategy: "merge")
        #expect(merged.state == .merged)
        let mainContent = try String(contentsOf: repo.appendingPathComponent("app.txt"), encoding: .utf8)
        #expect(mainContent.contains("buggy_value = 99"))

        let allRequestsAfterMerge = Self.readLoggedRequests(from: server.logURL)
        let archiveCalls = allRequestsAfterMerge.filter { ($0["method"] as? String) == "UpdateConversation" }
        #expect(archiveCalls.isEmpty)
    }

    @Test func explicitDesktopMonitorOnlyFollowUpCommitsAndReReviews() throws {
        let root = try TestSandbox.makeTempDir(prefix: "explicit-monitor-only")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockReviewAgy = root.appendingPathComponent("mock-review-monitor.py")

        let reviewScript = """
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        content = (Path.cwd() / "app.txt").read_text(encoding="utf-8")
        if "2026" in content:
            rep = {"verdict": "APPROVE", "summary": "追加修复复审通过", "findings": []}
        else:
            rep = {
                "verdict": "REQUEST_CHANGES",
                "summary": "还需将值更新为 2026",
                "findings": [{
                    "id": "R1", "severity": "major", "category": "correctness",
                    "title": "未达到 2026", "file": "app.txt", "line": "2",
                    "why": "当前不是 2026", "fix": "更新为 2026"
                }]
            }
        print(json.dumps({"event": "result", "result": {"response": json.dumps(rep, ensure_ascii=False)}}))
        """
        try TestSandbox.writeExecutableScript(reviewScript, to: mockReviewAgy)

        let server = try Self.startMockConversationServer(
            in: root,
            worktreeFixFileName: "app.txt",
            worktreeFixContent: "line1\nbuggy_value = 50\nline3\n"
        )
        defer { AgyStreamParser.terminateProcessTree(rootPid: server.process.processIdentifier) }

        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(server.port)", csrfToken: "tok")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockReviewAgy.path,
            endpointProvider: { endpoint },
            explicitPollInterval: 0.1,
            explicitIdleGraceSeconds: 0.3
        )

        let created = try runner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            parentConversationId: "parent-main-cid-001",
            title: "追加监控测试",
            goal: "改为 2026"
        ))
        // 第 1 轮显式会话修改为 50 -> 复审打回进入 needs_attention
        let firstRound = try #require(runner.executeJob(jobId: created.jobId))
        #expect(firstRound.state == .needsAttention)
        #expect(firstRound.executionMode == "gui")
        #expect(firstRound.progress.contains(where: { $0.contains("请在显式 Fork 会话或下方继续追加修复") }))

        // 模拟用户在桌面端显式 Fork 会话继续把 worktree 中的 app.txt 改为 2026，然后调用 monitorOnly 监听并复审
        let wtApp = URL(fileURLWithPath: firstRound.worktreePath).appendingPathComponent("app.txt")
        try "line1\nbuggy_value = 2026\nline3\n".write(to: wtApp, atomically: true, encoding: .utf8)

        // 先让 server 写回内容时也保持 2026（避免 mock server 覆盖），所以用不覆写 worktree 的新 server 或直接复测
        let server2 = try Self.startMockConversationServer(
            in: root.appendingPathComponent("srv2", isDirectory: true),
            worktreeFixFileName: "app.txt",
            worktreeFixContent: "line1\nbuggy_value = 2026\nline3\n"
        )
        defer { AgyStreamParser.terminateProcessTree(rootPid: server2.process.processIdentifier) }
        let runner2 = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockReviewAgy.path,
            endpointProvider: { ConversationAPI.EndpointConfig(address: "127.0.0.1:\(server2.port)", csrfToken: "tok") },
            explicitPollInterval: 0.1,
            explicitIdleGraceSeconds: 0.3
        )
        let followUp = try runner2.sendFollowUp(jobId: created.jobId, message: "", runReview: true, monitorOnly: true)
        #expect(followUp.state == .readyToMerge)
        #expect(followUp.verdict == "APPROVE")
        #expect(followUp.rounds.count == 2)
    }

    @Test func explicitDesktopUnavailableFallsBackSmoothlyToCLIMode() throws {
        let root = try TestSandbox.makeTempDir(prefix: "explicit-fallback-cli")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let jobsURL = root.appendingPathComponent("state/fork-jobs.json")
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        let mockAgy = root.appendingPathComponent("mock-agy.py")

        let script = """
        #!/usr/bin/env python3
        import json, sys
        from pathlib import Path
        args = sys.argv[1:]
        if "--agent" in args and "code-reviewer" in args:
            rep = {"verdict": "APPROVE", "summary": "fallback ok", "findings": []}
            print(json.dumps({"event": "result", "result": {"response": json.dumps(rep)}}))
        else:
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 55\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "cli-fallback-01", "response": "cli done"}}))
        """
        try TestSandbox.writeExecutableScript(script, to: mockAgy)

        let server = try Self.startMockConversationServer(in: root, failCreate: true)
        defer {
            AgyStreamParser.terminateProcessTree(rootPid: server.process.processIdentifier)
        }
        let endpoint = ConversationAPI.EndpointConfig(address: "127.0.0.1:\(server.port)", csrfToken: "tok")
        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: jobsURL),
            worktreesRoot: wtRoot,
            agyExecutable: mockAgy.path,
            endpointProvider: { endpoint }
        )
        let created = try runner.createJob(from: ForkFixRequest(workspacePath: repo.path, goal: "fallback test"))
        let finished = try #require(runner.executeJob(jobId: created.jobId))
        #expect(finished.state == .readyToMerge)
        #expect(finished.executionMode == "cli")
        #expect(finished.forkConversationId == "cli-fallback-01")
        #expect(finished.progress.contains(where: { $0.contains("自动回退后台 CLI 模式") }))
    }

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

        // 1. 活跃 Fork 会话使用 edit_file 修改主工作区已有文件 -> deny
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

        // 2. 活跃 Fork 会话使用 mcp_agy-fast_fast_apply_edits（含相对路径 edits）指向主工作区 -> deny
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

        // 3. 活跃 Fork 会话使用 edit_file / mcp_agy-fast_fast_apply_edits 指向隔离 Worktree -> 放行 {}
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

        // 4. 非 Fork 普通会话修改主工作区 -> 零拦截 allow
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

        // 5. 已结案（merged）的 Fork 会话不再拦截
        _ = try store.update(jobId: "mf-guard01") { $0.state = .merged }
        #expect(HookHandlers.handleGuard(editMainInput, environment: [:], forkJobsURL: jobsURL) == "{\"decision\":\"allow\"}")
    }

    @Test func modelSpecArgumentsAndDesktopModelResolution() {
        let runner = ForkFixRunner()

        // Orchestrator + Claude Opus 5.5
        let fixClaudeArgs = runner.cliModelArguments(for: "orchestrator:claude-opus-5-5-high", forReview: false)
        #expect(fixClaudeArgs == [
            "--model", "gemini-pro-orchestrator",
            "--settings", "{\"orchestrator\":{\"planner\":\"claude-opus-5-5-high\"}}"
        ])
        let reviewClaudeArgs = runner.cliModelArguments(for: "orchestrator:claude-opus-5-5-high", forReview: true)
        #expect(reviewClaudeArgs == ["--model", "claude-opus-5-5-high"])

        // Orchestrator + Neon / Argon
        #expect(runner.cliModelArguments(for: "orchestrator:gemini-4-neon-high", forReview: false).prefix(2) == ["--model", "gemini-pro-orchestrator-neon"])
        #expect(runner.cliModelArguments(for: "orchestrator:gemini-4-argon-high", forReview: false).prefix(2) == ["--model", "gemini-pro-orchestrator-argon"])

        // 普通直连模型与占位值
        #expect(runner.cliModelArguments(for: "claude-sonnet-4-5", forReview: false) == ["--model", "claude-sonnet-4-5"])
        #expect(runner.cliModelArguments(for: "follow", forReview: false).isEmpty)
        #expect(runner.cliModelArguments(for: "orchestrator:default", forReview: false).isEmpty)

        // 桌面端模型 ID 解析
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

        // 1. AGY_CODE_REVIEW_NO_MCP=1 或 AGY_SESSION_MESH_ROLE=fork 严禁写入缓存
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

        // 2. 启动本地 Mock Hub 并持久化缓存
        let hubServer = try Self.startMockConversationServer(in: root)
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

        // 3. 无 Hub 标识的 CLI 临时 LS 不可覆盖仍存活的 Hub 缓存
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

        // 4. resolve 在无 Hub 标识的 CLI 环境下优先返回缓存的 Hub 端点，而在 Hub 环境下优先返回新 Hub 端点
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

    @Test func legacyForkJobsJSONDecodesWithNewOptionalFieldsNilAndProcessTreeTerminatesCleanly() throws {
        // 1. 旧版 fork-jobs.json（缺少 projectId/executionMode/modelLabel/childPid）100% 向后兼容解码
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
        #expect(decoded[0].modelLabel == nil)
        #expect(decoded[0].childPid == nil)

        // 2. terminateProcessTree 递归终止父子进程树，不留孤儿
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

        // 若任何路径错误穿透并调用了 agy 复审，则写标记文件以触发断言失败
        let forbiddenAgyScript = """
        #!/usr/bin/env python3
        import json
        from pathlib import Path
        Path("\(agyCalledMarker.path)").write_text("CALLED", encoding="utf-8")
        rep = {"verdict": "APPROVE", "summary": "should not run", "findings": []}
        print(json.dumps({"event": "result", "result": {"response": json.dumps(rep)}}))
        """
        try TestSandbox.writeExecutableScript(forbiddenAgyScript, to: mockAgy)

        // 1. 首轮 executeJob：桌面端 GetConversation 返回 RUN_STATE_CANCELLING
        let cancelServer1 = try Self.startMockConversationServer(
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

        // 2. 追加 monitorOnly (runReview: false)：写入半成品脏改动后收到 RUN_STATE_CANCELLING，
        // 严禁误提交并标为 readyToMerge，也严禁调用 agy
        let wtURL = URL(fileURLWithPath: abortedInitial.worktreePath)
        try "line1\nbuggy_value = partial_unverified\nline3\n".write(
            to: wtURL.appendingPathComponent("app.txt"),
            atomically: true,
            encoding: .utf8
        )

        let cancelServer2 = try Self.startMockConversationServer(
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
        // 验证未误执行 commitChangesIfNeeded，脏改动仍停留在工作树待人工确认
        let porcelain = try TestSandbox.git(["status", "--porcelain"], in: wtURL)
        #expect(porcelain.contains("app.txt"))
    }
}
