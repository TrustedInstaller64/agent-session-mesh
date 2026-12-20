import Foundation

extension WorktreeManager {
    static func repositoryLockRoot(for worktreePath: String) -> URL {
        let trimmed = worktreePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return URL(fileURLWithPath: trimmed).deletingLastPathComponent()
        }
        return AppPaths.worktreesDirectory
    }

    /// 针对同一 Git 主仓库的跨进程排他锁，消除多 Fork 并发 prepareWorktree / preparePR / merge 时的 .git/index.lock 竞争。
    static func withRepositoryLock<T>(
        repoRoot: String,
        worktreesRoot: URL = AppPaths.worktreesDirectory,
        timeout: TimeInterval = 30.0,
        body: () throws -> T
    ) throws -> T {
        let normalized = URL(fileURLWithPath: repoRoot).resolvingSymlinksInPath().path
        var hash: UInt64 = 14695981039346656037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let lockTarget = worktreesRoot
            .appendingPathComponent(".locks", isDirectory: true)
            .appendingPathComponent("repo-\(String(hash, radix: 16))")
        return try FileLock.withExclusiveLock(at: lockTarget, timeout: timeout, body: body)
    }

    static func commitIdentityArgs(in directory: String) -> [String] {
        var extra: [String] = []
        let name = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", directory, "config", "--get", "user.name"])?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let email = Shell.run(executable: ProjectIdentity.gitExecutable, arguments: ["-C", directory, "config", "--get", "user.email"])?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { extra.append(contentsOf: ["-c", "user.name=agy-session-mesh"]) }
        if email.isEmpty { extra.append(contentsOf: ["-c", "user.email=mesh@local"]) }
        return extra
    }

    @discardableResult
    static func runGit(_ args: [String], in directory: String, timeout: TimeInterval? = nil) throws -> String {
        String(decoding: try runGitData(args, in: directory, timeout: timeout), as: UTF8.self)
    }

    static func runGitData(
        _ args: [String],
        in directory: String,
        stdinData: Data? = nil,
        timeout: TimeInterval? = nil
    ) throws -> Data {
        guard let res = Shell.runData(
            executable: ProjectIdentity.gitExecutable,
            arguments: ["-C", directory] + args,
            stdinData: stdinData,
            timeout: timeout
        ) else {
            throw WorktreeError.gitFailed("无法执行 git \(args.joined(separator: " "))")
        }
        if res.timedOut {
            throw WorktreeError.gitFailed("git \(args.first ?? "") 执行超时")
        }
        guard res.status == 0 else {
            let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorktreeError.gitFailed(detail.isEmpty ? res.stdout : detail)
        }
        return res.stdoutData
    }

    static func isSafeWorktreePath(_ path: String, allowedRoot: URL?) -> Bool {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var roots = [AppPaths.worktreesDirectory.resolvingSymlinksInPath().path]
        if let allowedRoot {
            roots.append(allowedRoot.resolvingSymlinksInPath().path)
        }
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        if target.hasPrefix(tmpRoot + "/") && target.contains("/worktrees/") {
            return true
        }
        return roots.contains { root in
            target != root && target.hasPrefix(root + "/")
        }
    }

    static func listUntrackedFiles(in repoRoot: String) -> [String] {
        guard let res = Shell.run(
            executable: ProjectIdentity.gitExecutable,
            arguments: ["-C", repoRoot, "ls-files", "--others", "--exclude-standard", "-z"]
        ), res.status == 0 else { return [] }
        return res.stdout.split(separator: "\0").map(String.init).filter { !$0.isEmpty && !$0.hasSuffix(".DS_Store") }
    }

    static func listDeletedTrackedFiles(in repoRoot: String) -> [String] {
        var deleted: Set<String> = []
        if let unstaged = Shell.run(
            executable: ProjectIdentity.gitExecutable,
            arguments: ["-C", repoRoot, "ls-files", "--deleted", "-z"]
        ), unstaged.status == 0 {
            for item in unstaged.stdout.split(separator: "\0").map(String.init) where !item.isEmpty {
                deleted.insert(item)
            }
        }
        if let staged = Shell.run(
            executable: ProjectIdentity.gitExecutable,
            arguments: ["-C", repoRoot, "diff", "--name-only", "--diff-filter=D", "--cached", "-z"]
        ), staged.status == 0 {
            for item in staged.stdout.split(separator: "\0").map(String.init) where !item.isEmpty {
                deleted.insert(item)
            }
        }
        return Array(deleted).sorted()
    }

    static func removeDeletedTrackedFiles(_ relPaths: [String], from srcRoot: String, in dstRoot: String) -> Int {
        guard !relPaths.isEmpty else { return 0 }
        let fm = FileManager.default
        let resolvedDstRoot = URL(fileURLWithPath: dstRoot).resolvingSymlinksInPath().path
        var removed = 0
        for rel in relPaths where !rel.contains("..") && !rel.hasPrefix("/") {
            let src = URL(fileURLWithPath: srcRoot).appendingPathComponent(rel)
            guard !fm.fileExists(atPath: src.path) else { continue }
            let dst = URL(fileURLWithPath: dstRoot).appendingPathComponent(rel).standardizedFileURL
            let resolvedParent = dst.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard resolvedParent == resolvedDstRoot || resolvedParent.hasPrefix(resolvedDstRoot + "/") else { continue }
            if fm.fileExists(atPath: dst.path) {
                if (try? fm.removeItem(at: dst)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    static func copyUntrackedFiles(_ relPaths: [String], from srcRoot: String, to dstRoot: String) -> Int {
        let fm = FileManager.default
        let resolvedSrcRoot = URL(fileURLWithPath: srcRoot).resolvingSymlinksInPath().path
        var count = 0
        for rel in relPaths {
            let src = URL(fileURLWithPath: srcRoot).appendingPathComponent(rel)
            let dst = URL(fileURLWithPath: dstRoot).appendingPathComponent(rel)
            guard let attrs = try? fm.attributesOfItem(atPath: src.path),
                  let ftype = attrs[.type] as? FileAttributeType else { continue }
            if ftype == .typeSymbolicLink {
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: src.path), !dest.hasPrefix("/") else { continue }
                let resolvedTarget = src.resolvingSymlinksInPath().path
                guard resolvedTarget.hasPrefix(resolvedSrcRoot + "/") else { continue }
                try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: dst)
                if (try? fm.createSymbolicLink(atPath: dst.path, withDestinationPath: dest)) != nil { count += 1 }
                continue
            }
            guard ftype == .typeRegular,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value,
                  size <= maxUntrackedFileSize else { continue }
            try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: dst)
            if (try? fm.copyItem(at: src, to: dst)) != nil { count += 1 }
        }
        return count
    }
}
