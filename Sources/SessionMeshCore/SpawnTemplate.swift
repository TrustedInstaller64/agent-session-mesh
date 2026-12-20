import Foundation

public enum SpawnTemplate {
    public static func buildForkFixPrompt(
        job: ForkJobRecord,
        parentDigest: String?
    ) -> String {
        let contextSection = (parentDigest?.isEmpty == false)
            ? parentDigest!
            : "（无主会话历史摘要，直接依据当前隔离 Worktree 现状与任务说明执行。）"
        let noteSection = job.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "无额外备注"
            : job.note.trimmingCharacters(in: .whitespacesAndNewlines)

        let taskDetailSection = buildTaskDetailSection(job: job)
        let clusterSection = buildClusterContractSection(job: job)
        let reviewRule: String
        if job.shouldSkipExternalReview {
            reviewRule = "- **内置强验收模式（\(job.effectiveClusterMode.rawValue)）**：请确保内置 `claude-verifier` 完成对抗性验收并输出明确 `VERDICT: PASS`（本模式将直接复用内置验收结论，免跑外部重复 `code-reviewer`）；切勿额外拉起 `code-reviewer`。"
        } else {
            reviewRule = "- **外部统一复审门禁**：切勿在本会话内自行调用 `invoke_subagent(TypeName: \"code-reviewer\")`；本会话完成验证并停机后，外部 `agy-session-mesh` 编排器将自动运行统一的 `code-reviewer` 复审、准备 Pull Request 并通过内部管道唤醒主分支终审合入。"
        }

        return """
        # 目标（\(job.effectiveTaskKind.displayTitle) · 模式：\(job.effectiveClusterMode.displayBadge) · 模型与思考深度：\(job.displayModelSummary)）
        - **执行模型与思考深度**：\(job.displayModelSummary)

        \(job.goal)

        # 背景（继承自主会话）
        \(contextSection)

        \(taskDetailSection)

        # 用户补充备注
        \(noteSection)

        \(clusterSection)

        # 双向实时直达管道（主分支 ↔ Fork）
        - **主动请示 / 接口对齐**：如遇到架构/需求硬阻塞或需向主分支核实约束，直接调用 `mesh_send_peer(targetId: "parent", jobId: "\(job.jobId)", kind: "question", waitReplySeconds: 120, message: "你的具体问题")`——系统会立即穿透唤醒主分支并在当前步同步返回主分支答复；非阻塞进度告知可传 `mesh_send_peer(targetId: "parent", jobId: "\(job.jobId)", kind: "sync", waitReplySeconds: 0, message: "...")`。
        - **实时接收主分支指令**：执行途中若上下文出现 `[⚡ MESH-DIRECT-PIPE ...]`，说明主分支发来了实时纠偏或答复，请立即按此调整当前工作。
        - **严禁越权**：禁止调用 `mesh_fork_fix`、`mesh_merge_fork` 或 `mesh_archive_fork`；禁止伪造其他任务的 `jobId` 或向非主分支的第三方会话发送消息。

        # 隔离边界与工程约束（硬红线）
        - **隔离工作树绝对路径**：`\(job.worktreePath)`（分支：`\(job.branchName)`）
        - **禁止触碰的主工作区绝对路径**：`\(job.workspacePath)`
        - 所有 `read_file`、`edit_file`、`write_file`、`mcp_agy-fast_fast_*`（显式传 `cwd: "\(job.worktreePath)"`）及 `run_command`（先 `cd "\(job.worktreePath)"`）以及任何派生集群子工兵，**必须 100% 指向 `\(job.worktreePath)`**（`PreToolUse` 级联写保护会拦截一切写主工作区行为）。
        - **最小切口修复纪律（Surgical Fix）**：仅针对原始目标与实证缺陷做最小局部精确改动（Surgical Fix），保持无关逻辑与既有公开契约稳定，严禁顺手跨模块大规模重写或过度防御改造以免引入次生回归。
        - 修改完成后必须在 `\(job.worktreePath)` 内运行编译或测试进行真实验证。
        \(reviewRule)

        # 唯一允许写入的工作目录（隔离 Git Worktree）
        \(job.worktreePath)

        # 验收与回报格式（固定必达流程）
        1. **主动向主会话回复（固定 SOP · 严禁省略）**：每轮开发/排查与验证完成、输出最终总结结束当前回合之前，**必须**调用 `mesh_send_peer(targetId: "parent", jobId: "\(job.jobId)", kind: "sync", delivery: "direct", message: "<本轮完成结果精炼摘要>")` 主动向主会话回复（严禁只输出本地文字总结而不主动回报主会话）。
        2. **总结规范**：请以简洁的简体中文总结（350 字以内）：完成的条目/需求、修改的文件路径、实际执行的验证命令与通过结果（若使用内置 `claude-verifier`，明确写出 `VERDICT: PASS`）。
        """
    }

