import Foundation

public enum ForkTaskKind: String, Codable, Equatable, CaseIterable {
    case reviewFix = "review_fix"
    case generalFix = "general_fix"
    case feature = "feature"
    case refactor = "refactor"

    public var displayTitle: String {
        switch self {
        case .reviewFix: return "代码审查修复"
        case .generalFix: return "通用缺陷修复"
        case .feature: return "功能开发"
        case .refactor: return "架构重构"
        }
    }
}

public enum ForkClusterMode: String, Codable, Equatable, CaseIterable {
    case single = "single"
    case team = "team"
    case swarm = "swarm"
    case swarmTeam = "swarm-team"
    case ultracode = "ultracode"

    public var usesBuiltInVerifier: Bool {
        self == .ultracode || self == .swarmTeam
    }

    public var displayBadge: String {
        switch self {
        case .single: return "单兵"
        case .team: return "👥 team"
        case .swarm: return "🌐 swarm"
        case .swarmTeam: return "🐝 swarm-team"
        case .ultracode: return "⚡ ultracode"
        }
    }
}

public struct ReviewFindingItem: Codable, Equatable {
    public var id: String
    public var severity: String
    public var category: String
    public var title: String
    public var file: String
    public var line: String
    public var why: String
    public var fix: String

    public init(
        id: String,
        severity: String = "major",
        category: String = "correctness",
        title: String,
        file: String = "",
        line: String = "-",
        why: String = "",
        fix: String = ""
    ) {
        self.id = id
        self.severity = severity
        self.category = category
        self.title = title
        self.file = file
        self.line = line
        self.why = why
        self.fix = fix
    }
}

public enum ForkJobState: String, Codable, Equatable {
    case queued
    case preparingWorktree = "preparing_worktree"
    case fixing
    case reviewing
    case readyToMerge = "ready_to_merge"
    case merged
    case prCreated = "pr_created"
    case needsAttention = "needs_attention"
    case failed
    case canceled

    public var isActive: Bool {
        switch self {
        case .queued, .preparingWorktree, .fixing, .reviewing:
            return true
        default:
            return false
        }
    }

    public var isTerminal: Bool {
        switch self {
        case .merged, .prCreated, .failed, .canceled:
            return true
        default:
            return false
        }
    }
}

public struct ForkReviewRound: Codable, Equatable {
    public var round: Int
    public var verdict: String
    public var blockingCount: Int
    public var totalFindings: Int
    public var summary: String
    public var blockingItems: [ReviewFindingItem]

    public init(
        round: Int,
        verdict: String,
        blockingCount: Int,
        totalFindings: Int,
        summary: String,
        blockingItems: [ReviewFindingItem] = []
    ) {
        self.round = round
        self.verdict = verdict
        self.blockingCount = blockingCount
        self.totalFindings = totalFindings
        self.summary = summary
        self.blockingItems = blockingItems
    }
}

public struct ForkJobRecord: Codable, Equatable {
    public var jobId: String
    public var parentConversationId: String?
    public var forkConversationId: String?
    public var projectId: String?
    public var executionMode: String?
    public var projectRoot: String
    public var workspacePath: String
    public var worktreePath: String
    public var branchName: String
    public var baseCommit: String
    public var baseBranch: String?
    public var baselineCommit: String
    public var hadDirtyBaseline: Bool
    public var hasRemote: Bool
    public var title: String
    public var goal: String
    public var note: String
    public var findings: [ReviewFindingItem]
    public var taskKind: ForkTaskKind?
    public var clusterMode: ForkClusterMode?
    public var acceptanceCriteria: [String]?
    public var skipExternalReview: Bool?
    public var descendantConversationIds: [String]?
    public var model: String?
    public var modelLabel: String?
    public var language: String
    public var maxRounds: Int
    public var currentRound: Int
    public var autoMerge: Bool
    public var autoCreatePR: Bool?
    public var state: ForkJobState
    public var verdict: String?
    public var diffStat: String
    public var changedFiles: [String]
    public var fixSummary: String
    public var reviewSummary: String
    public var prUrl: String?
    public var prBranch: String?
    public var patchPath: String?
    public var reportedToParentAt: Date?
    public var lastReportedSignature: String?
    public var lastAutoReplySignature: String? = nil
    public var lastTranscriptOffset: UInt64? = nil
    public var conversationArchived: Bool?
    public var conversationArchivedAt: Date?
    public var error: String?
    public var workerPid: Int32?
    public var childPid: Int32?
    public var progress: [String]
    public var rounds: [ForkReviewRound]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        jobId: String,
        parentConversationId: String? = nil,
        projectRoot: String,
        workspacePath: String,
        title: String,
        goal: String,
        note: String = "",
        findings: [ReviewFindingItem] = [],
        taskKind: ForkTaskKind? = nil,
        clusterMode: ForkClusterMode? = nil,
        acceptanceCriteria: [String]? = nil,
        skipExternalReview: Bool? = nil,
        model: String? = nil,
        language: String = "zh",
        maxRounds: Int = 2,
        autoMerge: Bool = false,
        autoCreatePR: Bool? = nil,
        projectId: String? = nil,
        executionMode: String? = nil,
        modelLabel: String? = nil,
        childPid: Int32? = nil,
        now: Date = Date()
    ) {
        self.jobId = jobId
        self.parentConversationId = parentConversationId
        self.forkConversationId = nil
        self.projectId = projectId
        self.executionMode = executionMode
        self.projectRoot = projectRoot
        self.workspacePath = workspacePath
        self.worktreePath = ""
        self.branchName = "fix/mesh-\(jobId)"
        self.baseCommit = ""
        self.baseBranch = nil
        self.baselineCommit = ""
        self.hadDirtyBaseline = false
        self.hasRemote = false
        self.title = title
        self.goal = goal
        self.note = note
        self.findings = findings
        self.taskKind = taskKind
        self.clusterMode = clusterMode
        self.acceptanceCriteria = acceptanceCriteria
        self.skipExternalReview = skipExternalReview
        self.descendantConversationIds = nil
        self.model = model
        self.modelLabel = modelLabel
        self.language = language
        self.maxRounds = max(1, min(maxRounds, 3))
        self.currentRound = 0
        self.autoMerge = autoMerge
        self.autoCreatePR = autoCreatePR
        self.state = .queued
        self.verdict = nil
        self.diffStat = ""
        self.changedFiles = []
        self.fixSummary = ""
        self.reviewSummary = ""
        self.prUrl = nil
        self.prBranch = nil
        self.patchPath = nil
        self.reportedToParentAt = nil
        self.lastReportedSignature = nil
        self.lastAutoReplySignature = nil
        self.lastTranscriptOffset = nil
        self.conversationArchived = nil
        self.conversationArchivedAt = nil
        self.error = nil
        self.workerPid = nil
        self.childPid = childPid
        self.progress = []
        self.rounds = []
        self.createdAt = now
        self.updatedAt = now
    }

    public var effectiveTaskKind: ForkTaskKind {
        taskKind ?? (findings.isEmpty ? .generalFix : .reviewFix)
    }

    public var effectiveClusterMode: ForkClusterMode {
        clusterMode ?? .single
    }

    public var effectiveAcceptanceCriteria: [String] {
        acceptanceCriteria ?? []
    }

    public var shouldSkipExternalReview: Bool {
        skipExternalReview ?? effectiveClusterMode.usesBuiltInVerifier
    }

    public var shouldAutoCreatePR: Bool {
        autoCreatePR ?? true
    }
}
