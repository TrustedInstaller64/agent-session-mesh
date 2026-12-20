import Foundation

public enum ThinkingLevel: String, Codable, Equatable, CaseIterable {
    case low = "low", medium = "medium", high = "high", xhigh = "xhigh"
    public var displayLabel: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "XHigh"
        }
    }
}

public struct ResolvedModelSpec: Equatable {
    public let model: String
    public let desktopModelId: String
    public let thinkingLevel: String
    public let modelLabel: String
    public let inheritedFromParent: Bool

    public init(model: String, desktopModelId: String, thinkingLevel: String, modelLabel: String, inheritedFromParent: Bool = false) {
        self.model = model
        self.desktopModelId = desktopModelId
        self.thinkingLevel = thinkingLevel
        self.modelLabel = modelLabel
        self.inheritedFromParent = inheritedFromParent
    }

    public var displaySummary: String {
        ModelSpecResolver.formatDisplaySummary(model: model, thinkingLevel: thinkingLevel, modelLabel: modelLabel)
    }
}

public enum ModelSpecResolver {
    public static let fallbackModelId = "gemini-4-carbon-high"
    public static let fallbackThinkingLevel: ThinkingLevel = .high
    public static let fallbackModelLabel = "Gemini Carbon (High)"

    private static let inheritKeywords: Set<String> = ["", "inherit", "auto", "follow", "default"]

    private struct FamilyDescriptor {
        let idPrefix: String
        let labelPrefix: String
        let supportsXHigh: Bool

        func clamp(_ level: ThinkingLevel) -> ThinkingLevel {
            (!supportsXHigh && level == .xhigh) ? .high : level
        }
        func officialId(for level: ThinkingLevel) -> String { "\(idPrefix)-\(clamp(level).rawValue)" }
        func displayLabel(for level: ThinkingLevel) -> String { "\(labelPrefix) (\(clamp(level).displayLabel))" }
    }

    private static let carbonFamily = FamilyDescriptor(idPrefix: "gemini-4-carbon", labelPrefix: "Gemini Carbon", supportsXHigh: false)

    private static func matchFamily(_ slug: String) -> FamilyDescriptor? {
        switch slug {
        case "neon", "gemini-neon", "gemini-4-neon": return FamilyDescriptor(idPrefix: "gemini-4-neon", labelPrefix: "Gemini Neon", supportsXHigh: true)
        case "carbon", "gemini-carbon", "gemini-4-carbon": return carbonFamily
        case "helium", "gemini-helium", "gemini-4-helium": return FamilyDescriptor(idPrefix: "gemini-helium", labelPrefix: "Gemini Helium", supportsXHigh: true)
        case "hydrogen", "gemini-hydrogen", "gemini-4-hydrogen", "flash": return FamilyDescriptor(idPrefix: "gemini-4-hydrogen", labelPrefix: "Gemini Hydrogen", supportsXHigh: true)
        case "argon", "gemini-argon", "gemini-4-argon": return FamilyDescriptor(idPrefix: "gemini-4-argon", labelPrefix: "Gemini Argon", supportsXHigh: true)
        case "opus", "claude-opus", "opus-5-5", "claude-opus-5-5": return FamilyDescriptor(idPrefix: "claude-opus-5-5", labelPrefix: "Claude Opus 5.5", supportsXHigh: false)
        case "sonnet", "claude-sonnet", "sonnet-5-5", "claude-sonnet-5-5": return FamilyDescriptor(idPrefix: "claude-sonnet-5-5", labelPrefix: "Claude Sonnet 5.5", supportsXHigh: false)
        default: return nil
        }
    }

    public static func isValidThinkingLevelInput(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && (isInheritKeyword(trimmed) || parseThinkingLevel(trimmed) != nil)
    }

