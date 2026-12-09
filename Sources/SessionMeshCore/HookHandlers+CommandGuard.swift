import Foundation

extension HookHandlers {
    static func matchesForbiddenMeshCLICommand(_ cmd: String) -> Bool {
        matchesRegex(
            pattern: "(?:^|[;&|()\\s\"'/])agy-session-mesh(?:\"|')?\\s+(?:fork-fix|merge|archive|cancel|install|uninstall)\\b",
            in: cmd
        )
    }

    static func checkForbiddenMeshSendCLICommand(_ cmd: String, owningJob: ForkJobRecord?) -> String? {
        guard matchesRegex(pattern: "(?:^|[;&|()\\s\"'/])agy-session-mesh(?:\"|')?\\s+send\\b", in: cmd) else {
            return nil
        }
        if matchesRegex(pattern: "\\s--monitor-only\\b", in: cmd) {
            return "[agy-session-mesh] Fork 隔离会话禁止调用 agy-session-mesh send --monitor-only。"
        }
        if let role = extractCLIFlagValue("--role", in: cmd), role.lowercased() != "fork" {
            return "[agy-session-mesh] Fork 隔离会话调用 agy-session-mesh send 禁止伪造 --role=\(role)。"
        }
        if let kind = extractCLIFlagValue("--kind", in: cmd), !["question", "sync"].contains(kind.lowercased()) {
            return "[agy-session-mesh] Fork 隔离会话调用 agy-session-mesh send 禁止传入 --kind=\(kind) 冒充主分支。"
        }
        let target = extractCLIFlagValue("--target-id", in: cmd)
        let jobFlag = extractCLIFlagValue("--job-id", in: cmd)
        if target == nil && jobFlag == nil {
            return "[agy-session-mesh] Fork 隔离会话调用 agy-session-mesh send 必须显式传入 --target-id parent。"
        }
        if let target {
            let parentCid = owningJob?.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let okTarget = target.lowercased() == "parent"
                || (owningJob != nil && (target == owningJob?.jobId || (!parentCid.isEmpty && target == parentCid)))
            if !okTarget {
                return "[agy-session-mesh] Fork 隔离会话调用 agy-session-mesh send 仅允许发往绑定的主分支（--target-id parent），禁止跨任务投递（\(target)）。"
            }
        }
        if let jobFlag, jobFlag.lowercased() != "parent" {
            guard let owningJob, jobFlag == owningJob.jobId else {
                return "[agy-session-mesh] Fork 隔离会话调用 agy-session-mesh send 禁止跨任务伪造 --job-id=\(jobFlag)。"
            }
        }
        return nil
    }

    static func containsShellWritePrimitive(_ cmd: String) -> Bool {
        var stripped = cmd
        for benign in ["2>&1", "1>&2", ">&2", "&>/dev/null", "2>/dev/null", "1>/dev/null", ">/dev/null", "2> /dev/null", "1> /dev/null", "> /dev/null", "->", "=>", ">=", "<="] {
            stripped = stripped.replacingOccurrences(of: benign, with: " ")
        }
        if stripped.contains(">") { return true }
        let patterns = [
            "(?:^|[;&|()\\s])(?:sudo\\s+)?(?:rm|mv|cp|mkdir|rmdir|touch|truncate|dd|install|ln|chmod|chown|patch|tee|rsync)\\b",
            "\\b(?:sed|perl|ruby)\\b[^\\n;|&]*\\s-[A-Za-z]*i\\b",
            "\\bgit\\b(?:\\s+-\\S+(?:\\s+\\S+)?)*\\s+(?:checkout|switch|reset|clean|restore|commit|merge|rebase|cherry-pick|apply|am|stash|pull|push|tag)\\b",
            "\\bgit\\b[^\\n;|&]*\\bbranch\\s+-[dDmM]\\b",
            "\\b(?:python3?|node|ruby|perl|swift)\\b[^\\n]*\\b(?:write_text|write_bytes|writeFileSync|writeFile|appendFile|unlink|remove|rmtree|rmSync|rename|replace|open\\s*\\([^)]*['\"][wa+])",
            "\\bmake\\s+install\\b"
        ]
        return patterns.contains { matchesRegex(pattern: $0, in: stripped) }
    }

    static func extractCommandDirectories(from cmd: String, baseCwd: String?) -> [String] {
        let patterns = [
            "(?:^|[;&|()\\s])cd\\s+(?:\"([^\"]+)\"|'([^']+)'|([^\\s;&|()]+))",
            "\\bgit\\s+-C\\s+(?:\"([^\"]+)\"|'([^']+)'|([^\\s;&|()]+))"
        ]
        var dirs: [String] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsRange = NSRange(cmd.startIndex..<cmd.endIndex, in: cmd)
            for match in regex.matches(in: cmd, range: nsRange) {
                for g in 1..<match.numberOfRanges {
                    if let r = Range(match.range(at: g), in: cmd) {
                        let raw = String(cmd[r])
                        if raw != "-", let resolved = HookInput.resolveCandidatePath(raw, baseCwd: baseCwd) {
                            dirs.append(canonicalPath(resolved))
                        }
                        break
                    }
                }
            }
        }
        return dirs
    }

    static func pathAppearsInCommand(_ path: String, in cmd: String) -> Bool {
        guard !path.isEmpty, path != "/" else { return false }
        var searchStart = cmd.startIndex
        while let range = cmd.range(of: path, range: searchStart..<cmd.endIndex) {
            let afterIdx = range.upperBound
            if afterIdx == cmd.endIndex { return true }
            let nextChar = cmd[afterIdx]
            if ["/", " ", "\t", "\n", "\"", "'", ";", "&", "|", ")"].contains(nextChar) {
                return true
            }
            searchStart = afterIdx
        }
        return false
    }

    static func expandTildeInCommand(_ cmd: String) -> String {
        cmd.replacingOccurrences(of: "~/", with: AppPaths.homeDirectory.path + "/")
    }

    private static func extractCLIFlagValue(_ flag: String, in cmd: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: flag)
        let pattern = "(?:^|\\s)\(escaped)(?:=|\\s+)(?:\"([^\"]+)\"|'([^']+)'|([^\\s;&|()\"']+))"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: cmd, range: NSRange(cmd.startIndex..<cmd.endIndex, in: cmd)) else {
            return nil
        }
        for g in 1..<match.numberOfRanges {
            if let r = Range(match.range(at: g), in: cmd) { return String(cmd[r]) }
        }
        return nil
    }
}
