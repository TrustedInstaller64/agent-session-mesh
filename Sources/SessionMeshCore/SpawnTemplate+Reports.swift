import Foundation

extension SpawnTemplate {
    public static func buildReReviewPrompt(
        job: ForkJobRecord,
        diffText: String,
        changedFilesSnapshot: String
    ) -> String {
        let langRule = job.language.lowercased() == "en"
            ? "All natural-language fields MUST be in concise English."
            : "除文件路径与代码标识符外，所有自然语言字段必须使用简体中文。"

        let cappedDiff = Redaction.truncate(Redaction.redactSecrets(diffText), to: 42_000)
        let cappedFiles = Redaction.truncate(Redaction.redactSecrets(changedFilesSnapshot), to: 90_000)

        return """
        Review the Fork changes in this isolated worktree against the original goal/findings and maintainer merge standards:
          1. Correctness — verify every requested issue/requirement is genuinely satisfied without regressions, races, or broken invariants.
          2. Security — check injection, path traversal, secret leaks, unsafe defaults.
          3. Reliability & performance — check blocking calls, error swallowing, resource leaks.
          4. Contract risk — check API / schema compatibility.

        \(langRule)
        重要：本次变更的完整 diff 与修改文件最新带行号全文已在下方 100% 内联；严禁调用 `run_command`（当前运行在只读无 shell 沙箱下），仅在确需核实未变更调用链时按需调用 `read_file`，并在单轮内直接输出严格校准结论，不要挑纯代码风格问题。

        最终回复格式契约（严格遵守）：必须且仅输出单个严格合法的裸 JSON 对象（禁止 Markdown 围栏或前后闲聊）：
        - `verdict`: `"APPROVE"` | `"COMMENT"` | `"REQUEST_CHANGES"`
        - `summary`: 简洁总体复审结论
        - `checks`: `{"correctness":"...","security":"...","reliability_performance":"...","contract_risk":"..."}`
        - `findings`: 数组，每项含 `id`, `category`, `severity` (`critical`|`major`|`minor`), `title`, `file`, `line`, `why`, `fix`

        # 原始任务目标（\(job.effectiveTaskKind.displayTitle)）
        \(job.goal)

        # 本次 Fork 变更 Diff（相对基准 \(job.baselineCommit)）
        \(cappedDiff.isEmpty ? "（无代码变更）" : cappedDiff)

        # 修改文件最新全文（带精确行号）
        \(cappedFiles.isEmpty ? "（无修改文件）" : cappedFiles)
        """
    }

    public static func buildChangedFilesSnapshot(
        worktreePath: String,
        changedFiles: [String]
    ) -> String {
        let fm = FileManager.default
        let resolvedRoot = URL(fileURLWithPath: worktreePath).resolvingSymlinksInPath().path
        var chunks: [String] = []
        for rel in changedFiles.prefix(20) {
            let fileURL = URL(fileURLWithPath: worktreePath).appendingPathComponent(rel)
            guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular else {
                continue
            }
            let resolvedFile = fileURL.resolvingSymlinksInPath().path
            guard resolvedFile.hasPrefix(resolvedRoot + "/") else { continue }
            guard let rawText = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
            let safeText = Redaction.redactSecrets(rawText)
            let numbered = safeText
                .split(separator: "\n", omittingEmptySubsequences: false)
                .prefix(650)
                .enumerated()
                .map { "\($0.offset + 1): \($0.element)" }
                .joined(separator: "\n")
            chunks.append("### FILE: \(rel)\n\(numbered)")
        }
        return chunks.joined(separator: "\n\n")
    }

