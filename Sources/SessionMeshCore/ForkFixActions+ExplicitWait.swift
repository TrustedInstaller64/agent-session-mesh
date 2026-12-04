import Darwin
import Foundation

extension ForkFixRunner {
    enum ExplicitTurnOutcome: Equatable {
        case completed
        case cancelling
        case canceled
        case timedOut
    }

    static let defaultWorkflowSoftTimeout: TimeInterval = 180.0
    static let defaultTaskSoftTimeout: TimeInterval = 120.0

    func waitForExplicitTurn(
        jobId: String,
        forkCid: String,
        worktreePath: String? = nil,
        config: ConversationAPI.EndpointConfig,
        timeout: TimeInterval = 1800,
        waitForNextUpdateAfter: Date? = nil
    ) -> ExplicitTurnOutcome {
        let startTime = Date()
        let effectiveTimeout = max(2.0, timeout)
        let deadline = startTime.addingTimeInterval(effectiveTimeout)
        var sawRunning = false
        var sawPlannerText = false
        var readOffset: UInt64 = 0
        var pendingBuffer = Data()
        var pendingSubagents: [String: Date] = [:]
        var pendingTasks: [String: Date] = [:]
        var pendingWorkflows: [String: Date] = [:]
        var pendingWorkflowLaunchUntil: Date? = nil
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

            var enteredNewHandoffInBatch = false
            while let nlRange = pendingBuffer.firstRange(of: Data([0x0A])) {
                let lineData = pendingBuffer.subdata(in: pendingBuffer.startIndex..<nlRange.lowerBound)
                pendingBuffer.removeSubrange(pendingBuffer.startIndex...nlRange.lowerBound)
                let beforeHandoff = phaseHandoffUntil
                processTranscriptLine(
                    lineData,
                    jobId: jobId,
                    sawPlannerText: &sawPlannerText,
                    pendingSubagents: &pendingSubagents,
                    pendingTasks: &pendingTasks,
                    pendingWorkflows: &pendingWorkflows,
                    pendingWorkflowLaunchUntil: &pendingWorkflowLaunchUntil,
                    phaseHandoffUntil: &phaseHandoffUntil,
                    sawIdleDuringHandoff: &sawIdleDuringHandoff,
                    phaseHandoffGrace: phaseHandoffGrace
                )
                if phaseHandoffUntil != nil && phaseHandoffUntil != beforeHandoff {
                    enteredNewHandoffInBatch = true
                } else if phaseHandoffUntil == nil {
                    enteredNewHandoffInBatch = false
                }
            }
            if enteredNewHandoffInBatch && phaseHandoffUntil != nil {
                sawRunning = false
                sawIdleDuringHandoff = false
            }
        }

        func hasActiveBackgroundChildren() -> Bool {
            let now = Date()
            let workflowSoftCap = min(Self.defaultWorkflowSoftTimeout, max(0.8, effectiveTimeout * 0.2))
            let taskSoftCap = min(Self.defaultTaskSoftTimeout, max(0.8, effectiveTimeout * 0.15))
            let probeGrace = min(workflowSoftCap, max(explicitIdleGraceSeconds * 2.5, 0.5))

            if let launchUntil = pendingWorkflowLaunchUntil {
                if now < launchUntil { return true }
                pendingWorkflowLaunchUntil = nil
            }

            pendingTasks = pendingTasks.filter { now.timeIntervalSince($0.value) < taskSoftCap }
            pendingWorkflows = pendingWorkflows.filter { now.timeIntervalSince($0.value) < workflowSoftCap }

            if !pendingWorkflows.isEmpty {
                let agedOutOfGrace = pendingWorkflows.contains { now.timeIntervalSince($0.value) >= probeGrace }
                if agedOutOfGrace,
                   !Self.hasLiveWorkflowOrTaskProcess(
                       taskIds: Array(pendingWorkflows.keys),
                       forkCid: forkCid,
                       worktreePath: worktreePath ?? store.get(jobId: jobId)?.worktreePath
                   ) {
                    pendingWorkflows = pendingWorkflows.filter { now.timeIntervalSince($0.value) < probeGrace }
                }
            }
            if !pendingTasks.isEmpty {
                let agedTasks = pendingTasks.contains { now.timeIntervalSince($0.value) >= probeGrace }
                if agedTasks,
                   !Self.hasLiveWorkflowOrTaskProcess(
                       taskIds: Array(pendingTasks.keys),
                       forkCid: forkCid,
                       worktreePath: worktreePath ?? store.get(jobId: jobId)?.worktreePath
                   ) {
                    pendingTasks = pendingTasks.filter { now.timeIntervalSince($0.value) < probeGrace }
                }
            }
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

    static func hasLiveWorkflowOrTaskProcess(
        taskIds: [String],
        forkCid: String,
        worktreePath: String?
    ) -> Bool {
        guard let res = Shell.run(executable: "/bin/ps", arguments: ["-ax", "-o", "pid=,command="], timeout: 1.0),
              res.status == 0 else {
            return false
        }
        let myPid = ProcessInfo.processInfo.processIdentifier
        let validIds = taskIds.filter { !$0.isEmpty }
        let wt = worktreePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for rawLine in res.stdout.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, let pid = Int32(parts[0]), pid != myPid else { continue }
            let cmd = String(parts[1])
            if cmd.contains("agy-session-mesh") { continue }
            if validIds.contains(where: { cmd.contains($0) }) { return true }
            if !forkCid.isEmpty && cmd.contains(forkCid) { return true }
            if !wt.isEmpty && cmd.contains(wt) && (cmd.contains("python") || cmd.contains("workflow") || cmd.contains("ultracode")) {
                return true
            }
        }
        return false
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
