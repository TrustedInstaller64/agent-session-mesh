# Agent Session Mesh (`agent-session-mesh`)

[简体中文](README.zh-CN.md) | [English](README.md) | [发行说明](RELEASE_NOTES.md) | [安全边界](SECURITY.md) | [声明与合规](NOTICE)

零第三方依赖的纯 **Swift 6.2** 跨会话协作、隔离 **Git Worktree Fork-Fix** 编排与原生 **Stdio MCP 服务端**，统一承载 **Antigravity (`agy-session-mesh`)** 与 **`cc-haha` (`session-mesh`)** 双生态。

> **仓库演进说明**：本仓由 `cc-haha-session-mesh` 原地重命名而来。默认 `main` 分支现为面向 Google Antigravity 的 **Antigravity Session Mesh v2.0 (`agy-session-mesh`)**；原 `cc-haha` 实现已完整归档保留至长期分支 [`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)（标签 `cc-haha-v0.1.1` / `v0.1.0`）。为确保与本机已部署插件 100% 兼容，内部 Swift Target、CLI 二进制与插件标识仍保持 `agy-session-mesh`。

## 双生态分支与版本矩阵

| 分支 | 目标生态 | 最新标签 | CLI 与运行形态 | 核心定位 |
| :--- | :--- | :--- | :--- | :--- |
| **`main`**（默认） | **Google Antigravity** (`agy-session-mesh`) | `v2.0.0` | `agy-session-mesh` + 原生插件 + Stdio MCP Server | Worktree 感知名册、五模集群隔离 Fork-Fix、自动复审、双向直达管道与保留/归档闭环 |
| **[`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)**（归档） | **cc-haha** (`session-mesh`) | `cc-haha-v0.1.1` (`v0.1.0`) | `session-mesh` + Hooks & Skill | 同项目桌面会话发现、只读上下文读取、原生消息投递与防递归安全建会话 |

---

## 核心能力（`main` — Antigravity v2.0）

1. **Worktree 感知跨会话名册与 Hook 引擎**
   毫秒级响应 `SessionStart` / `PreInvocation` / `Stop` / `PreToolUse`（`hook-start` / `hook-prompt` / `hook-stop` / `hook-guard`），通过 `git rev-parse --git-common-dir` 将同一仓库下所有隔离 Worktree 归并至统一名册，自动注入 `[mesh-roster]` 与 `[mesh-fork]` 实时状态，并在 `PreToolUse` 阶段强制执行防递归、防越权合入/归档、Worktree 写边界保护、跨任务 `jobId` 校验与反定时器轮询护栏。
2. **无损脏工作树克隆与五模集群编排（`WorktreeManager`）**
   利用 `git stash create`（对主工作区与暂存区零侵入）+ 未追踪文件复制，在 `~/.gemini/session-mesh/worktrees/` 切出独立分支 `fix/mesh-<jobId>` 建立基线提交。支持通过 `clusterMode` 按需调度五种集群模式：
   - `single`：1–3 文件明确修复或独立小需求（外部 `code-reviewer` 复审）
   - `team`：职责分明、含 DAG 依赖的多模块协作（外部 `code-reviewer` 复审）
   - `swarm`：高度平行的多切片并发改造（外部 `code-reviewer` 复审）
   - `swarm-team`：跨模块强耦合公告板协同蜂群（复用内置 `claude-verifier`，免重复复审）
   - `ultracode`：高风险核心重构与复杂并发/算法攻关（复用内置 `claude-verifier`，免重复复审）
3. **修复 ↔ `code-reviewer` 自动二次复审与多策略合入**
   修复完成后自动在 `AGY_CODE_REVIEW_NO_MCP=1` 零 MCP 干扰的只读环境下执行复审；命中 `critical` / `major` 阻塞项时自动 `--resume` 同一 Fork 会话重修（最多 2 轮）。终审通过后支持干净分支 `git merge --no-ff`、脏主树无损 `--check --3way` 增量补丁回写（`patch`），以及远端仓库 `gh` 提 PR（`pr`）。
4. **双向穿透实时管道与必达主动回复**
   结合 `SendAgentMessage` 与本地 DirectPipe 实现对工作态/空闲态主会话的双穿透实时唤醒；全流程写死 Fork 完成主动回传（配 `<3s` `Stop` Hook 保底补投）以及“主会话每次收到回复后必决【保留】或【归档】”机制，支持一步合入并归档对话（`archiveConversation: true`）。
5. **原生 Stdio MCP 服务端（`mcp-serve`）**
   向主会话直接暴露 6 个原生工具：
   - `mesh_list_peers` — 查询同仓库活跃 Peer 会话与 Fork 任务状态
   - `mesh_read_peer` — 读取指定 Peer 或 Fork 的摘要、变更统计与最新报告
   - `mesh_fork_fix` — 派发隔离 Git Worktree Fork-Fix 任务并选择五模集群策略
   - `mesh_send_peer` — 通过双向直达管道发送 `question` / `answer` / `directive` / `sync` 消息
   - `mesh_merge_fork` — 将验收通过的 Fork 合入主分支（`auto` / `merge` / `patch` / `pr`）并可选一步归档
   - `mesh_archive_fork` — 按任务或按项目批量安全归档已完成的 Fork 分支对话

## CLI 常用命令

```sh
agy-session-mesh install [--dry-run | --check] [--scope user|project]
agy-session-mesh uninstall [--dry-run | --check] [--scope user|project]
agy-session-mesh doctor
agy-session-mesh mcp-serve
agy-session-mesh fork-fix [--input-json <path|->] [--workspace <path>] [--goal <text>] [--task-kind <k>] [--cluster-mode <m>] [--wait]
agy-session-mesh send [--job-id <id> | --target-id <id>] [--message <text>] [--kind <k>] [--reply-to <msgId>] [--delivery direct|when_idle] [--wait-reply <sec>]
agy-session-mesh merge --job-id <id> [--strategy auto|merge|pr|patch] [--pr-title <t>] [--keep-worktree] [--force] [--archive]
agy-session-mesh archive [--job-id <id> | --all-completed] [--workspace <path>] [--cid <cid>] [--force]
agy-session-mesh cancel --job-id <id> [--archive]
agy-session-mesh status [--job-id <id>] [--cid <cid>] [--workspace <path>] [--json]
```

## 构建、测试与安装

**环境要求**：macOS 26、Swift 6.2 工具链、零第三方依赖。

```sh
make test
make build
./bin/agy-session-mesh install --scope user
./bin/agy-session-mesh doctor
agy plugin validate . --strict
```

## 使用归档的 `cc-haha` 版本

如需使用原版 `cc-haha` 桌面端集成（`session-mesh` v0.1.x），直接切换至归档分支或标签即可：

```sh
git checkout cc-haha
# 或检出冻结归档标签：
git checkout cc-haha-v0.1.1
```

## 相关文档与许可

- 英文主页：[README.md](README.md)
- 完整发行说明（`v2.0.0` 与 `v0.1.0`）：[RELEASE_NOTES.md](RELEASE_NOTES.md)
- 安全边界与权限隔离：[SECURITY.md](SECURITY.md)
- 互操作与第三方许可声明：[NOTICE](NOTICE)
- 开源许可证：[MIT](LICENSE)
