import Foundation

extension ForkFixRunner {
    public static let headlessNoMCPSettings: [String: Any] = [
        "permissions": ["deny": ["mcp__*"]]
    ]

    public static let headlessForkSettings: [String: Any] = [
        "permissions": [
            "allow": ["mcp__mesh__*", "mcp__agy-session-mesh_mesh__*"],
            "deny": ["mcp__*"]
        ]
    ]

    /// 深度合并 CLI 参数中已有的 `--settings` JSON 与附加设置（如禁用外部 `mcp__*`），去重合并 `deny` 数组并输出唯一一份 `--settings`。
    public static func mergingCLISettingsArguments(
        _ args: [String],
        extraSettings: [String: Any]
    ) -> [String] {
        var filtered: [String] = []
        var mergedSettings: [String: Any] = [:]
        var insertIndex: Int?
        var idx = 0
        while idx < args.count {
            let token = args[idx]
            if token == "--settings", idx + 1 < args.count {
                if insertIndex == nil { insertIndex = filtered.count }
                if let parsed = parseSettingsJSON(args[idx + 1]) {
                    mergedSettings = deepMergeSettings(mergedSettings, parsed)
                }
                idx += 2
                continue
            }
            if token.hasPrefix("--settings=") {
                if insertIndex == nil { insertIndex = filtered.count }
                let raw = String(token.dropFirst("--settings=".count))
                if let parsed = parseSettingsJSON(raw) {
                    mergedSettings = deepMergeSettings(mergedSettings, parsed)
                }
                idx += 1
                continue
            }
            filtered.append(token)
            idx += 1
        }
        mergedSettings = deepMergeSettings(mergedSettings, extraSettings)
        guard !mergedSettings.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: mergedSettings, options: [.sortedKeys]),
              let jsonStr = String(data: data, encoding: .utf8) else {
            return filtered
        }
        let pos = min(insertIndex ?? filtered.count, filtered.count)
        filtered.insert(contentsOf: ["--settings", jsonStr], at: pos)
        return filtered
    }

    public static func validateFindingsBelongToWorkspace(
        _ items: [ReviewFindingItem],
        workspacePath: String,
        projectRoot: String
    ) throws {
        let fm = FileManager.default
        let wsPath = canonicalizeFindingPath(workspacePath)
        let rootPath = canonicalizeFindingPath(projectRoot)
        let wsURL = URL(fileURLWithPath: wsPath, isDirectory: true)
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
        let wsName = wsURL.lastPathComponent
        let rootName = rootURL.lastPathComponent

        var checkedFiles: [String] = []
        var matchedCount = 0

        for item in items {
            let cleaned = stripFindingLocationAffixes(item.file)
            if cleaned.isEmpty || cleaned == "-" { continue }
            checkedFiles.append(cleaned)

            if cleaned.hasPrefix("/") || cleaned == "~" || cleaned.hasPrefix("~/") {
                let resolved = canonicalizeFindingPath(cleaned)
                guard isStrictSubpath(resolved, inside: wsPath, or: rootPath) else {
                    throw WorktreeError.gitFailed(
                        "审查问题包含跨仓库路径（\(cleaned)），不存在于目标工作区 \(wsName)，已阻断跨仓库创建 Fork。"
                    )
                }
                matchedCount += 1
                continue
            }

            let resolvedWS = canonicalizeFindingPath(wsURL.appendingPathComponent(cleaned).path)
            let resolvedRoot = canonicalizeFindingPath(rootURL.appendingPathComponent(cleaned).path)
            guard isStrictSubpath(resolvedWS, inside: wsPath, or: rootPath)
                || isStrictSubpath(resolvedRoot, inside: wsPath, or: rootPath) else {
                throw WorktreeError.gitFailed(
                    "审查问题路径越界逃逸出目标工作区 \(wsName)（\(cleaned)），已阻断跨仓库创建 Fork。"
                )
            }

            var relCandidates: [String] = [cleaned]
            for prefixName in [wsName, rootName] where !prefixName.isEmpty && cleaned.hasPrefix(prefixName + "/") {
                let stripped = String(cleaned.dropFirst(prefixName.count + 1))
                if !stripped.isEmpty && !relCandidates.contains(stripped) {
                    let checkStripped = canonicalizeFindingPath(wsURL.appendingPathComponent(stripped).path)
                    guard isStrictSubpath(checkStripped, inside: wsPath, or: rootPath) else {
                        throw WorktreeError.gitFailed(
                            "审查问题路径越界逃逸出目标工作区 \(wsName)（\(cleaned)），已阻断跨仓库创建 Fork。"
                        )
                    }
                    relCandidates.append(stripped)
                }
            }

            var itemMatched = false
            for rel in relCandidates where !itemMatched {
                for (baseURL, basePath) in [(wsURL, wsPath), (rootURL, rootPath)] {
                    let target = canonicalizeFindingPath(baseURL.appendingPathComponent(rel).path)
                    guard isStrictSubpath(target, inside: wsPath, or: rootPath) else { continue }
                    if fm.fileExists(atPath: target) || gitHeadContainsPath(rel, in: basePath) {
                        itemMatched = true
                        break
                    }
                    if rel.contains("/") {
                        let parentRel = (rel as NSString).deletingLastPathComponent
                        let parentTarget = canonicalizeFindingPath(baseURL.appendingPathComponent(parentRel).path)
                        if isStrictSubpath(parentTarget, inside: wsPath, or: rootPath),
                           isExistingDirectory(parentTarget, fm: fm) || gitHeadContainsPath(parentRel, in: basePath) {
                            itemMatched = true
                            break
                        }
                    }
                }
            }

            if itemMatched {
                matchedCount += 1
                continue
            }

            if cleaned.contains("/") {
                let firstSeg = String(cleaned.split(separator: "/", maxSplits: 1)[0])
                let knownRepoPrefix = (firstSeg == wsName || firstSeg == rootName)
                let topWS = canonicalizeFindingPath(wsURL.appendingPathComponent(firstSeg).path)
                let topRoot = canonicalizeFindingPath(rootURL.appendingPathComponent(firstSeg).path)
                let topExists = (isStrictSubpath(topWS, inside: wsPath, or: rootPath) && (isExistingDirectory(topWS, fm: fm) || gitHeadContainsPath(firstSeg, in: wsPath)))
                    || (isStrictSubpath(topRoot, inside: wsPath, or: rootPath) && (isExistingDirectory(topRoot, fm: fm) || gitHeadContainsPath(firstSeg, in: rootPath)))
                if !knownRepoPrefix && !topExists {
                    throw WorktreeError.gitFailed(
                        "审查问题包含异仓路径（\(cleaned)），不存在于目标工作区 \(wsName)，已阻断跨仓库创建 Fork。"
                    )
                }
            }
        }

        if !checkedFiles.isEmpty && matchedCount == 0 {
            throw WorktreeError.gitFailed(
                "审查问题文件（如 \(checkedFiles[0])）均不存在于目标工作区 \(wsName)，疑似切换工作区后未重新审查，已阻断跨仓库创建 Fork。"
            )
        }
    }

    private static func parseSettingsJSON(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return dict
    }

    private static func deepMergeSettings(_ base: [String: Any], _ extra: [String: Any]) -> [String: Any] {
        var result = base
        for (key, extraVal) in extra {
            if let baseDict = result[key] as? [String: Any],
               let extraDict = extraVal as? [String: Any] {
                result[key] = deepMergeSettings(baseDict, extraDict)
            } else if let baseArr = (result[key] as? [Any])?.compactMap({ $0 as? String }),
                      let extraArr = (extraVal as? [Any])?.compactMap({ $0 as? String }) {
                var merged: [String] = []
                for item in baseArr + extraArr where !merged.contains(item) {
                    merged.append(item)
                }
                result[key] = merged
            } else {
                result[key] = extraVal
            }
        }
        return result
    }

    static func stripFindingLocationAffixes(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("file://"), let url = URL(string: s), !url.path.isEmpty {
            s = url.path
        }
        var changed = true
        while changed {
            changed = false
            if let hashRange = s.range(of: "#L", options: [.backwards, .caseInsensitive]) {
                let tail = s[hashRange.upperBound...]
                if !tail.isEmpty && tail.allSatisfy({ $0.isNumber || $0 == "-" || $0 == ":" || $0 == "L" || $0 == "l" || $0 == "C" || $0 == "c" }) {
                    s = String(s[..<hashRange.lowerBound])
                    changed = true
                }
            }
            if let colonIdx = s.lastIndex(of: ":"), colonIdx > s.startIndex {
                let suffix = s[s.index(after: colonIdx)...]
                if !suffix.isEmpty && suffix.allSatisfy({ $0.isNumber || $0 == "-" }) {
                    s = String(s[..<colonIdx])
                    changed = true
                }
            }
        }
        while s.hasPrefix("./") {
            s = String(s.dropFirst(2))
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func canonicalizeFindingPath(_ rawPath: String) -> String {
        let fm = FileManager.default
        let expanded: String
        if rawPath == "~" {
            expanded = AppPaths.homeDirectory.path
        } else if rawPath.hasPrefix("~/") {
            expanded = AppPaths.homeDirectory.path + "/" + String(rawPath.dropFirst(2))
        } else {
            expanded = rawPath
        }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL
        if fm.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().path
        }
        var missing: [String] = []
        var cursor = standardized
        while cursor.path != "/" && !cursor.path.isEmpty && !fm.fileExists(atPath: cursor.path) {
            missing.append(cursor.lastPathComponent)
            cursor = cursor.deletingLastPathComponent()
        }
        var resolved = cursor.resolvingSymlinksInPath()
        for component in missing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    private static func isStrictSubpath(_ candidate: String, inside wsPath: String, or rootPath: String) -> Bool {
        candidate.hasPrefix(wsPath + "/") || candidate.hasPrefix(rootPath + "/")
    }

    private static func isExistingDirectory(_ path: String, fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func gitHeadContainsPath(_ relPath: String, in repoDir: String) -> Bool {
        let trimmed = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"), !trimmed.contains("..") else { return false }
        guard let res = Shell.run(
            executable: ProjectIdentity.gitExecutable,
            arguments: ["-C", repoDir, "cat-file", "-e", "HEAD:\(trimmed)"],
            timeout: 3.0
        ) else {
            return false
        }
        return res.status == 0
    }
}
