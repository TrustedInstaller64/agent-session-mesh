import Foundation

public struct ReviewFindingItem: Codable, Equatable {
    public var id: String
    public var severity: String
    public var category: String
    public var title: String
    public var file: String
    public var line: String
    public var why: String
    public var fix: String
    public var confidence: String

    private enum CodingKeys: String, CodingKey {
        case id, severity, category, title, file, line, why, fix, confidence
    }

    public init(
        id: String,
        severity: String = "major",
        category: String = "correctness",
        title: String,
        file: String = "",
        line: String = "-",
        why: String = "",
        fix: String = "",
        confidence: String = "high"
    ) {
        self.id = id
        self.severity = severity
        self.category = category
        self.title = title
        self.file = file
        self.line = line
        self.why = why
        self.fix = fix
        let trimmed = confidence.trimmingCharacters(in: .whitespacesAndNewlines)
        self.confidence = trimmed.isEmpty ? "high" : trimmed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.severity = try container.decodeIfPresent(String.self, forKey: .severity) ?? "major"
        self.category = try container.decodeIfPresent(String.self, forKey: .category) ?? "correctness"
        self.title = try container.decode(String.self, forKey: .title)
        self.file = try container.decodeIfPresent(String.self, forKey: .file) ?? ""
        self.line = try container.decodeIfPresent(String.self, forKey: .line) ?? "-"
        self.why = try container.decodeIfPresent(String.self, forKey: .why) ?? ""
        self.fix = try container.decodeIfPresent(String.self, forKey: .fix) ?? ""
        let rawConfidence = try container.decodeIfPresent(String.self, forKey: .confidence)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.confidence = rawConfidence.isEmpty ? "high" : rawConfidence
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(severity, forKey: .severity)
        try container.encode(category, forKey: .category)
        try container.encode(title, forKey: .title)
        try container.encode(file, forKey: .file)
        try container.encode(line, forKey: .line)
        try container.encode(why, forKey: .why)
        try container.encode(fix, forKey: .fix)
        try container.encode(confidence, forKey: .confidence)
    }
}

public struct ParsedReviewReport: Equatable {
    public let verdict: String
    public let summary: String
    public let findings: [ReviewFindingItem]

    public init(verdict: String, summary: String, findings: [ReviewFindingItem]) {
        self.verdict = verdict
        self.summary = summary
        self.findings = findings
    }

    public var blockingFindings: [ReviewFindingItem] {
        findings.filter {
            let sev = $0.severity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let conf = $0.confidence.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return (sev == "critical" || sev == "major") && conf == "high"
        }
    }

    public var isApproved: Bool {
        let v = verdict.uppercased()
        return (v == "APPROVE" || v == "COMMENT") && blockingFindings.isEmpty
    }
}

extension AgyStreamParser {
    private static let validVerdicts: Set<String> = ["APPROVE", "COMMENT", "REQUEST_CHANGES"]

    static func normalizeReviewConfidence(_ raw: Any?) -> String {
        guard let str = raw as? String else { return "high" }
        let normalized = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty { return "high" }
        return normalized == "high" ? "high" : "medium"
    }

    public static func extractReviewReport(from rawText: String) -> ParsedReviewReport? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var candidates: [String] = [text]
        candidates.append(contentsOf: extractFencedJSONBlocks(text).reversed())
        candidates.append(contentsOf: extractBalancedJSONObjects(text).reversed())

        for cand in candidates {
            guard let data = cand.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawVerdict = obj["verdict"] as? String else {
                continue
            }
            let verdict = rawVerdict.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard validVerdicts.contains(verdict) else { continue }
            let summary = ((obj["summary"] as? String) ?? "已完成自动二次复审。").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawFindings = ((obj["findings"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }
            let findings: [ReviewFindingItem] = rawFindings.enumerated().map { idx, item in
                ReviewFindingItem(
                    id: (item["id"] as? String) ?? "R\(idx + 1)",
                    severity: ((item["severity"] as? String) ?? "minor").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    category: ((item["category"] as? String) ?? "correctness").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    title: (item["title"] as? String) ?? "复审问题",
                    file: (item["file"] as? String) ?? "",
                    line: "\(item["line"] ?? "-")",
                    why: (item["why"] as? String) ?? (item["detail"] as? String) ?? "",
                    fix: (item["fix"] as? String) ?? (item["suggestion"] as? String) ?? "",
                    confidence: normalizeReviewConfidence(item["confidence"])
                )
            }
            let initialReport = ParsedReviewReport(verdict: verdict, summary: summary, findings: findings)
            if verdict == "REQUEST_CHANGES" && !findings.isEmpty && initialReport.blockingFindings.isEmpty {
                return ParsedReviewReport(verdict: "COMMENT", summary: summary, findings: findings)
            }
            return initialReport
        }
        return nil
    }

    private static func extractFencedJSONBlocks(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "```(?:json)?\\s*(\\{[\\s\\S]*?\\})\\s*```", options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    private static func extractBalancedJSONObjects(_ text: String) -> [String] {
        var results: [String] = []
        var depth = 0
        var startIdx: String.Index?
        var inString = false
        var escaped = false
        for idx in text.indices {
            let ch = text[idx]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
                continue
            }
            if ch == "\"" { inString = true }
            else if ch == "{" {
                if depth == 0 { startIdx = idx }
                depth += 1
            } else if ch == "}", depth > 0 {
                depth -= 1
                if depth == 0, let s = startIdx {
                    results.append(String(text[s...idx]))
                    startIdx = nil
                }
            }
        }
        return results
    }
}