    public static func isInheritKeyword(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if inheritKeywords.contains(lower) { return true }
        if lower.hasPrefix("orchestrator:") {
            let body = String(lower.dropFirst("orchestrator:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if inheritKeywords.contains(body) { return true }
        }
        return false
    }

    public static func parseThinkingLevel(_ raw: String?) -> ThinkingLevel? {
        guard let raw else { return nil }
        var token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while token.hasPrefix("(") || token.hasPrefix("[") { token.removeFirst() }
        while token.hasSuffix(")") || token.hasSuffix("]") { token.removeLast() }
        token = slugify(token)
        if inheritKeywords.contains(token) { return nil }
        switch token {
        case "low": return .low
        case "medium", "middle", "mid", "med": return .medium
        case "high": return .high
        case "xhigh", "extra-high", "x-high", "extrahigh", "max": return .xhigh
        default: return nil
        }
    }

    public static func resolve(
        rawModel: String?,
        rawThinkingLevel: String?,
        rawModelLabel: String? = nil,
        parentConversationId: String? = nil,
        brainRoots: [URL] = AppPaths.brainRoots
    ) -> ResolvedModelSpec {
        let explicitLevel = parseThinkingLevel(rawThinkingLevel)
        let trimmedLabel = rawModelLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validCustomLabel = (trimmedLabel?.isEmpty == false) ? trimmedLabel : nil

        var cachedParent: String??
        func loadParentSpec() -> String? {
            if let cachedParent { return cachedParent }
            let pid = parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let loaded = pid.isEmpty ? nil : TranscriptDigest.extractLatestModelSpec(conversationId: pid, brainRoots: brainRoots)
            cachedParent = loaded
            return loaded
        }

        if isInheritKeyword(rawModel) {
            if let inheritedRaw = loadParentSpec(), !isInheritKeyword(inheritedRaw) {
                let res = resolveConcrete(spec: inheritedRaw, explicitLevel: explicitLevel, fallbackLevel: fallbackThinkingLevel, overrideSingle: explicitLevel != nil, overrideDual: explicitLevel != nil)
                return ResolvedModelSpec(model: res.model, desktopModelId: res.desktopModelId, thinkingLevel: res.thinkingLevel, modelLabel: validCustomLabel ?? res.modelLabel, inheritedFromParent: true)
            }
            let lv = carbonFamily.clamp(explicitLevel ?? fallbackThinkingLevel)
            let id = carbonFamily.officialId(for: lv)
            return ResolvedModelSpec(model: id, desktopModelId: id, thinkingLevel: lv.rawValue, modelLabel: validCustomLabel ?? carbonFamily.displayLabel(for: lv), inheritedFromParent: false)
        }

        let inheritedFallback: ThinkingLevel = {
            if let explicitLevel { return explicitLevel }
            if isInheritKeyword(rawThinkingLevel), let pSpec = loadParentSpec(),
               let tail = inferThinkingLevelString(from: pSpec)?.split(separator: "+").last.map(String.init),
               let parsed = parseThinkingLevel(tail) {
                return parsed
            }
            return fallbackThinkingLevel
        }()

        let res = resolveConcrete(spec: rawModel ?? fallbackModelId, explicitLevel: explicitLevel, fallbackLevel: inheritedFallback, overrideSingle: explicitLevel != nil)
        return ResolvedModelSpec(model: res.model, desktopModelId: res.desktopModelId, thinkingLevel: res.thinkingLevel, modelLabel: validCustomLabel ?? res.modelLabel, inheritedFromParent: false)
    }

    public static func normalizeExplicitModel(_ raw: String?) -> String? {
        guard let raw, !isInheritKeyword(raw) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("orchestrator:") {
            let body = String(trimmed.dropFirst("orchestrator:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.contains("+") {
                let parts = body.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
                if isInheritKeyword(String(parts[0])) || isInheritKeyword(String(parts[1])) { return nil }
            } else if isInheritKeyword(body) {
                return nil
            }
        }
        return resolveConcrete(spec: trimmed, explicitLevel: nil, fallbackLevel: fallbackThinkingLevel, overrideSingle: false).model
    }

    public static func resolveDesktopModelId(from spec: String?) -> String? {
        normalizeExplicitModel(spec).map(desktopId(forNormalizedModel:))
    }

    public static func inferThinkingLevelString(from spec: String?) -> String? {
        guard let spec, !isInheritKeyword(spec) else { return nil }
        return resolveConcrete(spec: spec, explicitLevel: nil, fallbackLevel: fallbackThinkingLevel, overrideSingle: false).thinkingLevel
    }

    public static func formatDisplaySummary(model: String?, thinkingLevel: String?, modelLabel: String?) -> String {
        let m = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let t = thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let l = modelLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if m.isEmpty && l.isEmpty { return "unspecified (thinking: \(t.isEmpty ? "default" : t))" }
        if !m.isEmpty && !isInheritKeyword(m) {
            let res = resolveConcrete(spec: m, explicitLevel: parseThinkingLevel(t), fallbackLevel: fallbackThinkingLevel, overrideSingle: false)
            let finalModel = res.model
            let finalThinking = t.isEmpty ? res.thinkingLevel : t
            let finalLabel = l.isEmpty ? res.modelLabel : l
            return finalLabel == finalModel
                ? "\(finalModel) (thinking: \(finalThinking))"
                : "\(finalLabel) (model: \(finalModel), thinking: \(finalThinking))"
        }
        return "\(l.isEmpty ? m : l) (thinking: \(t.isEmpty ? "default" : t))"
    }

    private static func resolveConcrete(spec: String, explicitLevel: ThinkingLevel?, fallbackLevel: ThinkingLevel, overrideSingle: Bool, overrideDual: Bool = false) -> ResolvedModelSpec {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("orchestrator:") {
            let body = String(trimmed.dropFirst("orchestrator:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.contains("+") {
                let parts = body.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
                let p = resolveSingle(String(parts[0]), explicit: explicitLevel, fallback: fallbackLevel, override: overrideDual)
                let e = resolveSingle(String(parts[1]), explicit: explicitLevel, fallback: fallbackLevel, override: overrideDual)
                let combined = "orchestrator:\(p.id)+\(e.id)"
                let lv = (p.level == e.level) ? p.level.rawValue : "\(p.level.rawValue)+\(e.level.rawValue)"
                return ResolvedModelSpec(model: combined, desktopModelId: desktopId(forNormalizedModel: combined), thinkingLevel: lv, modelLabel: "Orchestrator (\(p.label) + \(e.label))")
            }
            let p = resolveSingle(body, explicit: explicitLevel, fallback: fallbackLevel, override: overrideSingle)
            let combined = "orchestrator:\(p.id)"
            return ResolvedModelSpec(model: combined, desktopModelId: desktopId(forNormalizedModel: combined), thinkingLevel: p.level.rawValue, modelLabel: "Orchestrator (\(p.label))")
        }
        if let orch = matchDirectOrchestrator(trimmed) {
            let rawLv = explicitLevel ?? fallbackLevel
            let lv = (!orch.supportsXHigh && rawLv == .xhigh) ? .high : rawLv
            return ResolvedModelSpec(model: orch.id, desktopModelId: orch.id, thinkingLevel: lv.rawValue, modelLabel: orch.label)
        }
        let s = resolveSingle(trimmed, explicit: explicitLevel, fallback: fallbackLevel, override: overrideSingle)
        return ResolvedModelSpec(model: s.id, desktopModelId: s.id, thinkingLevel: s.level.rawValue, modelLabel: s.label)
    }

    private static func matchDirectOrchestrator(_ raw: String) -> (id: String, label: String, supportsXHigh: Bool)? {
        switch slugify(raw) {
        case "gemini-pro-orchestrator", "orchestrator", "orchestrator-carbon", "gemini-orchestrator", "gemini-orchestrator-carbon":
            return ("gemini-pro-orchestrator", "Orchestrator (Carbon)", false)
        case "gemini-pro-orchestrator-neon", "orchestrator-neon", "gemini-orchestrator-neon":
            return ("gemini-pro-orchestrator-neon", "Orchestrator (Neon)", true)
        case "gemini-pro-orchestrator-argon", "orchestrator-argon", "gemini-orchestrator-argon":
            return ("gemini-pro-orchestrator-argon", "Orchestrator (Argon)", true)
        default: return nil
        }
    }

    private static func resolveSingle(_ raw: String, explicit: ThinkingLevel?, fallback: ThinkingLevel, override: Bool) -> (id: String, level: ThinkingLevel, label: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let (basePart, bracketLv) = stripTrailingBracketLevel(trimmed)
        let slug = slugify(basePart)
        let (familySlug, suffixLv) = stripTrailingSlugLevel(slug, allowStrip: bracketLv == nil)
        let embedded = bracketLv ?? suffixLv
        if let family = matchFamily(familySlug) {
            let chosen = family.clamp((override ? explicit : nil) ?? embedded ?? explicit ?? fallback)
            return (family.officialId(for: chosen), chosen, family.displayLabel(for: chosen))
        }
        if let orch = matchDirectOrchestrator(trimmed) {
            let rawLv = explicit ?? fallback
            return (orch.id, (!orch.supportsXHigh && rawLv == .xhigh) ? .high : rawLv, orch.label)
        }
        let unsafe = trimmed.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "[" || $0 == "]" })
        let safeId = unsafe ? (slug.isEmpty ? fallbackModelId : slug) : (trimmed.isEmpty ? fallbackModelId : trimmed)
        let lv = (override ? explicit : nil) ?? embedded ?? explicit ?? fallback
        return (safeId, lv, trimmed.isEmpty ? fallbackModelLabel : trimmed)
    }

    private static func stripTrailingBracketLevel(_ trimmed: String) -> (String, ThinkingLevel?) {
        for (o, c) in [("(", ")"), ("[", "]")] as [(Character, Character)] where trimmed.hasSuffix(String(c)) {
            if let idx = trimmed.lastIndex(of: o), idx > trimmed.startIndex,
               let parsed = parseThinkingLevel(String(trimmed[trimmed.index(after: idx)..<trimmed.index(before: trimmed.endIndex)])) {
                return (String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines), parsed)
            }
        }
        return (trimmed, nil)
    }

    private static func stripTrailingSlugLevel(_ slug: String, allowStrip: Bool) -> (String, ThinkingLevel?) {
        guard allowStrip else { return (slug, nil) }
        let suffixes: [(String, ThinkingLevel)] = [
            ("-extra-high", .xhigh), ("-x-high", .xhigh), ("-extrahigh", .xhigh), ("-xhigh", .xhigh), ("-max", .xhigh),
            ("-high", .high), ("-medium", .medium), ("-middle", .medium), ("-mid", .medium), ("-med", .medium), ("-low", .low)
        ]
        for (sfx, lv) in suffixes where slug.hasSuffix(sfx) && slug.count > sfx.count {
            return (String(slug.dropLast(sfx.count)), lv)
        }
        return (slug, nil)
    }

    private static func desktopId(forNormalizedModel normalized: String) -> String {
        guard normalized.lowercased().hasPrefix("orchestrator:") else { return normalized }
        let body = String(normalized.dropFirst("orchestrator:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        let isDual = body.contains("+")
        let target = isDual ? String(body.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[1]).lowercased() : body.lowercased()
        if target.contains("neon") || (isDual && target.contains("hydrogen")) { return "gemini-pro-orchestrator-neon" }
        if target.contains("argon") { return "gemini-pro-orchestrator-argon" }
        if target.contains("carbon") { return "gemini-pro-orchestrator" }
        return isDual ? "gemini-pro-orchestrator-neon" : body
    }

    private static func slugify(_ text: String) -> String {
        var out = ""
        var prevDash = true
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash {
                out.append("-")
                prevDash = true
            }
        }
        if out.hasSuffix("-") { out.removeLast() }
        return out
    }
}
