import Foundation

extension MCPTools {
    static func handleMergeFork(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        if isForkCaller(server) {
            return ExecutionOutcome(text: "Fork 隔离会话禁止调用 mesh_merge_fork", isError: true)
        }
        guard let jobId = (args["jobId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !jobId.isEmpty else {
            return ExecutionOutcome(text: "缺少必需参数 jobId", isError: true)
        }
        do {
            let merged = try server.runner.mergeJob(
                jobId: jobId,
                strategy: (args["strategy"] as? String) ?? "auto",
                prTitle: args["prTitle"] as? String,
                prBody: args["prBody"] as? String,
                baseBranch: args["baseBranch"] as? String,
                keepWorktree: (args["keepWorktree"] as? Bool) ?? false,
                force: (args["force"] as? Bool) ?? false,
                archiveConversation: (args["archiveConversation"] as? Bool) ?? false
            )
            return encodeEncodable(merged)
        } catch {
            return ExecutionOutcome(text: error.localizedDescription, isError: true)
        }
    }

    static func handleArchiveFork(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        if isForkCaller(server) {
            return ExecutionOutcome(text: "Fork 隔离会话禁止调用 mesh_archive_fork", isError: true)
        }
        let allCompleted = (args["allCompleted"] as? Bool) ?? false
        do {
            if allCompleted {
                let ws = (args["workspacePath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasWS = (ws?.isEmpty == false)
                let explicitParent = (args["parentConversationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let parentCid = (explicitParent?.isEmpty == false)
                    ? explicitParent
                    : (hasWS ? nil : server.environment["ANTIGRAVITY_CONVERSATION_ID"])
                let batch = try server.runner.archiveCompletedForkConversations(
                    workspacePath: hasWS ? ws : nil,
                    parentConversationId: parentCid
                )
                return encodeEncodable(batch)
            }
            guard let jobId = (args["jobId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !jobId.isEmpty else {
                return ExecutionOutcome(text: "缺少必需参数 jobId（或传入 allCompleted: true）", isError: true)
            }
            let archived = try server.runner.archiveForkConversation(
                jobId: jobId,
                force: (args["force"] as? Bool) ?? false
            )
            return encodeEncodable(archived)
        } catch {
            return ExecutionOutcome(text: error.localizedDescription, isError: true)
        }
    }

    static func isForkCaller(_ server: MCPServer) -> Bool {
        if server.environment["AGY_SESSION_MESH_ROLE"] == "fork" {
            return true
        }
        let envJobId = (server.environment["AGY_SESSION_MESH_JOB_ID"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !envJobId.isEmpty {
            return true
        }
        let callerCid = (server.environment["ANTIGRAVITY_CONVERSATION_ID"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !callerCid.isEmpty else { return false }
        return server.runner.store.loadAll().contains {
            $0.forkConversationId == callerCid || ($0.descendantConversationIds?.contains(callerCid) == true)
        }
    }

    static func encodeEncodable<T: Encodable>(_ value: T) -> ExecutionOutcome {
        guard let data = try? MeshJSON.makeEncoder(pretty: true).encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return ExecutionOutcome(text: "{}", isError: false)
        }
        return ExecutionOutcome(text: text, isError: false)
    }

    static func jsonOutcome(_ obj: [String: Any]) -> ExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return ExecutionOutcome(text: "{}", isError: false)
        }
        return ExecutionOutcome(text: text, isError: false)
    }
}
