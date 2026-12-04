import Foundation
@testable import SessionMeshCore

enum MockConversationServer {
    static func start(
        in root: URL,
        worktreeFixFileName: String = "app.txt",
        worktreeFixContent: String = "line1\nbuggy_value = 99\nline3\n",
        brainRoot: URL? = nil,
        failCreate: Bool = false,
        finalRunState: String = "RUN_STATE_IDLE",
        acceptAgentMessages: Bool = false
    ) throws -> (process: Process, port: Int, logURL: URL, stateURL: URL) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let portFile = root.appendingPathComponent("mock-ls-port.txt")
        let logURL = root.appendingPathComponent("mock-ls-requests.jsonl")
        let stateURL = root.appendingPathComponent("mock-ls-state.json")
        let serverScript = root.appendingPathComponent("mock-ls-server.py")

        let brainPathLiteral = brainRoot?.path ?? ""
        let script = """
        #!/usr/bin/env python3
        import http.server, json, re, socketserver, sys
        from pathlib import Path

        PORT_FILE, LOG_FILE, STATE_FILE = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
        BRAIN_ROOT = Path(sys.argv[4]) if sys.argv[4] else None
        FAIL_CREATE = (sys.argv[5] == "1")
        FIX_FILE, FIX_CONTENT, FINAL_RUN_STATE = sys.argv[6], sys.argv[7], sys.argv[8]
        ACCEPT_AGENT_MSG = (sys.argv[9] == "1")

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
                        "conversations": [{
                            "id": STATE["parent_cid"],
                            "metadata": {"projectId": STATE["parent_project_id"]},
                            "runState": "RUN_STATE_IDLE"
                        }]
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
                                "state": {"runState": "RUN_STATE_IDLE", "updateTime": "2026-12-01T10:00:00Z"}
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
                                "state": {"runState": "RUN_STATE_RUNNING", "updateTime": "2026-12-01T10:00:05Z"}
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
                        (Path(wt) / FIX_FILE).write_text(FIX_CONTENT, encoding="utf-8")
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

                if ACCEPT_AGENT_MSG and method in ("SendAgentMessage", "SendUserCascadeMessage"):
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
            PORT_FILE.write_text(str(httpd.server_address[1]), encoding="utf-8")
            httpd.serve_forever()
        """
        try TestSandbox.writeExecutableScript(script, to: serverScript)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "python3", serverScript.path, portFile.path, logURL.path, stateURL.path,
            brainPathLiteral, failCreate ? "1" : "0", worktreeFixFileName, worktreeFixContent, finalRunState,
            acceptAgentMessages ? "1" : "0"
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

    static func readLoggedRequests(from url: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return obj
        }
    }
}
