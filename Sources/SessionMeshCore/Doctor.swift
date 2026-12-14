import CryptoKit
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
        public let referenceBinaryURL: URL?
        public let fileManager: FileManager

        public init(
            runtimeRoot: URL = AppPaths.runtimeRoot,
            runtimeBinaryURL: URL = AppPaths.installedBinaryURL,
            pluginDirectory: URL = AppPaths.userPluginDirectory,
            referenceBinaryURL: URL? = Doctor.defaultReferenceBinaryURL(),
            fileManager: FileManager = .default
        ) {
            self.runtimeRoot = runtimeRoot
            self.runtimeBinaryURL = runtimeBinaryURL
            self.pluginDirectory = pluginDirectory
            self.referenceBinaryURL = referenceBinaryURL
            self.fileManager = fileManager
        }
    }

    public static func defaultReferenceBinaryURL() -> URL? {
        let candidate = Installer.defaultBinarySource
        guard candidate.lastPathComponent == "agy-session-mesh",
              FileManager.default.isExecutableFile(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256File(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return sha256Hex(data)
    }

    public static func run(environment: Environment = Environment()) -> [Check] {
        [
            checkExecutable(name: "Git CLI", envKey: nil, candidates: ["/opt/homebrew/bin/git", "/usr/bin/git"], fallback: "git", required: true),
            checkExecutable(name: "Antigravity CLI (agy)", envKey: "AGY_SESSION_MESH_AGY_BIN", candidates: [AppPaths.homeDirectory.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"], fallback: "agy", required: true),
            checkExecutable(name: "GitHub CLI (gh)", envKey: nil, candidates: ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"], fallback: "gh", required: false),
            checkRuntimeDirectory(environment: environment),
            checkBinary(name: "Runtime binary", url: environment.runtimeBinaryURL, fm: environment.fileManager),
            checkPluginBundle(environment: environment),
            checkArtifactIntegrity(environment: environment),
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

    private static func checkArtifactIntegrity(environment: Environment) -> Check {
        let fm = environment.fileManager
        let pluginBinURL = environment.pluginDirectory.appendingPathComponent("bin/agy-session-mesh")
        let hooksURL = environment.pluginDirectory.appendingPathComponent("hooks.json")
        let rulesURL = environment.pluginDirectory.appendingPathComponent("rules/AGENTS.md")
        let skillURL = environment.pluginDirectory.appendingPathComponent("skills/session-mesh/SKILL.md")

        guard fm.fileExists(atPath: environment.runtimeBinaryURL.path),
              fm.fileExists(atPath: pluginBinURL.path),
              fm.fileExists(atPath: hooksURL.path),
              fm.fileExists(atPath: rulesURL.path),
              fm.fileExists(atPath: skillURL.path) else {
            return Check(name: "Artifact SHA-256", status: .warning, detail: "尚未完成完整安装，跳过漂移校验")
        }
        guard let runtimeHash = sha256File(at: environment.runtimeBinaryURL),
              let pluginBinHash = sha256File(at: pluginBinURL) else {
            return Check(name: "Artifact SHA-256", status: .failure, detail: "无法计算已安装二进制的 SHA-256")
        }
        if runtimeHash != pluginBinHash {
            return Check(
                name: "Artifact SHA-256",
                status: .failure,
                detail: "运行时二进制 (\(runtimeHash.prefix(12))) 与插件二进制 (\(pluginBinHash.prefix(12))) SHA-256 漂移不一致，请执行 make install"
            )
        }
        if let refURL = environment.referenceBinaryURL,
           fm.fileExists(atPath: refURL.path),
           let refHash = sha256File(at: refURL),
           refHash != runtimeHash {
            return Check(
                name: "Artifact SHA-256",
                status: .failure,
                detail: "构建二进制 (\(refHash.prefix(12))) 与已安装二进制 (\(runtimeHash.prefix(12))) SHA-256 漂移，请执行 make install"
            )
        }
        let assetSpecs: [(String, URL, String)] = [
            ("hooks.json", hooksURL, PluginAssets.hooksJSON),
            ("rules/AGENTS.md", rulesURL, PluginAssets.rulesAgentsMarkdown),
            ("skills/session-mesh/SKILL.md", skillURL, PluginAssets.skillMarkdown)
        ]
        var hashes: [String: String] = [:]
        for (label, fileURL, expectedContent) in assetSpecs {
            guard let installedHash = sha256File(at: fileURL) else {
                return Check(name: "Artifact SHA-256", status: .failure, detail: "无法计算已安装 \(label) 的 SHA-256")
            }
            let expectedHash = sha256Hex(Data(expectedContent.utf8))
            if installedHash != expectedHash {
                return Check(
                    name: "Artifact SHA-256",
                    status: .failure,
                    detail: "已安装 \(label) (\(installedHash.prefix(12))) 与期望 (\(expectedHash.prefix(12))) SHA-256 漂移不一致，请执行 make install"
                )
            }
            hashes[label] = installedHash
        }
        let hooksShort = hashes["hooks.json"]?.prefix(12) ?? ""
        let rulesShort = hashes["rules/AGENTS.md"]?.prefix(12) ?? ""
        let skillShort = hashes["skills/session-mesh/SKILL.md"]?.prefix(12) ?? ""
        return Check(
            name: "Artifact SHA-256",
            status: .pass,
            detail: "bin=\(runtimeHash.prefix(12)) hooks=\(hooksShort) rules=\(rulesShort) skill=\(skillShort)"
        )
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
