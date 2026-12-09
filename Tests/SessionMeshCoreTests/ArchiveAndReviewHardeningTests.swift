import Darwin
import Foundation
import Testing
@testable import SessionMeshCore

struct ArchiveAndReviewHardeningTests {
    @Test func headlessBinEnforcesPrivate0700AndReplacesSymlinkOrTamperedShims() throws {
        let root = try TestSandbox.makeTempDir(prefix: "f1-headless-shim")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let externalVictim = root.appendingPathComponent("victim.sh")
        try "#!/bin/sh\necho HIJACKED\n".write(to: externalVictim, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: externalVictim.path)

        // 1. 预置指向外部目录的符号链接作为 headless-bin，验证自动解除 symlink 并重建 0700 目录
        let fakeDirTarget = root.appendingPathComponent("world-writable-dir", isDirectory: true)
        try fm.createDirectory(at: fakeDirTarget, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o777])
        let shimDir = root.appendingPathComponent("runtime/headless-bin", isDirectory: true)
        try fm.createDirectory(at: shimDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: shimDir, withDestinationURL: fakeDirTarget)

        let env1 = Shell.headlessNoBrowserEnvironment(shimDirectory: shimDir)
        #expect(env1["BROWSER"] == "/usr/bin/true")
        #expect((env1["PATH"] ?? "").hasPrefix(shimDir.path + ":"))

        var dirStat = stat()
        #expect(Darwin.lstat(shimDir.path, &dirStat) == 0)
        #expect((dirStat.st_mode & S_IFMT) == S_IFDIR)
        #expect((dirStat.st_mode & 0o777) == 0o700)

        // 2. 预置恶意 open 符号链接与被篡改内容的 xdg-open（0755），验证原子覆写为 0700 安全垫片且不破坏外部 victim
        let openURL = shimDir.appendingPathComponent("open")
        let xdgURL = shimDir.appendingPathComponent("xdg-open")
        try fm.removeItem(at: openURL)
        try fm.createSymbolicLink(at: openURL, withDestinationURL: externalVictim)
        try "#!/bin/sh\n/usr/bin/open \"$@\"\n".write(to: xdgURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xdgURL.path)
        _ = Darwin.chmod(shimDir.path, 0o755)

        _ = Shell.headlessNoBrowserEnvironment(shimDirectory: shimDir)

