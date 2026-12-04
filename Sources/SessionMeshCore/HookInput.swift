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

public struct HookCommandInvocation: Equatable {
    public let command: String
    public let cwd: String?

    public init(command: String, cwd: String? = nil) {
        self.command = command
        self.cwd = cwd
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
    public let scheduleDurationSeconds: Int?
    public let commandInvocations: [HookCommandInvocation]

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
        isCronSchedule: Bool = false,
        scheduleDurationSeconds: Int? = nil,
        commandInvocations: [HookCommandInvocation] = []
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
        self.scheduleDurationSeconds = scheduleDurationSeconds
        self.commandInvocations = commandInvocations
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
        self.toolCall = Self.parseToolCall(from: obj, fallbackCwd: fallbackCwd)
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