    private static func buildTaskDetailSection(job: ForkJobRecord) -> String {
        var blocks: [String] = []
        if !job.findings.isEmpty {
            let list = job.findings.enumerated().map { idx, item in
                """
                \(idx + 1). [\(item.severity.uppercased())] [\(item.category)] \(item.id) · \(item.title)
                   - 位置: \(item.file):\(item.line)
                   - 原因: \(item.why)
                   - 建议: \(item.fix)
                """
            }.joined(separator: "\n")
            blocks.append("# 待修复代码审查问题（共 \(job.findings.count) 项）\n\(list)")
        }
        let criteria = job.effectiveAcceptanceCriteria.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !criteria.isEmpty {
            let cList = criteria.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            blocks.append("# 验收标准\n\(cList)")
        }
        if blocks.isEmpty {
            return "# 任务清单\n请围绕上述目标在隔离 Worktree 内完成分析、实现与全量验证。"
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func buildClusterContractSection(job: ForkJobRecord) -> String {
        let wt = job.worktreePath
        let ws = job.workspacePath
        switch job.effectiveClusterMode {
        case .single:
            return """
            # 执行模式：单兵直改（single）
            在隔离 Worktree `\(wt)` 内直接完成代码修改与验证，保持改动精准克制。
            """
        case .team:
            return """
            # 执行模式：👥 Team 依赖图协作集群（team）
            1. 先调用 `read_file` 读取 `~/.gemini/config/skills/team/SKILL.md` 并按其流程通过 `team_ctl.py` 建队分工。
            2. **强制隔离注入**：发给所有 `claude-worker` / `claude-explore` 的任务简报必须明确锁定绝对工作目录 `\(wt)`，严禁编辑主工作区 `\(ws)`。
            """
        case .swarm:
            return """
            # 执行模式：🌐 原生 Swarm 蜂群（swarm）
            1. 先调用 `read_file` 读取 `~/.gemini/config/skills/native-swarm-bridge/SKILL.md` 解锁原生 `swarm` 工具。
            2. **强制隔离注入**：所有工兵修改与最终分支合流目标必须全部落入隔离 Worktree `\(wt)`（严禁合回主仓库 `\(ws)`）。
            """
        case .swarmTeam:
            return """
            # 执行模式：🐝 Swarm-Team 混合双轨蜂群（swarm-team）
            1. 先调用 `read_file` 读取 `~/.gemini/config/skills/swarm-team/SKILL.md` 并执行双轨协商闭环。
            2. DAG 任务板建在当前会话 Artifact 目录，所有工兵改动必须锁定在隔离 Worktree `\(wt)` 内（严禁触碰 `\(ws)`）。
            3. 终局必须运行 `claude-verifier` 对抗实测直至输出 `VERDICT: PASS`，并在最终回执中写明 `VERDICT: PASS` 与验证证据。
            """
        case .ultracode:
            return """
            # 执行模式：⚡ Ultracode 五阶段重炮工程闭环（ultracode）
            1. 先调用 `read_file` 读取 `~/.gemini/config/skills/ultracode/SKILL.md`（若当前处于只读 Plan Mode，请直接 `exit_plan_mode` 交由执行轮第一步启动）。
            2. 调用 `run_workflow` 运行 `~/.gemini/config/skills/ultracode/scripts/ultracode.py`（展开 `~` 为绝对路径）时，**必须显式传入**：
               - `Cwd`: `"\(wt)"`
               - `Args`: `{"task": "<完整目标与约束，注明所有修改与测试限定在 \(wt)>", "conversationId": "<当前 Fork 会话 ID>", "worktreePath": "\(wt)"}`
            3. 等待五阶段工作流完成并读取其终局报告，确保输出 `VERDICT: PASS`（本模式自动复用内置 `claude-verifier` 结论）。
            """
        }
    }

    public static func buildRetryPrompt(
        round: Int,
        blockingItems: [ReviewFindingItem],
        reviewSummary: String,
        clusterMode: ForkClusterMode = .single,
        skipExternalReview: Bool? = nil,
        jobId: String? = nil
    ) -> String {
        let usesBuiltIn = skipExternalReview ?? clusterMode.usesBuiltInVerifier
        let resolvedJobId = (jobId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? jobId! : "<jobId>"
        let gateName = usesBuiltIn
            ? "内置强验收门禁（\(clusterMode.rawValue) · claude-verifier）"
            : "自动二次复审（code-reviewer · 模式：\(clusterMode.displayBadge)）"
        let list = blockingItems.enumerated().map { idx, item in
            """
            \(idx + 1). [\(item.severity.uppercased())] \(item.id) · \(item.title) (\(item.file):\(item.line))
               - 验收指出原因: \(item.why)
               - 修复建议: \(item.fix)
            """
        }.joined(separator: "\n")
        let closingRule = usesBuiltIn
            ? "请在当前隔离 Worktree 内继续按 `\(clusterMode.rawValue)` 集群规范彻底修复上述全部阻塞问题，重新运行内置 `claude-verifier` 对抗实测与编译单测，并在最终回执末尾明确写出 `VERDICT: PASS`。"
            : "请在当前隔离 Worktree 内继续按 `\(clusterMode.displayBadge)` 模式彻底修复上述全部阻塞问题，重新运行编译与测试验证，并输出简洁的中文修复回执。"

        return """
        # 第 \(round) 轮验收未通过打回重修（\(clusterMode.displayBadge)）
        \(gateName)仍检测到 \(blockingItems.count) 项待修问题：

        验收综述：\(reviewSummary)

        \(list)

        【最小切口修复纪律（Surgical Fix）】：仅针对上述实证阻塞缺陷与原始目标做最小局部精确改动（Surgical Fix），严禁顺手跨模块大规模重写或触碰无关代码以免引入次生回归。

        \(closingRule)

        【固定主动回复 SOP（严禁省略）】：本轮修复与验证完成、输出最终总结结束当前回合之前，**必须**调用 `mesh_send_peer(targetId: "parent", jobId: "\(resolvedJobId)", kind: "sync", delivery: "direct", message: "<本轮完成结果精炼摘要>")` 主动向主会话回复（严禁只输出本地文字总结而不主动回报主会话）。
        """
    }
}
