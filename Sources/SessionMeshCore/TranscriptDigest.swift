import Foundation

public struct TranscriptSummary: Equatable {
    public let conversationId: String
    public let latestUserGoal: String
    public let latestAssistantConclusion: String
    public let modifiedAt: Date?
    public let digestText: String

    public init(
        conversationId: String,
        latestUserGoal: String,
        latestAssistantConclusion: String,
        modifiedAt: Date?,
        digestText: String
    ) {
        self.conversationId = conversationId
        self.latestUserGoal = latestUserGoal
        self.latestAssistantConclusion = latestAssistantConclusion
        self.modifiedAt = modifiedAt
        self.digestText = digestText
    }
}

public enum TranscriptDigest {
    public static let tailByteLimit: UInt64 = 256 * 1024

    public static func locateTranscript(
        conversationId: String,
        brainRoots: [URL] = AppPaths.brainRoots
    ) -> URL? {
        guard Redaction.isSafeIdentifier(conversationId) else { return nil }
        let fm = FileManager.default
        for root in brainRoots {
            let candidate = root
                .appendingPathComponent(conversationId, isDirectory: true)
                .appendingPathComponent(".system_generated/logs/transcript.jsonl")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    public static func currentFileSize(
        conversationId: String,
        brainRoots: [URL] = AppPaths.brainRoots
    ) -> UInt64? {
        guard let url = locateTranscript(conversationId: conversationId, brainRoots: brainRoots),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            return nil
        }
        return size
    }

    /// 从尾部回溯定位最后一条新轮次输入（`USER_INPUT` 或主分支直达管道 `SYSTEM_MESSAGE`）行之后的精确字节偏移，消除 `monitorOnly` 投递后跳至 EOF 漏读同轮事件。
    public static func offsetAfterLatestUserTurn(
        conversationId: String,
        brainRoots: [URL] = AppPaths.brainRoots
    ) -> UInt64? {
        guard let fileURL = locateTranscript(conversationId: conversationId, brainRoots: brainRoots),
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return 0 }
        let windowStart = fileSize > tailByteLimit ? (fileSize - tailByteLimit) : 0
        try? handle.seek(toOffset: windowStart)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return fileSize }

        var cursor = data.startIndex
        if windowStart > 0, let firstNL = data.firstIndex(of: 0x0A) {
            cursor = data.index(after: firstNL)
        }
        var latestTurnEndOffset: UInt64?
        while cursor < data.endIndex {
            let lineEnd = data[cursor...].firstIndex(of: 0x0A) ?? data.endIndex
            let lineSlice = data[cursor..<lineEnd]
            let nextCursor = lineEnd < data.endIndex ? data.index(after: lineEnd) : data.endIndex
            if !lineSlice.isEmpty,
               let obj = try? JSONSerialization.jsonObject(with: Data(lineSlice)) as? [String: Any] {
                let type = (obj["type"] as? String) ?? ""
                let content = (obj["content"] as? String) ?? ""
                if type == "USER_INPUT" || (type == "SYSTEM_MESSAGE" && content.contains("MESH-DIRECT-PIPE")) {
                    let relBytes = data.distance(from: data.startIndex, to: nextCursor)
                    latestTurnEndOffset = windowStart + UInt64(relBytes)
                }
            }
            cursor = nextCursor
        }
        return latestTurnEndOffset ?? fileSize
    }

    public static func extractSummary(
        conversationId: String,
        maxChars: Int = 1800,
        brainRoots: [URL] = AppPaths.brainRoots
    ) -> TranscriptSummary? {
        guard let fileURL = locateTranscript(conversationId: conversationId, brainRoots: brainRoots) else {
            return nil
        }
        return extractSummary(conversationId: conversationId, from: fileURL, maxChars: maxChars)
    }

    public static func extractSummary(
        conversationId: String,
        from fileURL: URL,
        maxChars: Int = 1800
    ) -> TranscriptSummary? {
        guard let rawText = readTailUTF8(of: fileURL) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let modifiedAt = attrs?[.modificationDate] as? Date

        var userTurns: [String] = []
        var assistantTurns: [String] = []

        for line in rawText.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let type = (obj["type"] as? String) ?? ""
            let content = (obj["content"] as? String) ?? ""
            guard !content.isEmpty else { continue }
            if type == "USER_INPUT" {
                let cleaned = extractUserRequest(content)
                if !cleaned.isEmpty {
                    userTurns.append(cleaned)
                }
            } else if type == "PLANNER_RESPONSE" || type == "AGENT_RESPONSE" {
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    assistantTurns.append(trimmed)
                }
            }
        }

        let lastUser = Redaction.sanitizeMultiline(userTurns.last ?? "", maxLength: 500)
        let assistantCap = max(900, min(max(900, maxChars - 400), 2400))
        let lastAssistant = Redaction.sanitizeMultilineTail(assistantTurns.last ?? "", maxLength: assistantCap)
        var sections: [String] = []
        let recentUsers = userTurns.suffix(3).map { Redaction.sanitize($0, maxLength: 220) }.filter { !$0.isEmpty }
        if !recentUsers.isEmpty {
            sections.append("最近主会话诉求：\n" + recentUsers.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !lastAssistant.isEmpty {
            let usedChars = sections.joined(separator: "\n\n").count
            let headerPrefix = "主会话最新结论/约束：\n"
            let remaining = max(200, maxChars - usedChars - headerPrefix.count - (sections.isEmpty ? 0 : 2))
            let tailBoundedAssistant = Redaction.sanitizeMultilineTail(lastAssistant, maxLength: remaining)
            sections.append(headerPrefix + tailBoundedAssistant)
        }
        let digest = Redaction.sanitizeMultilineTail(sections.joined(separator: "\n\n"), maxLength: maxChars)
        return TranscriptSummary(
            conversationId: conversationId,
            latestUserGoal: lastUser,
            latestAssistantConclusion: lastAssistant,
            modifiedAt: modifiedAt,
            digestText: digest
        )
    }

    private static func readTailUTF8(of fileURL: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let offset = fileSize > tailByteLimit ? fileSize - tailByteLimit : 0
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd() else { return nil }
        var text = String(decoding: data, as: UTF8.self)
        if offset > 0, let nl = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: nl)...])
        }
        return text
    }

    private static func extractUserRequest(_ raw: String) -> String {
        if let start = raw.range(of: "<USER_REQUEST>"),
           let end = raw.range(of: "</USER_REQUEST>", range: start.upperBound..<raw.endIndex) {
            return String(raw[start.upperBound..<end.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
