import Foundation

public struct ParsedReviewReport: Equatable {
    public let verdict: String
    public let summary: String
    public let findings: [ReviewFindingItem]

    public var blockingFindings: [ReviewFindingItem] {
        findings.filter {
            let sev = $0.severity.lowercased()
            return sev == "critical" || sev == "major"
        }
    }

    public var isApproved: Bool {
        let v = verdict.uppercased()
        return (v == "APPROVE" || v == "COMMENT") && blockingFindings.isEmpty
    }
}

extension AgyStreamParser {
    private static let validVerdicts: Set<String> = ["APPROVE", "COMMENT", "REQUEST_CHANGES"]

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
            let rawFindings = (obj["findings"] as? [[String: Any]]) ?? []
            let findings: [ReviewFindingItem] = rawFindings.enumerated().map { idx, item in
                ReviewFindingItem(
                    id: (item["id"] as? String) ?? "R\(idx + 1)",
                    severity: ((item["severity"] as? String) ?? "minor").lowercased(),
                    category: ((item["category"] as? String) ?? "correctness").lowercased(),
                    title: (item["title"] as? String) ?? "复审问题",
                    file: (item["file"] as? String) ?? "",
                    line: "\(item["line"] ?? "-")",
                    why: (item["why"] as? String) ?? (item["detail"] as? String) ?? "",
                    fix: (item["fix"] as? String) ?? (item["suggestion"] as? String) ?? ""
                )
            }
            return ParsedReviewReport(verdict: verdict, summary: summary, findings: findings)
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
