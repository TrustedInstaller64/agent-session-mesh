import Foundation

extension ForkFixRunner {
    public func sendFollowUp(
        jobId: String,
        message: String,
        runReview: Bool = true,
        monitorOnly: Bool = false
    ) throws -> ForkJobRecord {
        Shell.enableDatalessMaterialization()
        guard var job = store.get(jobId: jobId) else {
            throw WorktreeError.gitFailed("未找到 Fork 任务：\(jobId)")
        }
        if Self.activeStates.contains(job.state) && !monitorOnly {
            let outcome = try sendPeerMessage(
                targetId: jobId,
                message: message,
                callerRole: "main",
                kind: .directive,
                delivery: .direct,
                runReview: runReview
            )
            return outcome.job ?? job
        }
        guard !job.worktreePath.isEmpty, FileManager.default.fileExists(atPath: job.worktreePath) else {
            throw WorktreeError.gitFailed("隔离 Worktree 已不存在，无法继续投递消息")
        }

        if monitorOnly,
           job.executionMode == "gui",
           let forkCid = job.forkConversationId, !forkCid.isEmpty,
           let lsConfig = endpointProvider() {
            let previousUpdateTime = ConversationAPI.getConversation(conversationId: forkCid, config: lsConfig)?.updateTime
            _ = try store.update(jobId: jobId) {
                $0.state = .fixing
                $0.error = nil
            }
            store.appendProgress(jobId: jobId, message: "已向桌面端显式 Fork 会话投递追加指令，等待本轮完成…")
            let outcome = waitForExplicitTurn(
                jobId: jobId,
                forkCid: forkCid,
                config: lsConfig,
                timeout: 1800,
                waitForNextUpdateAfter: previousUpdateTime
            )
            if isCanceled(jobId) || outcome == .canceled { return store.get(jobId: jobId) ?? job }
            if outcome == .cancelling {
                let updated = try store.update(jobId: jobId) {
                    $0.state = .needsAttention
                    $0.progress.append("桌面端显式 Fork 会话追加轮次已被手动中止，已跳过自动复审并保留隔离 Worktree 待确认")
                } ?? job
                return notifyParentIfPossible(jobId: updated.jobId, force: true) ?? updated
            }
            if outcome == .timedOut {
                return failJob(jobId: jobId, reason: "等待桌面端显式 Fork 会话追加回复超时（>1800s）") ?? job
            }
            if let refreshed = store.get(jobId: jobId) { job = refreshed }
            if runReview {
                let nextRound = max(job.currentRound + 1, 1)
                let review = try runVerificationGate(job: &job, round: nextRound)
                if isCanceled(jobId) { return store.get(jobId: jobId) ?? job }
                if review.isApproved { return try finalizeApprovedJob(jobId: jobId) ?? job }
                let attn = try store.update(jobId: jobId) { $0.state = .needsAttention } ?? job
                return notifyParentIfPossible(jobId: attn.jobId, force: true) ?? attn
            }
            let commit = try WorktreeManager.commitChangesIfNeeded(in: job.worktreePath, baselineCommit: job.baselineCommit, jobId: job.jobId)
            let ready = try store.update(jobId: jobId) {
                $0.diffStat = commit.diffStat
                $0.changedFiles = commit.changedFiles
                $0.state = .readyToMerge
            } ?? job
            return notifyParentIfPossible(jobId: ready.jobId, force: true) ?? ready
        }

        _ = try store.update(jobId: jobId) { $0.state = .fixing; $0.error = nil }
        store.appendProgress(jobId: jobId, message: "收到主会话追加指令，继续在隔离 Worktree 修复…")
        let fixRes = runFixTurn(job: job, prompt: message)
        if isCanceled(jobId) { return store.get(jobId: jobId) ?? job }
        _ = try store.update(jobId: jobId) {
            if let cid = fixRes.conversationId { $0.forkConversationId = cid }
            $0.fixSummary = Redaction.sanitizeMultiline(fixRes.responseText, maxLength: 1000)
        }
        guard fixRes.exitCode == 0 else {
            return failJob(jobId: jobId, reason: "追加修复退出码 \(fixRes.exitCode)：\(Redaction.truncate(fixRes.rawTail, to: 200))") ?? job
        }
        if let refreshed = store.get(jobId: jobId) { job = refreshed }
        if runReview {
            let nextRound = max(job.currentRound + 1, 1)
            let review = try runVerificationGate(job: &job, round: nextRound)
            if isCanceled(jobId) { return store.get(jobId: jobId) ?? job }
            if review.isApproved { return try finalizeApprovedJob(jobId: jobId) ?? job }
            let attn = try store.update(jobId: jobId) { $0.state = .needsAttention } ?? job
            return notifyParentIfPossible(jobId: attn.jobId, force: true) ?? attn
        }
        let commit = try WorktreeManager.commitChangesIfNeeded(in: job.worktreePath, baselineCommit: job.baselineCommit, jobId: job.jobId)
        let ready = try store.update(jobId: jobId) {
            $0.diffStat = commit.diffStat
            $0.changedFiles = commit.changedFiles
            $0.state = .readyToMerge
        } ?? job
        return notifyParentIfPossible(jobId: ready.jobId, force: true) ?? ready
    }