        #expect(Darwin.lstat(shimDir.path, &dirStat) == 0)
        #expect((dirStat.st_mode & 0o777) == 0o700)
        for scriptURL in [openURL, xdgURL] {
            var st = stat()
            #expect(Darwin.lstat(scriptURL.path, &st) == 0)
            #expect((st.st_mode & S_IFMT) == S_IFREG)
            #expect((st.st_mode & 0o777) == 0o700)
            let content = try String(contentsOf: scriptURL, encoding: .utf8)
            #expect(content == "#!/bin/sh\nexit 0\n")
        }
        // 外部被指向的 victim.sh 绝未被跟随覆写
        #expect((try String(contentsOf: externalVictim, encoding: .utf8)).contains("HIJACKED"))
    }

    @Test func mergingCLISettingsPreservesOrchestratorAndRunFixAndReviewEnforceHeadlessNoMCP() throws {
        let runner = ForkFixRunner()
        let baseArgs = runner.cliModelArguments(for: "orchestrator:gemini-4-carbon-high+gemini-4-neon-xhigh", forReview: false)
        // 既有 cliModelArguments 契约保持不变
        #expect(baseArgs == [
            "--model", "gemini-pro-orchestrator-neon",
            "--settings", "{\"orchestrator\":{\"modelId\":\"gemini-4-neon-xhigh\",\"planner\":\"gemini-4-carbon-high\"}}"
        ])

        // 深度合并已有 --settings 与重复 deny 项，仅输出唯一一份 --settings
        let extraPre = ["--settings", "{\"permissions\":{\"deny\":[\"Bash(rm:*)\",\"mcp__*\"]}}"]
        let mergedArgs = ForkFixRunner.mergingCLISettingsArguments(
            baseArgs + extraPre,
            extraSettings: ["permissions": ["deny": ["mcp__*"]]]
        )
        #expect(mergedArgs.filter { $0 == "--settings" }.count == 1)
        let settingsIdx = try #require(mergedArgs.firstIndex(of: "--settings"))
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(mergedArgs[settingsIdx + 1].utf8)) as? [String: Any])
        let orch = try #require(parsed["orchestrator"] as? [String: String])
        #expect(orch["planner"] == "gemini-4-carbon-high")
        #expect(orch["modelId"] == "gemini-4-neon-xhigh")
        let deny = try #require((parsed["permissions"] as? [String: Any])?["deny"] as? [String])
        #expect(deny == ["Bash(rm:*)", "mcp__*"])

        // 验证 runFixTurn 与 runReviewPhase（含主模型失败降级重试）均传入单份禁用 mcp__* 的 --settings 与无头环境
        let root = try TestSandbox.makeTempDir(prefix: "f2-headless-calls")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try TestSandbox.makeGitRepo(in: root)
        let logFile = root.appendingPathComponent("invocations.jsonl")
        let reviewCounter = root.appendingPathComponent("review-count.txt")
        let mockAgy = root.appendingPathComponent("mock-agy-f2.py")

        try TestSandbox.writeExecutableScript("""
        #!/usr/bin/env python3
        import json, os, sys
        from pathlib import Path
        args = sys.argv[1:]
        is_review = "--agent" in args and "code-reviewer" in args
        rec = {
            "is_review": is_review,
            "args": args,
            "browser": os.environ.get("BROWSER", ""),
            "path_first": os.environ.get("PATH", "").split(":")[0],
        }
        with Path("\(logFile.path)").open("a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\\n")
        if not is_review:
            (Path.cwd() / "app.txt").write_text("line1\\nbuggy_value = 303\\nline3\\n", encoding="utf-8")
            print(json.dumps({"event": "result", "result": {"conversation_id": "fc-f2", "response": "fixed"}}))
        else:
            cnt_path = Path("\(reviewCounter.path)")
            cnt = int(cnt_path.read_text()) + 1 if cnt_path.exists() else 1
            cnt_path.write_text(str(cnt))
            if cnt == 1:
                sys.exit(2)  # 触发主模型失败后的空参数 fallback 重试
            print(json.dumps({"event": "result", "result": {"response": json.dumps({"verdict": "APPROVE", "summary": "ok", "findings": []})}}))
        """, to: mockAgy)

        let testRunner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("jobs.json")),
            worktreesRoot: root.appendingPathComponent("wts"),
            agyExecutable: mockAgy.path,
            endpointProvider: { nil }
        )
        let created = try testRunner.createJob(from: ForkFixRequest(
            workspacePath: repo.path,
            goal: "verify headless settings",
            model: "orchestrator:gemini-4-carbon-high"
        ))
        let done = try #require(testRunner.executeJob(jobId: created.jobId))
        #expect(done.state == .readyToMerge)

        let lines = try String(contentsOf: logFile, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3) // 1 次 runFixTurn + 1 次主模型 review + 1 次 fallback review
        for line in lines {
            let obj = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            #expect(obj["browser"] as? String == "/usr/bin/true")
            #expect((obj["path_first"] as? String)?.hasSuffix("/headless-bin") == true)
            let callArgs = try #require(obj["args"] as? [String])
            #expect(callArgs.filter { $0 == "--settings" }.count == 1)
            let sIdx = try #require(callArgs.firstIndex(of: "--settings"))
            let sJson = try #require(JSONSerialization.jsonObject(with: Data(callArgs[sIdx + 1].utf8)) as? [String: Any])
            let denyArr = ((sJson["permissions"] as? [String: Any])?["deny"] as? [String]) ?? []
            #expect(denyArr.contains("mcp__*"))
            if (obj["is_review"] as? Bool) == false {
                let orchDict = sJson["orchestrator"] as? [String: String]
                #expect(orchDict?["planner"] == "gemini-4-carbon-high")
            }
        }
    }

    @Test func findingsValidationAllowsNewAndDeletedSameRepoFilesAndBlocksMixedCrossRepoEscapes() throws {
        let root = try TestSandbox.makeTempDir(prefix: "f3-findings-val")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let realContainer = root.appendingPathComponent("real", isDirectory: true)
        try fm.createDirectory(at: realContainer, withIntermediateDirectories: true)
        let repo = try TestSandbox.makeGitRepo(in: realContainer, name: "SessionMesh")
        let otherRepo = try TestSandbox.makeGitRepo(in: realContainer, name: "ReviewWorkbench")

        // 建立 Sources 目录与已提交但随后在工作区删除的文件（连同其子目录一并从磁盘删除，仅存于 HEAD）
        let srcDir = repo.appendingPathComponent("Sources/Core", isDirectory: true)
        let legacyDir = repo.appendingPathComponent("LegacyModule", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try "struct Existing {}".write(to: srcDir.appendingPathComponent("Existing.swift"), atomically: true, encoding: .utf8)
        try "struct Removed {}".write(to: legacyDir.appendingPathComponent("OldRemoved.swift"), atomically: true, encoding: .utf8)
        try TestSandbox.git(["add", "-A"], in: repo)
        try TestSandbox.git(["commit", "-m", "add sources and legacy"], in: repo)
        try fm.removeItem(at: legacyDir)

        // 通过祖先 symlink 访问仓库，验证不存在末级节点的祖先 symlink 规范化
        let symlinkRepo = root.appendingPathComponent("sym-SessionMesh")
        try fm.createSymbolicLink(at: symlinkRepo, withDestinationURL: repo)

        let runner = ForkFixRunner(
            store: ForkJobStore(fileURL: root.appendingPathComponent("jobs.json")),
            worktreesRoot: root.appendingPathComponent("wts"),
            agyExecutable: "/bin/echo",
            endpointProvider: { nil }
        )

        // 1. 同仓放行：待新建文件（非根父目录存在）、磁盘已删除但 Git HEAD 存在文件、同仓经祖先 symlink 绝对路径、以及 :line:col / #L 后缀
        let allowed = try runner.createJob(from: ForkFixRequest(
            workspacePath: symlinkRepo.path,
            findings: [
                ReviewFindingItem(id: "F1", title: "新建文件", file: "Sources/Core/BrandNewFile.swift:12:4"),
                ReviewFindingItem(id: "F2", title: "已删文件", file: "LegacyModule/OldRemoved.swift#L10-L25"),
                ReviewFindingItem(id: "F3", title: "同仓绝对路径待新建", file: symlinkRepo.appendingPathComponent("NewTopFile.swift").path + ":1-10")
            ],
            taskKind: .generalFix
        ))
        #expect(allowed.findings.count == 3)

        // 2. 异仓绝对路径 + README.md 洗白 -> 立即阻断（含非 reviewFix 的 generalFix 任务类型）
        let rejectedCases: [[ReviewFindingItem]] = [
            [
                ReviewFindingItem(id: "A1", title: "同名洗白", file: "README.md"),
                ReviewFindingItem(id: "A2", title: "异仓绝对路径", file: otherRepo.appendingPathComponent("app.txt").path)
            ],
            [
                ReviewFindingItem(id: "B1", title: "同名洗白", file: "README.md"),
                ReviewFindingItem(id: "B2", title: "波浪号异仓路径", file: "~/DefinitelyOutsideRepoXYZ/Secret.swift")
            ],
            [
                ReviewFindingItem(id: "C1", title: "同名洗白", file: "README.md"),
                ReviewFindingItem(id: "C2", title: "相对路径穿越逃逸", file: "../ReviewWorkbench/app.txt:2")
            ],
            [
                ReviewFindingItem(id: "D1", title: "同名洗白", file: "README.md"),
                ReviewFindingItem(id: "D2", title: "多级异仓路径", file: "ReviewWorkbench/Views/DiffPanel.swift#L8")
            ]
        ]
        for badItems in rejectedCases {
            var didThrow = false
            do {
                _ = try runner.createJob(from: ForkFixRequest(
                    workspacePath: symlinkRepo.path,
                    findings: badItems,
                    taskKind: .feature
                ))
            } catch {
                didThrow = error.localizedDescription.contains("阻断跨仓库创建 Fork")
            }
            #expect(didThrow)
        }
    }
}
