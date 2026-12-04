import Foundation

public struct ArchiveForkBatchOutcome: Codable, Equatable {
    public var archivedCount: Int
    public var skippedAlreadyArchivedCount: Int
    public var archivedJobIds: [String]
    public var failedJobIds: [String]
    public var jobs: [ForkJobRecord]

    public init(
        archivedCount: Int,
        skippedAlreadyArchivedCount: Int,
        archivedJobIds: [String],
        failedJobIds: [String],
        jobs: [ForkJobRecord]
    ) {
        self.archivedCount = archivedCount
        self.skippedAlreadyArchivedCount = skippedAlreadyArchivedCount
        self.archivedJobIds = archivedJobIds
        self.failedJobIds = failedJobIds
        self.jobs = jobs
    }
}

extension ForkFixRunner {
    /// 将指定已完成（或指定 force 的待合入/待关注）Fork 任务的分支对话及集群子对话归档。
    public func archiveForkConversation(
        jobId targetId: String,
        force: Bool = false
    ) throws -> ForkJobRecord {
        let cleaned = targetId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw WorktreeError.gitFailed("缺少必需参数 jobId")
        }
        guard let job = store.get(jobId: cleaned) ?? store.findByForkConversationId(cleaned) else {
            throw WorktreeError.gitFailed("未找到 Fork 任务：\(cleaned)")
        }
        if job.conversationArchived == true {
            return job
        }
        if !force {
            if job.state.isActive {
                throw WorktreeError.gitFailed(
                    "Fork 任务 \(job.jobId) 当前仍在运行中（\(job.state.rawValue)），禁止默认归档活跃分支对话；若桌面端交互已完结且无需合入，可传入 force: true 归档"
                )
            }
            if !job.state.isTerminal {
                throw WorktreeError.gitFailed(
                    "Fork 任务 \(job.jobId) 当前状态为 \(job.state.rawValue)（尚未结案），请先调用 mesh_merge_fork 合入，若桌面端交互已完结且无需合入可传入 force: true 强制归档"
                )
            }
        } else if HookHandlers.hasLiveExternalWorker(job: job) {
            throw WorktreeError.gitFailed(
                "Fork 任务 \(job.jobId) 后台存在存活的外部编排进程（workerPid/childPid），禁止强制归档；如需终止请先调用 cancel"
            )
        }
        let forkCid = job.forkConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !forkCid.isEmpty else {
            throw WorktreeError.gitFailed("Fork 任务 \(job.jobId) 未绑定分支对话 ID（forkConversationId 为空），无法归档")
        }
        guard archiveJobConversationsIfPossible(job: job) else {
            throw WorktreeError.gitFailed("归档 Fork 分支对话 \(forkCid) 失败（桌面端会话服务不可达或返回异常）")
        }
        let archivedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        return try store.update(jobId: job.jobId) {
            $0.conversationArchived = true
            $0.conversationArchivedAt = archivedAt
            if $0.state.isActive {
                $0.state = .canceled
            }
            $0.workerPid = nil
            $0.childPid = nil
            $0.progress.append("✓ 已归档 Fork 分支对话（\(forkCid.prefix(8))）")
            if $0.progress.count > 24 {
                $0.progress = Array($0.progress.suffix(24))
            }
        } ?? job
    }

    /// 批量归档指定工作区或父会话下所有已结案（merged / pr_created / failed / canceled）的 Fork 分支对话。
    public func archiveCompletedForkConversations(
        workspacePath: String? = nil,
        parentConversationId: String? = nil
    ) throws -> ArchiveForkBatchOutcome {
        let cleanWS = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanParentCid = parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetRoot = cleanWS.isEmpty ? nil : URL(fileURLWithPath: ProjectIdentity.projectRoot(for: cleanWS)).resolvingSymlinksInPath().path
        let normalizedWS = cleanWS.isEmpty ? nil : URL(fileURLWithPath: cleanWS).resolvingSymlinksInPath().path

        let candidates = store.loadAll()
            .filter { job in
                guard job.state.isTerminal,
                      let fcid = job.forkConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !fcid.isEmpty else {
                    return false
                }
                if let targetRoot, let normalizedWS {
                    let jobRoot = URL(fileURLWithPath: job.projectRoot).resolvingSymlinksInPath().path
                    let jobWS = URL(fileURLWithPath: job.workspacePath).resolvingSymlinksInPath().path
                    if jobRoot != targetRoot && jobWS != normalizedWS {
                        return false
                    }
                }
                if !cleanParentCid.isEmpty && job.parentConversationId != cleanParentCid {
                    return false
                }
                return true
            }
            .sorted { $0.updatedAt > $1.updatedAt }

        var archivedCount = 0
        var skippedCount = 0
        var archivedIds: [String] = []
        var failedIds: [String] = []
        var updatedJobs: [ForkJobRecord] = []
        var firstError: Error?

        for job in candidates {
            if job.conversationArchived == true {
                skippedCount += 1
                continue
            }
            do {
                let updated = try archiveForkConversation(jobId: job.jobId, force: false)
                archivedCount += 1
                archivedIds.append(updated.jobId)
                updatedJobs.append(updated)
            } catch {
                if firstError == nil { firstError = error }
                failedIds.append(job.jobId)
            }
        }

        if let firstError, archivedCount == 0 && skippedCount == 0 && !failedIds.isEmpty {
            throw firstError
        }

        return ArchiveForkBatchOutcome(
            archivedCount: archivedCount,
            skippedAlreadyArchivedCount: skippedCount,
            archivedJobIds: archivedIds,
            failedJobIds: failedIds,
            jobs: updatedJobs
        )
    }

    @discardableResult
    func archiveJobConversationsIfPossible(job: ForkJobRecord) -> Bool {
        guard let forkCid = job.forkConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !forkCid.isEmpty,
              let lsConfig = endpointProvider() else {
            return false
        }
        let ok = ConversationAPI.archiveConversation(conversationId: forkCid, config: lsConfig)
        guard ok else { return false }
        if let descendants = job.descendantConversationIds {
            for subCid in Set(descendants) {
                let cleanSub = subCid.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanSub.isEmpty && cleanSub != forkCid {
                    _ = ConversationAPI.archiveConversation(conversationId: cleanSub, config: lsConfig)
                }
            }
        }
        return true
    }
}
