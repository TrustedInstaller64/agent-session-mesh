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
        let claimedWorkerPid = (job.workerPid == nil)
        if claimedWorkerPid {
            if let updated = try store.update(jobId: jobId, mutate: {
                $0.workerPid = ProcessInfo.processInfo.processIdentifier
            }) {
                job = updated
            }
        }
        defer {
            if claimedWorkerPid {
                _ = try? store.update(jobId: jobId) { $0.workerPid = nil }
            }
        }

        do {
            if monitorOnly,
               job.executionMode == "gui",
               let forkCid = job.forkConversationId, !forkCid.isEmpty,
               let lsConfig = endpointProvider() {
                let priorMinOffset = job.lastTranscriptOffset
                let priorSummary = job.fixSummary
                let monitorStartOffset = TranscriptDigest.offsetAfterLatestUserTurn(
                    conversationId: forkCid,
                    brainRoots: brainRoots,
                    minOffset: priorMinOffset,
                    expectedMessage: message,
                    priorAssistantSummary: priorSummary
                )
                let previousUpdateTime = ConversationAPI.getConversation(conversationId: forkCid, config: lsConfig)?.updateTime
                if let updated = try store.update(jobId: jobId, mutate: {
                    $0.state = .fixing
                    $0.error = nil
                    $0.fixSummary = ""
                    $0.reportedToParentAt = nil
                    $0.lastReportedSignature = nil
                    $0.lastAutoReplySignature = nil
                }) {
                    job = updated
                }
                store.appendProgress(jobId: jobId, message: "已向桌面端显式 Fork 会话投递追加指令，等待本轮完成…")
                let outcome = waitForExplicitTurn(
                    jobId: jobId,
                    forkCid: forkCid,
                    worktreePath: job.worktreePath,
                    config: lsConfig,
                    timeout: 1800,
                    waitForNextUpdateAfter: previousUpdateTime,
                    initialTranscriptOffset: monitorStartOffset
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
                    _ = try store.update(jobId: jobId) { $0.currentRound = nextRound }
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

            if let updated = try store.update(jobId: jobId, mutate: {
                $0.state = .fixing
                $0.error = nil
                $0.fixSummary = ""
                $0.reportedToParentAt = nil
                $0.lastReportedSignature = nil
                $0.lastAutoReplySignature = nil
            }) {
                job = updated
            }
            store.appendProgress(jobId: jobId, message: "收到主会话追加指令，继续在隔离 Worktree 修复…")
            let fixRes = runFixTurn(job: job, prompt: message)
            if isCanceled(jobId) { return store.get(jobId: jobId) ?? job }
            _ = try store.update(jobId: jobId) {
                if let cid = fixRes.conversationId { $0.forkConversationId = cid }
                $0.fixSummary = Redaction.sanitizeMultilineTail(fixRes.responseText, maxLength: 1000)
            }
            guard fixRes.exitCode == 0 else {
                return failJob(jobId: jobId, reason: "追加修复退出码 \(fixRes.exitCode)：\(Redaction.truncate(fixRes.rawTail, to: 200))") ?? job
            }
            if let refreshed = store.get(jobId: jobId) { job = refreshed }
            if runReview {
                let nextRound = max(job.currentRound + 1, 1)
                _ = try store.update(jobId: jobId) { $0.currentRound = nextRound }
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
        } catch {
            if isCanceled(jobId) { return store.get(jobId: jobId) ?? job }
            return failJob(jobId: jobId, reason: error.localizedDescription) ?? job
        }
    }

    @discardableResult
    public func notifyParentIfPossible(jobId: String, force: Bool = false) -> ForkJobRecord? {
        guard let job = store.get(jobId: jobId),
              let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parentCid.isEmpty else {
            return store.get(jobId: jobId)
        }
        let reportSignature = "\(job.state.rawValue)#\(job.currentRound)"
        if job.reportedToParentAt != nil && (!force || job.lastReportedSignature == reportSignature) {
            return job
        }
        let recent = pipeStore.recentMessages(
            forJobId: job.jobId,
            involvedCids: [parentCid, job.forkConversationId ?? ""],
            limit: 6
        )
        let markdown = SpawnTemplate.buildParentReportMarkdown(job: job, pipeMessages: recent)
        let fromCid = (job.forkConversationId?.isEmpty == false) ? job.forkConversationId! : job.jobId
        let isWarn = (job.state == .needsAttention || job.state == .failed || job.state == .canceled)
        let title: String
        if job.state == .merged {
            title = "✅ Fork 自动合入完成报告 (\(job.jobId))"
        } else if isWarn {
            title = "⚠️ Fork 阻塞/待处理报告 (\(job.jobId))"
        } else {
            title = "🌿 Fork 执行与 PR 结果报告 (\(job.jobId))"
        }

        var reportMsg = DirectPipeMessage(
            jobId: job.jobId,
            fromCid: fromCid,
            toCid: parentCid,
            fromRole: "fork",
            kind: .sync,
            delivery: .direct,
            content: markdown,
            isTerminalReport: true
        )

        var sentLS = false
        if let lsConfig = endpointProvider() {
            sentLS = ConversationAPI.deliverDirectPipeMessage(
                reportMsg,
                displayTitle: title,
                config: lsConfig,
                timeout: 3.0
            )
        }
        let now = Date()
        if sentLS {
            reportMsg.deliveredViaLS = true
        }
        let enqueued = ((try? pipeStore.enqueue(reportMsg)) != nil)
        guard sentLS || enqueued else { return job }

        let note = sentLS
            ? "✓ 已通过实时管道与语言服务器向主会话提交结果报告"
            : "✓ 已将结果报告写入主会话实时管道账本（待主会话下一步自动注入）"
        return try? store.update(jobId: jobId) {
            $0.reportedToParentAt = now
            $0.lastReportedSignature = reportSignature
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
            var reportMsg = DirectPipeMessage(
                jobId: job.jobId,
                fromCid: fromCid,
                toCid: parentCid,
                fromRole: "fork",
                kind: .sync,
                delivery: .direct,
                content: markdown,
                isTerminalReport: true
            )
            if let lsConfig = endpointProvider() {
                sentLS = ConversationAPI.deliverDirectPipeMessage(
                    reportMsg,
                    displayTitle: "🌿 Fork 执行与 PR 结果报告 (\(job.jobId))",
                    config: lsConfig,
                    timeout: 3.0
                )
            }
            if sentLS {
                reportMsg.deliveredViaLS = true
            }
            _ = try? pipeStore.enqueue(reportMsg)
        }
        if markReported || sentLS {
            let sig = "\(job.state.rawValue)#\(job.currentRound)"
            if let updated = try store.update(jobId: jobId, mutate: {
                $0.reportedToParentAt = Date()
                $0.lastReportedSignature = sig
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
