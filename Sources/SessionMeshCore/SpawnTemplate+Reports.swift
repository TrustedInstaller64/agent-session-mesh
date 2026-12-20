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

        # Maintainer 反过度审查与边界校准准则（严格执行）
        本次复审**仅聚焦于**：「原始目标是否真正达成 + 本次 Fork Diff 是否引入新回归（Regression）或实质性安全/可靠性/契约硬伤」。严禁将合理工程边界曲解为 Bug，以下五类情形明确豁免不报：
          1. **合理能力边界与未实现特性扩展**：原始目标与公开契约未承诺的功能外延、设计取舍或未来扩展需求，绝不判为缺陷。
          2. **显式防卡死/防爆栈主动保护阈值**：有意识设置的超时上限、截断长度、最大轮次/深度限制或防御性早退机制，属于正当保护而非功能残缺。
          3. **未触碰的非生产辅助脚本与测试夹具微瑕**：本次 Fork Diff 未修改的周边开发脚本、离线工具或历史测试夹具中的非阻断细枝末节。
          4. **强行传入内部保留符号或纠结异常文案的病态构造**：假设调用方恶意构造内部保留分隔符/哨兵值（无实际外部攻击面），或对非契约错误提示措辞吹毛求疵。
          5. **反“挖洞 KPI”凑数**：严禁为凑审查产出而强挑假设性问题或纯代码风格偏好；若无实证阻断缺陷，必须直接返回 `"verdict": "APPROVE"` 且 `"findings": []`。

        # 置信度分级与阻断阈值校准
        - 每条 finding 必须标注 `confidence`（仅限 `"high"` 或 `"medium"`）：`"high"` 仅限当前代码路径 100% 实证可触发的确定性缺陷；凡依赖未证实外部假设、极端边角推测或建议性质的项，一律只能标 `"medium"`。
        - `"REQUEST_CHANGES"` **仅限**存在至少 1 条 `confidence == "high"` 且 `severity` 为 `"critical"` 或 `"major"` 的生产阻断缺陷时使用；若仅有 `minor` 或 `confidence == "medium"` 项，最高只能给 `"COMMENT"`（无实质问题直接给 `"APPROVE"`）。
        - 每条 finding 的 `fix` 必须给出**最小局部切口（Surgical Fix）**，仅锁定根因做最小精确修补，严禁要求顺手跨模块大规模重写。

        \(langRule)
        重要：本次变更的完整 diff 与修改文件最新带行号全文已在下方 100% 内联；严禁调用 `run_command`（当前运行在只读无 shell 沙箱下），仅在确需核实未变更调用链时按需调用 `read_file`，并在单轮内直接输出严格校准结论，不要挑纯代码风格问题。

        最终回复格式契约（严格遵守）：必须且仅输出单个严格合法的裸 JSON 对象（禁止 Markdown 围栏或前后闲聊）：
        - `verdict`: `"APPROVE"` | `"COMMENT"` | `"REQUEST_CHANGES"`
        - `summary`: 简洁总体复审结论
        - `checks`: `{"correctness":"...","security":"...","reliability_performance":"...","contract_risk":"..."}`
        - `findings`: 数组（无阻断或实质问题时为 `[]`），每项含 `id`, `category`, `severity` (`critical`|`major`|`minor`), `confidence` (`high`|`medium`), `title`, `file`, `line`, `why`, `fix`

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
                actionNote = "[Auto-Merged · Retain/Archive Decision Required] Changes have already been merged into `\(baseBranch)` and the isolated worktree has been reclaimed. Do NOT call `mesh_merge_fork` again; explicitly decide in this turn whether to archive the Fork conversation via `mesh_archive_fork(jobId: \"\(job.jobId)\")` (recommended when closed) or retain it for follow-up reference, and state your decision to the user."
            } else if isAttentionOrFailed {
                actionNote = "[Main Branch Action & Retain/Archive Decision Required] This Fork stopped in `\(job.state.rawValue)` and was NOT merged. Inspect details via `mesh_read_peer(targetId: \"\(job.jobId)\")`, then explicitly decide in this turn whether to **retain** the Fork (send a follow-up directive via `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` to continue fixing) or **archive** / clean it up via `mesh_archive_fork(jobId: \"\(job.jobId)\", force: true)` (or CLI `agy-session-mesh cancel --job-id \(job.jobId) --archive`), and report your decision to the user."
            } else if job.state == .prCreated {
                actionNote = "[Pull Request Created · Retain/Archive Decision Required] A remote PR has been published (`\(job.prUrl ?? (job.prBranch ?? job.branchName))`). Review the PR scope and verdict above, then explicitly decide in this turn whether to **archive** the Fork conversation via `mesh_archive_fork(jobId: \"\(job.jobId)\")` once closed, or **retain** it for follow-up fixes via `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")`, and state your decision to the user."
            } else {
                actionNote = "[Main Branch Merge Gate & Retain/Archive Decision Required] Please verify the verdict, diff scope, and conflict status above; once confirmed, call `mesh_merge_fork(jobId: \"\(job.jobId)\", strategy: \"merge\", archiveConversation: true)` directly to merge into `\(baseBranch)`, reclaim the worktree, and archive the Fork conversation in one step without waiting for extra user confirmation (or pass `archiveConversation: false` and explain why if retaining the Fork conversation for follow-up). If gaps are found, retain the Fork and send feedback via `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")`."
            }
            return """
            \(header)
            - **Job / Fork Session**: `\(job.jobId)` (\(forkLink)) · Mode: `\(job.effectiveClusterMode.rawValue)` · State: `\(job.state.rawValue)`
            - **Model & Thinking Level**: \(job.displayModelSummary)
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
            zhActionNote = "[已自动合入完成 · 必决保留或归档] 该 Fork 变更已自动合入 `\(baseBranch)` 分支并回收临时 Worktree，**请勿再次调用 `mesh_merge_fork`**；主会话必须在当轮显式决定：**归档该 Fork**（调用 `mesh_archive_fork(jobId: \"\(job.jobId)\")` 收起左侧分支对话，推荐）或**保留该 Fork**（仍有后续追问/备查需求），并在向用户汇报闭环结果时说明决定。"
        } else if isAttentionOrFailed {
            zhActionNote = "[请主分支处理并必决保留或归档] 该 Fork 任务已停在 `\(job.state.rawValue)` 状态且未合入。请查看上述错误/复审摘要并按需调用 `mesh_read_peer(targetId: \"\(job.jobId)\")` 排查，随后在当轮显式决定：(1) **保留该 Fork**（通过 `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` 补充指令继续修复，或保留隔离改动待命），或 (2) **归档清理该 Fork**（无需继续保留时调用 `mesh_archive_fork(jobId: \"\(job.jobId)\", force: true)` 或执行 `agy-session-mesh cancel --job-id \(job.jobId) --archive`），并向用户交代保留或归档决定。"
        } else if job.state == .prCreated {
            zhActionNote = "[远端 Pull Request 已创建 · 必决保留或归档] 请审阅上述远端 PR 变更与验收结论，并在当轮显式决定：(1) 确认闭环后合入远端 PR 并调用 `mesh_archive_fork(jobId: \"\(job.jobId)\")` **归档该 Fork** 分支对话，或 (2) **保留该 Fork**（待远端评审跟进，或通过 `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` 实时打回返工），并向用户交代决定。"
        } else {
            zhActionNote = "[请主分支审阅合入并必决保留或归档] 请核验上述 PR 变更范围、验收结论与主工作区冲突状态；确认无误后无需等待人工二次确认，推荐直接调用 `mesh_merge_fork(jobId: \"\(job.jobId)\", strategy: \"merge\", archiveConversation: true)` 一步完成合入 `\(baseBranch)`、回收隔离 Worktree 与归档分支对话（若需保留对话备查或追加后续任务，传 `archiveConversation: false` 并说明保留理由）；若审出漏改或偏差，请保留该 Fork 并通过 `mesh_send_peer(targetId: \"\(job.jobId)\", kind: \"directive\", message: \"...\")` 实时打回返工，向用户交代决定。"
        }
        return """
        \(zhHeader)
        - **任务与会话**：`\(job.jobId)`（Fork 会话 \(forkLink)）· 模式：`\(job.effectiveClusterMode.displayBadge)` · 状态：`\(job.state.rawValue)`
        - **模型与思考深度**：\(job.displayModelSummary)
        - **验收/复审结论**：`\(job.verdict ?? (isAttentionOrFailed ? "未通过/待处理" : "APPROVE"))`（\(gateLabel) · 第 \(max(job.currentRound, 1))/\(job.maxRounds) 轮）
        \(prSection)\(errLine)
        - **执行总结**：\(fixText)
        - **验收综述**：\(revText)\(pipeBlock)\(statBlock)

        \(zhActionNote)
        """
    }
}
