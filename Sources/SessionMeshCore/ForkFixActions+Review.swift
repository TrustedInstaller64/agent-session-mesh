import Foundation

extension ForkFixRunner {
    func runVerificationGate(job: inout ForkJobRecord, round: Int) throws -> ParsedReviewReport {
        if job.shouldSkipExternalReview {
            return try evaluateBuiltInVerifierPhase(job: &job, round: round)
        }
        return try runReviewPhase(job: &job, round: round)
    }

    func evaluateBuiltInVerifierPhase(job: inout ForkJobRecord, round: Int) throws -> ParsedReviewReport {
        _ = try store.update(jobId: job.jobId) { $0.state = .reviewing }
        store.appendProgress(jobId: job.jobId, message: "验收去重：复用 \(job.effectiveClusterMode.rawValue) 内置 claude-verifier 强验收结论…")

        let commit = try WorktreeManager.commitChangesIfNeeded(
            in: job.worktreePath,
            baselineCommit: job.baselineCommit,
            jobId: job.jobId
        )

        var evidence = job.fixSummary
        if let fcid = job.forkConversationId,
           let summary = TranscriptDigest.extractSummary(conversationId: fcid, maxChars: 4000, brainRoots: brainRoots) {
            evidence += "\n" + summary.latestAssistantConclusion
        }

        let upper = evidence.uppercased()
        let hasPass = upper.contains("VERDICT: PASS")
            || upper.contains("VERDICT=PASS")
            || upper.contains("FINAL VERDICT: PASS")
            || upper.contains("\"FINAL_VERDICT\": \"PASS\"")
            || upper.contains("\"FINAL_VERDICT\":\"PASS\"")
        let hasFail = upper.contains("VERDICT: FAIL")
            || upper.contains("VERDICT=FAIL")
            || upper.contains("VERDICT: PARTIAL")
            || upper.contains("VERDICT=PARTIAL")
            || upper.contains("\"FINAL_VERDICT\": \"FAIL\"")
            || upper.contains("\"FINAL_VERDICT\": \"PARTIAL\"")
            || evidence.contains("Ultracode 实施阶段阻断")

        let report: ParsedReviewReport
        if hasFail && !hasPass {
            let reason = "内置 \(job.effectiveClusterMode.rawValue) claude-verifier 验收未达 PASS 门禁，保留隔离分支待继续修复或人工核查。"
            report = ParsedReviewReport(
                verdict: "REQUEST_CHANGES",
                summary: reason,
                findings: [
                    ReviewFindingItem(
                        id: "V1",
                        severity: "major",
                        category: "correctness",
                        title: "内置 claude-verifier 未通过",
                        file: commit.changedFiles.first ?? "",
                        line: "-",
                        why: Redaction.truncate(job.fixSummary, to: 220),
                        fix: "请解决内置 claude-verifier 报告的失败项并确认输出 VERDICT: PASS。"
                    )
                ]
            )
        } else {
            let summaryText = hasPass
                ? "已复用 \(job.effectiveClusterMode.rawValue) 内置 claude-verifier 终局验收结论（VERDICT: PASS），免跑外部重复 code-reviewer。"
                : "已完成 \(job.effectiveClusterMode.rawValue) 集群闭环提交（无失败阻断标记），免跑外部重复 code-reviewer。"
            report = ParsedReviewReport(verdict: "APPROVE", summary: summaryText, findings: [])
        }

        let roundRecord = ForkReviewRound(
            round: round,
            verdict: report.verdict,
            blockingCount: report.blockingFindings.count,
            totalFindings: report.findings.count,
            summary: Redaction.sanitizeMultiline(report.summary, maxLength: 600),
            blockingItems: report.blockingFindings
        )
        if let updated = try store.update(jobId: job.jobId, mutate: {
            $0.diffStat = commit.diffStat
            $0.changedFiles = commit.changedFiles
            $0.verdict = report.verdict
            $0.reviewSummary = roundRecord.summary
            $0.rounds.append(roundRecord)
        }) {
            job = updated
        }
        return report
    }

