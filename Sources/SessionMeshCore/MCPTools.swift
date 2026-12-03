import Foundation

public enum MCPTools {
    public struct ExecutionOutcome {
        public let text: String
        public let isError: Bool
    }

    public static var definitions: [[String: Any]] {
        MCPToolSchemas.definitions
    }

    public static func execute(
        name: String,
        arguments: [String: Any],
        server: MCPServer
    ) -> ExecutionOutcome {
        switch name {
        case "mesh_list_peers":
            return handleListPeers(arguments, server: server)
        case "mesh_read_peer":
            return handleReadPeer(arguments, server: server)
        case "mesh_fork_fix":
            return handleForkFix(arguments, server: server)
        case "mesh_send_peer":
            return handleSendPeer(arguments, server: server)
        case "mesh_merge_fork":
            return handleMergeFork(arguments, server: server)
        default:
            return ExecutionOutcome(text: "未知工具：\(name)", isError: true)
        }
    }

    private static func handleListPeers(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        let ws = (args["workspacePath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = (ws?.isEmpty == false) ? ws! : FileManager.default.currentDirectoryPath
        let projectRoot = ProjectIdentity.projectRoot(for: dir)
        let includeDone = (args["includeCompletedForks"] as? Bool) ?? true
        let selfId = server.environment["ANTIGRAVITY_CONVERSATION_ID"] ?? ""

        var sessions: [Session] = []
        if let data = try? Data(contentsOf: server.rosterURL),
           let map = try? MeshJSON.makeDecoder().decode([String: HookSessionRecord].self, from: data) {
            sessions.append(contentsOf: map.values.map {
                Session(id: $0.sessionId, title: $0.title, state: $0.state, lastSeen: $0.lastSeen, projectRoot: $0.projectRoot, workDir: $0.workDir, isForkWorker: $0.isForkWorker)
            })
        }
        let apiSessions = ConversationAPI.listConversations()
        let existingIds = Set(sessions.map(\.id))
        sessions.append(contentsOf: apiSessions.filter { !existingIds.contains($0.id) })

        let peers = Roster.peers(from: sessions, projectRoot: projectRoot, excluding: selfId)
        let forks = server.runner.store.listForProject(projectRoot: projectRoot, includeCompleted: includeDone)
        let payload: [String: Any] = [
            "projectRoot": projectRoot,
            "peersCount": peers.count,
            "peers": peers.map { ["id": $0.id, "title": $0.title, "state": $0.state.rawValue, "workDir": $0.workDir ?? ""] },
            "forkJobsCount": forks.count,
            "forkJobs": forks.prefix(12).map {
                [
                    "jobId": $0.jobId,
                    "state": $0.state.rawValue,
                    "taskKind": $0.effectiveTaskKind.rawValue,
                    "clusterMode": $0.effectiveClusterMode.rawValue,
                    "branchName": $0.branchName,
                    "prBranch": $0.prBranch ?? "",
                    "round": "\($0.currentRound)/\($0.maxRounds)",
                    "verdict": $0.verdict ?? "",
                    "hasRemote": $0.hasRemote,
                    "title": $0.title,
                    "diffStat": $0.diffStat
                ]
            }
        ]
        return jsonOutcome(payload)
    }

    private static func handleReadPeer(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        guard let targetId = (args["targetId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetId.isEmpty else {
            return ExecutionOutcome(text: "缺少必需参数 targetId", isError: true)
        }
        let maxChars = max(400, min((args["maxChars"] as? Int) ?? 2400, 8000))
        if let job = server.runner.store.get(jobId: targetId) ?? server.runner.store.findByForkConversationId(targetId) {
            let recent = server.runner.pipeStore.recentMessages(
                forJobId: job.jobId,
                involvedCids: [job.parentConversationId ?? "", job.forkConversationId ?? ""],
                limit: 5
            )
            let pipeLines = recent.isEmpty
                ? "(无)"
                : recent.map { "[\($0.fromRole)·\($0.kind.rawValue)·\($0.msgId)] \(Redaction.clean($0.content, maxLength: 120))" }.joined(separator: "\n")
            let text = """
            [Fork 回执] jobId=\(job.jobId) state=\(job.state.rawValue) mode=\(job.effectiveClusterMode.displayBadge) branch=\(job.branchName) round=\(job.currentRound)/\(job.maxRounds) verdict=\(job.verdict ?? "-")
            标题：\(job.title)
            修改文件：\(job.changedFiles.joined(separator: ", "))
            Diff 统计：\(job.diffStat.isEmpty ? "(暂无)" : job.diffStat)
            执行摘要：\(Redaction.sanitizeMultiline(job.fixSummary, maxLength: 700))
            验收/复审结论：\(Redaction.sanitizeMultiline(job.reviewSummary, maxLength: 700))
            最近管道消息：
            \(pipeLines)
            PR 链接：\(job.prUrl ?? "-")
            PR 分支：\(job.prBranch ?? job.branchName)
            错误：\(job.error ?? "-")
            """
            return ExecutionOutcome(text: Redaction.truncate(text, to: maxChars), isError: false)
        }
        if let digest = TranscriptDigest.extractSummary(conversationId: targetId, maxChars: maxChars, brainRoots: server.brainRoots) {
            return ExecutionOutcome(text: "[Peer 摘要] id=\(targetId)\n\(digest.digestText)", isError: false)
        }
        return ExecutionOutcome(text: "未找到目标会话或 Fork 任务：\(targetId)", isError: true)
    }

    private static func handleForkFix(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        guard let ws = (args["workspacePath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ws.isEmpty else {
            return ExecutionOutcome(text: "缺少必需参数 workspacePath", isError: true)
        }
        if server.environment["AGY_SESSION_MESH_ROLE"] == "fork" {
            return ExecutionOutcome(text: "Fork 隔离会话禁止递归调用 mesh_fork_fix", isError: true)
        }
        var findings: [ReviewFindingItem] = []
        if let rawList = args["findings"] as? [[String: Any]] {
            findings = rawList.enumerated().map { idx, item in
                ReviewFindingItem(
                    id: (item["id"] as? String) ?? "F\(idx + 1)",
                    severity: (item["severity"] as? String) ?? "major",
                    category: (item["category"] as? String) ?? "correctness",
                    title: (item["title"] as? String) ?? "审查问题",
                    file: (item["file"] as? String) ?? "",
                    line: "\(item["line"] ?? "-")",
                    why: (item["why"] as? String) ?? (item["detail"] as? String) ?? "",
                    fix: (item["fix"] as? String) ?? (item["suggestion"] as? String) ?? ""
                )
            }
        }
        let taskKind = (args["taskKind"] as? String).flatMap { ForkTaskKind(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let clusterMode = (args["clusterMode"] as? String).flatMap { ForkClusterMode(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let req = ForkFixRequest(
            workspacePath: ws,
            parentConversationId: (args["parentConversationId"] as? String) ?? server.environment["ANTIGRAVITY_CONVERSATION_ID"],
            title: args["title"] as? String,
            goal: args["goal"] as? String,
            note: args["note"] as? String,
            findings: findings,
            taskKind: taskKind,
            clusterMode: clusterMode,
            acceptanceCriteria: args["acceptanceCriteria"] as? [String],
            skipExternalReview: args["skipExternalReview"] as? Bool,
            model: args["model"] as? String,
            language: (args["language"] as? String) ?? "zh",
            maxRounds: (args["maxRounds"] as? Int) ?? 2,
            autoMerge: (args["autoMerge"] as? Bool) ?? false,
            autoCreatePR: args["autoCreatePR"] as? Bool,
            projectId: args["projectId"] as? String,
            modelLabel: args["modelLabel"] as? String
        )
        let shouldWait = (args["wait"] as? Bool) ?? false
        do {
            let job: ForkJobRecord
            if shouldWait {
                let created = try server.runner.createJob(from: req)
                job = server.runner.executeJob(jobId: created.jobId) ?? created
            } else {
                job = try server.runner.spawnBackgroundJob(from: req, binaryPath: server.binaryPath)
            }
            return encodeEncodable(job)
        } catch {
            return ExecutionOutcome(text: error.localizedDescription, isError: true)
        }
    }

    private static func handleSendPeer(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        let explicitTarget = ((args["targetId"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitJobId = ((args["jobId"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTarget = !explicitTarget.isEmpty ? explicitTarget : explicitJobId
        let msg = ((args["message"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTarget.isEmpty, !msg.isEmpty else {
            return ExecutionOutcome(text: "缺少必需参数 targetId/jobId 或 message", isError: true)
        }
        let effectiveCallerJobId = !explicitJobId.isEmpty
            ? explicitJobId
            : server.environment["AGY_SESSION_MESH_JOB_ID"]
        let kind = (args["kind"] as? String).flatMap { DirectPipeMessageKind(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
        let delivery = (args["delivery"] as? String).flatMap { DirectPipeDelivery(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) } ?? .direct
        let replyTo = (args["replyTo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let waitReply = (args["waitReplySeconds"] as? Int) ?? 0
        let runReview = (args["runReview"] as? Bool) ?? true

        do {
            let outcome = try server.runner.sendPeerMessage(
                targetId: rawTarget,
                message: msg,
                callerCid: server.environment["ANTIGRAVITY_CONVERSATION_ID"],
                callerRole: server.environment["AGY_SESSION_MESH_ROLE"],
                callerJobId: effectiveCallerJobId,
                kind: kind,
                replyTo: (replyTo?.isEmpty == false) ? replyTo : nil,
                delivery: delivery,
                waitReplySeconds: waitReply,
                runReview: runReview
            )
            if outcome.msgId.hasPrefix("mp-cli-"), let job = outcome.job {
                return encodeEncodable(job)
            }
            return encodeEncodable(outcome)
        } catch {
            return ExecutionOutcome(text: error.localizedDescription, isError: true)
        }
    }

    private static func handleMergeFork(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        if server.environment["AGY_SESSION_MESH_ROLE"] == "fork" {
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
                force: (args["force"] as? Bool) ?? false
            )
            return encodeEncodable(merged)
        } catch {
            return ExecutionOutcome(text: error.localizedDescription, isError: true)
        }
    }

    private static func encodeEncodable<T: Encodable>(_ value: T) -> ExecutionOutcome {
        guard let data = try? MeshJSON.makeEncoder(pretty: true).encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return ExecutionOutcome(text: "{}", isError: false)
        }
        return ExecutionOutcome(text: text, isError: false)
    }

    private static func jsonOutcome(_ obj: [String: Any]) -> ExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return ExecutionOutcome(text: "{}", isError: false)
        }
        return ExecutionOutcome(text: text, isError: false)
    }
}