    public static func buildParentReportMarkdown(
        job: ForkJobRecord,
        pipeMessages: [DirectPipeMessage] = []
    ) -> String {
        let isEn = job.language.lowercased() == "en"
        let baseBranch = job.baseBranch ?? "main"
        let isAttentionOrFailed = (job.state == .needsAttention || job.state == .failed || job.state == .canceled)
        let isMerged = (job.state == .merged)

        let prSection: String
        if isMerged {
            prSection = isEn
                ? "- **Merge Status**: Automatically merged into `\(baseBranch)` and temporary worktree reclaimed (branch: `\(job.branchName)`)"
                : "- **合入状态**：已自动合入 `\(baseBranch)` 并回收临时 Worktree（原分支：`\(job.branchName)`）"
        } else if let prUrl = job.prUrl, !prUrl.isEmpty {
            prSection = isEn
                ? "- **Pull Request**: \(prUrl) (`\(job.prBranch ?? job.branchName)` -> `\(baseBranch)`)"
                : "- **Pull Request（已提交远端）**：\(prUrl)（`\(job.prBranch ?? job.branchName)` -> `\(baseBranch)`）"
        } else if isAttentionOrFailed {
            let wtLabel = job.worktreePath.isEmpty ? "-" : job.worktreePath
            prSection = isEn
                ? "- **Isolated Branch Status**: `\(job.branchName)` (No pending PR; isolated worktree: `\(wtLabel)`)"
                : "- **隔离分支状态**：`\(job.branchName)`（未生成待合入 PR，改动保留于隔离 Worktree：`\(wtLabel)`）"
        } else if job.state == .prCreated {
            let prBr = job.prBranch ?? job.branchName
            prSection = isEn
                ? "- **Remote Pull Request Branch**: `\(prBr)` -> `\(baseBranch)`"
                : "- **已推送 Pull Request 分支**：`\(prBr)` -> `\(baseBranch)`"
        } else {
            let prBr = job.prBranch ?? job.branchName
            let patchNote = (job.patchPath?.isEmpty == false) ? "（补丁：`\(job.patchPath!)`）" : ""
            prSection = isEn
                ? "- **Local Pull Request Branch**: `\(prBr)` -> `\(baseBranch)` \(patchNote)"
                : "- **待合入 Pull Request 分支**：`\(prBr)` -> `\(baseBranch)`\(patchNote)"
        }

        let forkLink: String = {
            if let fcid = job.forkConversationId, !fcid.isEmpty {
                return "[`\(fcid.prefix(8))`](conversation://\(fcid))"
            }
            return "`\(job.jobId)`"
        }()
        let fixText = job.fixSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (isEn ? "(Completed in isolated worktree)" : "（已在隔离 Worktree 完成执行）")
            : job.fixSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let gateLabel = job.shouldSkipExternalReview ? "内置 claude-verifier 强验收" : "外部 code-reviewer 复审"
        let revText = job.reviewSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (isEn ? (isAttentionOrFailed ? "Pending verification." : "Approved.") : (isAttentionOrFailed ? "尚未通过验收。" : "已通过\(gateLabel)。"))
            : job.reviewSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let statBlock = job.diffStat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ""
            : "\n```text\n\(job.diffStat)\n```"

        let pipeBlock: String = {
            guard !pipeMessages.isEmpty else { return "" }
            let items = pipeMessages.suffix(4).map { m in
                "- [\(m.fromRole)·\(m.kind.rawValue)] \(Redaction.clean(m.content, maxLength: 100))"
            }.joined(separator: "\n")
            return isEn ? "\n- **Direct Pipe Exchanges**:\n\(items)" : "\n- **中途实时管道协作摘要**：\n\(items)"
        }()

        let errLine: String = {
            guard let err = job.error?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty else { return "" }
            return isEn ? "\n- **Error / Blocker**: \(err)" : "\n- **阻塞/错误信息**：\(err)"
        }()

        if isEn {
            let header = isMerged
                ? "[✅ Fork Execution & Auto-Merge Completed Report]"
                : (isAttentionOrFailed ? "[⚠️ Fork Execution Attention / Failure Report]" : "[🌿 Fork Execution & Pull Request Report]")
            let actionNote: String
            if isMerged {
                actionNote = "[Auto-Merged] Changes have already been merged into `\(baseBranch)` and the isolated worktree has been reclaimed. Do NOT call `mesh_merge_fork` again; report completion directly to the user."
            } else if isAttentionOrFailed {
                actionNote = "[Main Branch Action Required] This Fork stopped in `\(job.state.rawValue)` and was NOT merged. Inspect details via `mesh_read_peer(targetId: \"\(job.jobId)\")`, send a follow-up directive via `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` to continue fixing, or escalate to the user."
            } else if job.state == .prCreated {
                actionNote = "[Pull Request Created] A remote PR has been published (`\(job.prUrl ?? (job.prBranch ?? job.branchName))`). Review the PR scope and verdict above; merge the remote PR or send feedback via `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")`."
            } else {
                actionNote = "[Main Branch Merge Gate] Please verify the verdict, diff scope, and conflict status above; once confirmed, call `mesh_merge_fork(jobId: \"\(job.jobId)\", strategy: \"merge\")` directly to merge into `\(baseBranch)` and reclaim the worktree without waiting for extra user confirmation. If gaps are found, send feedback via `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")`."
            }
            return """
            \(header)
            - **Job / Fork Session**: `\(job.jobId)` (\(forkLink)) · Mode: `\(job.effectiveClusterMode.rawValue)` · State: `\(job.state.rawValue)`
            - **Verification Verdict**: `\(job.verdict ?? (isAttentionOrFailed ? "PENDING" : "APPROVE"))` (Round \(max(job.currentRound, 1))/\(job.maxRounds))
            \(prSection)\(errLine)
            - **Execution Summary**: \(fixText)
            - **Verification Summary**: \(revText)\(pipeBlock)\(statBlock)

            \(actionNote)
            """
        }

        let zhHeader = isMerged
            ? "【✅ Fork 分支修复与自动合入完成报告】"
            : (isAttentionOrFailed ? "【⚠️ Fork 分支阻塞 / 待处理结果报告】" : "【🌿 Fork 分支修复与 Pull Request 结果报告】")
        let zhActionNote: String
        if isMerged {
            zhActionNote = "[已自动合入完成] 该 Fork 变更已自动合入 `\(baseBranch)` 分支并回收临时 Worktree，**请勿再次调用 `mesh_merge_fork`**；可直接向用户汇报闭环结果（如需收起左侧分支对话可调用 `mesh_archive_fork(jobId: \"\(job.jobId)\")`）。"
        } else if isAttentionOrFailed {
            zhActionNote = "[请主分支处理] 该 Fork 任务已停在 `\(job.state.rawValue)` 状态且未合入。请查看上述错误/复审摘要，按需调用 `mesh_read_peer(targetId: \"\(job.jobId)\")` 排查，并通过 `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` 补充指令继续修复，或向用户汇报处理。"
        } else if job.state == .prCreated {
            zhActionNote = "[远端 Pull Request 已创建] 请审阅上述远端 PR 变更与验收结论；确认无误后可合入远端 PR（或调用 `mesh_archive_fork(jobId: \"\(job.jobId)\")` 归档分支对话），若发现偏差可通过 `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` 实时打回返工。"
        } else {
            zhActionNote = "[请主分支审阅核验上述 PR 变更范围、验收结论与主工作区冲突状态；确认无误后无需等待人工二次确认，请直接调用 `mesh_merge_fork(jobId: \"\(job.jobId)\", strategy: \"merge\")` 合入 `\(baseBranch)` 分支并回收隔离 Worktree；若审出漏改或偏差，请通过 `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` 实时打回返工]"
        }
        return """
        \(zhHeader)
        - **任务与会话**：`\(job.jobId)`（Fork 会话 \(forkLink)）· 模式：`\(job.effectiveClusterMode.displayBadge)` · 状态：`\(job.state.rawValue)`
        - **验收/复审结论**：`\(job.verdict ?? (isAttentionOrFailed ? "未通过/待处理" : "APPROVE"))`（\(gateLabel) · 第 \(max(job.currentRound, 1))/\(job.maxRounds) 轮）
        \(prSection)\(errLine)
        - **执行总结**：\(fixText)
        - **验收综述**：\(revText)\(pipeBlock)\(statBlock)

        \(zhActionNote)
        """
    }
}
