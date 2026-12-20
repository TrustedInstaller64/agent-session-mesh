# Agent Session Mesh (`agent-session-mesh`)

[English](README.md) | [详细技术手册](README.detail.zh-CN.md) | [发行说明](RELEASE_NOTES.md) | [安全边界](SECURITY.md) | [声明与合规](NOTICE) | [许可证](LICENSE)

## 概述

`agent-session-mesh` 是一个基于 **Swift 6.2**（Swift 5 语言模式，适用 macOS 26）构建的零第三方依赖多会话协调工具，用于管理在同一个 Git 仓库中并发运行的 AI 编程会话。当多个编码任务在同一仓库内并行推进时，未提交的本地修改容易相互覆盖，或者干扰主工作区的当前开发进度。

通常，该工具会发现位于同一仓库内的活跃同伴会话，并将具体的修改任务隔离在独立的 Git Worktree 工作树中执行。在变更合入前，系统会校验分支中的代码差异，并负责协调父会话与分支对话之间的消息传递及分支清理。

| 分支 | 目标生态 | 最新标签 | 运行形态与兼容性 |
| :--- | :--- | :--- | :--- |
| **`main`**（默认） | **Google Antigravity** (`agy-session-mesh`) | `v2.0.0` | 该分支提供 `agy-session-mesh` CLI、原生插件、Stdio MCP 服务端（`mcp-serve`）以及 4 个生命周期 Hooks。 |
| **[`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)**（已归档） | **cc-haha** (`session-mesh`) | `cc-haha-v0.1.1` / `v0.1.0` | 该分支保留已归档的 `cc-haha` 桌面端集成（包含 `session-mesh` CLI、5 个 Hooks 与 Skill）。 |

为保持 `main` 分支对既有 Antigravity 部署的向后兼容性，编译生成的二进制文件、Swift Target、插件标识符以及 `~/.gemini/session-mesh/` 运行时路径均保留 `agy-session-mesh` 命名。

---

## 工作原理概览

在日常协作中，协调器会保持父工作区的原有状态不变，同时交由独立的 Fork 分支对话在隔离环境中完成代码修改、变更验证与合入准备。

```mermaid
flowchart LR
    Main["主会话 (父工作区)"] -->|"mesh_fork_fix"| Snapshot["Worktree 快照 (fix/mesh-jobId)"]
    Snapshot -->|"TranscriptDigest"| Fork["Fork 分支对话"]
    Fork <-->|"DirectPipe 问答与同步"| Main
    Fork -->|"baselineCommit..HEAD"| Gate["验证门禁"]
    Gate -->|"在 maxRounds 内返工"| Fork
    Gate -->|"结果报告"| Decision["主会话审阅、合入与归档"]
```

在 `SessionStart` 与 `PreInvocation` 阶段，生命周期 Hook 会通过 `git rev-parse --git-common-dir` 解析规范的仓库根目录，并向当前会话注入 `[mesh-roster]` 状态摘要。该摘要会列出在最近 2 小时窗口内活跃的最多 `8` 个同伴会话，以及最多 `4` 个正在运行的 Fork 任务。当父会话通过 `mesh_fork_fix` 派发非琐碎任务时，`WorktreeManager` 会在不改动父工作区与暂存区的前提下将未提交变更同步至隔离工作树，并基于父会话的上下文摘要启动独立的 Fork 分支对话。

在分支任务运行期间，父会话在主工作区内保持空闲可控。双方会话可以通过 DirectPipe 管道直接收发消息，无需设置定时器反复轮询。当分支内的修改在 `baselineCommit..HEAD` 范围内通过自动验证门禁后，Fork 分支对话会向父会话发送结案报告，以便父会话核对差异统计、合入已验证的变更，并决定继续保留或归档该分支对话。

---

## Fork 分支对话与实时协同

### 桌面端分支创建、模型真实继承与 CLI 回退

默认情况下，当本机 Antigravity Language Server 可达且 `AGY_SESSION_MESH_FORCE_CLI` 未设为 `"1"` 时，调度器会在同一项目中创建一个标题为 `🌿 [Fork mf-xxxx] <title>` 的可见 Fork 分支对话。调度器会通过 `TranscriptDigest` 向该对话传入浓缩后的父会话上下文摘要（包含近期用户诉求与最新助手结论，默认最多 `1,800` 个字符）。

启用 Fork 必须在请示选项、`mesh_fork_fix` 必填参数（`model` 与 `thinkingLevel`）与派发通报中显式标明模型与思考深度。`ModelSpecResolver` 会将官方模型 ID、家族简写、人类可读别名与思考深度（`low` / `medium` / `high` / `xhigh` / `inherit`，其中 Carbon 与 Claude 收到 `xhigh` 时自动收敛至 `high`）统一规范化为无空格的合法官方模型 ID；当传入 `model: "inherit"` 时，`TranscriptDigest.extractLatestModelSpec` 会读取父会话 `transcript.jsonl` 尾部 `256 KiB` 真实继承单模或 `orchestrator:<planner>+<executor>` 双模编排器规格（无本地轨迹时安全保底 `gemini-4-carbon-high`），彻底杜绝 `CreateConversation` 省略 `model` 字段回退服务端默认 `flash`（Hydrogen），并在派发回执、运行进度、提示词、`mesh_list_peers`、`mesh_read_peer` 与中英文结案报告全链路显式展示模型与思考深度。

如果桌面端语言服务不可达或设置了 `AGY_SESSION_MESH_FORCE_CLI=1`，调度器会改用无头 `agy` CLI 执行该任务。如果用户在桌面端界面手动中止运行（`RUN_STATE_CANCELLING`），任务会停留在 `needs_attention` 状态，同时隔离 Worktree 中的修改会被完整保留。

### 双向 DirectPipe 实时消息

在任务执行过程中，父会话与 Fork 分支对话可以通过 `mesh_send_peer` 交换 `directive`、`question`、`answer` 与 `sync` 四类消息。底层传输结合语言服务 RPC（优先调用 `SendAgentMessage`，失败时回退至 `SendUserCascadeMessage`）与位于 `~/.gemini/session-mesh/state/pipes/` 的本地 JSONL 信箱实现。默认情况下，`delivery` 策略设为 `"direct"`，用于在运行步间即时投递或唤醒空闲会话；调用方也可以按需指定 `"when_idle"`。

当 Fork 分支对话遇到需求歧义时，它可以向父会话（`targetId: "parent"` 并附带 `jobId`）发送 `question` 消息，并设置 `waitReplySeconds`（范围 `1` 至 `300` 秒，默认 `0` 秒）以在当前步骤内同步等待父会话的 `answer` 答复。顶层主会话在以默认的 `wait: false` 派发 `mesh_fork_fix` 后，应当结束当前回合以等待自动唤醒，因为 `PreToolUse` 会拦截针对活跃 Fork 任务的 `schedule` 轮询定时器。如果 Fork 分支对话在回合结束时未主动发送 `sync` 消息，`Stop` Hook 会从 `transcript.jsonl` 中提取最新实质回复并转发给父会话。

### 父会话决策保留与对话归档

Fork 分支对话禁止派生嵌套分支、自行合入代码或自行归档自身，因为 `PreToolUse`（`hook-guard`）与运行时校验会在 Fork 会话及其子智能体中拒绝调用 `mesh_fork_fix`、`mesh_merge_fork` 与 `mesh_archive_fork`。每当收到 Fork 分支对话的任何回复后，父会话必须在当轮显式决策后续处理方式：

- **保留分支对话**：当仍需要发送后续 `directive` 指令或隔离 Worktree 中尚存未合入的有效修改时，父会话应当保留该 Fork 分支对话以继续推进任务。
- **一步合入并归档**：当代码修改已通过核验且不再需要保留对话时，父会话可以调用 `mesh_merge_fork(..., archiveConversation: true)`（或命令行 `merge --archive`），在合入代码并回收 Worktree 的同时归档该分支对话。
- **单独或批量归档**：当任务无需合入代码或已进入终态时，父会话可以通过 `mesh_archive_fork` 对单个任务（传入 `jobId`，非终态桌面端对话支持 `force: true`）或已完成任务批量归档（传入 `allCompleted: true`）；该操作会级联归档 `descendantConversationIds` 中记录的子对话，并在后台工作进程（`workerPid` 或 `childPid`）仍存活时拒绝强制归档。

---

## 工作区隔离、执行模式与验证

### 无损脏工作树快照

在 Fork 会话开始执行前，`WorktreeManager` 会在 `~/.gemini/session-mesh/worktrees/` 下创建独立分支 `fix/mesh-<jobId>`。它会通过 `git stash create` 捕获已跟踪文件的未提交变更，复制 `10 MiB`（`maxUntrackedFileSize`）以内的未追踪文件，并将已跟踪文件的删除同步写入本地的 `baselineCommit`，同时保持父工作区与暂存区不变。后续所有差异对比、验证检查、导出的 `.patch` 文件以及干净 PR 分支（`fix/pr-<jobId>`）均严格基于 `baselineCommit..HEAD` 计算，从而避免父工作区的基线未提交修改混入 Fork 输出或远端推送。

### 任务类型、集群模式与合入策略

调用方可以将 `taskKind` 指定为 `review_fix`（传入 `findings` 时的默认值，会在创建工作树前先行校验缺陷文件路径归属）、`general_fix`（其余情况下的默认值）、`feature` 或 `refactor`。自动验证流程最多运行 `maxRounds` 轮（范围 `1` 至 `3`，默认 `2` 轮）。当变更通过验证后（结论为 `APPROVE`、无阻塞项的 `COMMENT` 或 `VERDICT: PASS`），系统会在默认的 `autoCreatePR: true` 配置下生成本地 `fix/pr-<jobId>` 分支与 `.patch` 补丁，或者在具备 Git 远端与 `gh` CLI 的环境中直接创建远端 Pull Request。在合入阶段，`mesh_merge_fork` 支持在主工作区应用 `auto`（默认）、`merge`、`pr` 与 `patch` 四种策略，同时 `PreToolUse` 护栏会阻止 Fork 会话修改所属工作树之外的文件。

| `clusterMode` | 执行模式说明 | 默认验证门禁 |
| :--- | :--- | :--- |
| `single`（默认） | 在隔离 Worktree 内由单个智能体直接执行 | 外部 `code-reviewer` |
| `team` | 按依赖图开展多智能体协作 | 外部 `code-reviewer` |
| `swarm` | 并行执行独立子任务切片 | 外部 `code-reviewer` |
| `swarm-team` | 跨模块协同的混合多智能体模式 | 内置 `claude-verifier`（`VERDICT: PASS`） |
| `ultracode` | 五阶段工程工作流执行模式 | 内置 `claude-verifier`（`VERDICT: PASS`） |

### 宿主扩展边界

上述模式中，`single` 模式直接在本仓库内独立运行，而 `team`、`swarm`、`swarm-team` 与 `ultracode` 会指示 Fork 会话读取宿主环境 `~/.gemini/config/skills/` 目录下的技能文件。自动验证阶段则会按模式调用宿主 Antigravity 环境中配置的外部 `code-reviewer` 子智能体（`single`、`team`、`swarm`），或检验内置 `claude-verifier` 子智能体输出的 `VERDICT: PASS` 结论（`swarm-team`、`ultracode`）。这些外部技能与子智能体未打包在本仓库中；如果宿主环境未安装 `code-reviewer`，调用方可以传入 `skipExternalReview: true` 以改用 `VERDICT: PASS` 内置校验。

---

## MCP 工具与常用命令行速览

### Stdio MCP 工具（`agy-session-mesh mcp-serve`）

| 工具名 | 说明 |
| :--- | :--- |
| `mesh_list_peers` | 列出同一仓库中的活跃同伴会话与项目 Fork 任务，并返回状态、集群模式、模型与思考深度及 PR 进度。 |
| `mesh_read_peer` | 读取指定同伴的 `TranscriptDigest` 摘要，或 Fork 任务的状态、模型与思考深度、评审结论、`diffStat` 与近期 DirectPipe 消息。 |
| `mesh_fork_fix` | 将脏工作区状态快照至 `fix/mesh-<jobId>` 分支，基于必填的 `model` 与 `thinkingLevel`（支持 `inherit` 真实继承父会话模型）派发带自动验证的桌面端或 CLI Fork 任务。 |
| `mesh_send_peer` | 通过 DirectPipe 在父会话与 Fork 会话间双向发送 `directive`、`question`（`waitReplySeconds` `0`–`300`）、`answer` 或 `sync` 消息。 |
| `mesh_merge_fork` | 合入已通过验证的 Fork 变更（`auto`、`merge`、`pr` 或 `patch`），默认回收 Worktree，并支持按需同时归档对话。 |
| `mesh_archive_fork` | 归档单个 Fork 分支对话（含 `descendantConversationIds`），或批量归档已结案任务（`allCompleted: true`）。 |

### 常用 CLI 命令

```sh
# 安装插件并检查运行环境
agy-session-mesh install --scope user
agy-session-mesh doctor

# 派发任务、双向通信与查询状态
agy-session-mesh fork-fix --workspace . --goal "..." --model inherit --thinking-level inherit --cluster-mode single
agy-session-mesh send --job-id mf-xxxxxxxx --kind directive --message "..."
agy-session-mesh status --workspace . --json

# 合入变更、归档对话或取消任务
agy-session-mesh merge --job-id mf-xxxxxxxx --strategy auto --archive
agy-session-mesh archive --all-completed
agy-session-mesh cancel --job-id mf-xxxxxxxx --archive
```

全部 `16` 个 CLI 命令的完整参数定义以及 `14` 个环境变量说明请参阅 [README.detail.zh-CN.md](README.detail.zh-CN.md)。

---

## 安装与相关文档

构建与运行 `agy-session-mesh` 需要 **macOS 26**、**Swift 6.2** 工具链、`git` 与 `agy` CLI（仅在创建远端 GitHub Pull Request 时需要 `gh` CLI）。本项目不依赖任何第三方 Swift 库。

```sh
make test                                      # 运行单元测试套件
make build                                     # 构建 Release 二进制至 bin/agy-session-mesh
./bin/agy-session-mesh install --scope user    # 安装运行时二进制与用户级插件
./bin/agy-session-mesh doctor                  # 校验工具链、权限、SHA-256 与存储健康度
```

默认情况下，`install --scope user` 会先备份既有插件目录再将运行时二进制与插件包部署至 `~/.gemini/config/plugins/agy-session-mesh`，而 `--scope project` 则会安装至目标仓库下的 `.agents/plugins/agy-session-mesh`（支持 `--dry-run` 与 `--check`）。如需检视或构建已归档的 `cc-haha` 版本（`session-mesh`），可以切换至对应的保留分支或发布标签：

```sh
git checkout cc-haha
git checkout cc-haha-v0.1.1
```

### 相关文档

- 详细技术手册：[README.detail.zh-CN.md](README.detail.zh-CN.md)
- 英文概览与英文技术手册：[README.md](README.md) · [README.detail.md](README.detail.md)
- 发行说明（`v2.0.0` 与 `v0.1.0`）：[RELEASE_NOTES.md](RELEASE_NOTES.md)
- 安全模型与 `PreToolUse` 护栏说明：[SECURITY.md](SECURITY.md)
- 互操作声明与开源许可证：[NOTICE](NOTICE) · [MIT License](LICENSE)
