import Darwin
import Foundation

public enum Shell {
    public struct RunResult: Equatable {
        public let status: Int32
        public let stdout: String
        public let stderr: String
        public let timedOut: Bool

        public init(status: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
            self.timedOut = timedOut
        }
    }

    public struct RunDataResult: Equatable {
        public let status: Int32
        public let stdoutData: Data
        public let stderrData: Data
        public let timedOut: Bool

        public var stdout: String { String(decoding: stdoutData, as: UTF8.self) }
        public var stderr: String { String(decoding: stderrData, as: UTF8.self) }
    }

    /// 解除 macOS LaunchAgent 后台进程禁止按需物化 iCloud Dataless 文件的策略（避免 git mmap 报 Operation canceled）。
    public static func enableDatalessMaterialization() {
        // IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES = 3, IOPOL_SCOPE_PROCESS = 0, IOPOL_MATERIALIZE_DATALESS_FILES_ON = 2
        _ = Darwin.setiopolicy_np(3, 0, 2)
    }

    public static func defaultEnvironment(overrides: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = AppPaths.homeDirectory.path
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(home)/.local/bin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(extraPath):\(existing)"
        } else {
            env["PATH"] = extraPath
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GH_PROMPT_DISABLED"] = "1"
        for (k, v) in overrides {
            env[k] = v
        }
        return env
    }

    /// 无头子进程专用环境：设置 BROWSER=/usr/bin/true 并在 PATH 最前注入空操作 open/xdg-open 垫片，物理阻断后台审查子进程唤醒浏览器弹窗。
    public static func headlessNoBrowserEnvironment(overrides: [String: String] = [:]) -> [String: String] {
        let shimDir = URL(fileURLWithPath: "/tmp/agy-session-mesh-headless-bin", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: shimDir, withIntermediateDirectories: true)
        let shimContent = "#!/bin/sh\nexit 0\n"
        for name in ["open", "xdg-open"] {
            let scriptURL = shimDir.appendingPathComponent(name)
            if !fm.isExecutableFile(atPath: scriptURL.path) {
                try? shimContent.write(to: scriptURL, atomically: true, encoding: .utf8)
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
            }
        }
        var env = defaultEnvironment(overrides: overrides)
        let existingPath = env["PATH"] ?? ""
        env["PATH"] = existingPath.isEmpty ? shimDir.path : "\(shimDir.path):\(existingPath)"
        env["BROWSER"] = "/usr/bin/true"
        return env
    }

    public static func resolveExecutable(
        envKey: String? = nil,
        candidates: [String],
        fallbackName: String? = nil
    ) -> String? {
        let fm = FileManager.default
        if let envKey,
           let value = ProcessInfo.processInfo.environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty,
           fm.isExecutableFile(atPath: value) {
            return value
        }
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let fallbackName,
           let res = run(executable: "/usr/bin/which", arguments: [fallbackName], timeout: 5.0),
           res.status == 0 {
            let found = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !found.isEmpty, fm.isExecutableFile(atPath: found) {
                return found
            }
        }
        return nil
    }

    public static func run(
        executable: String,
        arguments: [String],
        in directory: String? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval? = nil
    ) -> RunResult? {
        guard let raw = runData(
            executable: executable,
            arguments: arguments,
            in: directory,
            environment: environment,
            stdinData: stdinData,
            timeout: timeout
        ) else {
            return nil
        }
        return RunResult(
            status: raw.status,
            stdout: raw.stdout,
            stderr: raw.stderr,
            timedOut: raw.timedOut
        )
    }

    public static func runData(
        executable: String,
        arguments: [String],
        in directory: String? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval? = nil
    ) -> RunDataResult? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? defaultEnvironment()
        if let directory {
            process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        }
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdinPipe = stdinData != nil ? Pipe() : nil
        process.standardInput = stdinPipe ?? FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let group = DispatchGroup()
        let stdoutBox = DataBox()
        let stderrBox = DataBox()
        drain(stdoutPipe, into: stdoutBox, group: group)
        drain(stderrPipe, into: stderrBox, group: group)

        if let stdinPipe, let stdinData {
            let writer = Thread {
                let handle = stdinPipe.fileHandleForWriting
                try? handle.write(contentsOf: stdinData)
                try? handle.close()
            }
            writer.name = "agy-session-mesh-stdin"
            writer.start()
        }

        var timedOut = false
        if let timeout, timeout > 0 {
            let sem = DispatchSemaphore(value: 0)
            let waiter = Thread {
                process.waitUntilExit()
                sem.signal()
            }
            waiter.start()
            if sem.wait(timeout: .now() + timeout) == .timedOut {
                timedOut = true
                process.terminate()
                if sem.wait(timeout: .now() + 2.0) == .timedOut {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                    _ = sem.wait(timeout: .now() + 1.0)
                }
            }
        } else {
            process.waitUntilExit()
        }
        _ = group.wait(timeout: .now() + 5.0)

        return RunDataResult(
            status: timedOut ? 124 : process.terminationStatus,
            stdoutData: stdoutBox.value,
            stderrData: stderrBox.value,
            timedOut: timedOut
        )
    }

    public static func spawnDetached(
        executable: String,
        arguments: [String],
        in directory: String? = nil,
        environment: [String: String]? = nil,
        logFile: URL
    ) throws -> Int32 {
        let fm = FileManager.default
        try fm.createDirectory(
            at: logFile.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if !fm.fileExists(atPath: logFile.path) {
            fm.createFile(atPath: logFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let logHandle = try FileHandle(forWritingTo: logFile)
        defer { try? logHandle.close() }
        logHandle.seekToEndOfFile()
        let devNull = FileHandle(forReadingAtPath: "/dev/null")
        defer { try? devNull?.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? defaultEnvironment()
        if let directory {
            process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        }
        process.standardInput = devNull ?? FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle
        try process.run()
        return process.processIdentifier
    }

    private static func drain(_ pipe: Pipe, into box: DataBox, group: DispatchGroup) {
        group.enter()
        let thread = Thread {
            box.value = pipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        thread.name = "agy-session-mesh-drain"
        thread.start()
    }

    private final class DataBox {
        private let lock = NSLock()
        private var storage = Data()

        var value: Data {
            get { lock.lock(); defer { lock.unlock() }; return storage }
            set { lock.lock(); storage = newValue; lock.unlock() }
        }
    }
}