    @discardableResult
    public func notifyParentIfPossible(jobId: String, force: Bool = false) -> ForkJobRecord? {
        guard let job = store.get(jobId: jobId),
              let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parentCid.isEmpty else {
            return store.get(jobId: jobId)
        }
        if !force && job.reportedToParentAt != nil { return job }
        let recent = pipeStore.recentMessages(
            forJobId: job.jobId,
            involvedCids: [parentCid, job.forkConversationId ?? ""],
            limit: 6
        )
        let markdown = SpawnTemplate.buildParentReportMarkdown(job: job, pipeMessages: recent)
        let fromCid = (job.forkConversationId?.isEmpty == false) ? job.forkConversationId! : job.jobId
        let isWarn = (job.state == .needsAttention || job.state == .failed)
        let title = isWarn ? "⚠️ Fork 阻塞/待处理报告 (\(job.jobId))" : "🌿 Fork 执行与 PR 结果报告 (\(job.jobId))"

        // 引擎 B：先持久化写入主会话直达管道信箱（即使 LS 瞬时不可达，主会话下一步 PreInvocation/Stop Hook 亦 100% 补投）
        var reportMsg = DirectPipeMessage(
            jobId: job.jobId,
            fromCid: fromCid,
            toCid: parentCid,
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            content: markdown
        )
        let savedMsg = try? pipeStore.enqueue(reportMsg)
        let enqueued = (savedMsg != nil)
        if let savedMsg { reportMsg = savedMsg }

        // 引擎 A：优先通过 Language Server SendAgentMessage 即时唤醒，失败自动回退 SendUserCascadeMessage
        var sentLS = false
        if let lsConfig = endpointProvider() {
            sentLS = ConversationAPI.deliverDirectPipeMessage(
                reportMsg,
                displayTitle: title,
                config: lsConfig,
                timeout: 3.0
            )
            if sentLS {
                pipeStore.markDeliveredViaLS(toCid: parentCid, msgId: reportMsg.msgId)
            }
        }
        guard sentLS || enqueued else { return job }
        let note = sentLS
            ? "✓ 已通过实时管道与语言服务器向主会话提交结果报告"
            : "✓ 已将结果报告写入主会话实时管道账本（待主会话下一步自动注入）"
        return try? store.update(jobId: jobId) {
            $0.reportedToParentAt = Date()
            $0.progress.append(note)
        }
    }

    public func buildAndMarkParentReport(
        jobId: String,
        markReported: Bool = false,
        sendViaLS: Bool = false
    ) throws -> (markdown: String, sentViaLS: Bool, job: ForkJobRecord) {
        guard var job = store.get(jobId: jobId) else {
            throw WorktreeError.gitFailed("未找到 Fork 任务：\(jobId)")
        }
        let recent = pipeStore.recentMessages(
            forJobId: job.jobId,
            involvedCids: [job.parentConversationId ?? "", job.forkConversationId ?? ""],
            limit: 6
        )
        let markdown = SpawnTemplate.buildParentReportMarkdown(job: job, pipeMessages: recent)
        var sentLS = false
        if sendViaLS,
           let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !parentCid.isEmpty {
            let fromCid = (job.forkConversationId?.isEmpty == false) ? job.forkConversationId! : job.jobId
            let reportMsg = DirectPipeMessage(
                jobId: job.jobId,
                fromCid: fromCid,
                toCid: parentCid,
                fromRole: "fork",
                kind: .sync,
                delivery: .direct,
                content: markdown
            )
            _ = try? pipeStore.enqueue(reportMsg)
            if let lsConfig = endpointProvider() {
                sentLS = ConversationAPI.deliverDirectPipeMessage(
                    reportMsg,
                    displayTitle: "🌿 Fork 执行与 PR 结果报告 (\(job.jobId))",
                    config: lsConfig,
                    timeout: 3.0
                )
                if sentLS {
                    pipeStore.markDeliveredViaLS(toCid: parentCid, msgId: reportMsg.msgId)
                }
            }
        }
        if markReported || sentLS {
            if let updated = try store.update(jobId: jobId, mutate: {
                $0.reportedToParentAt = Date()
                if !$0.progress.contains(where: { $0.contains("向主会话提交") }) {
                    $0.progress.append("✓ 已通过内部管道向主会话提交 PR 与复审结果报告")
                }
            }) {
                job = updated
            }
        }
        return (markdown, sentLS, job)
    }
}
