# v2.0.0

[中文](#中文-v200) | [English](#english-v200)

## 中文 {#中文-v200}

仓库正式演进并更名为 **`agent-session-mesh`**，覆盖 **Google Antigravity (`agy-session-mesh`)** 与 **`cc-haha` (`session-mesh`)** 双生态。`main` 主线全面升级为 **Antigravity Session Mesh v2.0**；原 `cc-haha` 实现已完整冻结归档于长期分支 **`cc-haha`** 与标签 **`cc-haha-v0.1.1`**（原 `v0.1.0` 标签保持不变）。

### 核心升级

- **零第三方依赖 Swift 6.2 原生插件与 Stdio MCP 服务端**：内建 `mcp-serve`，向主会话暴露 6 个原生工具：`mesh_list_peers`、`mesh_read_peer`、`mesh_fork_fix`、`mesh_send_peer`、`mesh_merge_fork`、`mesh_archive_fork`；CLI 二进制与插件标识继续保持 `agy-session-mesh`，100% 兼容既有部署环境。
- **Worktree 感知跨会话名册与 Hook 引擎**：支持 `hook-start`、`hook-prompt`、`hook-stop`、`hook-guard`，通过 `git rev-parse --git-common-dir` 聚合同一仓库下所有隔离 Worktree 的活跃会话。
- **无损脏工作树隔离 Fork-Fix 与五模集群编排**：支持 `single`、`team`、`swarm`、`swarm-team`、`ultracode` 五种集群模式；使用 `git stash create` + 未追踪文件复制无损克隆主树至独立分支 `fix/mesh-<jobId>`；支持干净 `merge`、无损 3-way `patch` 回写与 `gh` `pr` 提交。
- **自动 `code-reviewer` 二次复审与回环修复**：在 `AGY_CODE_REVIEW_NO_MCP=1` 只读环境下自动复审 Fork 改动，检出 `critical`/`major` 问题时自动 `--resume` 同一 Fork 会话修复；`swarm-team` 与 `ultracode` 模式自动复用内置 `claude-verifier` 免重复复审。
- **双向穿透实时管道与必达主动回复**：结合 `SendAgentMessage` 与本地 DirectPipe，实现工作态/空闲态主分支双穿透实时唤醒；内建 `<3s` `Stop` 补投防漏信机制与“主会话每次收到回复后必决保留或归档”全流程规范，支持一步合入并归档（`archiveConversation: true`）及批量/单条归档清理。
- **严格测试与安全护栏**：`PreToolUse` 护栏覆盖防递归、防越权合入/归档、Worktree 写边界、跨任务 `jobId` 校验与反定时器轮询；配套 52 项单元测试覆盖核心状态机、归档安全与资产一致性。

### 构建与安装

```sh
make test
make build
./bin/agy-session-mesh install --scope user
./bin/agy-session-mesh doctor
agy plugin validate . --strict
```

### 要求

- macOS 26
- Swift 6.2 工具链
- 零第三方依赖

### 分支归档说明

- **`main` 分支（Tag `v2.0.0`）**：Antigravity Session Mesh v2.0（`agy-session-mesh`）。
- **`cc-haha` 分支（Tag `cc-haha-v0.1.1` / `v0.1.0`）**：原 `cc-haha` 生态实现（`session-mesh`），代码与文档原样归档保留。

---

## English {#english-v200}

This repository has evolved and been renamed to **`agent-session-mesh`**, unifying interoperability lineage across **Google Antigravity (`agy-session-mesh`)** and **`cc-haha` (`session-mesh`)**. The `main` branch now tracks **Antigravity Session Mesh v2.0**, while the original `cc-haha` implementation is preserved intact on the long-lived **`cc-haha`** branch and tag **`cc-haha-v0.1.1`** (alongside the original `v0.1.0` tag).

### Highlights

- **Zero-Dependency Swift 6.2 Native Plugin & Stdio MCP Server**: Built-in `mcp-serve` exposing 6 tools (`mesh_list_peers`, `mesh_read_peer`, `mesh_fork_fix`, `mesh_send_peer`, `mesh_merge_fork`, `mesh_archive_fork`). The CLI executable, Swift target, and plugin ID remain `agy-session-mesh` for 100% compatibility with existing local deployments.
- **Worktree-Aware Peer Roster & Hook Engine**: `hook-start`, `hook-prompt`, `hook-stop`, and `hook-guard` unify all worktree sessions belonging to the same repository via `git rev-parse --git-common-dir`.
- **Lossless Dirty-Tree Fork-Fix & Five-Mode Cluster Orchestration**: Supports `single`, `team`, `swarm`, `swarm-team`, and `ultracode` cluster modes, lossless dirty-tree cloning via `git stash create` + untracked file sync onto `fix/mesh-<jobId>`, and flexible integration (`merge`, 3-way `patch`, or `pr`).
- **Automated `code-reviewer` Re-Review Loop**: Runs read-only re-review with `AGY_CODE_REVIEW_NO_MCP=1` and auto-resumes the same Fork session on `critical`/`major` findings (`swarm-team` and `ultracode` reuse their built-in `claude-verifier`).
- **Bidirectional Direct-Pipe Messaging & Guaranteed Active Replies**: Combines `SendAgentMessage` with local DirectPipe for live wakeup of both working and idle parent sessions, backed by a `<3s` `Stop` fallback delivery guard, explicit Keep-or-Archive workflow after every Fork reply, and one-step merge + archive (`archiveConversation: true`).
- **Guardrails & Verification**: `PreToolUse` enforces anti-recursion, merge/archive authority, worktree write boundaries, cross-job `jobId` validation, and anti-polling guards, backed by 52 unit tests.

### Build & Install

```sh
make test
make build
./bin/agy-session-mesh install --scope user
./bin/agy-session-mesh doctor
agy plugin validate . --strict
```

### Requirements

- macOS 26
- Swift 6.2 toolchain
- Zero third-party dependencies

### Branch Archive Map

- **`main` (Tag `v2.0.0`)**: Antigravity Session Mesh v2.0 (`agy-session-mesh`).
- **`cc-haha` (Tags `cc-haha-v0.1.1`, `v0.1.0`)**: Archived `cc-haha` edition (`session-mesh`).

---

# v0.1.0

[中文](#中文) | [English](#english)

## 中文

首个可用版本。目标很窄：同一项目的 cc-haha 桌面会话能互相发现、读取上下文、发消息，并能安全地新建会话。

### 包含

- `session-mesh` CLI：安装、卸载、`doctor` 自检、内部 hook 入口。
- 5 个 hooks：SessionStart、UserPromptSubmit、Stop、SessionEnd、PreToolUse。
- 同项目名册：2 小时窗口、最多 8 个 peer；排除子会话和 cc-haha 生成的 worktree 子会话。
- PreToolUse 防递归：子会话调用 `CreateSession` / `CreateSessions` 会被拒绝；依赖 `state.json`，缺失时 fail-open。
- 项目级或用户级安装；settings 合并前备份，二进制、skill 和名册写入均为原子操作。
- 会话策略 skill 和新建会话模板（八段提示词、每请求最多 2 个、模型卡由用户确认）。

### 安装

```sh
swift build -c release
./.build/release/session-mesh install --dry-run
./.build/release/session-mesh install --scope project
./.build/release/session-mesh doctor
```

已打开的会话需要打开一次 `/hooks`，或在仓库内新建会话，才能加载新 hooks。

### 要求

- macOS 26
- Swift 6.2 工具链
- 零第三方依赖

### 已知限制

- 没有文件 inbox；只使用原生 `SendSessionMessage`。
- idle / stopped 目标的完整投递矩阵和跨项目投递未验证。
- 名册依赖 cc-haha 的非公开 API、`state.json` 和会话索引，版本升级可能失效。
- 防递归 hook 不是安全边界；禁用 hooks 即可绕过。
- Ollama `qwen3.5:0.8b-mlx` 在当前工具集下首轮提示词超过上下文上限，暂不可用。

### 许可证

MIT。见仓库根目录 `LICENSE`。本项目是独立工具，不包含 cc-haha 代码；cc-haha 自身许可与商业使用限制见 `NOTICE`。

## English

First usable release. The scope is narrow: cc-haha desktop sessions in the same project can find each other, read context, send messages, and start new sessions safely.

### Included

- `session-mesh` CLI: install, uninstall, `doctor`, and internal hook entry points.
- Five hooks: SessionStart, UserPromptSubmit, Stop, SessionEnd, PreToolUse.
- Same-project roster: two-hour window, at most eight peers; child sessions and cc-haha-generated worktree children are excluded.
- PreToolUse recursion guard: child sessions are denied when they call `CreateSession` or `CreateSessions`. It reads `state.json` and fails open when the file is unavailable.
- Project or user scope install. Settings are backed up before merging; binary, skill, and roster writes are atomic.
- Session policy skill and a new-session template: eight-section prompt, at most two sessions per request, user-confirmed model card.

### Install

```sh
swift build -c release
./.build/release/session-mesh install --dry-run
./.build/release/session-mesh install --scope project
./.build/release/session-mesh doctor
```

Open `/hooks` once, or start a new session in the repo, so already-open sessions pick up the new hooks.

### Requirements

- macOS 26
- Swift 6.2 toolchain
- No third-party dependencies

### Known limitations

- No file inbox; transport uses the native `SendSessionMessage` only.
- The full delivery matrix for idle and stopped targets, and cross-project delivery, are unverified.
- The roster depends on private cc-haha interfaces, `state.json`, and the session index; version upgrades may break it.
- The recursion guard is not a security boundary. Disabling hooks bypasses it.
- With the current tool set, an Ollama `qwen3.5:0.8b-mlx` child session exceeds the context limit on its first prompt and is not usable yet.

### License

MIT. See `LICENSE` at the repository root. This project is an independent tool and does not include cc-haha code; cc-haha's own license and commercial-use terms are in `NOTICE`.
