import Foundation

public enum InstallMode: Equatable {
    case apply
    case dryRun
    case check
}

public enum InstallScope: String, CaseIterable, Equatable {
    case user
    case project
}

public struct InstallPlan: Equatable {
    public let scope: InstallScope
    public let pluginDirectory: URL
    public let runtimeBinaryURL: URL
    public let pluginBinaryURL: URL
    public let isInstalled: Bool
    public let notes: [String]
}

public final class Installer {
    public let scope: InstallScope
    public let projectRoot: URL
    public let binarySource: URL
    public let runtimeBinaryURL: URL
    public let pluginDirectory: URL
    public let backupRoot: URL
    public let fileManager: FileManager

    public static var defaultBinarySource: URL {
        Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    }

    public init(
        scope: InstallScope = .user,
        projectRoot: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        binarySource: URL = Installer.defaultBinarySource,
        runtimeBinaryURL: URL = AppPaths.installedBinaryURL,
        pluginDirectory: URL? = nil,
        backupRoot: URL = AppPaths.backupDirectory,
        fileManager: FileManager = .default
    ) {
        self.scope = scope
        self.projectRoot = projectRoot
        self.binarySource = binarySource
        self.runtimeBinaryURL = runtimeBinaryURL
        self.pluginDirectory = pluginDirectory ?? (
            scope == .user
                ? AppPaths.userPluginDirectory
                : AppPaths.projectPluginDirectory(for: projectRoot)
        )
        self.backupRoot = backupRoot
        self.fileManager = fileManager
    }

    public func install(mode: InstallMode) throws -> InstallPlan {
        let pluginBin = pluginDirectory.appendingPathComponent("bin/agy-session-mesh")
        let installedNow = checkInstalled(pluginBinaryURL: pluginBin)
        if mode == .check {
            return InstallPlan(
                scope: scope,
                pluginDirectory: pluginDirectory,
                runtimeBinaryURL: runtimeBinaryURL,
                pluginBinaryURL: pluginBin,
                isInstalled: installedNow,
                notes: [installedNow ? "status: installed" : "status: incomplete or not installed"]
            )
        }
        if mode == .dryRun {
            return InstallPlan(
                scope: scope,
                pluginDirectory: pluginDirectory,
                runtimeBinaryURL: runtimeBinaryURL,
                pluginBinaryURL: pluginBin,
                isInstalled: installedNow,
                notes: [
                    "dry-run: will install runtime binary -> \(runtimeBinaryURL.path)",
                    "dry-run: will populate Antigravity plugin -> \(pluginDirectory.path)"
                ]
            )
        }

        try AppPaths.ensureRuntimeDirectories()
        var notes: [String] = []
        if let backupPath = try backupExistingPluginIfNeeded() {
            notes.append("backup: \(backupPath)")
        }

        try installBinaryIfDistinct(from: binarySource, to: runtimeBinaryURL)
        try installBinaryIfDistinct(from: binarySource, to: pluginBin)
        try writePluginBundle(to: pluginDirectory)
        notes.append("status: installed successfully")
        return InstallPlan(
            scope: scope,
            pluginDirectory: pluginDirectory,
            runtimeBinaryURL: runtimeBinaryURL,
            pluginBinaryURL: pluginBin,
            isInstalled: true,
            notes: notes
        )
    }

    public func uninstall(mode: InstallMode) throws -> InstallPlan {
        let pluginBin = pluginDirectory.appendingPathComponent("bin/agy-session-mesh")
        let exists = fileManager.fileExists(atPath: pluginDirectory.path)
        if mode == .check || mode == .dryRun {
            return InstallPlan(
                scope: scope,
                pluginDirectory: pluginDirectory,
                runtimeBinaryURL: runtimeBinaryURL,
                pluginBinaryURL: pluginBin,
                isInstalled: exists,
                notes: [exists ? "target exists and will be removed" : "target does not exist"]
            )
        }
        var notes: [String] = []
        if exists {
            if let backupPath = try backupExistingPluginIfNeeded() {
                notes.append("backup: \(backupPath)")
            }
            try fileManager.removeItem(at: pluginDirectory)
            notes.append("removed plugin directory: \(pluginDirectory.path)")
        } else {
            notes.append("plugin directory already absent")
        }
        return InstallPlan(
            scope: scope,
            pluginDirectory: pluginDirectory,
            runtimeBinaryURL: runtimeBinaryURL,
            pluginBinaryURL: pluginBin,
            isInstalled: false,
            notes: notes
        )
    }

    public func writePluginBundle(to directory: URL) throws {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let files: [(String, String)] = [
            ("plugin.json", PluginAssets.pluginJSON),
            ("hooks.json", PluginAssets.hooksJSON),
            ("mcp_config.json", PluginAssets.mcpConfigJSON),
            ("assets/logo.svg", PluginAssets.logoSVG),
            ("rules/AGENTS.md", PluginAssets.rulesAgentsMarkdown),
            ("skills/session-mesh/SKILL.md", PluginAssets.skillMarkdown)
        ]
        for (rel, content) in files {
            let dst = directory.appendingPathComponent(rel)
            try AtomicFile.write(Data(content.utf8), to: dst, filePermissions: 0o644, directoryPermissions: 0o755)
        }
    }

    private func installBinaryIfDistinct(from source: URL, to destination: URL) throws {
        let resolvedSrc = source.resolvingSymlinksInPath().path
        let resolvedDst = destination.resolvingSymlinksInPath().path
        guard resolvedSrc != resolvedDst else {
            try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
            return
        }
        try AtomicFile.copyAtomically(from: source, to: destination, filePermissions: 0o755, directoryPermissions: 0o755)
    }

    private func backupExistingPluginIfNeeded() throws -> String? {
        guard fileManager.fileExists(atPath: pluginDirectory.path) else { return nil }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dest = backupRoot.appendingPathComponent("plugin-\(stamp)", isDirectory: true)
        try fileManager.createDirectory(at: backupRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fileManager.copyItem(at: pluginDirectory, to: dest)
        return dest.path
    }

    private func checkInstalled(pluginBinaryURL: URL) -> Bool {
        let required = [
            runtimeBinaryURL,
            pluginBinaryURL,
            pluginDirectory.appendingPathComponent("plugin.json"),
            pluginDirectory.appendingPathComponent("hooks.json"),
            pluginDirectory.appendingPathComponent("mcp_config.json"),
            pluginDirectory.appendingPathComponent("rules/AGENTS.md"),
            pluginDirectory.appendingPathComponent("skills/session-mesh/SKILL.md")
        ]
        return required.allSatisfy { fileManager.fileExists(atPath: $0.path) }
            && fileManager.isExecutableFile(atPath: runtimeBinaryURL.path)
            && fileManager.isExecutableFile(atPath: pluginBinaryURL.path)
    }
}
