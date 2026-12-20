import Foundation

public final class ForkFixRunner {
    public let store: ForkJobStore
    public let pipeStore: DirectPipeStore
    public let worktreesRoot: URL
    public let agyExecutable: String
    public let endpointProvider: () -> ConversationAPI.EndpointConfig?
    public let brainRoots: [URL]
    let explicitPollInterval: TimeInterval
    let explicitIdleGraceSeconds: TimeInterval
    private let preferCLI: Bool

    var patchesDirectoryURL: URL {
        store.fileURL.deletingLastPathComponent().appendingPathComponent("patches", isDirectory: true)
    }

    public init(
        store: ForkJobStore = ForkJobStore(),
        pipeStore: DirectPipeStore? = nil,
        worktreesRoot: URL = AppPaths.worktreesDirectory,
        agyExecutable: String? = nil,
        endpointProvider: (() -> ConversationAPI.EndpointConfig?)? = nil,
        brainRoots: [URL] = AppPaths.brainRoots,
        explicitPollInterval: TimeInterval = 1.0,
        explicitIdleGraceSeconds: TimeInterval = 2.5
    ) {
        self.store = store
        self.pipeStore = pipeStore ?? DirectPipeStore(directoryURL: DirectPipeStore.pipesDirectory(for: store.fileURL))
        self.worktreesRoot = worktreesRoot
        self.brainRoots = brainRoots
        self.explicitPollInterval = max(0.05, explicitPollInterval)
        self.explicitIdleGraceSeconds = max(0.2, explicitIdleGraceSeconds)

        let env = ProcessInfo.processInfo.environment
        let envAgyBin = env["AGY_SESSION_MESH_AGY_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let forceCLI = env["AGY_SESSION_MESH_FORCE_CLI"] == "1"
        if endpointProvider != nil {
            self.preferCLI = forceCLI
        } else {
            self.preferCLI = (agyExecutable != nil) || !envAgyBin.isEmpty || forceCLI
        }
        self.endpointProvider = endpointProvider ?? { ConversationAPI.EndpointConfig.resolve() }
        self.agyExecutable = agyExecutable
            ?? Shell.resolveExecutable(
                envKey: "AGY_SESSION_MESH_AGY_BIN",
                candidates: [
                    AppPaths.homeDirectory.appendingPathComponent(".local/bin/agy").path,
                    "/opt/homebrew/bin/agy",
                    "/usr/local/bin/agy"
                ],
                fallbackName: "agy"
            )
            ?? AppPaths.homeDirectory.appendingPathComponent(".local/bin/agy").path
    }

    public func createJob(from req: ForkFixRequest) throws -> ForkJobRecord {
        let ws = URL(fileURLWithPath: req.workspacePath).resolvingSymlinksInPath().path
        guard ProjectIdentity.isGitRepository(ws) else {
            throw WorktreeError.notAGitRepository(ws)
        }
        let projectRoot = ProjectIdentity.projectRoot(for: ws)
        let jobId = "mf-\(String(UUID().uuidString.prefix(8)).lowercased())"
        let items = req.findings ?? []
        let resolvedKind = req.taskKind ?? (items.isEmpty ? .generalFix : .reviewFix)
        if !items.isEmpty {
            try Self.validateFindingsBelongToWorkspace(items, workspacePath: ws, projectRoot: projectRoot)
        }
        let resolvedCluster = req.clusterMode ?? .single
        let title = (req.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? req.title!
            : (items.isEmpty ? "\(resolvedKind.displayTitle)（\(resolvedCluster.displayBadge)）" : "修复 \(items.count) 项代码审查问题")
        let goal = (req.goal?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? req.goal!
            : "在隔离 Git Worktree 中完成任务并通过验收。"
        let cleanedProjectId = req.projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSpec = ModelSpecResolver.resolve(
            rawModel: req.model, rawThinkingLevel: req.thinkingLevel,
            rawModelLabel: req.modelLabel, parentConversationId: req.parentConversationId, brainRoots: brainRoots
        )
        let criteria = req.acceptanceCriteria?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var record = ForkJobRecord(
            jobId: jobId, parentConversationId: req.parentConversationId, projectRoot: projectRoot, workspacePath: ws,
            title: Redaction.clean(title, maxLength: 80), goal: goal, note: req.note ?? "", findings: items,
            taskKind: resolvedKind, clusterMode: resolvedCluster,
            acceptanceCriteria: (criteria?.isEmpty == false) ? criteria : nil,
            skipExternalReview: req.skipExternalReview, model: resolvedSpec.model,
            thinkingLevel: resolvedSpec.thinkingLevel, language: req.language ?? "zh",
            maxRounds: req.maxRounds ?? 2, autoMerge: req.autoMerge ?? false, autoCreatePR: req.autoCreatePR,
            projectId: (cleanedProjectId?.isEmpty == false) ? cleanedProjectId : nil, modelLabel: resolvedSpec.modelLabel
        )
        record.hasRemote = ProjectIdentity.hasGitRemote(in: ws)
        record.progress = ["任务已入队（\(resolvedCluster.displayBadge) · 模型与思考深度：\(record.displayModelSummary)），等待创建隔离 Worktree"]
        return try store.upsert(record)
    }

    public func spawnBackgroundJob(from req: ForkFixRequest, binaryPath: String) throws -> ForkJobRecord {
        var record = try createJob(from: req)
        let logURL = AppPaths.logDirectory.appendingPathComponent("job-\(record.jobId).log")
        let pid = try Shell.spawnDetached(
            executable: binaryPath,
            arguments: ["run-job", "--job-id", record.jobId],
            in: record.workspacePath,
            logFile: logURL
        )
        if let updated = try store.update(jobId: record.jobId, mutate: { $0.workerPid = pid }) {
            record = updated
        }
        return record
    }

    @discardableResult
    public func executeJob(jobId: String) -> ForkJobRecord? {
        Shell.enableDatalessMaterialization()
        guard var job = store.get(jobId: jobId) else { return nil }
        if job.workerPid == nil {
            if let updated = try? store.update(jobId: jobId, mutate: { $0.workerPid = ProcessInfo.processInfo.processIdentifier }) {
                job = updated
            }
        }
        defer {
            _ = try? store.update(jobId: jobId) {
                $0.workerPid = nil
                $0.childPid = nil
            }
        }
        do {
            job = try prepareWorktreeIfNeeded(job)
            if isCanceled(jobId) { return store.get(jobId: jobId) }

            let parentDigest = job.parentConversationId.flatMap {
                TranscriptDigest.extractSummary(conversationId: $0, brainRoots: brainRoots)?.digestText
            }

            if !preferCLI, let lsConfig = endpointProvider() {
                if let explicitResult = try runExplicitDesktopJob(
                    job: &job,
                    parentDigest: parentDigest,
                    lsConfig: lsConfig
                ) {
                    return explicitResult
                }
                if isCanceled(jobId) { return store.get(jobId: jobId) }
            }

            if let updated = try store.update(jobId: jobId, mutate: { $0.executionMode = "cli" }) {
                job = updated
            }

            var pendingBlocking: [ReviewFindingItem] = []
            var lastReviewSummary = ""

            for round in 1...job.maxRounds {
                if isCanceled(jobId) { return store.get(jobId: jobId) }
                if let updated = try store.update(jobId: jobId, mutate: {
                    $0.state = .fixing
                    $0.currentRound = round
                    if round > 1 {
                        $0.fixSummary = ""
                        $0.reportedToParentAt = nil
                        $0.lastReportedSignature = nil
                        $0.lastAutoReplySignature = nil
                    }
                }) {
                    job = updated
                }
                store.appendProgress(jobId: jobId, message: "第 \(round)/\(job.maxRounds) 轮：Fork 分支执行（\(job.effectiveClusterMode.displayBadge) · \(job.displayModelSummary)）…")

                let prompt = (round == 1)
                    ? SpawnTemplate.buildForkFixPrompt(job: job, parentDigest: parentDigest)
                    : SpawnTemplate.buildRetryPrompt(
                        round: round,
                        blockingItems: pendingBlocking,
                        reviewSummary: lastReviewSummary,
                        clusterMode: job.effectiveClusterMode,
                        skipExternalReview: job.shouldSkipExternalReview, jobId: job.jobId
                    )

                let fixRes = runFixTurn(job: job, prompt: prompt)
                if isCanceled(jobId) { return store.get(jobId: jobId) }
                _ = try store.update(jobId: jobId) {
                    if let cid = fixRes.conversationId { $0.forkConversationId = cid }
                    $0.fixSummary = Redaction.sanitizeMultilineTail(fixRes.responseText, maxLength: 1000)
                }
                if let refreshed = store.get(jobId: jobId) { job = refreshed }
                guard fixRes.exitCode == 0 else {
                    let tail = fixRes.responseText.isEmpty ? fixRes.rawTail : fixRes.responseText
                    return failJob(jobId: jobId, reason: "Fork 执行进程退出码 \(fixRes.exitCode)：\(Redaction.truncate(tail, to: 260))")
                }

                let reviewOutcome = try runVerificationGate(job: &job, round: round)
                if isCanceled(jobId) { return store.get(jobId: jobId) }
                pendingBlocking = resolveBlockingItems(for: reviewOutcome)
                lastReviewSummary = reviewOutcome.summary

                if reviewOutcome.isApproved {
                    return try finalizeApprovedJob(jobId: jobId)
                }
                if round < job.maxRounds {
                    store.appendProgress(jobId: jobId, message: "第 \(round) 轮验收发现 \(pendingBlocking.count) 项待修问题，自动打回重修")
                }
            }

            if isCanceled(jobId) { return store.get(jobId: jobId) }
            let updated = try store.update(jobId: jobId) {
                $0.state = .needsAttention
                $0.progress.append("已达最大重试轮次（\($0.maxRounds) 轮），保留隔离 Worktree 待确认")
            }
            if let finalJob = updated {
                return notifyParentIfPossible(jobId: finalJob.jobId, force: true) ?? finalJob
            }
            return updated
        } catch {
            if isCanceled(jobId) { return store.get(jobId: jobId) }
            return failJob(jobId: jobId, reason: error.localizedDescription)
        }
    }

    func isCanceled(_ jobId: String) -> Bool {
        store.get(jobId: jobId)?.state == .canceled
    }

    func resolveBlockingItems(for report: ParsedReviewReport) -> [ReviewFindingItem] {
        if !report.blockingFindings.isEmpty { return report.blockingFindings }
        if !report.findings.isEmpty { return report.findings }
        return [
            ReviewFindingItem(
                id: "R0",
                severity: "major",
                category: "correctness",
                title: "验收结论为 \(report.verdict)",
                file: "",
                line: "-",
                why: report.summary,
                fix: "请根据验收综述逐项核查并完成修复与自测。"
            )
        ]
    }

    func finalizeApprovedJob(jobId: String) throws -> ForkJobRecord? {
        if isCanceled(jobId) { return store.get(jobId: jobId) }
        var ready = try store.update(jobId: jobId) {
            $0.state = .readyToMerge
            $0.error = nil
            $0.progress.append("✓ 验收通过，正在准备 Pull Request 与结果报告…")
        }
        if let current = ready, current.autoMerge {
            let merged = try mergeJob(jobId: jobId, strategy: "auto")
            return notifyParentIfPossible(jobId: merged.jobId, force: true) ?? merged
        }
        if let current = ready, current.shouldAutoCreatePR {
            if let prOutcome = try? WorktreeManager.preparePullRequestOnApproval(
                job: current,
                patchesDir: patchesDirectoryURL
            ) {
                ready = try store.update(jobId: jobId) {
                    $0.state = prOutcome.state
                    if !prOutcome.diffStat.isEmpty { $0.diffStat = prOutcome.diffStat }
                    if let url = prOutcome.prUrl, !url.isEmpty { $0.prUrl = url }
                    if let br = prOutcome.prBranch, !br.isEmpty { $0.prBranch = br }
                    if let pp = prOutcome.patchPath, !pp.isEmpty { $0.patchPath = pp }
                    $0.progress.append(prOutcome.message)
                }
            }
        }
        if let finalized = ready {
            return notifyParentIfPossible(jobId: finalized.jobId, force: true) ?? finalized
        }
        return ready
    }

    func failJob(jobId: String, reason: String) -> ForkJobRecord? {
        if isCanceled(jobId) { return store.get(jobId: jobId) }
        let clean = Redaction.sanitizeMultiline(reason, maxLength: 400)
        let failed = try? store.update(jobId: jobId) {
            $0.state = .failed
            $0.error = clean
            $0.progress.append("✗ 失败：\(Redaction.truncate(clean, to: 120))")
        }
        if let failedJob = failed {
            return notifyParentIfPossible(jobId: failedJob.jobId, force: true) ?? failedJob
        }
        return failed
    }
}
