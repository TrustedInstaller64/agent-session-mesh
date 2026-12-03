import Foundation

public enum Doctor {
    public enum Status: String, Equatable {
        case pass = "PASS"
        case warning = "WARN"
        case failure = "FAIL"
    }

    public struct Check: Equatable {
        public let name: String
        public let status: Status
        public let detail: String

        public init(name: String, status: Status, detail: String) {
            self.name = name
            self.status = status
            self.detail = detail
        }
    }

    public struct Environment {
        public let runtimeRoot: URL
        public let runtimeBinaryURL: URL
        public let pluginDirectory: URL
        public let fileManager: FileManager

        public init(
            runtimeRoot: URL = AppPaths.runtimeRoot,
            runtimeBinaryURL: URL = AppPaths.installedBinaryURL,
            pluginDirectory: URL = AppPaths.userPluginDirectory,
            fileManager: FileManager = .default
        ) {
            self.runtimeRoot = runtimeRoot
            self.runtimeBinaryURL = runtimeBinaryURL
            self.pluginDirectory = pluginDirectory
            self.fileManager = fileManager
        }
    }

    public static func run(environment: Environment = Environment()) -> [Check] {
        [
            checkExecutable(name: "Git CLI", envKey: nil, candidates: ["/opt/homebrew/bin/git", "/usr/bin/git"], fallback: "git", required: true),
            checkExecutable(name: "Antigravity CLI (agy)", envKey: "AGY_SESSION_MESH_AGY_BIN", candidates: [AppPaths.homeDirectory.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"], fallback: "agy", required: true),
            checkExecutable(name: "GitHub CLI (gh)", envKey: nil, candidates: ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"], fallback: "gh", required: false),
            checkRuntimeDirectory(environment: environment),
            checkBinary(name: "Runtime binary", url: environment.runtimeBinaryURL, fm: environment.fileManager),
            checkPluginBundle(environment: environment),
            checkStateStore(environment: environment)
        ]
    }

    public static func formatReport(_ checks: [Check]) -> String {
        let lines = checks.map { "[\($0.status.rawValue)] \($0.name): \($0.detail)" }
        let fails = checks.filter { $0.status == .failure }.count
        let warns = checks.filter { $0.status == .warning }.count
        let summary = "Summary: \(checks.count) checks, \(fails) failed, \(warns) warnings"
        return (lines + [summary]).joined(separator: "\n")
    }

    public static func hasFailure(_ checks: [Check]) -> Bool {
        checks.contains { $0.status == .failure }
    }

    private static func checkExecutable(name: String, envKey: String?, candidates: [String], fallback: String, required: Bool) -> Check {
        if let path = Shell.resolveExecutable(envKey: envKey, candidates: candidates, fallbackName: fallback) {
            return Check(name: name, status: .pass, detail: path)
        }
        return Check(name: name, status: required ? .failure : .warning, detail: "未检测到可执行文件")
    }

    private static func checkRuntimeDirectory(environment: Environment) -> Check {
        let fm = environment.fileManager
        let root = environment.runtimeRoot
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else {
            return Check(name: "Runtime directory", status: .warning, detail: "尚未初始化：\(root.path)")
        }
        guard isDir.boolValue else {
            return Check(name: "Runtime directory", status: .failure, detail: "\(root.path) 不是目录")
        }
        guard let attrs = try? fm.attributesOfItem(atPath: root.path),
              let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue else {
            return Check(name: "Runtime directory", status: .warning, detail: "无法读取目录权限")
        }
        if mode & 0o077 != 0 {
            return Check(name: "Runtime directory", status: .warning, detail: "\(root.path) 权限为 \(String(mode, radix: 8))，应为 0700")
        }
        return Check(name: "Runtime directory", status: .pass, detail: "\(root.path) (0700)")
    }

    private static func checkBinary(name: String, url: URL, fm: FileManager) -> Check {
        guard fm.fileExists(atPath: url.path) else {
            return Check(name: name, status: .warning, detail: "未安装：\(url.path)")
        }
        guard fm.isExecutableFile(atPath: url.path) else {
            return Check(name: name, status: .failure, detail: "不可执行：\(url.path)")
        }
        return Check(name: name, status: .pass, detail: url.path)
    }

    private static func checkPluginBundle(environment: Environment) -> Check {
        let fm = environment.fileManager
        let dir = environment.pluginDirectory
        let required = ["plugin.json", "hooks.json", "mcp_config.json", "rules/AGENTS.md", "skills/session-mesh/SKILL.md", "bin/agy-session-mesh"]
        let missing = required.filter { !fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
        guard missing.isEmpty else {
            return Check(name: "Plugin bundle", status: .warning, detail: "缺少文件：\(missing.joined(separator: ", "))")
        }
        for jsonFile in ["plugin.json", "hooks.json", "mcp_config.json"] {
            let fileURL = dir.appendingPathComponent(jsonFile)
            guard let data = try? Data(contentsOf: fileURL),
                  (try? JSONSerialization.jsonObject(with: data)) != nil else {
                return Check(name: "Plugin bundle", status: .failure, detail: "\(jsonFile) 不是合法 JSON")
            }
        }
        return Check(name: "Plugin bundle", status: .pass, detail: dir.path)
    }

    private static func checkStateStore(environment: Environment) -> Check {
        let jobsURL = environment.runtimeRoot.appendingPathComponent("state/fork-jobs.json")
        guard environment.fileManager.fileExists(atPath: jobsURL.path) else {
            return Check(name: "Fork job store", status: .pass, detail: "空状态（尚未创建任务）")
        }
        guard let data = try? Data(contentsOf: jobsURL),
              let jobs = try? MeshJSON.makeDecoder().decode([ForkJobRecord].self, from: data) else {
            return Check(name: "Fork job store", status: .failure, detail: "\(jobsURL.path) JSON 解析失败")
        }
        return Check(name: "Fork job store", status: .pass, detail: "\(jobs.count) 条任务记录有效")
    }
}
