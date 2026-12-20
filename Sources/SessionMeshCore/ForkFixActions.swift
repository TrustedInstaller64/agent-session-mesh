import Foundation

extension ForkFixRunner {
    static let activeStates: Set<ForkJobState> = [.queued, .preparingWorktree, .fixing, .reviewing]

    func runExplicitDesktopJob(
        job: inout ForkJobRecord,
        parentDigest: String?,
        lsConfig: ConversationAPI.EndpointConfig
    ) throws -> ForkJobRecord? {
        let resolvedProj = ConversationAPI.resolveProjectId(
            explicitProjectId: job.projectId,
            parentConversationId: job.parentConversationId,
            workspacePath: job.workspacePath,
            config: lsConfig
        )
        let prompt = SpawnTemplate.buildForkFixPrompt(job: job, parentDigest: parentDigest)
        let title = "🌿 [Fork \(job.jobId)] \(job.title)"
        let tags = ["session-mesh", "fork-fix", "job:\(job.jobId)", "cluster:\(job.effectiveClusterMode.rawValue)"]
        let effectiveModel: String = {
            if let existing = job.model, ConversationAPI.resolveDesktopModelId(from: existing) != nil {
                return existing
            }
            return ModelSpecResolver.resolve(
                rawModel: job.model,
                rawThinkingLevel: job.thinkingLevel,
                rawModelLabel: job.modelLabel,
                parentConversationId: job.parentConversationId,
                brainRoots: brainRoots
            ).model
        }()
        guard let forkCid = ConversationAPI.createConversation(
            title: title,
            projectId: resolvedProj,
            model: effectiveModel,
            tags: tags,
            promptText: prompt,
            config: lsConfig
        ), !forkCid.isEmpty else {
            store.appendProgress(jobId: job.jobId, message: "桌面端会话服务暂不可达，自动回退后台 CLI 模式继续修复")
            return nil
        }

        if let updated = try store.update(jobId: job.jobId, mutate: {
            $0.forkConversationId = forkCid
            if let resolvedProj, !resolvedProj.isEmpty { $0.projectId = resolvedProj }
            $0.executionMode = "gui"
            $0.state = .fixing
            $0.currentRound = 1
        }) {
            job = updated
        }
        store.appendProgress(
            jobId: job.jobId,
            message: "已在桌面端创建显式 Fork 会话（\(forkCid.prefix(8)) · \(job.effectiveClusterMode.displayBadge) · \(job.displayModelSummary)），可随时打开查看或实时管道沟通"
        )

        var waitAfter: Date? = nil
        var nextTranscriptOffset: UInt64? = nil
        for round in 1...job.maxRounds {
            if round > 1 {
                if let updated = try store.update(jobId: job.jobId, mutate: {
                    $0.state = .fixing
                    $0.currentRound = round
                    $0.fixSummary = ""
                    $0.reportedToParentAt = nil
                    $0.lastReportedSignature = nil
                    $0.lastAutoReplySignature = nil
                }) {
                    job = updated
                }
            }
            let turnOutcome = waitForExplicitTurn(
                jobId: job.jobId,
                forkCid: forkCid,
                worktreePath: job.worktreePath,
                config: lsConfig,
                timeout: 1800,
                waitForNextUpdateAfter: waitAfter,
                initialTranscriptOffset: nextTranscriptOffset
            )
            nextTranscriptOffset = nil
            if isCanceled(job.jobId) || turnOutcome == .canceled {
                return store.get(jobId: job.jobId)
            }
            if turnOutcome == .cancelling {
                let updated = try store.update(jobId: job.jobId) {
                    $0.state = .needsAttention
                    $0.progress.append("桌面端显式 Fork 会话已被手动中止，已跳过自动复审并保留隔离 Worktree 待确认")
                }
                if let finalJob = updated {
                    return notifyParentIfPossible(jobId: finalJob.jobId, force: true) ?? finalJob
                }
                return updated
            }
            if turnOutcome == .timedOut {
                return failJob(jobId: job.jobId, reason: "桌面端显式 Fork 会话等待超时（>1800s）")
            }
            if let refreshed = store.get(jobId: job.jobId) { job = refreshed }

            let reviewOutcome = try runVerificationGate(job: &job, round: round)
            if isCanceled(job.jobId) { return store.get(jobId: job.jobId) }
            if reviewOutcome.isApproved {
                return try finalizeApprovedJob(jobId: job.jobId)
            }

            let pendingBlocking = resolveBlockingItems(for: reviewOutcome)
            if round < job.maxRounds {
                let retryPrompt = SpawnTemplate.buildRetryPrompt(
                    round: round + 1,
                    blockingItems: pendingBlocking,
                    reviewSummary: reviewOutcome.summary,
                    clusterMode: job.effectiveClusterMode,
                    skipExternalReview: job.shouldSkipExternalReview,
                    jobId: job.jobId
                )
                let retryMsg = DirectPipeMessage(
                    jobId: job.jobId,
                    fromCid: job.parentConversationId ?? job.jobId,
                    toCid: forkCid,
                    fromRole: "main",
                    kind: .directive,
                    delivery: .direct,
                    content: retryPrompt
                )
                let preDeliverOffset = TranscriptDigest.currentFileSize(conversationId: forkCid, brainRoots: brainRoots)
                waitAfter = ConversationAPI.getConversation(conversationId: forkCid, config: lsConfig)?.updateTime
                let pushed = ConversationAPI.deliverDirectPipeMessage(
                    retryMsg,
                    displayTitle: "🔁 第 \(round + 1) 轮自动复审打回重修 (\(job.jobId))",
                    config: lsConfig
                )
                if pushed {
                    nextTranscriptOffset = preDeliverOffset ?? 0
                    var recorded = retryMsg
                    recorded.deliveredViaLS = true
                    _ = try? pipeStore.enqueue(recorded)
                    store.appendProgress(jobId: job.jobId, message: "第 \(round) 轮复审发现 \(pendingBlocking.count) 项待修问题，已通过实时管道发回 Fork 重修…")
                    continue
                }
            }
            let updated = try store.update(jobId: job.jobId) {
                $0.state = .needsAttention
                $0.progress.append("第 \(round) 轮复审发现 \(pendingBlocking.count) 项待修问题，请在显式 Fork 会话或下方继续追加修复")
            }
            if let finalJob = updated {
                return notifyParentIfPossible(jobId: finalJob.jobId, force: true) ?? finalJob
            }
            return updated
        }
        return store.get(jobId: job.jobId)
    }
}