    func runFixTurn(job: ForkJobRecord, prompt: String) -> AgyExecutionResult {
        var args: [String] = []
        if let cid = job.forkConversationId, !cid.isEmpty {
            args.append(contentsOf: ["--resume", cid])
        }
        args.append(contentsOf: cliModelArguments(for: job.model, forReview: false))
        args.append(contentsOf: [
            "--mode", "accept-edits",
            "--dangerously-skip-permissions",
            "--disable-slash-commands",
            "--output-format", "stream-json",
            "--print=\(prompt)"
        ])
        let env = Shell.defaultEnvironment(overrides: [
            "AGY_CODE_REVIEW_NO_MCP": "1",
            "AGY_SESSION_MESH_ROLE": "fork",
            "AGY_SESSION_MESH_JOB_ID": job.jobId
        ])
        let currentJobId = job.jobId
        defer { _ = try? store.update(jobId: currentJobId) { $0.childPid = nil } }
        return AgyStreamParser.runStreaming(
            executable: agyExecutable,
            arguments: args,
            in: job.worktreePath,
            environment: env,
            onConversationId: { [store] cid in
                _ = try? store.update(jobId: currentJobId) {
                    if $0.forkConversationId == nil || $0.forkConversationId?.isEmpty == true {
                        $0.forkConversationId = cid
                    }
                }
            },
            onProgress: { [store] msg in store.appendProgress(jobId: currentJobId, message: msg) },
            shouldCancel: { [store] in store.get(jobId: currentJobId)?.state == .canceled },
            onProcessSpawned: { [store] pid in
                _ = try? store.update(jobId: currentJobId) { $0.childPid = pid }
            }
        )
    }

    func runReviewPhase(job: inout ForkJobRecord, round: Int) throws -> ParsedReviewReport {
        _ = try store.update(jobId: job.jobId) { $0.state = .reviewing }
        store.appendProgress(jobId: job.jobId, message: "第 \(round)/\(job.maxRounds) 轮：启动 code-reviewer 自动二次复审…")

        let commit = try WorktreeManager.commitChangesIfNeeded(
            in: job.worktreePath,
            baselineCommit: job.baselineCommit,
            jobId: job.jobId
        )
        let diffText = (try? WorktreeManager.exportPatch(in: job.worktreePath, baselineCommit: job.baselineCommit)) ?? ""
        let filesSnap = SpawnTemplate.buildChangedFilesSnapshot(worktreePath: job.worktreePath, changedFiles: commit.changedFiles)
        let reviewPrompt = SpawnTemplate.buildReReviewPrompt(job: job, diffText: diffText, changedFilesSnapshot: filesSnap)

        let env = Shell.headlessNoBrowserEnvironment(overrides: [
            "AGY_CODE_REVIEW_NO_MCP": "1",
            "AGY_SESSION_MESH_ROLE": "fork"
        ])
        let currentJobId = job.jobId
        defer { _ = try? store.update(jobId: currentJobId) { $0.childPid = nil } }

        func invokeReviewer(modelArgs: [String], timeoutSec: TimeInterval, idleSec: TimeInterval) -> AgyExecutionResult {
            var callArgs = ["--agent", "code-reviewer"]
            callArgs.append(contentsOf: modelArgs)
            callArgs.append(contentsOf: ["--sandbox", "--disable-slash-commands", "--output-format", "stream-json", "--print=\(reviewPrompt)"])
            return AgyStreamParser.runStreaming(
                executable: agyExecutable,
                arguments: callArgs,
                in: job.worktreePath,
                environment: env,
                timeout: timeoutSec,
                idleTimeout: idleSec,
                shouldCancel: { [store] in store.get(jobId: currentJobId)?.state == .canceled },
                onProcessSpawned: { [store] pid in _ = try? store.update(jobId: currentJobId) { $0.childPid = pid } }
            )
        }

        let primaryModelArgs = cliModelArguments(for: job.model, forReview: true)
        var res = invokeReviewer(modelArgs: primaryModelArgs, timeoutSec: 2400, idleSec: 480)
        if res.exitCode != 0 && !primaryModelArgs.isEmpty && !isCanceled(currentJobId) {
            store.appendProgress(jobId: currentJobId, message: "主选复审模型超时或异常（exit=\(res.exitCode)），自动切换默认快速模型重试复审…")
            res = invokeReviewer(modelArgs: [], timeoutSec: 900, idleSec: 300)
        }

        let report: ParsedReviewReport
        if res.exitCode == 0, let parsed = AgyStreamParser.extractReviewReport(from: res.responseText) {
            report = parsed
        } else if commit.hasChanges {
            let reason = (res.exitCode != 0)
                ? "二次复审子进程退出码 \(res.exitCode)（\(Redaction.truncate(res.rawTail, to: 120))），已完整保留隔离分支修改待主会话确认。"
                : "二次复审未返回标准 JSON，已完整保留隔离分支修改待主会话确认。"
            report = ParsedReviewReport(verdict: "REQUEST_CHANGES", summary: reason, findings: [])
        } else {
            guard res.exitCode == 0 else {
                throw WorktreeError.gitFailed("二次复审异常退出（exit=\(res.exitCode)）：\(Redaction.truncate(res.rawTail, to: 180))")
            }
            throw WorktreeError.gitFailed("二次复审未返回包含合法 verdict 的审查 JSON")
        }

        let roundRecord = ForkReviewRound(
            round: round,
            verdict: report.verdict,
            blockingCount: report.blockingFindings.count,
            totalFindings: report.findings.count,
            summary: Redaction.sanitizeMultiline(report.summary, maxLength: 600),
            blockingItems: report.blockingFindings
        )
        if let updated = try store.update(jobId: job.jobId, mutate: {
            $0.diffStat = commit.diffStat
            $0.changedFiles = commit.changedFiles
            $0.verdict = report.verdict
            $0.reviewSummary = roundRecord.summary
            $0.rounds.append(roundRecord)
        }) {
            job = updated
        }
        return report
    }

