import Foundation

public struct ForkJobStore {
    public static let maxStoredJobs = 100
    public let fileURL: URL

    public init(fileURL: URL = AppPaths.forkJobsFileURL) {
        self.fileURL = fileURL
    }

    public func loadAll() -> [ForkJobRecord] {
        (try? FileLock.withExclusiveLock(at: fileURL) {
            readUnlocked()
        }) ?? []
    }

    public func get(jobId: String) -> ForkJobRecord? {
        loadAll().first { $0.jobId == jobId }
    }

    public func findByForkConversationId(_ conversationId: String) -> ForkJobRecord? {
        loadAll().first { $0.forkConversationId == conversationId }
    }

    public func listForProject(
        projectRoot: String,
        includeCompleted: Bool = true
    ) -> [ForkJobRecord] {
        let normalized = URL(fileURLWithPath: projectRoot).resolvingSymlinksInPath().path
        return loadAll()
            .filter { URL(fileURLWithPath: $0.projectRoot).resolvingSymlinksInPath().path == normalized }
            .filter { includeCompleted || !$0.state.isTerminal }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func latest(
        parentConversationId: String? = nil,
        workspacePath: String? = nil
    ) -> ForkJobRecord? {
        let all = loadAll().sorted { $0.updatedAt > $1.updatedAt }
        if let cid = parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
            return all.first(where: { $0.parentConversationId == cid })
        }
        if let ws = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty {
            let root = ProjectIdentity.projectRoot(for: ws)
            let normalizedWs = URL(fileURLWithPath: ws).resolvingSymlinksInPath().path
            return all.first(where: { job in
                let unowned = (job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                return unowned && (job.projectRoot == root || job.workspacePath == normalizedWs)
            })
        }
        return all.first
    }

    @discardableResult
    public func upsert(_ record: ForkJobRecord) throws -> ForkJobRecord {
        try FileLock.withExclusiveLock(at: fileURL) {
            var jobs = readUnlocked()
            var next = record
            next.updatedAt = Date()
            if let idx = jobs.firstIndex(where: { $0.jobId == next.jobId }) {
                jobs[idx] = next
            } else {
                jobs.append(next)
            }
            jobs.sort { $0.updatedAt > $1.updatedAt }
            if jobs.count > Self.maxStoredJobs {
                jobs = Array(jobs.prefix(Self.maxStoredJobs))
            }
            try writeUnlocked(jobs)
            return next
        }
    }

    @discardableResult
    public func update(jobId: String, mutate: (inout ForkJobRecord) -> Void) throws -> ForkJobRecord? {
        try FileLock.withExclusiveLock(at: fileURL) {
            var jobs = readUnlocked()
            guard let idx = jobs.firstIndex(where: { $0.jobId == jobId }) else {
                return nil
            }
            mutate(&jobs[idx])
            jobs[idx].updatedAt = Date()
            let updated = jobs[idx]
            try writeUnlocked(jobs)
            return updated
        }
    }

    public func appendProgress(jobId: String, message: String) {
        let cleaned = Redaction.clean(message, maxLength: 180)
        guard !cleaned.isEmpty else { return }
        _ = try? update(jobId: jobId) { job in
            if job.progress.last != cleaned {
                job.progress.append(cleaned)
                if job.progress.count > 24 {
                    job.progress = Array(job.progress.suffix(24))
                }
            }
        }
    }

    private func readUnlocked() -> [ForkJobRecord] {
        guard let data = try? Data(contentsOf: fileURL),
              let jobs = try? MeshJSON.makeDecoder().decode([ForkJobRecord].self, from: data) else {
            return []
        }
        return jobs
    }

    private func writeUnlocked(_ jobs: [ForkJobRecord]) throws {
        let data = try MeshJSON.makeEncoder(pretty: true).encode(jobs)
        try AtomicFile.write(data, to: fileURL)
    }
}
