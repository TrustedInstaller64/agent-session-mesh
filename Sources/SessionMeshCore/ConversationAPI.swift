import Foundation

public enum ConversationAPI {
    public struct ConversationSnapshot: Equatable {
        public let id: String
        public let projectId: String?
        public let runState: String
        public let updateTime: Date?
        public let parentConversationId: String?
        public let rootConversationId: String?

        public init(
            id: String,
            projectId: String? = nil,
            runState: String,
            updateTime: Date? = nil,
            parentConversationId: String? = nil,
            rootConversationId: String? = nil
        ) {
            self.id = id
            self.projectId = projectId
            self.runState = runState
            self.updateTime = updateTime
            self.parentConversationId = parentConversationId
            self.rootConversationId = rootConversationId
        }
    }

    public static func resolveDesktopModelId(from spec: String?) -> String? {
        guard let spec else { return nil }
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.isEmpty || lower == "inherit" || lower == "auto" || lower == "follow" || lower == "orchestrator:default" {
            return nil
        }
        if lower.hasPrefix("orchestrator:") {
            let body = String(trimmed.dropFirst("orchestrator:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            let invalid: Set<String> = ["", "default", "inherit", "auto", "follow"]
            if body.contains("+") {
                let parts = body.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
                let planner = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let executor = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                if invalid.contains(planner.lowercased()) || invalid.contains(executor.lowercased()) {
                    return nil
                }
                let execLower = executor.lowercased()
                if execLower.contains("neon") || execLower.contains("hydrogen") { return "gemini-pro-orchestrator-neon" }
                if execLower.contains("argon") { return "gemini-pro-orchestrator-argon" }
                if execLower.contains("carbon") { return "gemini-pro-orchestrator" }
                return "gemini-pro-orchestrator-neon"
            }
            let planner = body
            let plannerLower = planner.lowercased()
            if invalid.contains(plannerLower) {
                return nil
            }
            if plannerLower.contains("neon") { return "gemini-pro-orchestrator-neon" }
            if plannerLower.contains("carbon") { return "gemini-pro-orchestrator" }
            if plannerLower.contains("argon") { return "gemini-pro-orchestrator-argon" }
            return planner
        }
        return trimmed
    }

    public static func getConversation(
        conversationId: String,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 2.5
    ) -> ConversationSnapshot? {
        guard let config, Redaction.isSafeIdentifier(conversationId) else { return nil }
        guard let obj = post(
            method: "GetConversation",
            body: ["conversationId": conversationId],
            config: config,
            timeout: timeout
        ) else {
            return nil
        }
        let root = (obj["conversation"] as? [String: Any]) ?? obj
        let id = (root["id"] as? String)
            ?? (root["conversationId"] as? String)
            ?? (obj["conversationId"] as? String)
            ?? conversationId
        let metadata = root["metadata"] as? [String: Any]
        let rawProjectId = (metadata?["projectId"] as? String)
            ?? (root["projectId"] as? String)
            ?? (obj["projectId"] as? String)
        let projectId = rawProjectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedProjectId = (projectId?.isEmpty == false) ? projectId : nil

        let stateObj = root["state"] as? [String: Any]
        let runState = (stateObj?["runState"] as? String)
            ?? (root["runState"] as? String)
            ?? (obj["runState"] as? String)
            ?? ""
        let updateTimeStr = (stateObj?["updateTime"] as? String)
            ?? (root["updateTime"] as? String)
            ?? (obj["updateTime"] as? String)

        let rawParent = (root["parentConversationId"] as? String)
            ?? (metadata?["parentConversationId"] as? String)
            ?? (root["forkParentConversationId"] as? String)
            ?? (obj["parentConversationId"] as? String)
        let rawRoot = (root["rootConversationId"] as? String)
            ?? (metadata?["rootConversationId"] as? String)
            ?? (obj["rootConversationId"] as? String)
        let normParent = rawParent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normRoot = rawRoot?.trimmingCharacters(in: .whitespacesAndNewlines)

        return ConversationSnapshot(
            id: id,
            projectId: normalizedProjectId,
            runState: runState,
            updateTime: parseISO8601(updateTimeStr),
            parentConversationId: (normParent?.isEmpty == false) ? normParent : nil,
            rootConversationId: (normRoot?.isEmpty == false) ? normRoot : nil
        )
    }

    public static func listConversations(
        config: EndpointConfig? = EndpointConfig.resolve(),
        pageSize: Int = 50,
        timeout: TimeInterval = 2.0,
        now: Date = Date()
    ) -> [Session] {
        guard let config else { return [] }
        let items = listRawConversations(config: config, pageSize: pageSize, timeout: timeout)
        var rootCache: [String: String] = [:]
        return items.compactMap { parseConversation($0, now: now, rootCache: &rootCache) }
    }

    public static func createConversation(
        title: String,
        projectId: String? = nil,
        model: String? = nil,
        tags: [String] = [],
        promptText: String? = nil,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 5.0
    ) -> String? {
        guard let config else { return nil }
        var payload: [String: Any] = ["title": Redaction.clean(title, maxLength: 80)]
        if let proj = projectId?.trimmingCharacters(in: .whitespacesAndNewlines), !proj.isEmpty {
            payload["projectId"] = proj
        }
        if let resolvedModel = resolveDesktopModelId(from: model), !resolvedModel.isEmpty {
            payload["model"] = resolvedModel
        }
        if !tags.isEmpty { payload["tags"] = tags }
        if let promptText, !promptText.isEmpty {
            payload["prompt"] = [["text": promptText]]
        }
        guard let obj = post(method: "CreateConversation", body: payload, config: config, timeout: timeout) else {
            return nil
        }
        return ((obj["conversation"] as? [String: Any])?["id"] as? String)
            ?? (obj["conversationId"] as? String)
            ?? (obj["id"] as? String)
    }

    public static func resolveProjectId(
        explicitProjectId: String?,
        parentConversationId: String?,
        workspacePath: String,
        config: EndpointConfig
    ) -> String? {
        if let explicit = explicitProjectId?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        let targetWorkspace = URL(fileURLWithPath: workspacePath).resolvingSymlinksInPath().path
        let targetRoot = ProjectIdentity.projectRoot(for: workspacePath)
        let rawItems = listRawConversations(config: config, pageSize: 50, timeout: 2.0)
        for raw in rawItems {
            let metadata = raw["metadata"] as? [String: Any]
            let proj = ((metadata?["projectId"] as? String) ?? (raw["projectId"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let proj, !proj.isEmpty else { continue }
            let uris = (raw["workspaceUris"] as? [String]) ?? (metadata?["workspaceUris"] as? [String]) ?? []
            for uri in uris {
                guard let dir = decodeWorkspaceURI(uri) else { continue }
                let normalizedDir = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
                if normalizedDir == targetWorkspace || ProjectIdentity.projectRoot(for: normalizedDir) == targetRoot {
                    return proj
                }
            }
        }
        if let parentCid = parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !parentCid.isEmpty {
            return getConversation(conversationId: parentCid, config: config)?.projectId
        }
        return nil
    }

    @discardableResult
    public static func archiveConversation(
        conversationId: String,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 2.0
    ) -> Bool {
        guard let config, Redaction.isSafeIdentifier(conversationId) else { return false }
        let payload: [String: Any] = [
            "conversationId": conversationId,
            "annotations": ["archived": true]
        ]
        return post(method: "UpdateConversation", body: payload, config: config, timeout: timeout) != nil
    }

    static func listRawConversations(
        config: EndpointConfig,
        pageSize: Int,
        timeout: TimeInterval
    ) -> [[String: Any]] {
        guard let obj = post(method: "ListConversations", body: ["pageSize": pageSize], config: config, timeout: timeout) else {
            return []
        }
        return (obj["conversations"] as? [[String: Any]]) ?? []
    }

    static func post(
        method: String,
        body: [String: Any],
        config: EndpointConfig,
        timeout: TimeInterval
    ) -> [String: Any]? {
        postRaw(servicePath: "/product.v1.ConversationService/\(method)", body: body, config: config, timeout: timeout)
    }

    static func postRaw(
        servicePath: String,
        body: [String: Any],
        config: EndpointConfig,
        timeout: TimeInterval
    ) -> [String: Any]? {
        guard let url = URL(string: "http://\(config.address)\(servicePath)"),
              let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(config.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        sessionConfig.connectionProxyDictionary = [:]
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var captured: [String: Any]?
        let task = session.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }
            lock.lock()
            captured = json
            lock.unlock()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + timeout + 0.5)
        lock.lock()
        let result = captured
        lock.unlock()
        return result
    }
}
