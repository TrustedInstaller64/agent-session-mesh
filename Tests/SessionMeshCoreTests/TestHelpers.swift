import Foundation
@testable import SessionMeshCore

enum TestSandbox {
    static func makeTempDir(prefix: String = "agy-mesh-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeGitRepo(in parent: URL, name: String = "repo") throws -> URL {
        let repo = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-b", "main"], in: repo)
        try git(["config", "user.name", "Test User"], in: repo)
        try git(["config", "user.email", "test@local"], in: repo)
        try "line1\nbuggy_value = 1\nline3\n".write(
            to: repo.appendingPathComponent("app.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "readme\n".write(
            to: repo.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try git(["add", "-A"], in: repo)
        try git(["commit", "-m", "initial commit"], in: repo)
        return repo
    }

    @discardableResult
    static func git(_ args: [String], in repo: URL) throws -> String {
        guard let res = Shell.run(
            executable: ProjectIdentity.gitExecutable,
            arguments: ["-C", repo.path] + args
        ), res.status == 0 else {
            throw WorktreeError.gitFailed("git \(args.joined(separator: " ")) failed")
        }
        return res.stdout
    }

    static func writeExecutableScript(_ content: String, to url: URL) throws {
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
