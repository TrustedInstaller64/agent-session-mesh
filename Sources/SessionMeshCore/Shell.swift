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

    /// 无头子进程专用环境：在私有 0700 runtimeRoot/headless-bin 注入经防篡改校验的 open/xdg-open 垫片，并设置 BROWSER=/usr/bin/true。
    public static func headlessNoBrowserEnvironment(
        overrides: [String: String] = [:],
        shimDirectory: URL = AppPaths.headlessBinDirectory
    ) -> [String: String] {
        ensurePrivateHeadlessShims(in: shimDirectory)
        var env = defaultEnvironment(overrides: overrides)
        let existingPath = env["PATH"] ?? ""
        env["PATH"] = existingPath.isEmpty ? shimDirectory.path : "\(shimDirectory.path):\(existingPath)"
        if overrides["BROWSER"] == nil {
            env["BROWSER"] = "/usr/bin/true"
        }
        return env
    }

    private static func ensurePrivateHeadlessShims(in shimDir: URL) {
        let fm = FileManager.default
        let rootDir = shimDir.deletingLastPathComponent()
        try? fm.createDirectory(at: rootDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var dirStat = stat()
        if Darwin.lstat(shimDir.path, &dirStat) == 0, (dirStat.st_mode & S_IFMT) != S_IFDIR {
            _ = Darwin.unlink(shimDir.path)
        }
        try? fm.createDirectory(at: shimDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dirFd = Darwin.open(shimDir.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        if dirFd >= 0 {
            _ = Darwin.fchmod(dirFd, 0o700)
            _ = Darwin.close(dirFd)
        }
        let expected = Data("#!/bin/sh\nexit 0\n".utf8)
        for name in ["open", "xdg-open"] {
            let scriptURL = shimDir.appendingPathComponent(name)
            if !isValidHeadlessShim(at: scriptURL.path, expected: expected) {
                var itemStat = stat()
                if Darwin.lstat(scriptURL.path, &itemStat) == 0, (itemStat.st_mode & S_IFMT) == S_IFDIR {
                    try? fm.removeItem(at: scriptURL)
                }
                try? AtomicFile.write(expected, to: scriptURL, filePermissions: 0o700, directoryPermissions: 0o700)
            }
        }
    }

    private static func isValidHeadlessShim(at path: String, expected: Data) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.geteuid(),
              (st.st_mode & 0o777) == 0o700,
              Int(st.st_size) == expected.count else {
            return false
        }
        var buf = [UInt8](repeating: 0, count: expected.count + 1)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n == expected.count else { return false }
        return Data(buf.prefix(n)) == expected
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
