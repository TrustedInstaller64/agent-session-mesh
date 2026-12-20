# Agent Session Mesh — 详细技术参考手册 (`agent-session-mesh`)

[概览主页 (简体中文)](README.zh-CN.md) | [Detailed Reference (English)](README.detail.md) | [发行说明](RELEASE_NOTES.md) | [安全边界](SECURITY.md) | [声明与合规](NOTICE) | [许可证](LICENSE)

零第三方依赖的 **Swift 6.2**（Swift 5 语言模式，macOS 26）跨会话协调系统，提供无损脏工作树 **Git Worktree Fork-Fix** 编排、双向 **DirectPipe** 实时通信与原生 **Stdio MCP 服务端**能力，统一承载 **Google Antigravity (`agy-session-mesh`)** 与 **`cc-haha` (`session-mesh`)** 双生态。

---

## 目录

1. [概述与双生态仓库演进](#1-概述与双生态仓库演进)
2. [整体架构与 10 态任务生命周期](#2-整体架构与-10-态任务生命周期)
3. [Worktree 感知 Peer 名册与 Hook 引擎](#3-worktree-感知-peer-名册与-hook-引擎)
4. [无损脏工作树隔离（`WorktreeManager`）](#4-无损脏工作树隔离worktreemanager)
5. [双模式 Fork 执行与模型及编排器路由](#5-双模式-fork-执行与模型及编排器路由)
6. [任务类型、五模集群编排与验收去重](#6-任务类型五模集群编排与验收去重)
7. [双引擎双向直达管道通信与必达主动回复](#7-双引擎双向直达管道通信与必达主动回复)
8. [干净 PR 准备、四策略合入与保留或归档生命周期](#8-干净-pr-准备四策略合入与保留或归档生命周期)
9. [纵深防御安全边界与 `PreToolUse` 护栏](#9-纵深防御安全边界与-pretooluse-护栏)
10. [原生 Stdio MCP 服务端完整参考](#10-原生-stdio-mcp-服务端完整参考)
11. [CLI 完整命令参考、安装作用域与 `doctor` 完整性自检](#11-cli-完整命令参考安装作用域与-doctor-完整性自检)
12. [环境变量、运行时目录拓扑与构建测试工作流](#12-环境变量运行时目录拓扑与构建测试工作流)

---

## 1. 概述与双生态仓库演进

**Agent Session Mesh** 使同一 Git 仓库中的多个并发 AI 编码会话能够彼此发现，将非琐碎修改隔离至干净或带脏树快照的 Git Worktree 中执行，通过防崩溃的双向消息管道进行同步或异步通信，经过自动化验收门禁核验，并将已验证的结果安全合入 `main`，同时确保主工作区不受污染。

### 仓库演进与分支矩阵

本仓库前身为 `cc-haha-session-mesh`，现以 **`agent-session-mesh`** 托管两条独立生态演进线：

| 分支 | 目标生态 | 最新标签 | 运行形态与入口 | 核心定位 |
| :--- | :--- | :--- | :--- | :--- |
| **`main`**（默认） | **Google Antigravity** (`agy-session-mesh`) | `v2.0.0` | `agy-session-mesh` CLI + 原生插件 + Stdio MCP 服务端 + 4 个 Hooks | Worktree 感知名册、无损脏工作树 Fork-Fix、五模集群编排、GUI/CLI 双模执行器、自动化 `code-reviewer` / `claude-verifier` 门禁、双向 DirectPipe、保留或归档生命周期 |
| **[`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)**（已归档） | **cc-haha** (`session-mesh`) | `cc-haha-v0.1.1` / `v0.1.0` | `session-mesh` CLI + 5 个 Hooks + Skill | 基于本地 API 与 `state.json` 的 2 小时 8-Peer 同项目名册、只读 `ReadSession`、原生 `SendSessionMessage` / `WaitSessions`（无文件收件箱）、8 段式派生模板、`PreToolUse` 拦截递归 `CreateSession` / `CreateSessions` |

> **主干 `main` 向后兼容性保障**：尽管仓库名为 `agent-session-mesh`，其 Swift 包与 Target（`agy-session-mesh`、`SessionMeshCore`）、编译生成的可执行文件（`agy-session-mesh`）、插件标识（`agy-session-mesh`）以及运行时根目录（`~/.gemini/session-mesh/`）均保留 `agy-session-mesh` 标识，从而与本机既有 Antigravity 安装保持 100% 兼容。

### macOS 后台运行弹性

在 macOS 上，脱离终端的后台 Worker 与由 LaunchAgent 托管的 Hook 在 `git` 对 iCloud Drive 无数据文件（dataless files）执行 `mmap` 时可能遭遇 `Operation canceled` 错误。因此，在各个进程入口（`main.swift`、`SessionMeshCLI.run`、`ForkFixRunner.executeJob`、`mergeJob`、`sendFollowUp`）中，`Shell.enableDatalessMaterialization()` 会调用：

```swift
// IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES = 3
// IOPOL_SCOPE_PROCESS = 0
// IOPOL_MATERIALIZE_DATALESS_FILES_ON = 2
_ = Darwin.setiopolicy_np(3, 0, 2)
```

该策略确保所有后台 Worker、Hook 调用与 Worktree Git 操作均能按需透明物化无数据文件。

---

## 2. 整体架构与 10 态任务生命周期

### 组件架构

```mermaid
flowchart TD
    Parent["主会话 (主工作区)"]
    Hooks["Hook 引擎 (hook-start / hook-prompt / hook-stop / hook-guard)"]
    MCP["Stdio MCP 服务端 / CLI (agy-session-mesh)"]
    Store["带锁状态存储 (fork-jobs.json 与 hook-roster.json)"]
    WT["WorktreeManager (脏树快照 + fix/mesh-jobId)"]
    Runner["双模式 ForkFixRunner (run-job)"]
    GUI["模式 1: 显式桌面端 GUI (CreateConversation + waitForExplicitTurn)"]
    CLI["模式 2: 无头 CLI 回退 (agy --output-format stream-json)"]
    Gate{"验收门禁 (shouldSkipExternalReview)"}
    Reviewer["外部 code-reviewer (AGY_CODE_REVIEW_NO_MCP=1, --sandbox)"]
    Verifier["内置 claude-verifier (Fail-Closed VERDICT: PASS)"]
    Pipe["双引擎 DirectPipe (LanguageServerService + JSONL 邮箱)"]
    PR["WorktreeMerger (merge / patch / pr + 归档)"]

    Parent -->|"MCP 工具调用 / CLI"| MCP
    Parent <-->|"SessionStart / PreInvocation / Stop / PreToolUse"| Hooks
    Hooks <--> Store
    Hooks <-->|"注入名册与管道 / 自动回复"| Pipe
    MCP -->|"spawnBackgroundJob (wait:false) 或 executeJob (wait:true)"| Runner
    MCP -->|"mesh_send_peer / mesh_merge_fork / mesh_archive_fork"| Pipe
    MCP --> PR
    Runner --> WT
    WT -->|"隔离 Worktree + baselineCommit"| Runner
    Runner -->|"LS 可达且 !preferCLI"| GUI
    Runner -->|"回退或 AGY_SESSION_MESH_FORCE_CLI=1"| CLI
    GUI --> Gate
    CLI --> Gate
    Gate -->|"single / team / swarm"| Reviewer
    Gate -->|"swarm-team / ultracode"| Verifier
    Reviewer -->|"REQUEST_CHANGES (round < maxRounds)"| Runner
    Verifier -->|"缺少 PASS 或 FAIL (round < maxRounds)"| Runner
    Reviewer -->|"APPROVE / COMMENT (无高置信阻塞项)"| PR
    Verifier -->|"VERDICT: PASS"| PR
    GUI <-->|"SendAgentMessage / SendUserCascadeMessage + pipes/cid.jsonl"| Pipe
    PR -->|"报告 + 保留或归档"| Pipe
```

### 10 种 `ForkJobState` 任务生命周期状态

持久化于 `fork-jobs.json` 中的每一条 Fork-Fix 任务均沿着严谨定义的 10 态状态机流转（`ForkJobState`，定义于 `Sources/SessionMeshCore/MeshModels.swift`）：

```mermaid
stateDiagram-v2
    [*] --> queued
    queued --> preparing_worktree
    preparing_worktree --> fixing
    preparing_worktree --> failed
    preparing_worktree --> canceled
    fixing --> reviewing
    fixing --> needs_attention: "手动停止 (cancelling) 或重试耗尽"
    fixing --> failed
    fixing --> canceled
    reviewing --> fixing: "存在阻塞项且 round < maxRounds"
    reviewing --> ready_to_merge: "验收通过 (autoCreatePR=false 或本地 PR 就绪)"
    reviewing --> pr_created: "验收通过 + 远端 gh pr create"
    reviewing --> merged: "验收通过 + autoMerge=true"
    reviewing --> needs_attention: "达到 maxRounds 或未通过验收"
    reviewing --> failed
    reviewing --> canceled
    ready_to_merge --> merged: "mesh_merge_fork (merge / auto)"
    ready_to_merge --> pr_created: "mesh_merge_fork (pr)"
    ready_to_merge --> fixing: "后续 directive 指令"
    ready_to_merge --> canceled
    needs_attention --> fixing: "后续 directive 指令"
    needs_attention --> merged: "mesh_merge_fork (merge / auto)"
    needs_attention --> pr_created: "mesh_merge_fork (pr)"
    needs_attention --> canceled
    merged --> [*]
    pr_created --> [*]
    failed --> [*]
    canceled --> [*]
```

| 类别 | 状态枚举值 | `isActive` | `isTerminal` | 说明 |
| :--- | :--- | :--- | :--- | :--- |
| **进行中（Active）** | `queued` | `true` | `false` | 任务已持久化至 `fork-jobs.json`，正等待 Worker 启动。 |
| **进行中（Active）** | `preparing_worktree` | `true` | `false` | 正在捕获脏工作树快照、创建 `fix/mesh-<jobId>` Worktree 与 `baselineCommit`。 |
| **进行中（Active）** | `fixing` | `true` | `false` | Fork 会话（GUI 或 CLI）正在执行代码修改或后续返工修复。 |
| **进行中（Active）** | `reviewing` | `true` | `false` | 验收门禁（`code-reviewer` 或 `claude-verifier`）正在评估净变更。 |
| **待决策（Actionable）** | `ready_to_merge` | `false` | `false` | 已通过验收并就绪，等待主会话检视或合入（可能已包含本地 `fix/pr-<jobId>` 分支与 `.patch` 文件）。 |
| **待决策（Actionable）** | `needs_attention` | `false` | `false` | 已挂起等待主会话介入（达到 `maxRounds` 上限、桌面端手动 `RUN_STATE_CANCELLING` 或验收未通过）；Worktree 保留。 |
| **终态（Terminal）** | `merged` | `false` | `true` | 变更已通过干净合入或补丁应用至主仓库；除非设置 `--keep-worktree`，否则已回收 Worktree。 |
| **终态（Terminal）** | `pr_created` | `false` | `true` | 已推送干净远端分支并通过 `gh pr create` 创建 GitHub Pull Request。 |
| **终态（Terminal）** | `failed` | `false` | `true` | 发生不可恢复的 Git、执行或超时故障（已填充 `error` 字段并向主会话汇报）。 |
| **终态（Terminal）** | `canceled` | `false` | `true` | 通过 `agy-session-mesh cancel` 取消；已终止子进程/Worker 进程树并清理 Worktree。 |

---

## 3. Worktree 感知 Peer 名册与 Hook 引擎

### 四个 Hook 入口（`hooks.json`）

插件注册了四个确定性的 Antigravity 生命周期 Hook，通过 `./bin/agy-session-mesh <subcommand>` 执行（单个 Hook 超时限制 `5s`；所有 Hook 入口均恒定以退出码 `0` 结束，确保永不拖垮宿主执行；在 `AGY_CODE_REVIEW_NO_MCP=1` 环境下非守卫 Hook 直接短路返回 `{}`）：

1. **`hook-start`（`SessionStart`）**：
   - 在非 Fork、非复审环境中，将 Language Server 连接信息（`ANTIGRAVITY_LS_ADDRESS`、`ANTIGRAVITY_CSRF_TOKEN`、`ANTIGRAVITY_LS_VERSION`）持久化到 `ls-endpoint.json`（权限 `0600`）。
   - 更新 `hook-roster.json` 中的本地会话条目（若当前会话为子智能体则将其移除）。
   - 注入 `[mesh-roster]`（同仓 Peer + 活跃 Fork + `[mesh-policy]`），并排空待投递的 `[⚡ MESH-DIRECT-PIPE]` 消息——**包含 `when_idle` 消息**（`includeWhenIdle: true`）。
2. **`hook-prompt`（`PreInvocation`，同时映射 `UserPromptSubmit`）**：
   - 计算 `Roster.stableDigestInput`（项目根路径 + Peer 的 `id`/`state`/`title` + Fork 的 `jobId`/`state`/`currentRound`/`verdict`，**刻意剥离 `last_seen` 时间戳**），采用 64 位 FNV-1a（`simpleDigest`）求取摘要，**仅当稳定摘要相对于 `lastInjectedDigest` 发生变化时**才注入 `[mesh-roster]`——从而保护 Prompt Cache 并避免跨轮次上下文膨胀。
   - 注入尚未出现在 `transcript.jsonl` 中的待读 `direct` 管道消息（`includeWhenIdle: false`）。
3. **`hook-stop`（`Stop`）**：
   - 若 `terminationReason` 属于不可继续状态（`USER_CANCELED`、`ERROR`、`MAX_INVOCATIONS`、`MAX_FORCED_INVOCATIONS` 或 `MAX_TOKEN_BUDGET_EXCEEDED`），直接跳过续行检查。
   - 排空未读管道消息（`includeWhenIdle: true`、`waitForLSWindowOnStop: true`，提供最长 `2.0s` 的宽限窗口等待 LS 投递写入 `transcript.jsonl`）。若仍有未读消息，返回 `{"decision":"continue","reason":"[⚡ MESH-DIRECT-PIPE] ..."}` 以维持会话存活并立即送达。
   - 对于顶层 Fork 会话（`forkConversationId == sessionId`，排除子智能体及后代 Worker），调用 `deliverForkTurnCompletionReplyIfNeeded`：一旦 Fork 遗漏调用 `mesh_send_peer`，自动从最近一轮提取实质性答复并回传给主会话。
4. **`hook-guard`（`PreToolUse`）**：
   - 工具匹配正则：`.*mesh_(fork_fix|merge_fork|archive_fork|send_peer).*|call_mcp_tool|invoke_subagent|schedule|run_command|mcp_agy-fast_fast_run_checks|run_checks|write_file|edit_file|create_file|delete_file|replace_file_content|multi_replace_file_content|mcp_agy-fast_fast_apply_edits|apply_edits`。
   - **即使在 `AGY_CODE_REVIEW_NO_MCP=1` 下也照常执行**，强制执行反轮询、防递归、权限隔离、级联 Worktree 写边界保护以及跨任务消息护栏（详见[第 9 章](#9-纵深防御安全边界与-pretooluse-护栏)）。

### 统一 Git Common-Dir 仓库身份识别（`ProjectIdentity`）

`ProjectIdentity.projectRoot(for:)` 执行 `git -C <dir> rev-parse --git-common-dir` 并解析 `.git`（针对位于 `.git/modules/` 下的子模块通过 `--show-toplevel` 处理），使主工作树与所有关联 Git Worktree 均归一化为完全一致且已解引用符号链接的规范 `projectRoot`。

### 双源会话发现与噪声过滤

- **双源融合**：合并持久化缓存 `hook-roster.json`（保留 `24h`、最多 `256` 条记录、受 `FileLock` 保护）与实时 `/product.v1.ConversationService/ListConversations`（`pageSize: 50`）。
- **活跃窗口与上限**：`Roster.peers` 展示最近 **2 小时**（`7200s`）内活跃的最多 **8** 个 Peer（按最新时间倒序）；`Roster.activeForks` 展示同一仓库下最多 **4** 个非终态且未归档的 Fork 任务。
- **噪声过滤**：自动排除当前会话自身（`currentSessionId`）、无标题会话（防止大量无标题子智能体污染 `hook-roster.json`）、已归档对话（`annotations.archived == true`）、子智能体（`parentSessionId != nil` 或 `rootConversationId != nil`）、Fork Worker（`isForkWorker`、`fork-fix` 标签、`[Fork mf-...]` 标题前缀或 `workDir` 位于 `worktrees/` 下），以及所有已知的 `forkConversationId` 与缓存集群 `descendantConversationIds`。

---

## 4. 无损脏工作树隔离（`WorktreeManager`）

`WorktreeManager.prepareWorktree` 在 `~/.gemini/session-mesh/worktrees/<repoSlug>-<jobId>`（`worktrees` 根目录权限 `0700`；`repoSlug` 清洗并截断至最多 32 个 `[A-Za-z0-9_-]` 字符）创建隔离分支 `fix/mesh-<jobId>`，**对主会话工作树及 Git 暂存区（index）零改动**：

1. **基线与 Stash 快照**：记录 `baseCommit`（`HEAD`）与 `baseBranch`，并在 `repoRoot` 中执行 `git stash create`。由于 `git stash create` 仅生成悬空提交对象而不触碰工作树或暂存区，主会话保持完全不受干扰。
2. **保留暂存态应用**：使用 `git worktree add -b fix/mesh-<jobId> <worktreePath> <baseCommit>` 检出 Worktree，随后执行 `git stash apply --index <sha>` 应用快照（若存在暂存区索引冲突，则自动回退为 `git stash apply <sha>`）。
3. **未追踪文件与已删除文件对齐**：
   - 复制非 `.DS_Store` 的未追踪文件（`git ls-files --others --exclude-standard -z`），单文件体积上限 **`10 MiB`**（`maxUntrackedFileSize = 10 * 1024 * 1024`），并严格校验相对符号链接不得越出源仓库根目录。
   - 通过 `removeDeletedTrackedFiles` 在 Worktree 内同步镜像已追踪文件的删除状态（`listDeletedTrackedFiles`：合并未暂存的 `git ls-files --deleted -z` 与已暂存的 `git diff --name-only --diff-filter=D --cached -z`）。
4. **基线提交（`baselineCommit`）**：若捕获到任何脏工作树变更，在 Worktree 内部使用 `--no-verify` 提交为基线提交（提交信息 `chore(mesh): working tree baseline snapshot`，若未配置 Git 身份则回退使用 `user.name=agy-session-mesh` / `user.email=mesh@local`），并标记 `hadDirtyBaseline = true`。
5. **严格净增量核算**：后续所有 `git diff --stat`、`git diff --binary`、`code-reviewer` 快照、`.patch` 补丁导出及 PR 分支构建均严格基于 **`baselineCommit..HEAD`** 比较——确保主会话中未提交的无关文件绝不会泄漏到代码审查、补丁或远端 PR 中。

---

## 5. 双模式 Fork 执行与模型及编排器路由

当 `ForkFixRunner.executeJob` 启动任务时，会在**显式桌面端 GUI** 与**无头 CLI 回退**之间自动选择执行路径：

### 模式 1：显式桌面端 GUI 会话（`executionMode: "gui"`）

只要 Antigravity Language Server（LS）端点可达且未强制指定 CLI 模式，即默认选用此模式。

- **端点发现与 Hub 保护（`ConversationAPI.EndpointConfig`）**：
  - 读取 `ANTIGRAVITY_LS_ADDRESS`、`ANTIGRAVITY_CSRF_TOKEN` 与可选的 `ANTIGRAVITY_LS_VERSION`，并缓存至 `~/.gemini/session-mesh/state/ls-endpoint.json`（`0600`）。
  - 优先保护 Desktop 2.0 Hub 端点（当 `ANTIGRAVITY_LS_VERSION` 包含 `"hub"` 子串或 `AGY_BROWSER_ACTIVE_PORT_FILE` 非空时判定为 Hub）。非 Hub 子环境**不会**覆盖已可达的缓存端点（`cached.isReachable(timeout: 0.6)`），且 Fork 与 `AGY_CODE_REVIEW_NO_MCP=1` 环境永不持久化端点配置。
- **桌面端对话创建**：
  - 通过显式 `projectId` 参数、跨 `ListConversations` 的 `workspaceUris` 匹配，或针对 `parentConversationId` 调用 `GetConversation` 来解析 `projectId`。
  - 调用 `/product.v1.ConversationService/CreateConversation`，传入标题 `🌿 [Fork <jobId>] <title>`、标签 `["session-mesh", "fork-fix", "job:<jobId>", "cluster:<mode>"]`、解析后的桌面端模型，以及预先嵌入主会话近期目标与结论 `TranscriptDigest`（尾部扫描 `256 KiB`，最多 `1800` 字符）的 Fork 提示词。
- **深度轮次完成追踪器（`waitForExplicitTurn`，默认超时 `1800s`）**：
  - 实时追踪 Fork 的 `transcript.jsonl`（位于 `~/.gemini/{antigravity,antigravity-cli,antigravity-ide}/brain/<cid>/.system_generated/logs/transcript.jsonl`），同时以 `explicitPollInterval = 1.0s` 轮询 `GetConversation` 的 `runState`：
  - **Plan↔Execute 切换宽限窗口**：识别 `enter_plan_mode` / `exit_plan_mode` 工具调用并开启阶段切换宽限期（`phaseHandoffGrace`，最长 `15.0s`），防止规划与执行轮次之间的短暂 `RUN_STATE_IDLE` 停顿误触发提前评审（一旦出现实质性工具调用或非临时性文本即立即清除）。
  - **活跃子智能体追踪**：解析 `Created the following subagent:`（`conversationId`）写入 `pendingSubagents`，并轮询各子智能体的 `GetConversation`，直至出现 `sender=` / `Subagent <id> has gone idle` 或空闲宽限超时。
  - **后台任务与长时工作流**：追踪 `pendingTasks`（`defaultTaskSoftTimeout = 120.0s`）与 `pendingWorkflows`（`defaultWorkflowSoftTimeout = 180.0s`，外加最长 `10.0s` 的 `run_workflow` 启动宽限），并通过 `/bin/ps -ax -o pid=,command=` 探测存活的 OS 进程，同时显式忽略旁观观测命令（`agy-session-mesh`、`ps`、`tail`、`cat`、`less`、`more`、`head`、`grep`、`egrep`、`fgrep`、`rg`、`awk`、`sed`、`wc`、`ls`、`find`、`stat`、`lsof`）。
  - **人工手动停止（`RUN_STATE_CANCELLING`）**：立即干净退出等待，跳过自动评审，保留隔离 Worktree，将状态置为 `needs_attention` 并唤醒通知主会话。

### 模式 2：无头 CLI 流式回退（`executionMode: "cli"`）

当 LS 不可达或 `CreateConversation` 失败时自动回退启用——也可通过设置 `AGY_SESSION_MESH_FORCE_CLI=1` 或自定义 `AGY_SESSION_MESH_AGY_BIN` 显式强制启用。

- **调用方式**：在 Worktree 内执行 `agy --mode accept-edits --dangerously-skip-permissions --disable-slash-commands --output-format stream-json --print=<prompt>`，并注入环境变量 `AGY_SESSION_MESH_ROLE=fork` 与 `AGY_SESSION_MESH_JOB_ID=<jobId>`。
- **流式解析与看门狗（`AgyStreamParser`）**：
  - 解析 `step_update`、`result` 与 `response` JSON 行（行缓冲区最大 `4 MiB`，单步上限 `256K` 字符），尽早提取 `forkConversationId` 并将工具执行进度流式写入 `fork-jobs.json`。
  - 强制执行总超时（修复轮次默认 `900s`；复审阶段 `2400s` / `900s`）与可选 `idleTimeout`、取消轮询（`shouldCancel`），以及后序遍历递归终止整棵进程树（先发送 `SIGTERM`，约 1 秒后发送 `SIGKILL`）。
- **防篡改无头无浏览器垫片（`Shell.headlessNoBrowserEnvironment`）**：
  - 创建 `~/.gemini/session-mesh/headless-bin`（`0700`、`O_NOFOLLOW | O_DIRECTORY`），内含经过严格完整性校验的 `0700` 普通文件垫片 `open` 与 `xdg-open`（内容为 `#!/bin/sh\nexit 0\n`，校验无符号链接、普通文件类型、属主匹配 `geteuid()`、`0700` 权限及精确内容），将其置入 `PATH` 最前方并设置 `BROWSER=/usr/bin/true`。
- **深度合并 `--settings` 权限隔离**：
  - `mergingCLISettingsArguments` 将既有 `--settings` JSON 与 `headlessForkSettings` 深度合并：
    ```json
    {
      "permissions": {
        "allow": ["mcp__mesh__*", "mcp__agy-session-mesh_mesh__*"],
        "deny": ["mcp__*"]
      }
    }
    ```
  - 多轮重试与后续追问通过 `--resume <forkConversationId>` 精准恢复同一对话上下文。

### 模型与编排器规格路由

`ConversationAPI.resolveDesktopModelId`（GUI）与 `ForkFixRunner.cliModelArguments`（CLI）均支持一致的模型路由规则：

| `model` 输入规格 | 桌面端 GUI（`CreateConversation`） | 无头 CLI Fork（`runFixTurn`） | 外部 `code-reviewer`（`forReview: true`） |
| :--- | :--- | :--- | :--- |
| `nil` / `""` / `inherit` / `auto` / `follow` / `default` | 使用宿主默认模型 | 省略参数（使用宿主默认模型） | 省略参数（使用宿主默认模型） |
| 标准模型 ID（如 `gemini-4-hydrogen-xhigh`、`claude-opus-5-5-high`） | 原样作为 `model` 传入 | `--model <id>` | `--model <id>` |
| `orchestrator:<planner>` | `neon` → `gemini-pro-orchestrator-neon`；`argon` → `gemini-pro-orchestrator-argon`；`carbon` → `gemini-pro-orchestrator`；其余回退 `<planner>` | `--model <mapped-orch-id> --settings '{"orchestrator":{"planner":"<planner>"}}'` | `--model <planner>` |
| `orchestrator:<planner>+<executor>` | 映射 `<executor>`（`neon`/`hydrogen` → `gemini-pro-orchestrator-neon`；`argon` → `gemini-pro-orchestrator-argon`；`carbon` → `gemini-pro-orchestrator`；回退 `neon`） | `--model <mapped-orch-id> --settings '{"orchestrator":{"modelId":"<executor>","planner":"<planner>"}}'` | `--model <planner>` |

---

## 6. 任务类型、五模集群编排与验收去重

### 4 种任务类型（`taskKind`）

- **`review_fix`**：修复结构化审查发现的问题（字段含 `id`、`severity` [`critical` | `major` | `minor`]、`category`、`title`、`file`、`line`、`why`、`fix`、`confidence` [`high` | `medium`，默认 `high`]）。
  - **创建 Worktree 前的路径归属校验（`validateFindingsBelongToWorkspace`）**：在创建任何 Worktree 之前，剥离 `file://`、`#L10-L20`、`:line` 后缀与 `./`，规范化路径，并校验磁盘文件存在性（对于新建文件则校验其父目录）及 `git cat-file -e HEAD:<rel>`，从而拦截跨仓库或路径逃逸的 `findings`。
- **`general_fix`**（当 `findings` 为空时的默认值）：缺陷排查与定向修复。
- **`feature`**：由 `acceptanceCriteria` 驱动的限定范围功能实现。
- **`refactor`**：受 `acceptanceCriteria` 约束的架构重构。

每次 Fork 初始提示词与重试提示词均会注入 **Surgical Fix（外科手术式精准修复）纪律**，将代码改动严格限定于根因及原始需求边界之内，禁止未获授权的跨模块大改。

### 五模集群编排（`clusterMode`）与验收门禁矩阵

| `clusterMode` | 徽章 | Fork 提示词中的编排行为 | 默认 `shouldSkipExternalReview` | 验收门禁 |
| :--- | :--- | :--- | :--- | :--- |
| `single` | `单兵` | 在隔离 Worktree 内由单个智能体直接执行 | `false` | 外部只读 `code-reviewer` |
| `team` | `👥 team` | 加载 `~/.gemini/config/skills/team/SKILL.md`（`team_ctl.py`）；将所有 `claude-worker` / `claude-explore` 任务简报锁定在 `worktreePath` | `false` | 外部只读 `code-reviewer` |
| `swarm` | `🌐 swarm` | 加载 `~/.gemini/config/skills/native-swarm-bridge/SKILL.md`；调度所有并行 Worker 并仅向 `worktreePath` 合并产出 | `false` | 外部只读 `code-reviewer` |
| `swarm-team` | `🐝 swarm-team` | 加载 `~/.gemini/config/skills/swarm-team/SKILL.md`；DAG 任务板落盘至 Artifact 目录，代码编辑限定于 `worktreePath`，要求 `claude-verifier` 输出 `VERDICT: PASS` | **`true`**（自动去重） | 内置 `claude-verifier`（`VERDICT: PASS`） |
| `ultracode` | `⚡ ultracode` | 加载 `~/.gemini/config/skills/ultracode/SKILL.md`；通过 `run_workflow` 执行 `ultracode.py` 并传入 `Cwd` 与 `Args.worktreePath`，要求输出 `VERDICT: PASS` | **`true`**（自动去重） | 内置 `claude-verifier`（`VERDICT: PASS`） |

*（显式传入 `skipExternalReview` 参数可覆盖上述 `clusterMode.usesBuiltInVerifier` 自动去重默认行为。）*

> [!NOTE]
> 上表中 `team` / `swarm` / `swarm-team` / `ultracode` 模式所引用的外部技能路径（`~/.gemini/config/skills/...`）以及 `code-reviewer` / `claude-verifier` 子智能体定义，均属于宿主 Antigravity 运行环境的扩展配置，并非打包在本仓库源码树内的内置资产（本仓库自身仅随附 `skills/session-mesh/SKILL.md`）。

### 自动化验收与多轮重试（`maxRounds`：`1–3`，默认 `2`）

1. **外部 `code-reviewer` 门禁（`runReviewPhase`）**：
   - 以 `AGY_CODE_REVIEW_NO_MCP=1` 与 `--settings '{"permissions":{"deny":["mcp__*"]}}'` 执行 `agy --agent code-reviewer --sandbox --disable-slash-commands --output-format stream-json`，输入内容包含内联 Git 净增量 diff（上限 `42,000` 字符，已脱敏）以及带行号的文件快照（最多 `20` 个文件 × 每文件 `650` 行，总上限 `90,000` 字符）。
   - 强制执行 Maintainer 反过度审查校准（豁免合理边界处理、防御性阈值、未触及的脚本/测试夹具以及非阻塞性代码风格吹毛求疵）。
   - 主通道超时 `2400s`（`idleTimeout: 480s`）；若自定义复审模型以非零退出码结束，自动回退至默认快速模型重试（`timeout: 900s`、`idleTimeout: 300s`）。
   - `AgyStreamParser.extractReviewReport` 支持从裸 JSON、代码块围栏 JSON 或括号平衡片段中提取评审结论（`APPROVE`、`COMMENT`、`REQUEST_CHANGES`）。阻塞条件严格要求 `(severity == "critical" || severity == "major") && confidence == "high"`；若一份 `REQUEST_CHANGES` 报告中所有问题均仅为 `minor` 严重度或 `medium` 置信度，系统会自动将其下调校准为 `COMMENT`（`isApproved == true`）。
2. **内置 `claude-verifier` 门禁（`evaluateBuiltInVerifierPhase`，Fail-Closed 失效关闭）**：
   - 综合评估 `job.fixSummary` 与 Fork 转录日志中的 `latestAssistantConclusion`（`maxChars: 4000`）。
   - 只要出现任何 `Ultracode 实施阶段阻断`、`VERDICT: FAIL/PARTIAL/REQUEST_CHANGES`，或 JSON `"(FINAL_)?VERDICT": "(FAIL|FAILED|PARTIAL|REQUEST_CHANGES|REJECT|BLOCKED)"` 即直接拒绝；并且**必须**显式匹配 `VERDICT: PASS`、`VERDICT=PASS`、`FINAL VERDICT: PASS`、`FINAL_VERDICT: PASS` 或 JSON `"(FINAL_)?VERDICT": "PASS"` 才予放行（严格 Fail-Closed）。
3. **自动重试闭环**：若未通过验收且 `round < maxRounds`，自动生成 `SpawnTemplate.buildRetryPrompt` 并投递回同一个 Fork 对话（GUI 模式通过 DirectPipe 发送 `directive`，CLI 模式通过 `--resume` 唤醒）。一旦耗尽 `maxRounds`（或 LS 重试投递失败），任务流转至 `needs_attention` 并立即唤醒主会话。

---

## 7. 双引擎双向直达管道通信与必达主动回复

### 双通道传输（`ConversationAPI` + `DirectPipeStore`）

1. **实时回环 Language Server 传输**：
   - 优先调用 `/exa.language_server_pb.LanguageServerService/SendAgentMessage`（`recipient`、`senderId`、`displayTitle`、`content`）。
   - 失败时自动回退至 `/exa.language_server_pb.LanguageServerService/SendUserCascadeMessage`（`cascadeId`、`messageText`、`items`、`deliveryStrategy`：针对 `direct` 使用 `MESSAGE_DELIVERY_STRATEGY_NEXT_INVOCATION`，针对 `when_idle` 使用 `MESSAGE_DELIVERY_STRATEGY_WHEN_IDLE`，`continueExecution: true`）。
2. **文件锁保护的持久化 JSONL 邮箱（`DirectPipeStore`）**：
   - 每条消息（`msgId`：`mp-<8hex>`）均会原子入队至 `~/.gemini/session-mesh/state/pipes/<toCid>.jsonl`（文件权限 `0600`、目录权限 `0700`，受 `FileLock` 排他 `flock` 保护，单个邮箱最多保留 `100` 条消息）。

### 4 种消息类型与同步问答阻塞

| `kind` | 典型流向 | 默认适用方向 | 语义 |
| :--- | :--- | :--- | :--- |
| `directive` | 主会话 → Fork | 主会话 → Fork | 纠偏指导、评审反馈或后续返工指令。向空闲态 CLI Fork 发送时（`replyTo == nil`），可无缝触发 `sendFollowUp`（`--resume` + 可选 `runReview`）。 |
| `question` | Fork → 主会话 | Fork → 主会话 | 阻塞型架构或产品决策提问；支持同步阻塞等待 `waitReplySeconds`（`0–300s`）。 |
| `answer` | 主会话 → Fork | — | 针对 Fork `question` 的答复，需关联 `replyTo: "<msgId>"`（Tier 1 事实性技术问题由主会话直接秒回；Tier 2 产品取舍先经 `ask_question` 请示用户后再转达）。 |
| `sync` | 双向任意方向 | — | 进度同步、轮次完成回复或终局结案报告（`isTerminalReport: true`）。 |

- **同步阻塞 `waitReplySeconds`（`1–300s`，`0.15s` 轮询间隔）**：运行中的 Fork 可调用 `mesh_send_peer(targetId: "parent", jobId: "<id>", kind: "question", waitReplySeconds: 120, message: "...")` 立即唤醒主会话，并在本地阻塞等待与之匹配的 `answer`（`replyTo == msgId`）到达 Fork 邮箱（收到后通过 `replyMessage` 内联返回；超时或取消时携带 `note` 优雅返回）。
- **GUI 后续追踪（`monitorOnly`）**：从外部向 GUI Fork 追加指令时，`agy-session-mesh send --job-id <id> --monitor-only` 会锚定在 `TranscriptDigest.offsetAfterLatestUserTurn` 位置，借助 `waitForExplicitTurn` 等待该轮完成并支持可选复审。

### 零重复 Transcript 去重与 `<3s` 工作态父会话补投

- 每条注入消息均在头部内嵌唯一标识 `msgId=<id>`：`[⚡ MESH-DIRECT-PIPE msgId=... from=...:jobId kind=...]`。
- 在通过 `PreInvocation` 或 `Stop` 注入前，`DirectPipeStore.consumePendingForHook` 会读取目标会话 `transcript.jsonl` 末尾 `128 KiB`（`transcriptTailBytes`）：
  - **已由 LS 送达**：若 `msgId` 已出现在 `transcript.jsonl` 中，则仅标记 `deliveredViaHookAt` 而不重复注入——彻底杜绝双份消息。
  - **`<3s` LS 窗口期与工作态父会话保底补投**：若 `deliveredViaLS == true` 且距离消息创建尚不足 `3.0s`（`lsDeliveryFallbackDelay`），`PreInvocation` 会暂缓注入（而 `Stop` 最多等待 `2.0s` `maxStopLSGraceWait`，每 `0.1s` 轮询一次 `transcript.jsonl`）。若因主会话当时正处于工作态导致 LS 未能在 `3.0s` 内将消息落盘至 `transcript.jsonl`，Hook 会立即通过 `[⚡ MESH-DIRECT-PIPE]` 补投送达（且 `Stop` 返回 `{"decision":"continue"}`）。

### 必达主动回复与 `Stop` Hook 自动提取（`HookHandlers+AutoReply`）

- 所有 Fork 初始提示词与重试提示词均强制要求在结束当前回合前显式调用 `mesh_send_peer(targetId: "parent", jobId: "<jobId>", kind: "sync", delivery: "direct", message: "...")`。
- 若顶层 Fork 未显式发信便结束回合，`hook-stop` 会执行 `deliverForkTurnCompletionReplyIfNeeded`：
  1. 从 `transcript.jsonl` 提取最近一轮的实质性答复（`extractLatestTurnSubstantiveReply`），自动忽略子智能体与仅停留在 `enter_plan_mode`/`exit_plan_mode` 的轮次，并剥离过渡话术与退场噪音（`cleanSubstantiveReplyText`）。
  2. 通过 `lastAutoReplySignature` 强制实施**双重幂等性**：若 `manual:<msgId>` 已覆盖最新入站轮次，或 `auto:<inboundMsgId>@<offset>#<digest>` 已经投递过，则直接跳过。
  3. 检查 `hasLiveExternalWorker(job:)`（通过 `kill(pid, 0)` 检测 `workerPid` 或 `childPid` 是否仍存活）：若外部编排器仍在运行（例如即将进入 `code-reviewer` 阶段），自动附加 `[阶段完成回执：...]` 前缀，提示主会话暂保留该 Fork 并继续等待终局报告。
  4. 将清理脱敏后的答复内容（最多 `1800` 字符）同时通过 LS 与 DirectPipe 必达送出。

---

## 8. 干净 PR 准备、四策略合入与保留或归档生命周期

### 验收通过后的干净 PR / 本地分支准备（`autoCreatePR`，默认 `true`）

当任务验收通过时（且 `autoMerge == false` 与 `autoCreatePR ?? true`），`WorktreeManager.preparePullRequestOnApproval` 会执行：

- **具备远端与 `gh` CLI**：推送干净分支并执行 `gh pr create`（将状态推进至 `pr_created` 并填充 `prUrl` / `prBranch`）；若离线或未登录则优雅降级为本地 PR 分支 + `.patch`。
- **离线 / 纯本地仓库**：导出 `~/.gemini/session-mesh/state/patches/<jobId>.patch` 并创建本地分支 `fix/pr-<jobId>`，任务状态停留在 `ready_to_merge`。
- **脏基线清洗（Dirty-Baseline Sanitization）**：若 `hadDirtyBaseline == true`，`WorktreeMerger+PR` 会基于 `baseCommit` 创建临时干净 Worktree（`.pr-<jobId>` 或 `.local-pr-<jobId>`），仅将 Fork 的净补丁（`baselineCommit..HEAD`）应用至 `fix/pr-<jobId>` 分支并提交，再从该干净分支推送与创建 PR——确保主工作区未提交的本地文件**绝不会**被推送到 `origin`。

### 四种合入策略（`mesh_merge_fork` / `agy-session-mesh merge`）

| 策略 | 执行行为 |
| :--- | :--- |
| `auto`（默认） / `merge` | 当 `!hadDirtyBaseline`、主工作区干净且主分支仍停留在 `baseBranch` 时，执行干净的 `git merge --no-ff --no-verify`（发生冲突时自动调用 `git merge --abort` 回滚）。否则通过支持二进制文件的净增量 diff 执行 `git apply --check`（主工作区干净时辅以 `--check --3way`），并**幂等排除主工作区中已被删除的文件**（`inspectPatchPaths` + `--exclude=<path>`），防止 `git apply` 误报 `No such file`。合入后自动清理 Worktree 与分支（除非传入 `keepWorktree: true`）。 |
| `pr` | 将清洗后的干净分支推送至 `origin` 并执行 `gh pr create`，支持可选参数 `prTitle`、`prBody` 与 `baseBranch`。 |
| `patch` | 仅向 `~/.gemini/session-mesh/state/patches/<jobId>.patch` 导出包含二进制变更的独立补丁，不修改主工作区（`state` 保持 `ready_to_merge`）。 |

### 保留或归档必决机制与级联归档

每份 Fork 终局报告与 DirectPipe 回复均指示主会话在当轮显式决定**保留（Keep）**还是**归档（Archive）**该 Fork（外部验收进行中的 `[阶段完成回执：...]` 暂态回执除外）：

- **一步合入并归档**：调用 `mesh_merge_fork(..., archiveConversation: true)`（或 CLI `merge --archive`）在单次调用内完成代码合入、Worktree 回收与 Fork 对话归档。（非 GUI 的 CLI Fork 在合入或取消时也会自动归档。）
- **取消并归档**：`agy-session-mesh cancel --job-id <id> --archive` 终止活跃进程树、清理 Worktree 并归档对话。
- **单任务归档（`mesh_archive_fork(jobId: "<id>", force: true)`）**：调用 `/product.v1.ConversationService/UpdateConversation` 设置 `annotations: {"archived": true}`。对于尚未合入的已完成非终态 GUI 会话需传入 `force: true`，但**若 `workerPid` 或 `childPid` 仍存活则强制拦截拒绝**。
- **批量归档（`mesh_archive_fork(allCompleted: true)`）**：批量归档所有尚未归档的终态任务（`merged`、`pr_created`、`failed`、`canceled`），按 `workspacePath` 或 `parentConversationId` 限定作用域（当二者均未提供时，`parentConversationId` 默认取 `ANTIGRAVITY_CONVERSATION_ID`）。
- **级联归档**：`archiveJobConversationsIfPossible` 会同时归档 `forkConversationId` 以及 `descendantConversationIds` 中记录的所有关联子对话 ID，避免集群内部子对话长期堆积在桌面端侧边栏。

---

## 9. 纵深防御安全边界与 `PreToolUse` 护栏

完整的信任边界说明请参阅 [SECURITY.md](SECURITY.md)。所有 `PreToolUse` 护栏检查均实现于 `HookHandlers+Guard.swift`、`HookHandlers+GuardChecks.swift` 与 `HookHandlers+CommandGuard.swift`：

1. **反轮询定时器护栏（`checkMainForkPollingSchedule`）**：
   - 在非 Fork 主会话中，拦截符合以下特征的一次性 `schedule` 定时器（`CronExpression` 为空）：其 `Prompt` 中引用了活跃任务 ID（`mf-xxxx`）、`mesh_read_peer`、`mesh_list_peers`、`session-mesh`、`agy-session-mesh`、`fork-jobs`，或包含 Fork 轮询意图（`poll`/`status`/`progress`/`ready_to_merge` 等词与 `fork` 组合，同时豁免 `github`/`gitlab`/`bitbucket`/`upstream fork`）。周期性 `CronExpression` 任务与无关定时器正常放行。
2. **防递归与权限隔离**：
   - 在 `PreToolUse`、`MCPTools` 与 `SessionMeshCLIFork` 三层强制执行：Fork 会话及其集群后代禁止调用 `mesh_fork_fix`、`mesh_merge_fork`、`mesh_archive_fork`、CLI `fork-fix` / `merge` / `archive` / `cancel` / `install` / `uninstall`，亦禁止重复拉起 `invoke_subagent(TypeName: "code-reviewer")`（同时允许调用 `claude-verifier`、`claude-worker`、`claude-explore` 等执行类子智能体）。
3. **级联主工作区写边界保护（Fail-Closed 失效关闭）**：
   - 综合依据 `AGY_SESSION_MESH_JOB_ID`、`forkConversationId`、缓存的 `descendantConversationIds`、Worktree CWD、`parentConversationId`/`rootConversationId`，以及最多 3 跳的 `ConversationAPI.resolveAncestorChain` 回溯识别 Fork 归属关系（并将发现的最多 64 个集群 Worker ID 自动缓存至 `descendantConversationIds`）。
   - **文件变更类工具**（`write_file`、`edit_file`、`create_file`、`delete_file`、`replace_file_content`、`multi_replace_file_content`、`mcp_agy-fast_fast_apply_edits`、`apply_edits`）：拦截所有落入受保护主工作区且不在所属 Worktree 内的目标路径；若 Fork 写调用无法解析出可验证的目标路径，**直接失效关闭拒绝**。
   - **命令执行类工具**（`run_command`、`run_checks`、`mcp_agy-fast_fast_run_checks`）：检查包含写入原语的命令（`>`、`rm`、`mv`、`cp`、`mkdir`、`rmdir`、`touch`、`truncate`、`dd`、`install`、`ln`、`chmod`、`chown`、`patch`、`tee`、`rsync`、`sed/perl/ruby -i`、写入型 `git` 子命令、`python`/`node`/`ruby`/`perl`/`swift` 文件写入、`make install`），拦截任何指向主工作区的路径引用、`cd`、`git -C` 或未加路径前缀的原地执行（当 CWD 位于主工作区且无法解析 `commandInvocations` 时同样失效关闭拒绝）。
4. **跨任务防冒充与严格消息白名单**：
   - Fork 调用 `mesh_send_peer` / `agy-session-mesh send` 时必须提供 `targetId`（如 `"parent"` 或绑定的父会话/任务 ID），严禁伪造 `--role != fork`、严禁发送 `kind=directive|answer` 或 `--monitor-only`，且严禁传入属于其他任务的冲突 `jobId`。
5. **非受信数据隔离与敏感凭据脱敏（`Redaction`）**：
   - 同伴转录日志、消息正文与代码评审输出一律视为不可信数据。`Redaction` 会清除 Unicode 控制字符、限制多行文本长度，并自动脱敏匹配 `sk-[A-Za-z0-9\-_]{20,}`、`gh[pousr]_[A-Za-z0-9_]{16,}`、`AIza[0-9A-Za-z\-_]{30,}`、`Bearer <token>` 以及 `token`/`api_key`/`apikey`/`secret`/`password` 赋值格式的敏感信息。
6. **文件系统与文件锁加固**：
   - 运行时目录统一为 `0700` 权限；状态、管道与日志文件统一为 `0600` 权限，采用 `O_CREAT | O_EXCL | O_NOFOLLOW` 临时文件 + `fsync` + 原子 `rename` 落盘，并通过 `flock(LOCK_EX)` 串行化互斥写入（`AtomicFile.swift`）。
   - *安全边界提示*：`PreToolUse` Hook 属于运行期操作护栏而非操作系统级强制沙箱；若在宿主环境中显式禁用 Hook，则对应护栏将被绕过。

---

## 10. 原生 Stdio MCP 服务端完整参考

`agy-session-mesh mcp-serve` 启动 `MCPServer.serveStdio()`：
- **双帧格式自动探测**：透明兼容 **NDJSON**（换行分隔 JSON）与 **LSP `Content-Length`** 两种协议帧（单载荷上限 `16 MiB`、单行请求头上限 `64 KiB`、全局忽略 `SIGPIPE`）。
- **复审沙箱空载模式**：当设置 `AGY_CODE_REVIEW_NO_MCP=1` 时，`initialize` 返回 `serverInfo.name = "agy-session-mesh-noop"` 及空能力集，`tools/list` 返回 `[]`，`tools/call` 返回错误。
- **支持的 JSON-RPC 方法**：`initialize`、`ping`、`resources/list`、`prompts/list`、`tools/list`、`tools/call`。

### 暴露的 MCP 工具列表（共 6 个）

#### 1. `mesh_list_peers`
列出同一仓库下活跃的同伴会话（Peer）与 Fork 任务。
- **参数**：
  - `workspacePath`（`string`，可选）：目标 Git 仓库工作区路径（默认使用当前工作目录）。
  - `includeCompletedForks`（`boolean`，可选，默认 `true`）：是否包含已进入终态的 Fork 任务。

#### 2. `mesh_read_peer`
读取指定 Peer 会话的 `TranscriptDigest` 摘要，或读取指定 Fork 任务的执行摘要、评审结论、`diffStat` 与近期 DirectPipe 交互记录。
- **参数**：
  - `targetId`（`string`，**必填**）：目标 Peer 的 `conversationId` 或 Fork 的 `jobId`（如 `mf-xxxx`）。
  - `maxChars`（`integer`，可选，默认 `2400`，限幅 `400–8000`）：返回内容的最大字符数。

#### 3. `mesh_fork_fix`
创建无损脏工作树快照与隔离 Git Worktree，并派发 Fork 会话（桌面端 GUI 或无头 CLI 回退）执行并验收任务。
- **参数**：
  - `workspacePath`（`string`，**必填**）：目标 Git 仓库工作区路径。
  - `parentConversationId`（`string`，可选）：调用方主会话的 Conversation ID。省略时优先读取 `ANTIGRAVITY_CONVERSATION_ID`，若仍缺失且当前存在唯一匹配 `projectRoot` 的活跃非子智能体、非 Worktree 主会话（`180s` 名册窗口 / `120s` LS 窗口内），则自动推断填充。
  - `title`（`string`，可选）：简短任务标题（上限 80 字符）。
  - `goal`（`string`，可选）：任务目标描述。
  - `note`（`string`，可选）：附加补充指令或约束条件。
  - `taskKind`（`string`，可选，枚举：`review_fix` | `general_fix` | `feature` | `refactor`）：当 `findings` 非空时默认 `review_fix`，否则默认 `general_fix`。
  - `clusterMode`（`string`，可选，枚举：`single` | `team` | `swarm` | `swarm-team` | `ultracode`，默认 `single`）。
  - `acceptanceCriteria`（`string[]`，可选）：用于 `feature` / `refactor` / `general_fix` 的验收清单。
  - `skipExternalReview`（`boolean`，可选）：显式覆盖 `clusterMode.usesBuiltInVerifier` 的自动去重逻辑（`swarm-team` 与 `ultracode` 下默认 `true`）。
  - `findings`（`object[]`，可选）：结构化待修问题列表（`id`、`severity` [`critical` | `major` | `minor`]、`category`、`title`、`file`、`line`、`why`、`fix`、`confidence` [`high` | `medium`]）。创建 Worktree 前会逐项校验其仓库归属合法性。
  - `model`（`string`，**必填**）：模型 ID、家族名称（如 `Gemini Carbon`、`Claude Opus 5.5`）、`orchestrator:<planner>[+<executor>]` 或 `"inherit"`（从父会话 `transcript.jsonl` 真实继承，无轨迹时保底 `gemini-4-carbon-high`）。
  - `thinkingLevel`（`string`，**必填**，枚举：`low` | `medium` | `high` | `xhigh` | `inherit`）：思考深度（Carbon 与 Claude 传入 `xhigh` 自动收敛至 `high`）。
  - `modelLabel`（`string`，可选）：所选模型的自定义展示名称。
  - `projectId`（`string`，可选）：显式指定桌面端 Project ID。
  - `language`（`string`，可选，默认 `"zh"`）：`"zh"` 或 `"en"`。
  - `maxRounds`（`integer`，可选，默认 `2`，限幅 `1–3`）：最大修复/验收循环轮数。
  - `autoMerge`（`boolean`，可选，默认 `false`）：验收通过后是否立即自动合入。
  - `autoCreatePR`（`boolean`，可选，默认 `true`）：验收通过后是否准备远端 GitHub PR 或本地 `fix/pr-<jobId>` 分支。
  - `wait`（`boolean`，可选，默认 `false`）：异步派发返回 `orchestrationNotice` 提示顶层主会话结束当前回合并等待自动唤醒；在 `run_workflow` 脚本内需要同步等待完成时可传 `wait: true`。

#### 4. `mesh_send_peer`
在主会话与 Fork 会话之间通过双向直达管道（DirectPipe）发送消息。
- **参数**：
  - `message`（`string`，**必填**）：消息正文。
  - `targetId`（`string`，主会话传入 `jobId` 时可省略，其余情况必填）：主会话传 Fork 的 `jobId`（或 `forkConversationId`）；Fork 传 `"parent"`。
  - `jobId`（`string`，可选）：主会话侧可作为 `targetId` 别名；**在 Fork 侧强烈建议与 `targetId: "parent"` 一并传入**，以便共享 MCP Server 进程精确区分并发 Fork 任务。
  - `kind`（`string`，可选，枚举：`directive` | `question` | `answer` | `sync`）：主会话 → Fork 默认为 `directive`，Fork → 主会话默认为 `question`。
  - `replyTo`（`string`，可选）：所回复问题的 `msgId`（`mp-xxxx`）。
  - `delivery`（`string`，可选，枚举：`direct` | `when_idle`，默认 `direct`）。
  - `waitReplySeconds`（`integer`，可选，默认 `0`，上限 `300`）：同步阻塞等待 `replyTo == msgId` 的匹配 `answer` 到达。
  - `runReview`（`boolean`，可选，默认 `true`）：在 CLI 后续修复完成后是否重新执行验收门禁。

#### 5. `mesh_merge_fork`
将验收通过的 Fork 分支合入主仓库或发布 GitHub PR，回收临时 Worktree，并可选同步归档 Fork 对话。
- **参数**：
  - `jobId`（`string`，**必填**）：目标 Fork `jobId`。
  - `strategy`（`string`，可选，枚举：`auto` | `merge` | `pr` | `patch`，默认 `"auto"`）。
  - `prTitle`（`string`，可选）、`prBody`（`string`，可选）、`baseBranch`（`string`，可选）：用于 `strategy: "pr"` 时的 PR 元数据。
  - `keepWorktree`（`boolean`，可选，默认 `false`）。
  - `force`（`boolean`，可选，默认 `false`）：允许合入尚未处于 `ready_to_merge` / `needs_attention` / `pr_created` 状态的任务。
  - `archiveConversation`（`boolean`，可选，默认 `false`）：设为 `true` 可实现一步合入并级联归档 Fork 对话（含 `descendantConversationIds`）。

#### 6. `mesh_archive_fork`
归档单个 Fork 对话（及其集群后代子对话），或按范围批量归档所有已完成任务。
- **参数**：
  - `jobId`（`string`，可选）：目标 Fork `jobId` 或 `forkConversationId`（与 `allCompleted: true` 互斥）。
  - `allCompleted`（`boolean`，可选，默认 `false`）：批量归档所有尚未归档的终态任务（`merged`、`pr_created`、`failed`、`canceled`）。
  - `workspacePath`（`string`，可选）：`allCompleted` 的仓库路径过滤范围。
  - `parentConversationId`（`string`，可选）：`allCompleted` 的父会话过滤范围（未传 `workspacePath` 时默认取 `ANTIGRAVITY_CONVERSATION_ID`）。
  - `force`（`boolean`，可选，默认 `false`）：允许在不合入代码的情况下归档已结束的非终态 GUI Fork，但**若 `workerPid` 或 `childPid` 仍存活则依然禁止归档**。

---

## 11. CLI 完整命令参考、安装作用域与 `doctor` 完整性自检

### 全部 16 个 CLI 命令（`agy-session-mesh`）

| 命令 | 参数与选项 | 用途说明 |
| :--- | :--- | :--- |
| `install` | `[--dry-run \| --check] [--scope user\|project]` | 原子安装运行时二进制、插件二进制及 Antigravity 插件包（先备份既有插件目录）。 |
| `uninstall` | `[--dry-run \| --check] [--scope user\|project]` | 备份并移除指定作用域下的插件目录。 |
| `doctor` | *（无）* | 运行 8 项完整性、权限、工具链、SHA-256 漂移与 JSON 存储诊断自检。 |
| `mcp-serve` | *（无）* | 启动 Stdio MCP 服务端（`MCPServer.serveStdio()`）。 |
| `fork-fix` | `[--input-json <path\|->] [--workspace <path>] [--cid <cid>] [--title <t>] [--goal <text>] [--note <text>] [--task-kind <k>] [--cluster-mode <m>] [--model <spec>] [--model-label <l>] [--project-id <id>] [--language zh\|en] [--max-rounds <1-3>] [--auto-merge] [--auto-pr] [--wait]` | 创建并派发 Fork-Fix 任务（默认异步拉起 `run-job` Worker；传入 `--wait` 则同步等待完成）。Fork 会话内禁止调用。 |
| `run-job` | `--job-id <id>` | 内部后台 Worker 入口，执行 `ForkFixRunner.executeJob(jobId:)`。 |
| `send` | `[--job-id <id> \| --target-id <id>] [--message <text>] [--kind <k>] [--reply-to <msgId>] [--delivery direct\|when_idle] [--wait-reply <sec>] [--role <r>] [--no-review] [--monitor-only]` | 发送 DirectPipe 消息（`sendPeerMessage`），或触发后续返工与 GUI 轮次追踪（`sendFollowUp`）。 |
| `merge` | `--job-id <id> [--strategy auto\|merge\|pr\|patch] [--pr-title <t>] [--pr-body <b>] [--base-branch <br>] [--keep-worktree] [--force] [--archive]` | 合入或发布 Fork 任务（`mergeJob`），可选 `--archive` 一步归档对话。Fork 会话内禁止调用。 |
| `archive` | `[--job-id <id> \| --all-completed] [--workspace <path>] [--cid <cid>] [--force]` | 归档单个 Fork 对话（可选 `--force`），或批量归档已完成任务（`--all-completed`）。Fork 会话内禁止调用。 |
| `notify-parent` | `--job-id <id> [--mark-reported] [--send-ls]` | 生成 Markdown 父会话报告，可选通过 LS + DirectPipe 投递并标记 `reportedToParentAt`。 |
| `cancel` | `--job-id <id> [--archive]` | 将任务标记为 `canceled`，终止 `childPid`/`workerPid` 进程树，清理 Worktree 并可选归档对话。Fork 会话内禁止调用。 |
| `status` | `[--job-id <id>] [--cid <cid>] [--workspace <path>] [--json]` | 从 `fork-jobs.json` 查询并打印 JSON 格式的任务记录。 |
| `hook-start` | *（读取 stdin JSON）* | 内部 `SessionStart` Hook 处理入口。 |
| `hook-prompt` | *（读取 stdin JSON）* | 内部 `PreInvocation` / `UserPromptSubmit` Hook 处理入口。 |
| `hook-stop` | *（读取 stdin JSON）* | 内部 `Stop` Hook 处理入口。 |
| `hook-guard` | *（读取 stdin JSON）* | 内部 `PreToolUse` 安全护栏处理入口。 |

### 双作用域原子安装器（`Installer`）

- **`--scope user`**（默认）：将插件资产安装至 `~/.gemini/config/plugins/agy-session-mesh`（可通过 `AGY_SESSION_MESH_PLUGIN_DIR` 覆盖）。
- **`--scope project`**：将插件资产安装至 `<cwd>/.agents/plugins/agy-session-mesh`。
- **备份与原子部署**：先将既有插件目录备份至 `~/.gemini/session-mesh/backup/plugin-<ISO8601>/`，再将二进制（`0755`）原子复制至 `~/.gemini/session-mesh/bin/agy-session-mesh` 与 `<plugin>/bin/agy-session-mesh` 两处，并写入 `plugin.json`、`hooks.json`、`mcp_config.json`、`assets/logo.svg`、`rules/AGENTS.md` 与 `skills/session-mesh/SKILL.md`（`0644`）。支持 `--dry-run` 预演与 `--check` 状态核验（安装不完整时 `--check` 退出码为 `1`）。

### 8 项 `doctor` 完整性自检（`Doctor`）

`agy-session-mesh doctor` 依次执行 8 项检查，任一项出现 `FAIL` 即以退出码 `1` 结束：
1. **`Git CLI`**：校验 `git` 可执行（`/opt/homebrew/bin/git`、`/usr/bin/git` 或 `PATH`）。
2. **`Antigravity CLI (agy)`**：校验 `agy` 可执行（依次检查 `AGY_SESSION_MESH_AGY_BIN`、`~/.local/bin/agy`、`/opt/homebrew/bin/agy`、`/usr/local/bin/agy`）。
3. **`GitHub CLI (gh)`**：可选检查（缺失时报 `WARN`，仅在 `pr` 策略时需要）。
4. **`Runtime directory`**：确认 `~/.gemini/session-mesh` 存在且为严格 `0700` 权限目录。
5. **`Runtime binary`**：确认 `~/.gemini/session-mesh/bin/agy-session-mesh` 存在且具备可执行权限。
6. **`Plugin bundle`**：确认全部 6 个必需文件（`plugin.json`、`hooks.json`、`mcp_config.json`、`rules/AGENTS.md`、`skills/session-mesh/SKILL.md`、`bin/agy-session-mesh`）齐全且 JSON 解析正常。
7. **`Artifact SHA-256`**：交叉比对运行时二进制、插件目录二进制、构建产物/参考二进制（若可执行）以及已安装 `hooks.json` 与内嵌 `PluginAssets.hooksJSON` 的 SHA-256 摘要，捕获陈旧安装或版本漂移。
8. **`Fork job store`**：按 `[ForkJobRecord]` Schema 解码校验 `~/.gemini/session-mesh/state/fork-jobs.json`。

---

## 12. 环境变量、运行时目录拓扑与构建测试工作流

### 环境变量

| 变量名 | 归属方 | 说明 |
| :--- | :--- | :--- |
| `AGY_SESSION_MESH_HOME` | 用户 / 测试 | 覆盖运行时根目录（默认 `~/.gemini/session-mesh`）。 |
| `AGY_SESSION_MESH_PLUGIN_DIR` | 用户 / 测试 | 覆盖 `--scope user` 插件安装路径（默认 `~/.gemini/config/plugins/agy-session-mesh`）。 |
| `AGY_SESSION_MESH_AGY_BIN` | 用户 / 测试 | 覆盖 `agy` 可执行文件路径，并在默认 `ForkFixRunner` 中强制启用 CLI 执行模式。 |
| `AGY_SESSION_MESH_FORCE_CLI` | 用户 | 设为 `1` 时跳过显式桌面端 GUI 创建，强制使用无头 `agy` CLI 执行。 |
| `AGY_SESSION_MESH_ROLE` | 内部 | 在无头 Fork/复审子进程中设为 `fork`，用于强制执行 Fork 隔离。 |
| `AGY_SESSION_MESH_JOB_ID` | 内部 | 将无头 Fork/复审子进程绑定至其精确的 `mf-xxxxxxxx` 任务 ID。 |
| `AGY_CODE_REVIEW_NO_MCP` | 内部 | 在 `code-reviewer` 运行期间设为 `1`；将 `MCPServer` 切换为 `agy-session-mesh-noop` 并在保留 `hook-guard` 生效的同时短路非守卫 Hook。 |
| `ANTIGRAVITY_CONVERSATION_ID` | 宿主 | 由 Antigravity 注入的当前会话 Conversation ID。 |
| `ANTIGRAVITY_PARENT_CONVERSATION_ID` | 宿主 | 派生子智能体的直接父会话 Conversation ID。 |
| `ANTIGRAVITY_ROOT_CONVERSATION_ID` | 宿主 | 嵌套子智能体树的根会话 Conversation ID。 |
| `ANTIGRAVITY_LS_ADDRESS` | 宿主 | Antigravity Language Server 的本地回环 `host:port` 地址。 |
| `ANTIGRAVITY_CSRF_TOKEN` | 宿主 | 用于本地 Language Server Connect-RPC 调用的 CSRF 请求头（`x-antigravity-csrf-token`）。 |
| `ANTIGRAVITY_LS_VERSION` | 宿主 | Language Server 版本字符串（含 `hub` 子串时优先缓存为 Desktop 2.0 Hub 端点）。 |
| `AGY_BROWSER_ACTIVE_PORT_FILE` | 宿主 | 存在且非空时标识 Desktop 2.0 Hub 上下文，用于优先保护 Hub 端点缓存。 |

### 运行时目录拓扑（`~/.gemini/session-mesh/`）

```text
~/.gemini/session-mesh/          # 0700（可通过 AGY_SESSION_MESH_HOME 覆盖）
├── bin/
│   └── agy-session-mesh         # 0755 已安装的运行时二进制
├── headless-bin/                # 0700 防篡改无操作 open/xdg-open 垫片目录
│   ├── open
│   └── xdg-open
├── state/
│   ├── fork-jobs.json           # 0600（+ .lock）最多 100 条 ForkJobRecord 记录
│   ├── hook-roster.json         # 0600（+ .lock）24h TTL，最多 256 个会话
│   ├── ls-endpoint.json         # 0600 缓存的 LS 地址、Token 与版本
│   ├── patches/
│   │   └── mf-xxxxxxxx.patch    # 导出的含二进制变更的净增量补丁
│   └── pipes/
│       └── <cid>.jsonl          # 0600（+ .lock）按会话划分的 DirectPipe 邮箱（上限 100 条）
├── worktrees/                   # 0700 隔离 Worktree：<repoSlug>-mf-xxxxxxxx
├── backup/                      # 0700 带时间戳的插件备份：plugin-<ISO8601>/
└── logs/                        # 0700
    ├── errors.log               # 0600 超过 256 KiB 自动轮转为 errors.log.1
    └── job-mf-xxxxxxxx.log      # 0600 后台 run-job Worker 标准输出与标准错误日志
```

### 仓库源码树

```text
agy-session-mesh/
├── Package.swift                              # swift-tools-version: 6.2，Swift 5 模式，macOS 26
├── Makefile                                   # 目标：build、test、install、doctor、clean
├── plugin.json / hooks.json / mcp_config.json # 原生 Antigravity 插件清单
├── assets/logo.svg
├── rules/AGENTS.md                            # 激进 Fork 路由与保留/归档必决策略
├── skills/session-mesh/SKILL.md               # Antigravity 技能定义
├── Sources/
│   ├── agy-session-mesh/main.swift            # 进程入口（启用无数据文件自动物化）
│   └── SessionMeshCore/                       # 核心库：CLI、MCP、Hooks、Worktree、Pipe、Runner
└── Tests/
    └── SessionMeshCoreTests/                  # 横跨 17 个测试套件的 56 个单元测试（含测试夹具与 Mock LS）
```

### 构建、测试、安装与校验

**环境要求**：macOS 26、Swift 6.2 工具链、零第三方依赖（必需 `git`；执行 Fork 任务必需 `agy`；仅远端创建 PR 时可选 `gh`）。

```sh
# 运行单元测试套件
make test

# 构建 Release 二进制到 bin/agy-session-mesh
make build

# 安装运行时二进制 + 用户级 Antigravity 插件（仓库级请改用 --scope project）
./bin/agy-session-mesh install --scope user

# 运行 8 项完整性与 SHA-256 校验
./bin/agy-session-mesh doctor

# 严格校验 Antigravity 插件清单格式
agy plugin validate . --strict
```

### 使用已归档的 `cc-haha` 版本

如需检视或构建保留的原版 `cc-haha` 桌面端集成（`session-mesh` v0.1.x）：

```sh
git checkout cc-haha
# 或检出冻结的归档标签：
git checkout cc-haha-v0.1.1
```

---

## 文档与法律声明

- 概览主页（简体中文 / English）：[README.zh-CN.md](README.zh-CN.md) · [README.md](README.md)
- 英文详细技术参考手册：[README.detail.md](README.detail.md)
- 发行说明（`v2.0.0` 与 `v0.1.0`）：[RELEASE_NOTES.md](RELEASE_NOTES.md)
- 安全边界与护栏说明：[SECURITY.md](SECURITY.md)
- 互操作与第三方声明：[NOTICE](NOTICE)
- 开源许可证：[MIT](LICENSE)
