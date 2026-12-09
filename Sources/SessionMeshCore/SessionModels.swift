import Foundation

public enum SessionState: String, Codable, Equatable {
    case running
    case idle
    case stopped
    case completed
    case unknown
}

public struct Session: Codable, Equatable {
    public var id: String
    public var title: String
    public var state: SessionState
    public var lastSeen: Date
    public var projectRoot: String?
    public var workDir: String?
    public var parentSessionId: String?
    public var isForkWorker: Bool

    public init(
        id: String,
        title: String,
        state: SessionState = .unknown,
        lastSeen: Date = Date(),
        projectRoot: String? = nil,
        workDir: String? = nil,
        parentSessionId: String? = nil,
        isForkWorker: Bool = false
    ) {
        self.id = id
        self.title = title
        self.state = state
        self.lastSeen = lastSeen
        self.projectRoot = projectRoot
        self.workDir = workDir
        self.parentSessionId = parentSessionId
        self.isForkWorker = isForkWorker
    }
}

public struct RosterPeer: Codable, Equatable {
    public let id: String
    public let title: String
    public let state: SessionState
    public let lastSeen: Date
    public let workDir: String?

    public init(id: String, title: String, state: SessionState, lastSeen: Date, workDir: String? = nil) {
        self.id = id
        self.title = title
        self.state = state
        self.lastSeen = lastSeen
        self.workDir = workDir
    }
}

public enum MeshJSON {
    public static func makeEncoder(pretty: Bool = false) -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        var fmt: JSONEncoder.OutputFormatting = [.sortedKeys]
        if pretty { fmt.insert(.prettyPrinted) }
        enc.outputFormatting = fmt
        return enc
    }

    public static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }
}
