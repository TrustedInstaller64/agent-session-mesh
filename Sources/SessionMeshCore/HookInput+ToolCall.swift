import Foundation

extension HookInput {
    static func parseToolCall(from obj: [String: Any], fallbackCwd: String?) -> HookToolCall? {
        let id: String?
        let name: String
        let args: [String: Any]?

        if let tc = obj["toolCall"] as? [String: Any],
           let rawName = (tc["name"] as? String) ?? (tc["toolName"] as? String) ?? (tc["tool_name"] as? String),
           !rawName.isEmpty {
            id = tc["id"] as? String
            name = rawName
            args = extractToolArgs(from: tc) ?? extractToolArgs(from: obj)
        } else if let legacyTool = (obj["tool_name"] as? String) ?? (obj["toolName"] as? String),
                  !legacyTool.isEmpty {
            id = obj["tool_call_id"] as? String
            name = legacyTool
            args = extractToolArgs(from: obj)
        } else {
            return nil
        }

        let boxes = argumentContainers(from: args)
        let nested = firstString(in: [args].compactMap { $0 }, keys: ["ToolName", "toolName", "tool_name", "name"])
        let subType = firstString(in: boxes, keys: ["TypeName", "typeName", "subagent_type", "type_name"])
        let (peerTarget, peerJob, peerKind) = extractPeerMeta(from: boxes)
        let paths = extractTargetPaths(from: boxes, fallbackCwd: fallbackCwd)
        let commands = extractCommandInvocations(from: boxes, fallbackCwd: fallbackCwd)
        let schedPrompt = firstString(in: boxes, keys: ["Prompt", "prompt"])
        let cronRaw = (firstString(in: boxes, keys: ["CronExpression", "cronExpression", "cron_expression", "cron"]) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let durationSec = firstInt(in: boxes, keys: ["DurationSeconds", "durationSeconds", "duration_seconds"])

        return HookToolCall(
            id: id,
            name: name,
            nestedToolName: nested,
            subagentType: subType,
            targetPaths: paths,
            peerTargetId: peerTarget,
            peerJobId: peerJob,
            peerKind: peerKind,
            schedulePrompt: schedPrompt,
            isCronSchedule: !cronRaw.isEmpty,
            scheduleDurationSeconds: durationSec,
            commandInvocations: commands
        )
    }

    static func extractToolArgs(from container: [String: Any]) -> [String: Any]? {
        for key in ["args", "arguments", "Arguments", "input", "tool_input", "parameters"] {
            if let dict = container[key] as? [String: Any] {
                return dict
            }
            if let jsonStr = container[key] as? String,
               let data = jsonStr.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return parsed
            }
        }
        return nil
    }

    private static func argumentContainers(from args: [String: Any]?) -> [[String: Any]] {
        guard let args else { return [] }
        var containers: [[String: Any]] = [args]
        if let nested = extractToolArgs(from: args) {
            containers.append(nested)
        }
        return containers
    }

    private static func firstString(in boxes: [[String: Any]], keys: [String]) -> String? {
        for box in boxes {
            for key in keys {
                if let str = box[key] as? String {
                    return str
                }
            }
        }
        return nil
    }