    static func validateFindingsBelongToWorkspace(
        _ items: [ReviewFindingItem],
        workspacePath: String,
        projectRoot: String
    ) throws {
        let fm = FileManager.default
        let wsURL = URL(fileURLWithPath: workspacePath).standardizedFileURL.resolvingSymlinksInPath()
        let rootURL = URL(fileURLWithPath: projectRoot).standardizedFileURL.resolvingSymlinksInPath()
        let wsPath = wsURL.path
        let rootPath = rootURL.path
        let wsName = wsURL.lastPathComponent

        var checkedFiles: [String] = []
        var matchedCount = 0

        for item in items {
            var cleaned = item.file.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty || cleaned == "-" { continue }
            if let colonIdx = cleaned.lastIndex(of: ":"), colonIdx > cleaned.startIndex {
                let suffix = String(cleaned[cleaned.index(after: colonIdx)...])
                if !suffix.isEmpty && suffix.allSatisfy({ $0.isNumber || $0 == "-" }) {
                    cleaned = String(cleaned[..<colonIdx])
                }
            }
            while cleaned.hasPrefix("./") {
                cleaned = String(cleaned.dropFirst(2))
            }
            if cleaned.isEmpty { continue }
            checkedFiles.append(cleaned)

            if cleaned.hasPrefix("/") {
                let resolved = URL(fileURLWithPath: cleaned).standardizedFileURL.resolvingSymlinksInPath().path
                let insideWS = resolved == wsPath || resolved.hasPrefix(wsPath + "/")
                let insideRoot = resolved == rootPath || resolved.hasPrefix(rootPath + "/")
                if (insideWS || insideRoot), fm.fileExists(atPath: resolved) {
                    matchedCount += 1
                }
                continue
            }

            let directWS = wsURL.appendingPathComponent(cleaned).standardizedFileURL.path
            let directRoot = rootURL.appendingPathComponent(cleaned).standardizedFileURL.path
            if fm.fileExists(atPath: directWS) || fm.fileExists(atPath: directRoot) {
                matchedCount += 1
                continue
            }
            if !wsName.isEmpty && cleaned.hasPrefix(wsName + "/") {
                let stripped = String(cleaned.dropFirst(wsName.count + 1))
                let strippedPath = wsURL.appendingPathComponent(stripped).standardizedFileURL.path
                if fm.fileExists(atPath: strippedPath) {
                    matchedCount += 1
                }
            }
        }

        if !checkedFiles.isEmpty && matchedCount == 0 {
            throw WorktreeError.gitFailed(
                "审查问题文件（如 \(checkedFiles[0])）均不存在于目标工作区 \(wsName)，疑似切换工作区后未重新审查，已阻断跨仓库创建 Fork。"
            )
        }
    }
}
