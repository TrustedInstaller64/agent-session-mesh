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
        let hasFail = Self.matchesBuiltInVerifierFailure(in: evidence, upper: upper)
        let hasPass = Self.matchesBuiltInVerifierPass(in: upper)

        let report: ParsedReviewReport
        if hasFail || !hasPass {
            let reason = hasFail
                ? "内置 \(job.effectiveClusterMode.rawValue) claude-verifier 验收检出失败或部分未达门禁（FAIL/PARTIAL），保留隔离分支待继续修复或人工核查。"
                : "内置 \(job.effectiveClusterMode.rawValue) 未输出明确 VERDICT: PASS 验收结论（严格 Fail-Closed 拒绝放行），保留隔离分支待补齐验收。"
            let whyDetail = job.fixSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "验收输出为空或缺失 VERDICT: PASS 标记"
                : Redaction.truncateTail(job.fixSummary, to: 220)
            report = ParsedReviewReport(
                verdict: "REQUEST_CHANGES",
                summary: reason,
                findings: [
                    ReviewFindingItem(
                        id: "V1",
                        severity: "major",
                        category: "correctness",
                        title: hasFail ? "内置 claude-verifier 验收失败" : "缺失明确 VERDICT: PASS 验收结论",
                        file: commit.changedFiles.first ?? "",
                        line: "-",
                        why: whyDetail,
                        fix: "请解决内置 claude-verifier 报告的全部失败项，并在最终回复末尾明确输出 VERDICT: PASS。"
                    )
                ]
            )
        } else {
            let summaryText = "已复用 \(job.effectiveClusterMode.rawValue) 内置 claude-verifier 终局验收结论（VERDICT: PASS），免跑外部重复 code-reviewer。"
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
        args = Self.mergingCLISettingsArguments(args, extraSettings: Self.headlessForkSettings)
        args.append(contentsOf: [
            "--mode", "accept-edits",
            "--dangerously-skip-permissions",
            "--disable-slash-commands",
            "--output-format", "stream-json",
            "--print=\(prompt)"
        ])
        let env = Shell.headlessNoBrowserEnvironment(overrides: [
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
            "AGY_SESSION_MESH_ROLE": "fork",
            "AGY_SESSION_MESH_JOB_ID": job.jobId
        ])
        let currentJobId = job.jobId
        defer { _ = try? store.update(jobId: currentJobId) { $0.childPid = nil } }

        func invokeReviewer(modelArgs: [String], timeoutSec: TimeInterval, idleSec: TimeInterval) -> AgyExecutionResult {
            var callArgs = ["--agent", "code-reviewer"]
            callArgs.append(contentsOf: modelArgs)
            callArgs = Self.mergingCLISettingsArguments(callArgs, extraSettings: Self.headlessNoMCPSettings)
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

    private static func matchesBuiltInVerifierFailure(in evidence: String, upper: String) -> Bool {
        if evidence.contains("Ultracode 实施阶段阻断") { return true }
        let plainTokens = [
            "VERDICT: FAIL", "VERDICT=FAIL", "FINAL VERDICT: FAIL", "FINAL_VERDICT: FAIL",
            "VERDICT: PARTIAL", "VERDICT=PARTIAL", "FINAL VERDICT: PARTIAL", "FINAL_VERDICT: PARTIAL",
            "VERDICT: REQUEST_CHANGES", "VERDICT=REQUEST_CHANGES"
        ]
        if plainTokens.contains(where: { upper.contains($0) }) { return true }
        guard let regex = try? NSRegularExpression(
            pattern: "\"(?:FINAL_)?VERDICT\"\\s*:\\s*\"(?:FAIL|FAILED|PARTIAL|REQUEST_CHANGES|REJECT|BLOCKED)\""
        ) else {
            return false
        }
        let range = NSRange(upper.startIndex..<upper.endIndex, in: upper)
        return regex.firstMatch(in: upper, range: range) != nil
    }

    private static func matchesBuiltInVerifierPass(in upper: String) -> Bool {
        let plainTokens = [
            "VERDICT: PASS", "VERDICT=PASS", "FINAL VERDICT: PASS", "FINAL_VERDICT: PASS"
        ]
        if plainTokens.contains(where: { upper.contains($0) }) { return true }
        guard let regex = try? NSRegularExpression(pattern: "\"(?:FINAL_)?VERDICT\"\\s*:\\s*\"PASS\"") else {
            return false
        }
        let range = NSRange(upper.startIndex..<upper.endIndex, in: upper)
        return regex.firstMatch(in: upper, range: range) != nil
    }
}
