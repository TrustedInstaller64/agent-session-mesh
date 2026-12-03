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
                return try store.update(jobId: jobId) {
                    $0.state = .needsAttention
                    $0.progress.append("桌面端显式 Fork 会话追加轮次已被手动中止，已跳过自动复审并保留隔离 Worktree 待确认")
                } ?? job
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
                return try store.update(jobId: jobId) { $0.state = .needsAttention } ?? job
            }
            let commit = try WorktreeManager.commitChangesIfNeeded(in: job.worktreePath, baselineCommit: job.baselineCommit, jobId: job.jobId)
            return try store.update(jobId: jobId) {
                $0.diffStat = commit.diffStat
                $0.changedFiles = commit.changedFiles
                $0.state = .readyToMerge
            } ?? job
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
            return notifyParentIfPossible(jobId: attn.jobId) ?? attn
        }
        let commit = try WorktreeManager.commitChangesIfNeeded(in: job.worktreePath, baselineCommit: job.baselineCommit, jobId: job.jobId)
        return try store.update(jobId: jobId) {
            $0.diffStat = commit.diffStat
            $0.changedFiles = commit.changedFiles
            $0.state = .readyToMerge
        } ?? job
    }

    @discardableResult
    public func notifyParentIfPossible(jobId: String, force: Bool = false) -> ForkJobRecord? {
        guard let job = store.get(jobId: jobId),
              let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parentCid.isEmpty else {
            return store.get(jobId: jobId)
        }
        if !force && job.reportedToParentAt != nil { return job }
        guard let lsConfig = endpointProvider() else { return job }
        let recent = pipeStore.recentMessages(
            forJobId: job.jobId,
            involvedCids: [parentCid, job.forkConversationId ?? ""],
            limit: 6
        )
        let markdown = SpawnTemplate.buildParentReportMarkdown(job: job, pipeMessages: recent)
        let ok = ConversationAPI.sendAgentMessageToParent(
            parentConversationId: parentCid,
            senderId: job.forkConversationId ?? job.jobId,
            displayTitle: "🌿 Fork 执行与 PR 结果报告 (\(job.jobId))",
            content: markdown,
            config: lsConfig
        )
        guard ok else { return job }
        return try? store.update(jobId: jobId) {
            $0.reportedToParentAt = Date()
            $0.progress.append("✓ 已通过内部消息管道向主会话提交 PR 与结果报告")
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
           !parentCid.isEmpty,
           let lsConfig = endpointProvider() {
            sentLS = ConversationAPI.sendAgentMessageToParent(
                parentConversationId: parentCid,
                senderId: job.forkConversationId ?? job.jobId,
                displayTitle: "🌿 Fork 执行与 PR 结果报告 (\(job.jobId))",
                content: markdown,
                config: lsConfig
            )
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
