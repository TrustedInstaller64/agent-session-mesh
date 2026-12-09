import Darwin
import Foundation

public enum FileLockError: LocalizedError {
    case openFailed(String, Int32)
    case lockTimeout(String)
    case writeFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let path, let code):
            return "无法打开锁文件 \(path) (errno=\(code))"
        case .lockTimeout(let path):
            return "获取排他文件锁超时：\(path)"
        case .writeFailed(let path, let code):
            return "原子写入失败 \(path) (errno=\(code))"
        }
    }
}

public enum AtomicFile {
    public static func write(
        _ data: Data,
        to url: URL,
        filePermissions: NSNumber = 0o600,
        directoryPermissions: NSNumber = 0o700
    ) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: directoryPermissions]
        )
        let temporary = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(ProcessInfo.processInfo.globallyUniqueString)"
        )
        let mode = mode_t(filePermissions.uint16Value)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard fd >= 0 else {
            throw FileLockError.writeFailed(temporary.path, errno)
        }
        var committed = false
        defer {
            if !committed {
                _ = Darwin.unlink(temporary.path)
            }
        }
        do {
            try writeAll(data, to: fd, path: temporary.path)
            _ = fchmod(fd, mode)
            _ = fsync(fd)
            _ = close(fd)
            if Darwin.rename(temporary.path, url.path) != 0 {
                let err = errno
                if err == EXDEV {
                    try replaceOrMove(temporary, to: url, fileManager: fm)
                } else {
                    throw FileLockError.writeFailed(url.path, err)
                }
            }
            committed = true
        } catch {
            if !committed {
                _ = close(fd)
            }
            throw error
        }
    }

    public static func copyAtomically(
        from source: URL,
        to destination: URL,
        filePermissions: NSNumber = 0o600,
        directoryPermissions: NSNumber = 0o700
    ) throws {
        let data = try Data(contentsOf: source)
        try write(data, to: destination, filePermissions: filePermissions, directoryPermissions: directoryPermissions)
    }

    private static func writeAll(_ data: Data, to fd: Int32, path: String) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileLockError.writeFailed(path, errno)
                }
                written += n
            }
        }
    }

    private static func replaceOrMove(_ temporary: URL, to destination: URL, fileManager: FileManager) throws {
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
            return
        }
        try fileManager.moveItem(at: temporary, to: destination)
    }
}

public enum FileLock {
    public static func withExclusiveLock<T>(
        at targetURL: URL,
        timeout: TimeInterval = 10.0,
        body: () throws -> T
    ) throws -> T {
        let directory = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let lockPath = targetURL.path + ".lock"
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw FileLockError.openFailed(lockPath, errno)
        }
        defer { _ = close(fd) }
        _ = fchmod(fd, 0o600)

        let deadline = Date().addingTimeInterval(max(0.2, timeout))
        var acquired = false
        while true {
            let res = flock(fd, LOCK_EX | LOCK_NB)
            if res == 0 {
                acquired = true
                break
            }
            if errno == EINTR { continue }
            if errno != EWOULDBLOCK && errno != EAGAIN {
                throw FileLockError.openFailed(lockPath, errno)
            }
            if Date() >= deadline {
                throw FileLockError.lockTimeout(lockPath)
            }
            usleep(20_000)
        }
        defer {
            if acquired { _ = flock(fd, LOCK_UN) }
        }
        return try body()
    }
}
