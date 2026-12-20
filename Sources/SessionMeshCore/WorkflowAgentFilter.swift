import Foundation
import SQLite3

public enum WorkflowAgentFilter {
    public static let snapshotFreshnessWindow: TimeInterval = 30 * 60

    public static var defaultSummariesDBURL: URL {
        AppPaths.homeDirectory.appendingPathComponent(".gemini/antigravity/conversations/conversation_summaries.db")
    }

    public static var candidateSummariesDBURLs: [URL] {
        let gemini = AppPaths.homeDirectory.appendingPathComponent(".gemini", isDirectory: true)
        return [
            defaultSummariesDBURL,
            gemini.appendingPathComponent("antigravity/conversation_summaries.db"),
            gemini.appendingPathComponent("antigravity-cli/conversation_summaries.db"),
            gemini.appendingPathComponent("antigravity-ide/conversation_summaries.db")
        ]
    }

    public static let workflowPromptPrefixes: [String] = [
        "Break this engineering task into ",
        "Thoroughness: very thorough.",
        "Perspective A (Minimal Surgical):",
        "Perspective B (Clean Architecture):",
        "Perspective C (Red-Team Devil's Advocate):",
        "Synthesize the two competing architectural proposals",
        "Execute implementation slice ",
        "You are the stateful adversarial verifier for ",
        "Fix the verified failures from Verification Round ",
        "Write a concise, authoritative engineering delivery report"
    ]

    public static let workflowBoundaryMarkers: [String] = ["[Workspace Boundary]", "Overall task:"]

    public static func isInternalWorkflowOrSubagent(
        conversationId: String?,
        title: String? = nil,
        lastUserInput: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        summariesDBURL: URL? = nil,
        teamHome: URL? = nil,
        workspacePath: String? = nil,
        now: Date = Date()
    ) -> Bool {
        if environment["AGY_CODE_REVIEW_NO_MCP"] == "1" { return true }
        if matchesPromptPrefix(title) || matchesPromptPrefix(lastUserInput) { return true }

        let cid = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cid.isEmpty {
            for dbURL in resolveSummariesDBURLs(summariesDBURL: summariesDBURL, environment: environment)
            where queryIsInternalInSQLite(conversationId: cid, dbURL: dbURL) {
                return true
            }
        }
        if containsBoundaryMarker(title) || containsBoundaryMarker(lastUserInput) {
            return matchesRunningWorkflowSnapshot(
                conversationId: cid, environment: environment, teamHome: teamHome, workspacePath: workspacePath, now: now
            )
        }
        return false
    }

    private static func resolveSummariesDBURLs(summariesDBURL: URL?, environment: [String: String]) -> [URL] {
        if let summariesDBURL { return [summariesDBURL] }
        if let raw = environment["AGY_SUMMARIES_DB_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return [URL(fileURLWithPath: HookHandlers.canonicalPath(raw))]
        }
        return candidateSummariesDBURLs
    }

    private static func queryIsInternalInSQLite(conversationId: String, dbURL: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL.path),
              (attrs[.type] as? FileAttributeType) != .typeDirectory,
              ((attrs[.size] as? NSNumber)?.uint64Value ?? 0) > 0 else {
            return false
        }
        var rawDB: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db = rawDB else {
            if let rawDB { sqlite3_close(rawDB) }
            return false
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        let sql = "SELECT agent_name, parent_conversation_id, nesting_depth FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1;"
        var rawStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &rawStmt, nil) == SQLITE_OK, let stmt = rawStmt else {
            if let rawStmt { sqlite3_finalize(rawStmt) }
            return false
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = conversationId.withCString { sqlite3_bind_text(stmt, 1, $0, -1, transient) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        let agentName = sqlite3_column_text(stmt, 0).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parentCid = sqlite3_column_text(stmt, 1).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nestingDepth = sqlite3_column_int(stmt, 2)
        return !agentName.isEmpty || !parentCid.isEmpty || nestingDepth > 0
    }

    private static func matchesPromptPrefix(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        let leadingTrimmed = String(raw.drop(while: \.isWhitespace))
        return !leadingTrimmed.isEmpty && workflowPromptPrefixes.contains { leadingTrimmed.hasPrefix($0) }
    }

    private static func containsBoundaryMarker(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty else { return false }
        return workflowBoundaryMarkers.contains { raw.contains($0) }
    }

    private static func matchesRunningWorkflowSnapshot(
        conversationId: String,
        environment: [String: String],
        teamHome: URL?,
        workspacePath: String?,
        now: Date
    ) -> Bool {
        let baseHome: URL = {
            if let teamHome { return teamHome }
            if let envHome = environment["AGY_TEAM_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envHome.isEmpty {
                return URL(fileURLWithPath: HookHandlers.canonicalPath(envHome), isDirectory: true)
            }
            return URL(fileURLWithPath: "/tmp/agy-teams", isDirectory: true)
        }()
        let ultracodeDir = baseHome.appendingPathComponent("ultracode", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: ultracodeDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return false }

        for fileURL in files where fileURL.lastPathComponent.hasPrefix("latest-") && fileURL.lastPathComponent.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: fileURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "running",
                  obj["deletedAt"] == nil || obj["deletedAt"] is NSNull else { continue }
            let ownerCid = ((obj["ownerCid"] as? String) ?? (obj["conversationId"] as? String) ?? (obj["ownerConversationId"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !ownerCid.isEmpty && ownerCid == conversationId { continue }
            if isFreshSnapshot(obj: obj, fileURL: fileURL, now: now), matchesProjectScope(obj: obj, workspacePath: workspacePath) {
                return true
            }
        }
        return false
    }

    private static func isFreshSnapshot(obj: [String: Any], fileURL: URL, now: Date) -> Bool {
        let rawTS = obj["heartbeatAt"] ?? obj["updatedAt"] ?? obj["createdAt"]
        let timestamp: Date? = {
            if let num = rawTS as? NSNumber {
                let val = num.doubleValue
                return Date(timeIntervalSince1970: val > 1_000_000_000_000 ? val / 1000.0 : val)
            }
            if let str = rawTS as? String {
                if let val = Double(str) { return Date(timeIntervalSince1970: val > 1_000_000_000_000 ? val / 1000.0 : val) }
                return ISO8601DateFormatter().date(from: str)
            }
            return (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
        }()
        guard let timestamp else { return false }
        return now.timeIntervalSince(timestamp) <= snapshotFreshnessWindow
    }

    private static func matchesProjectScope(obj: [String: Any], workspacePath: String?) -> Bool {
        guard let ws = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty else { return true }
        let snapPaths = [obj["workspace"] as? String, obj["worktreePath"] as? String, obj["projectRoot"] as? String]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !snapPaths.isEmpty else { return true }
        let callerCanon = HookHandlers.canonicalPath(ws)
        let callerProj = HookHandlers.canonicalPath(ProjectIdentity.projectRoot(for: ws))
        return snapPaths.contains { raw in
            let snapCanon = HookHandlers.canonicalPath(raw)
            return HookHandlers.isSameOrSubpath(callerCanon, of: snapCanon)
                || HookHandlers.isSameOrSubpath(snapCanon, of: callerCanon)
                || callerProj == HookHandlers.canonicalPath(ProjectIdentity.projectRoot(for: raw))
        }
    }
}
