import Foundation

public enum AppPaths {
    public static var homeDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    public static var runtimeRoot: URL {
        if let custom = ProcessInfo.processInfo.environment["AGY_SESSION_MESH_HOME"],
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("session-mesh", isDirectory: true)
    }

    public static var binDirectory: URL {
        runtimeRoot.appendingPathComponent("bin", isDirectory: true)
    }

    public static var headlessBinDirectory: URL {
        runtimeRoot.appendingPathComponent("headless-bin", isDirectory: true)
    }

    public static var installedBinaryURL: URL {
        binDirectory.appendingPathComponent("agy-session-mesh")
    }

    public static var stateDirectory: URL {
        runtimeRoot.appendingPathComponent("state", isDirectory: true)
    }

    public static var rosterFileURL: URL {
        stateDirectory.appendingPathComponent("hook-roster.json")
    }

    public static var forkJobsFileURL: URL {
        stateDirectory.appendingPathComponent("fork-jobs.json")
    }

    public static var lsEndpointFileURL: URL {
        stateDirectory.appendingPathComponent("ls-endpoint.json")
    }

    public static var patchesDirectory: URL {
        stateDirectory.appendingPathComponent("patches", isDirectory: true)
    }

    public static var pipesDirectory: URL {
        stateDirectory.appendingPathComponent("pipes", isDirectory: true)
    }

    public static var worktreesDirectory: URL {
        runtimeRoot.appendingPathComponent("worktrees", isDirectory: true)
    }

    public static var backupDirectory: URL {
        runtimeRoot.appendingPathComponent("backup", isDirectory: true)
    }

    public static var logDirectory: URL {
        runtimeRoot.appendingPathComponent("logs", isDirectory: true)
    }

    public static var errorLogURL: URL {
        logDirectory.appendingPathComponent("errors.log")
    }

    public static var userPluginDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["AGY_SESSION_MESH_PLUGIN_DIR"],
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent(".gemini/config/plugins/agy-session-mesh", isDirectory: true)
    }

    public static func projectPluginDirectory(for projectRoot: URL) -> URL {
        projectRoot
            .appendingPathComponent(".agents/plugins/agy-session-mesh", isDirectory: true)
    }

    public static var brainRoots: [URL] {
        let gemini = homeDirectory.appendingPathComponent(".gemini", isDirectory: true)
        return [
            gemini.appendingPathComponent("antigravity/brain", isDirectory: true),
            gemini.appendingPathComponent("antigravity-cli/brain", isDirectory: true),
            gemini.appendingPathComponent("antigravity-ide/brain", isDirectory: true)
        ]
    }

    public static func ensureRuntimeDirectories() throws {
        let fm = FileManager.default
        let dirs = [
            runtimeRoot, binDirectory, headlessBinDirectory, stateDirectory,
            patchesDirectory, pipesDirectory, worktreesDirectory, backupDirectory, logDirectory
        ]
        for dir in dirs {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }
}
