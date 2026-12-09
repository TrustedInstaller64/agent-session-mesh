import Foundation

public enum Redaction {
    public static let maxTitleLength = 60

    private static let secretPatterns: [NSRegularExpression] = {
        let patterns = [
            "gh[pousr]_[A-Za-z0-9_]{16,}",
            "AIza[0-9A-Za-z\\-_]{30,}",
            "sk-[A-Za-z0-9\\-_]{20,}",
            "(?i)Bearer\\s+[A-Za-z0-9\\._\\-]{16,}",
            "(?i)(token|api_key|apikey|secret|password)\\s*[:=]\\s*[\"']?[A-Za-z0-9_\\-\\.]{12,}[\"']?"
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// 脱敏、清理控制字符并单行截断，不做引号/反斜杠转义（用于持久化存储与 UI 展示，防止重复转义）。
    public static func clean(_ text: String, maxLength: Int = maxTitleLength) -> String {
        let scrubbed = redactSecrets(text)
        let plain = stripControlCharacters(scrubbed)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return truncate(plain, to: maxLength)
    }

    /// 脱敏并转义双引号与反斜杠（仅用于单行日志键值对 formatContext 渲染）。
    public static func sanitize(_ text: String, maxLength: Int = maxTitleLength) -> String {
        escape(clean(text, maxLength: maxLength))
    }

    public static func sanitizeMultiline(_ text: String, maxLength: Int = 2400) -> String {
        let scrubbed = redactSecrets(text)
        let filtered = String(scrubbed.unicodeScalars.filter { scalar in
            if scalar == "\n" || scalar == "\t" { return true }
            return scalar.properties.generalCategory != .control
        })
        return truncate(filtered.trimmingCharacters(in: .whitespacesAndNewlines), to: maxLength)
    }

    public static func sanitizeMultilineTail(_ text: String, maxLength: Int = 2400) -> String {
        let scrubbed = redactSecrets(text)
        let filtered = String(scrubbed.unicodeScalars.filter { scalar in
            if scalar == "\n" || scalar == "\t" { return true }
            return scalar.properties.generalCategory != .control
        })
        return truncateTail(filtered.trimmingCharacters(in: .whitespacesAndNewlines), to: maxLength)
    }

    public static func sanitizePath(_ path: String) -> String {
        escape(stripControlCharacters(path))
    }

    public static func redactSecrets(_ text: String) -> String {
        var result = text
        for regex in secretPatterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "[REDACTED]")
        }
        return result
    }

    public static func truncate(_ text: String, to maxLength: Int) -> String {
        guard maxLength > 0, text.count > maxLength else { return text }
        if maxLength <= 3 {
            return String(text.prefix(maxLength))
        }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    public static func truncateTail(_ text: String, to maxLength: Int) -> String {
        guard maxLength > 0, text.count > maxLength else { return text }
        if maxLength <= 3 {
            return String(text.suffix(maxLength))
        }
        return "…" + String(text.suffix(maxLength - 1))
    }

    public static func stripControlCharacters(_ text: String) -> String {
        String(text.filter { !$0.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) })
    }

    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    public static func isSafeIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
