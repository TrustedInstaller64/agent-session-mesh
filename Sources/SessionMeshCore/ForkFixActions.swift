import Darwin
import Foundation

extension ForkFixRunner {
    enum ExplicitTurnOutcome: Equatable {
        case completed
        case cancelling
        case canceled
        case timedOut
    }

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
        guard let forkCid = ConversationAPI.createConversation(
            title: title,
            projectId: resolvedProj,
            model: job.model,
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
            message: "已在桌面端创建显式 Fork 会话（\(forkCid.prefix(8)) · \(job.effectiveClusterMode.displayBadge)），可随时打开查看或实时管道沟通"
        )

        var waitAfter: Date? = nil
        for round in 1...job.maxRounds {
            if round > 1 {
                _ = try store.update(jobId: job.jobId) {
                    $0.state = .fixing
                    $0.currentRound = round
                }
            }
            let turnOutcome = waitForExplicitTurn(
                jobId: job.jobId,
                forkCid: forkCid,
                config: lsConfig,
                timeout: 1800,
                waitForNextUpdateAfter: waitAfter
            )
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
                    reviewSummary: reviewOutcome.summary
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
                waitAfter = ConversationAPI.getConversation(conversationId: forkCid, config: lsConfig)?.updateTime
                let pushed = ConversationAPI.deliverDirectPipeMessage(
                    retryMsg,
                    displayTitle: "🔁 第 \(round + 1) 轮自动复审打回重修 (\(job.jobId))",
                    config: lsConfig
                )
                if pushed {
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

    func waitForExplicitTurn(
        jobId: String,
        forkCid: String,
        config: ConversationAPI.EndpointConfig,
        timeout: TimeInterval = 1800,
        waitForNextUpdateAfter: Date? = nil
    ) -> ExplicitTurnOutcome {
        let startTime = Date()
        let deadline = startTime.addingTimeInterval(max(5.0, timeout))
        var sawRunning = false
        var sawPlannerText = false
        var readOffset: UInt64 = 0
        var pendingBuffer = Data()
        var pendingSubagents: [String: Date] = [:]
        var pendingTasks: [String: Date] = [:]
        var pendingWorkflows: [String: Date] = [:]
        var phaseHandoffUntil: Date? = nil
        var sawIdleDuringHandoff = false
        let phaseHandoffGrace = min(15.0, max(explicitIdleGraceSeconds * 6.0, 1.5))

        if waitForNextUpdateAfter != nil,
           let existingURL = TranscriptDigest.locateTranscript(conversationId: forkCid, brainRoots: brainRoots),
           let attrs = try? FileManager.default.attributesOfItem(atPath: existingURL.path),
           let size = (attrs[.size] as? NSNumber)?.uint64Value {
            readOffset = size
        }

        func drainTranscript() {
            guard let transcriptURL = TranscriptDigest.locateTranscript(conversationId: forkCid, brainRoots: brainRoots),
                  let handle = try? FileHandle(forReadingFrom: transcriptURL) else { return }
            defer { try? handle.close() }
            let fileSize = (try? handle.seekToEnd()) ?? 0
            guard fileSize > readOffset else { return }
            do {
                try handle.seek(toOffset: readOffset)
                guard let chunk = try handle.readToEnd(), !chunk.isEmpty else { return }
                readOffset += UInt64(chunk.count)
                pendingBuffer.append(chunk)
            } catch { return }
            while let nlRange = pendingBuffer.firstRange(of: Data([0x0A])) {
                let lineData = pendingBuffer.subdata(in: pendingBuffer.startIndex..<nlRange.lowerBound)
                pendingBuffer.removeSubrange(pendingBuffer.startIndex...nlRange.lowerBound)
                let prevHandoff = phaseHandoffUntil
                processTranscriptLine(
                    lineData,
                    jobId: jobId,
                    sawPlannerText: &sawPlannerText,
                    pendingSubagents: &pendingSubagents,
                    pendingTasks: &pendingTasks,
                    pendingWorkflows: &pendingWorkflows,
                    phaseHandoffUntil: &phaseHandoffUntil,
                    phaseHandoffGrace: phaseHandoffGrace
                )
                if phaseHandoffUntil != prevHandoff && phaseHandoffUntil != nil {
                    sawRunning = false
                    sawIdleDuringHandoff = false
                }
            }
        }

        func hasActiveBackgroundChildren() -> Bool {
            let now = Date()
            pendingTasks = pendingTasks.filter { now.timeIntervalSince($0.value) < 180.0 }
            pendingWorkflows = pendingWorkflows.filter { now.timeIntervalSince($0.value) < 1800.0 }
            if !pendingTasks.isEmpty || !pendingWorkflows.isEmpty { return true }
            guard !pendingSubagents.isEmpty else { return false }
            for (subCid, spawnedAt) in Array(pendingSubagents) {
                if let subSnap = ConversationAPI.getConversation(conversationId: subCid, config: config, timeout: 1.2) {
                    if subSnap.runState == "RUN_STATE_RUNNING" { return true }
                    if now.timeIntervalSince(spawnedAt) >= max(explicitIdleGraceSeconds, 3.0) {
                        pendingSubagents.removeValue(forKey: subCid)
                    } else {
                        return true
                    }
                } else {
                    pendingSubagents.removeValue(forKey: subCid)
                }
            }
            return !pendingSubagents.isEmpty
        }

        while true {
            if isCanceled(jobId) { return .canceled }
            drainTranscript()
            if let snap = ConversationAPI.getConversation(conversationId: forkCid, config: config) {
                switch snap.runState {
                case "RUN_STATE_RUNNING":
                    sawRunning = true
                    if sawIdleDuringHandoff {
                        phaseHandoffUntil = nil
                        sawIdleDuringHandoff = false
                    }
                case "RUN_STATE_CANCELLING":
                    drainTranscript()
                    return .cancelling
                case "RUN_STATE_IDLE":
                    drainTranscript()
                    if let handoffDeadline = phaseHandoffUntil {
                        if Date() < handoffDeadline {
                            sawIdleDuringHandoff = true
                            sawRunning = false
                            break
                        }
                        phaseHandoffUntil = nil
                        sawIdleDuringHandoff = false
                    }
                    if hasActiveBackgroundChildren() {
                        sawRunning = true
                        break
                    }
                    let elapsed = Date().timeIntervalSince(startTime)
                    if let baseline = waitForNextUpdateAfter {
                        let hasNewerUpdate = (snap.updateTime != nil && snap.updateTime! > baseline)
                        if sawRunning || sawPlannerText || hasNewerUpdate || elapsed >= max(explicitIdleGraceSeconds, 10.0) {
                            drainTranscript()
                            if hasActiveBackgroundChildren() { break }
                            return .completed
                        }
                    } else if sawRunning || sawPlannerText || elapsed >= explicitIdleGraceSeconds {
                        drainTranscript()
                        if hasActiveBackgroundChildren() { break }
                        return .completed
                    }
                default:
                    break
                }
            }
            if Date() >= deadline {
                drainTranscript()
                return .timedOut
            }
            sleepInterruptibly(seconds: explicitPollInterval, jobId: jobId)
        }
    }

    private func sleepInterruptibly(seconds: TimeInterval, jobId: String) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if isCanceled(jobId) { return }
            let remaining = end.timeIntervalSinceNow
            if remaining <= 0 { return }
            let slice = min(remaining, 0.1)
            usleep(useconds_t(max(10_000, Int(slice * 1_000_000))))
        }
    }
}