    private static func firstInt(in boxes: [[String: Any]], keys: [String]) -> Int? {
        for box in boxes {
            for key in keys {
                if let i = box[key] as? Int { return i }
                if let n = box[key] as? NSNumber { return n.intValue }
                if let s = (box[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let parsed = Int(s) {
                    return parsed
                }
            }
        }
        return nil
    }

    private static func extractTargetPaths(from containers: [[String: Any]], fallbackCwd: String?) -> [String] {
        guard !containers.isEmpty else { return [] }
        var collected: [String] = []
        var seen: Set<String> = []

        func appendCandidate(_ raw: String?, baseCwd: String?) {
            guard let resolved = resolveCandidatePath(raw, baseCwd: baseCwd), !seen.contains(resolved) else {
                return
            }
            seen.insert(resolved)
            collected.append(resolved)
        }

        for container in containers {
            let argsCwdRaw = ((container["cwd"] as? String) ?? (container["Cwd"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveBase = (argsCwdRaw?.isEmpty == false) ? argsCwdRaw : fallbackCwd

            for key in ["Path", "path", "TargetFile", "file_path", "target_file", "FilePath"] {
                if let value = container[key] as? String {
                    appendCandidate(value, baseCwd: effectiveBase)
                }
            }
            if let cwdValue = argsCwdRaw, !cwdValue.isEmpty {
                appendCandidate(cwdValue, baseCwd: fallbackCwd)
            }

            let editItems: [[String: Any]]
            if let direct = container["edits"] as? [[String: Any]] {
                editItems = direct
            } else if let jsonStr = container["edits"] as? String,
                      let data = jsonStr.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                editItems = parsed
            } else {
                editItems = []
            }
            for item in editItems {
                for key in ["path", "Path", "file_path", "TargetFile"] {
                    if let p = item[key] as? String {
                        appendCandidate(p, baseCwd: effectiveBase)
                    }
                }
            }
        }
        return collected
    }

    private static func extractCommandInvocations(
        from containers: [[String: Any]],
        fallbackCwd: String?
    ) -> [HookCommandInvocation] {
        guard !containers.isEmpty else { return [] }
        var list: [HookCommandInvocation] = []
        var seen: Set<String> = []

        func record(_ rawCmd: String?, cwd: String?) {
            guard let trimmed = rawCmd?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
            let resolvedCwd = resolveCandidatePath(cwd, baseCwd: fallbackCwd) ?? fallbackCwd
            let dedupKey = "\(resolvedCwd ?? "")|\(trimmed)"
            guard !seen.contains(dedupKey) else { return }
            seen.insert(dedupKey)
            list.append(HookCommandInvocation(command: trimmed, cwd: resolvedCwd))
        }

        for container in containers {
            let rawCwd = ((container["cwd"] as? String)
                ?? (container["Cwd"] as? String)
                ?? (container["working_directory"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let baseCwd = (rawCwd?.isEmpty == false) ? rawCwd : fallbackCwd

            for key in ["CommandLine", "commandLine", "command_line", "command", "cmd", "verify"] {
                if let value = container[key] as? String {
                    record(value, cwd: baseCwd)
                }
            }

            let cmdItems: [[String: Any]]
            if let direct = container["commands"] as? [[String: Any]] {
                cmdItems = direct
            } else if let jsonStr = container["commands"] as? String,
                      let data = jsonStr.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                cmdItems = parsed
            } else {
                cmdItems = []
            }
            for item in cmdItems {
                let itemCwd = ((item["cwd"] as? String) ?? (item["Cwd"] as? String))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveItemCwd = (itemCwd?.isEmpty == false) ? itemCwd : baseCwd
                for key in ["command", "CommandLine", "commandLine", "cmd"] {
                    if let cmdStr = item[key] as? String {
                        record(cmdStr, cwd: effectiveItemCwd)
                    }
                }
            }
        }
        return list
    }

    static func resolveCandidatePath(_ raw: String?, baseCwd: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded: String
        if trimmed == "~" {
            expanded = AppPaths.homeDirectory.path
        } else if trimmed.hasPrefix("~/") {
            expanded = AppPaths.homeDirectory.path + "/" + String(trimmed.dropFirst(2))
        } else {
            expanded = trimmed
        }
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        if let baseCwd, !baseCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: baseCwd)
                .appendingPathComponent(expanded)
                .standardizedFileURL
                .path
        }
        return expanded
    }

    private static func extractPeerMeta(from boxes: [[String: Any]]) -> (String?, String?, String?) {
        var target: String?
        var jobId: String?
        var kind: String?
        for box in boxes {
            if target == nil {
                let raw = (box["targetId"] as? String) ?? (box["jobId"] as? String)
                let cleaned = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned?.isEmpty == false { target = cleaned }
            }
            if jobId == nil {
                let cleaned = (box["jobId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned?.isEmpty == false { jobId = cleaned }
            }
            if kind == nil {
                let raw = (box["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if raw?.isEmpty == false { kind = raw }
            }
        }
        return (target, jobId, kind)
    }
}
