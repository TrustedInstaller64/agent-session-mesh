import Foundation

extension MCPTools {
    static func handleListPeers(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
        let ws = (args["workspacePath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = (ws?.isEmpty == false) ? ws! : FileManager.default.currentDirectoryPath
        let projectRoot = ProjectIdentity.projectRoot(for: dir)
        let includeDone = (args["includeCompletedForks"] as? Bool) ?? true
        let selfId = server.environment["ANTIGRAVITY_CONVERSATION_ID"] ?? ""
        let allJobs = server.runner.store.loadAll()
        let excludedIds = HookHandlers.knownNonMainSessionIds(from: allJobs)

        var sessions: [Session] = []
        if let data = try? Data(contentsOf: server.rosterURL),
           let map = try? MeshJSON.makeDecoder().decode([String: HookSessionRecord].self, from: data) {
            sessions.append(contentsOf: map.values.filter { !excludedIds.contains($0.sessionId) }.map {
                Session(
                    id: $0.sessionId,
                    title: $0.title,
                    state: $0.state,
                    lastSeen: $0.lastSeen,
                    projectRoot: $0.projectRoot,
                    workDir: $0.workDir,
                    parentSessionId: $0.parentSessionId,
                    isForkWorker: $0.isForkWorker
                )
            })
        }
        let apiSessions = server.runner.endpointProvider().map { ConversationAPI.listConversations(config: $0) } ?? []
        let existingIds = Set(sessions.map(\.id))
        sessions.append(contentsOf: apiSessions.filter { !existingIds.contains($0.id) && !excludedIds.contains($0.id) })

        let peers = Roster.peers(
            from: sessions,
            projectRoot: projectRoot,
            excluding: selfId,
            environment: server.environment
        )
        let forks = server.runner.store.listForProject(projectRoot: projectRoot, includeCompleted: includeDone)
        let payload: [String: Any] = [
            "projectRoot": projectRoot,
            "peersCount": peers.count,
            "peers": peers.map { ["id": $0.id, "title": $0.title, "state": $0.state.rawValue, "workDir": $0.workDir ?? ""] },
            "forkJobsCount": forks.count,
            "forkJobs": forks.prefix(12).map {
                [
                    "jobId": $0.jobId,
                    "forkConversationId": $0.forkConversationId ?? "",
                    "conversationArchived": $0.conversationArchived ?? false,
                    "state": $0.state.rawValue,
                    "taskKind": $0.effectiveTaskKind.rawValue,
                    "clusterMode": $0.effectiveClusterMode.rawValue,
                    "model": $0.model ?? "",
                    "thinkingLevel": $0.thinkingLevel ?? ModelSpecResolver.inferThinkingLevelString(from: $0.model) ?? "",
                    "modelSummary": $0.displayModelSummary,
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

    static func handleReadPeer(_ args: [String: Any], server: MCPServer) -> ExecutionOutcome {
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
            模型与思考深度：\(job.displayModelSummary)
            修改文件：\(job.changedFiles.joined(separator: ", "))
            Diff 统计：\(job.diffStat.isEmpty ? "(暂无)" : job.diffStat)
            执行摘要：\(Redaction.sanitizeMultilineTail(job.fixSummary, maxLength: 700))
            验收/复审结论：\(Redaction.sanitizeMultiline(job.reviewSummary, maxLength: 700))
            最近管道消息：
            \(pipeLines)
            PR 链接：\(job.prUrl ?? "-")
            PR 分支：\(job.prBranch ?? job.branchName)
            错误：\(job.error ?? "-")\(job.state.isActive ? "\n[防轮询提示] 该 Fork 正在后台自动运行，结案或提问时将通过实时管道自动唤醒主会话；请立即结束当前回合等待唤醒，切勿调用 schedule 设置定时器反复读取。" : "")
            """
            return ExecutionOutcome(text: Redaction.truncate(text, to: maxChars), isError: false)
        }
        if let digest = TranscriptDigest.extractSummary(conversationId: targetId, maxChars: maxChars, brainRoots: server.brainRoots) {
            return ExecutionOutcome(text: "[Peer 摘要] id=\(targetId)\n\(digest.digestText)", isError: false)
        }
        return ExecutionOutcome(text: "未找到目标会话或 Fork 任务：\(targetId)", isError: true)
    }

    static func inferCallingMainConversationId(
        workspacePath: String,
        server: MCPServer,
        now: Date = Date()
    ) -> String? {
        let targetRoot = HookHandlers.canonicalPath(ProjectIdentity.projectRoot(for: workspacePath))
        let allJobs = server.runner.store.loadAll()
        let excludedIds = HookHandlers.knownNonMainSessionIds(from: allJobs)
        let worktreeRoots: [String] = [
            HookHandlers.canonicalPath(AppPaths.worktreesDirectory.path),
            HookHandlers.canonicalPath(server.runner.worktreesRoot.path)
        ] + allJobs.compactMap { $0.worktreePath.isEmpty ? nil : HookHandlers.canonicalPath($0.worktreePath) }

        func isInsideWorktrees(_ path: String?) -> Bool {
            guard let path, !path.isEmpty else { return false }
            let resolved = HookHandlers.canonicalPath(path)
            return worktreeRoots.contains { root in
                !root.isEmpty && (resolved == root || resolved.hasPrefix(root + "/"))
            }
        }

        if let data = try? Data(contentsOf: server.rosterURL),
           let map = try? MeshJSON.makeDecoder().decode([String: HookSessionRecord].self, from: data) {
            let candidates = map.values.filter { rec in
                let hasParent = !(rec.parentSessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                guard !rec.isForkWorker,
                      !hasParent,
                      !rec.sessionId.isEmpty,
                      !excludedIds.contains(rec.sessionId),
                      !isInsideWorktrees(rec.workDir),
                      !isInsideWorktrees(rec.projectRoot),
                      !WorkflowAgentFilter.isInternalWorkflowOrSubagent(
                          conversationId: rec.sessionId,
                          title: rec.title,
                          lastUserInput: nil,
                          environment: server.environment,
                          workspacePath: rec.workDir ?? rec.projectRoot,
                          now: now
                      ) else {
                    return false
                }
                let recRoot = HookHandlers.canonicalPath(rec.projectRoot)
                return recRoot == targetRoot && now.timeIntervalSince(rec.lastSeen) <= 180
            }
            let runningCandidates = candidates.filter { $0.state == .running }
            if runningCandidates.count == 1 {
                return runningCandidates[0].sessionId
            }
            if runningCandidates.count > 1 {
                return nil
            }
        }

        guard let lsConfig = server.runner.endpointProvider() else {
            return nil
        }
        let apiCandidates = ConversationAPI.listConversations(config: lsConfig, now: now).filter { sess in
            let hasParent = !(sess.parentSessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            guard !sess.isForkWorker,
                  !hasParent,
                  !sess.id.isEmpty,
                  !excludedIds.contains(sess.id),
                  !isInsideWorktrees(sess.workDir),
                  !isInsideWorktrees(sess.projectRoot),
                  !WorkflowAgentFilter.isInternalWorkflowOrSubagent(
                      conversationId: sess.id,
                      title: sess.title,
                      lastUserInput: nil,
                      environment: server.environment,
                      workspacePath: sess.workDir ?? sess.projectRoot ?? workspacePath,
                      now: now
                  ),
                  let root = sess.projectRoot else {
                return false
            }
            return HookHandlers.canonicalPath(root) == targetRoot && now.timeIntervalSince(sess.lastSeen) <= 120
        }
        let runningAPI = apiCandidates.filter { $0.state == .running }
        return runningAPI.count == 1 ? runningAPI[0].id : nil
    }
}
