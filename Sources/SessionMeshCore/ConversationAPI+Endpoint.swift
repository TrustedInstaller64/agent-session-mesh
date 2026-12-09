import Foundation

extension ConversationAPI {
    public struct EndpointConfig: Codable, Equatable {
        public let address: String
        public let csrfToken: String
        public let lsVersion: String?

        public init(address: String, csrfToken: String, lsVersion: String? = nil) {
            self.address = address
            self.csrfToken = csrfToken
            self.lsVersion = lsVersion
        }

        public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> EndpointConfig? {
            guard let addr = env["ANTIGRAVITY_LS_ADDRESS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !addr.isEmpty,
                  let token = env["ANTIGRAVITY_CSRF_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else {
                return nil
            }
            let rawVersion = env["ANTIGRAVITY_LS_VERSION"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let version = (rawVersion?.isEmpty == false) ? rawVersion : nil
            return EndpointConfig(address: addr, csrfToken: token, lsVersion: version)
        }

        public func isReachable(timeout: TimeInterval = 1.0) -> Bool {
            ConversationAPI.post(
                method: "ListConversations",
                body: ["pageSize": 1],
                config: self,
                timeout: timeout
            ) != nil
        }

        public static func persistIfPresent(
            from env: [String: String] = ProcessInfo.processInfo.environment,
            to fileURL: URL = AppPaths.lsEndpointFileURL
        ) {
            guard env["AGY_CODE_REVIEW_NO_MCP"] != "1",
                  env["AGY_SESSION_MESH_ROLE"] != "fork",
                  let current = fromEnvironment(env) else {
                return
            }
            let hasHubVersion = (env["ANTIGRAVITY_LS_VERSION"]?.lowercased().contains("hub") == true)
            let hasBrowserPort = !(env["AGY_BROWSER_ACTIVE_PORT_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let looksLikeHub = hasHubVersion || hasBrowserPort

            if let cached = loadCached(from: fileURL) {
                if cached == current {
                    return
                }
                if !looksLikeHub && cached.isReachable(timeout: 0.6) {
                    return
                }
            }

            var payload: [String: Any] = [
                "address": current.address,
                "csrfToken": current.csrfToken,
                "updatedAt": ISO8601DateFormatter().string(from: Date())
            ]
            if let version = current.lsVersion, !version.isEmpty {
                payload["lsVersion"] = version
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
                return
            }
            try? AtomicFile.write(data, to: fileURL, filePermissions: 0o600)
        }

        public static func loadCached(from fileURL: URL = AppPaths.lsEndpointFileURL) -> EndpointConfig? {
            guard let data = try? Data(contentsOf: fileURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let addr = (obj["address"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !addr.isEmpty,
                  let token = (obj["csrfToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else {
                return nil
            }
            let rawVersion = (obj["lsVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let version = (rawVersion?.isEmpty == false) ? rawVersion : nil
            return EndpointConfig(address: addr, csrfToken: token, lsVersion: version)
        }

        public static func resolve(
            env: [String: String] = ProcessInfo.processInfo.environment,
            fileURL: URL = AppPaths.lsEndpointFileURL
        ) -> EndpointConfig? {
            let cached = loadCached(from: fileURL)
            if env["AGY_CODE_REVIEW_NO_MCP"] != "1",
               env["AGY_SESSION_MESH_ROLE"] != "fork",
               let envConfig = fromEnvironment(env) {
                let hasHubVersion = (env["ANTIGRAVITY_LS_VERSION"]?.lowercased().contains("hub") == true)
                let hasBrowserPort = !(env["AGY_BROWSER_ACTIVE_PORT_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                if hasHubVersion || hasBrowserPort || cached == nil {
                    return envConfig
                }
            }
            return cached
        }
    }

    static func parseConversation(_ raw: [String: Any], now: Date, rootCache: inout [String: String]) -> Session? {
        guard let id = (raw["conversationId"] as? String) ?? (raw["id"] as? String), !id.isEmpty else { return nil }
        let annotations = raw["annotations"] as? [String: Any]
        if (annotations?["archived"] as? Bool) == true { return nil }
        let stateObj = raw["state"] as? [String: Any]
        let metadata = raw["metadata"] as? [String: Any]
        let updateTime = parseISO8601((raw["updateTime"] as? String) ?? (stateObj?["updateTime"] as? String)) ?? now
        if now.timeIntervalSince(updateTime) > Roster.activeWindow { return nil }
        let title = (annotations?["title"] as? String) ?? (raw["title"] as? String) ?? (metadata?["title"] as? String) ?? ""
        let runState = (raw["runState"] as? String) ?? (stateObj?["runState"] as? String) ?? ""
        let state: SessionState
        switch runState {
        case "RUN_STATE_RUNNING": state = .running
        case "RUN_STATE_IDLE": state = .idle
        case "RUN_STATE_CANCELLING": state = .stopped
        default: state = .unknown
        }
        let workspaceUris = (raw["workspaceUris"] as? [String]) ?? (metadata?["workspaceUris"] as? [String]) ?? []
        let workDir = workspaceUris.first.flatMap(decodeWorkspaceURI)
        let projectRoot: String? = workDir.map { dir in
            if let cached = rootCache[dir] { return cached }
            let computed = ProjectIdentity.projectRoot(for: dir)
            rootCache[dir] = computed
            return computed
        }
        let rawParent = (raw["parentConversationId"] as? String)
            ?? (metadata?["parentConversationId"] as? String)
            ?? (raw["forkParentConversationId"] as? String)
            ?? (metadata?["forkParentConversationId"] as? String)
        let rawRoot = (raw["rootConversationId"] as? String)
            ?? (metadata?["rootConversationId"] as? String)
        let normParent = rawParent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normRoot = rawRoot?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveParent: String? = {
            if let p = normParent, !p.isEmpty, p != id { return p }
            if let r = normRoot, !r.isEmpty, r != id { return r }
            return nil
        }()
        let tags = (raw["tags"] as? [String]) ?? (metadata?["tags"] as? [String]) ?? []
        let isTaggedFork = tags.contains("fork-fix") || title.contains("[Fork mf-")
        return Session(
            id: id,
            title: title,
            state: state,
            lastSeen: updateTime,
            projectRoot: projectRoot,
            workDir: workDir,
            parentSessionId: effectiveParent,
            isForkWorker: isTaggedFork
        )
    }

    static func decodeWorkspaceURI(_ uri: String) -> String? {
        if uri.hasPrefix("file://"), let url = URL(string: uri) { return url.path }
        return uri.isEmpty ? nil : uri
    }

    static func parseISO8601(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }
}
