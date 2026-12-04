import Foundation

public enum HookEvent: Equatable {
    case sessionStart
    case preInvocation
    case stop
    case preToolUse
    case unknown(String)

    public init(name: String?) {
        switch name {
        case "SessionStart":
            self = .sessionStart
        case "PreInvocation", "UserPromptSubmit":
            self = .preInvocation
        case "Stop":
            self = .stop
        case "PreToolUse":
            self = .preToolUse
        case let other?:
            self = .unknown(other)
        case nil:
            self = .unknown("")
        }
    }
}

public struct HookToolCall: Equatable {
    public let id: String?
    public let name: String
    public let nestedToolName: String?
    public let subagentType: String?
    public let targetPaths: [String]
    public let peerTargetId: String?
    public let peerJobId: String?
    public let peerKind: String?
    public let schedulePrompt: String?
    public let isCronSchedule: Bool

    public init(
        id: String? = nil,
        name: String,
        nestedToolName: String? = nil,
        subagentType: String? = nil,
        targetPaths: [String] = [],
        peerTargetId: String? = nil,
        peerJobId: String? = nil,
        peerKind: String? = nil,
        schedulePrompt: String? = nil,
        isCronSchedule: Bool = false
    ) {
        self.id = id
        self.name = name
        self.nestedToolName = nestedToolName
        self.subagentType = subagentType
        self.targetPaths = targetPaths
        self.peerTargetId = peerTargetId
        self.peerJobId = peerJobId
        self.peerKind = peerKind
        self.schedulePrompt = schedulePrompt
        self.isCronSchedule = isCronSchedule
    }
}

public struct HookInput: Equatable {
    public let event: HookEvent
    public let conversationId: String?
    public let parentConversationId: String?
    public let rootConversationId: String?
    public let workspacePaths: [String]
    public let transcriptPath: String?
    public let cwd: String?
    public let lastUserInput: String?
    public let invocationNum: Int?
    public let terminationReason: String?
    public let continuationActive: Bool
    public let toolCall: HookToolCall?

    public var effectiveWorkspace: String? {
        if let cwd, !cwd.isEmpty { return cwd }
        return workspacePaths.first(where: { !$0.isEmpty })
    }

    public init?(data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let eventName = (obj["hookEventName"] as? String) ?? (obj["hook_event_name"] as? String)
        self.event = HookEvent(name: eventName)
        self.conversationId = (obj["conversationId"] as? String) ?? (obj["session_id"] as? String)
        self.parentConversationId = (obj["parentConversationId"] as? String) ?? (obj["parent_conversation_id"] as? String)
        self.rootConversationId = (obj["rootConversationId"] as? String) ?? (obj["root_conversation_id"] as? String)
        self.workspacePaths = (obj["workspacePaths"] as? [String]) ?? []
        self.transcriptPath = (obj["transcriptPath"] as? String) ?? (obj["transcript_path"] as? String)
        self.cwd = obj["cwd"] as? String
        self.lastUserInput = (obj["lastUserInput"] as? String) ?? (obj["prompt"] as? String)
        self.invocationNum = obj["invocationNum"] as? Int
        self.terminationReason = obj["terminationReason"] as? String
        self.continuationActive = (obj["continuationActive"] as? Bool) ?? false

        let fallbackCwd = (self.cwd?.isEmpty == false)
            ? self.cwd
            : self.workspacePaths.first(where: { !$0.isEmpty })

        if let tc = obj["toolCall"] as? [String: Any],
           let name = tc["name"] as? String {
            let args = Self.extractToolArgs(from: tc) ?? Self.extractToolArgs(from: obj)
            let nested = (args?["ToolName"] as? String)
                ?? (args?["toolName"] as? String)
                ?? (args?["tool_name"] as? String)
                ?? (args?["name"] as? String)
            let subType = (args?["TypeName"] as? String)
                ?? (args?["typeName"] as? String)
                ?? (args?["subagent_type"] as? String)
            let (peerTarget, peerJob, peerKind) = Self.extractPeerMeta(from: args)
            let paths = Self.extractTargetPaths(from: args, fallbackCwd: fallbackCwd)
            let schedPrompt = (args?["Prompt"] as? String) ?? (args?["prompt"] as? String)
            let cronRaw = ((args?["CronExpression"] as? String) ?? (args?["cron_expression"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.toolCall = HookToolCall(
                id: tc["id"] as? String, name: name, nestedToolName: nested, subagentType: subType,
                targetPaths: paths, peerTargetId: peerTarget, peerJobId: peerJob, peerKind: peerKind,
                schedulePrompt: schedPrompt, isCronSchedule: !cronRaw.isEmpty
            )
        } else if let legacyTool = obj["tool_name"] as? String {
            let args = Self.extractToolArgs(from: obj)
            let nested = (args?["ToolName"] as? String) ?? (args?["toolName"] as? String) ?? (args?["tool_name"] as? String)
            let (peerTarget, peerJob, peerKind) = Self.extractPeerMeta(from: args)
            let paths = Self.extractTargetPaths(from: args, fallbackCwd: fallbackCwd)
            let schedPrompt = (args?["Prompt"] as? String) ?? (args?["prompt"] as? String)
            let cronRaw = ((args?["CronExpression"] as? String) ?? (args?["cron_expression"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            self.toolCall = HookToolCall(
                id: nil, name: legacyTool, nestedToolName: nested,
                targetPaths: paths, peerTargetId: peerTarget, peerJobId: peerJob, peerKind: peerKind,
                schedulePrompt: schedPrompt, isCronSchedule: !cronRaw.isEmpty
            )
        } else {
            self.toolCall = nil
        }
    }

    private static func extractToolArgs(from container: [String: Any]) -> [String: Any]? {
        for key in ["args", "arguments", "Arguments", "input", "tool_input"] {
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

    private static func extractTargetPaths(from args: [String: Any]?, fallbackCwd: String?) -> [String] {
        guard let args else { return [] }
        // 若为 call_mcp_tool 封装，优先同时深入内层 Arguments/arguments 提取路径
        var containers: [[String: Any]] = [args]
        if let nestedArgs = extractToolArgs(from: args) {
            containers.append(nestedArgs)
        }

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
            let argsCwdRaw = (container["cwd"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static func resolveCandidatePath(_ raw: String?, baseCwd: String?) -> String? {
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

    private static func extractPeerMeta(from args: [String: Any]?) -> (String?, String?, String?) {
        guard let args else { return (nil, nil, nil) }
        var containers: [[String: Any]] = [args]
        if let nested = extractToolArgs(from: args) {
            containers.append(nested)
        }
        var target: String?
        var jobId: String?
        var kind: String?
        for box in containers {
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

    public init(
        event: HookEvent,
        conversationId: String?,
        workspacePaths: [String] = [],
        transcriptPath: String? = nil,
        cwd: String? = nil,
        lastUserInput: String? = nil,
        invocationNum: Int? = nil,
        terminationReason: String? = nil,
        toolCall: HookToolCall? = nil,
        parentConversationId: String? = nil,
        rootConversationId: String? = nil,
        continuationActive: Bool = false
    ) {
        self.event = event
        self.conversationId = conversationId
        self.parentConversationId = parentConversationId
        self.rootConversationId = rootConversationId
        self.workspacePaths = workspacePaths
        self.transcriptPath = transcriptPath
        self.cwd = cwd
        self.lastUserInput = lastUserInput
        self.invocationNum = invocationNum
        self.terminationReason = terminationReason
        self.continuationActive = continuationActive
        self.toolCall = toolCall
    }
}
