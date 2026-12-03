import Foundation

public enum ProjectIdentity {
    public static var gitExecutable: String {
        Shell.resolveExecutable(
            candidates: ["/opt/homebrew/bin/git", "/usr/bin/git", "/usr/local/bin/git"],
            fallbackName: "git"
        ) ?? "/usr/bin/git"
    }

    public static func workingTreeRoot(for directory: String) -> String {
        guard let result = Shell.run(
            executable: gitExecutable,
            arguments: ["-C", directory, "rev-parse", "--show-toplevel"]
        ), result.status == 0 else {
            return URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        }
        let top = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: top).resolvingSymlinksInPath().path
    }

    public static func projectRoot(for directory: String) -> String {
        guard let result = Shell.run(
            executable: gitExecutable,
            arguments: ["-C", directory, "rev-parse", "--git-common-dir"]
        ), result.status == 0 else {
            return URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        }
        let commonDir = resolvePath(
            result.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            relativeTo: directory
        )
        let commonURL = URL(fileURLWithPath: commonDir)
        let root: String
        if commonURL.lastPathComponent == ".git" {
            root = commonURL.deletingLastPathComponent().path
        } else if commonDir.contains("/.git/modules/") {
            root = workingTreeRoot(for: directory)
        } else {
            root = commonDir
        }
        return URL(fileURLWithPath: root).resolvingSymlinksInPath().path
    }

    public static func isGitRepository(_ directory: String) -> Bool {
        guard let res = Shell.run(
            executable: gitExecutable,
            arguments: ["-C", directory, "rev-parse", "--is-inside-work-tree"]
        ) else {
            return false
        }
        return res.status == 0 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    public static func hasGitRemote(in directory: String) -> Bool {
        guard let res = Shell.run(
            executable: gitExecutable,
            arguments: ["-C", directory, "remote"]
        ), res.status == 0 else {
            return false
        }
        return !res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func currentBranch(in directory: String) -> String? {
        guard let res = Shell.run(
            executable: gitExecutable,
            arguments: ["-C", directory, "symbolic-ref", "--quiet", "--short", "HEAD"]
        ), res.status == 0 else {
            return nil
        }
        let name = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    public static func repoSlug(for projectRoot: String) -> String {
        let base = URL(fileURLWithPath: projectRoot).lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? "repo" : String(cleaned.prefix(32))
    }

    private static func resolvePath(_ path: String, relativeTo base: String) -> String {
        guard !path.hasPrefix("/") else { return path }
        let joined = base.hasSuffix("/") ? base + path : base + "/" + path
        return URL(fileURLWithPath: joined).standardizedFileURL.path
    }
}
