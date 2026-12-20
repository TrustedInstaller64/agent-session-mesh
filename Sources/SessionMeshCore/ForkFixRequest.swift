import Foundation

public struct ForkFixRequest: Codable {
    public var workspacePath: String
    public var parentConversationId: String?
    public var title: String?
    public var goal: String?
    public var note: String?
    public var findings: [ReviewFindingItem]?
    public var taskKind: ForkTaskKind?
    public var clusterMode: ForkClusterMode?
    public var acceptanceCriteria: [String]?
    public var skipExternalReview: Bool?
    public var model: String?
    public var thinkingLevel: String?
    public var language: String?
    public var maxRounds: Int?
    public var autoMerge: Bool?
    public var autoCreatePR: Bool?
    public var projectId: String?
    public var modelLabel: String?

    public init(
        workspacePath: String,
        parentConversationId: String? = nil,
        title: String? = nil,
        goal: String? = nil,
        note: String? = nil,
        findings: [ReviewFindingItem]? = nil,
        taskKind: ForkTaskKind? = nil,
        clusterMode: ForkClusterMode? = nil,
        acceptanceCriteria: [String]? = nil,
        skipExternalReview: Bool? = nil,
        model: String? = nil,
        thinkingLevel: String? = nil,
        language: String? = "zh",
        maxRounds: Int? = 2,
        autoMerge: Bool? = false,
        autoCreatePR: Bool? = nil,
        projectId: String? = nil,
        modelLabel: String? = nil
    ) {
        self.workspacePath = workspacePath
        self.parentConversationId = parentConversationId
        self.title = title
        self.goal = goal
        self.note = note
        self.findings = findings
        self.taskKind = taskKind
        self.clusterMode = clusterMode
        self.acceptanceCriteria = acceptanceCriteria
        self.skipExternalReview = skipExternalReview
        self.model = model
        self.thinkingLevel = thinkingLevel
        self.language = language
        self.maxRounds = maxRounds
        self.autoMerge = autoMerge
        self.autoCreatePR = autoCreatePR
        self.projectId = projectId
        self.modelLabel = modelLabel
    }

    public var displayModelSummary: String {
        ModelSpecResolver.formatDisplaySummary(
            model: model,
            thinkingLevel: thinkingLevel,
            modelLabel: modelLabel
        )
    }
}
