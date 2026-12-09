# Security Boundaries / 安全边界

[中文](#中文) | [English](#english)

---

## 中文

本文档说明 **Agent Session Mesh v2.0（`main` 分支，`agy-session-mesh` 面向 Antigravity）** 的安全边界、权限隔离、不可信数据处理与已知限制。
原 `cc-haha` 生态实现（`session-mesh` v0.1.x）已完整归档至 [`cc-haha` 分支](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)，其安全边界请见 [`cc-haha` 分支的 `SECURITY.md`](https://github.com/TrustedInstaller64/agent-session-mesh/blob/cc-haha/SECURITY.md)。

### 1. 本地回环通信与无静默外网访问

- 运行时仅访问本机回环 Antigravity Language Server 与本机 DirectPipe 存储，会话标题、任务摘要、消息与复审报告均留在本机。
- 本工具不会主动上传任何仓库代码或对话内容；仅当用户显式调用 `mesh_merge_fork` / `merge --strategy pr` 时，才调用本机已登录的 `gh` CLI 创建 Pull Request。

### 2. 文件系统权限与原子写入

- 运行时目录位于 `~/.gemini/session-mesh/`（含 `worktrees/`、`jobs/`、`pipes/`、`logs/` 等），目录权限严格设为 `0700`，状态与消息文件权限设为 `0600`。
- 所有任务状态、名册及管道记录均采用排他文件锁 + 临时文件原子重命名写入，避免多会话并发读写损坏。
- `install` / `uninstall` 修改本地配置前会先执行备份，支持 `--dry-run` / `--check` 预检及可逆回滚。

### 3. `PreToolUse` 防越权、防递归与 Worktree 隔离护栏

- **防递归与防越权合入/归档**：Fork 子会话中调用 `mesh_fork_fix`、`mesh_merge_fork`、`mesh_archive_fork` 时由 `hook-guard` 直接拒绝，确保只有顶层主会话能派生、合入或归档分支。
- **Worktree 写边界保护**：Fork 子会话对隔离 Worktree 之外路径发起写操作时触发拦截，防止污染主工作区。
- **跨任务 `jobId` 归属校验**：拦截跨任务伪造或串线的 `mesh_send_peer` 调用，确保消息仅在合法父子会话间路由。
- **反轮询护栏**：拦截主会话创建定时器（`schedule`）反复轮询 `mesh_read_peer` / `mesh_list_peers`，强制走事件驱动实时唤醒。
- **存活进程归档保护**：`mesh_archive_fork` / `archive` 归档前会检查关联后台编排进程是否仍存活，存活状态下默认拒绝归档（除非显式传入 `--force`）。
- **边界声明**：`PreToolUse` Hooks 属于协作与防呆护栏而非操作系统级强制沙箱；若手动禁用 Hooks 则护栏不生效。

### 4. 不可信数据隔离与脱敏

- 来自其他 Peer 会话与 Fork 子会话的转录摘要、消息正文及复审结论一律视为**不可信数据**，经控制字符清理、长度裁剪与 `Redaction` 敏感信息脱敏后注入上下文，不触发隐式权限提升或配置修改。
- 复审阶段（`code-reviewer`）显式设置 `AGY_CODE_REVIEW_NO_MCP=1`，以纯只读、零外部 MCP 工具干扰的方式执行。

### 5. 许可证与漏洞报告

- 本仓库代码采用 **MIT License**（见 [LICENSE](LICENSE)），零第三方依赖；互操作与第三方许可声明见 [NOTICE](NOTICE)。
- 请勿在公开 Issue 中粘贴会话正文、访问 Token、凭据或个人本机隐私路径；报告安全问题请先脱敏并附带版本/Commit、复现步骤与影响面。

---

## English

This document describes the security boundaries, isolation controls, untrusted-data handling, and known limitations of **Agent Session Mesh v2.0 (`main` branch, `agy-session-mesh` for Antigravity)**.
For the archived `cc-haha` edition (`session-mesh` v0.1.x), see [`SECURITY.md` on the `cc-haha` branch](https://github.com/TrustedInstaller64/agent-session-mesh/blob/cc-haha/SECURITY.md).

### 1. Local Loopback Only

- Runtime discovery and messaging communicate exclusively with the local loopback Antigravity Language Server and local DirectPipe storage. Session titles, summaries, and messages remain on the local machine.
- No repository data or conversation content is transmitted externally unless the user explicitly runs `mesh_merge_fork` / `merge --strategy pr`, which delegates PR creation to the locally authenticated `gh` CLI.

### 2. Filesystem Permissions & Atomic Persistence

- Runtime state under `~/.gemini/session-mesh/` uses `0700` directories and `0600` files.
- Roster, job, and pipe updates use exclusive file locks combined with atomic write-and-rename operations to prevent corruption under concurrent sessions.
- `install` and `uninstall` back up target configuration before writing and support `--dry-run` / `--check` inspection.

### 3. `PreToolUse` Guardrails & Isolation Boundaries

- **Anti-Recursion & Merge/Archive Authority**: `hook-guard` denies `mesh_fork_fix`, `mesh_merge_fork`, and `mesh_archive_fork` inside Fork child sessions so only the parent session can dispatch, merge, or archive forks.
- **Worktree Write Boundary**: Fork sessions are guarded against mutating files outside their assigned isolated Git worktree.
- **Cross-Job Identity Check**: `mesh_send_peer` validates `jobId` ownership to prevent cross-task spoofing or crosstalk.
- **Anti-Polling Guard**: Denies timer-based polling (`schedule`) against `mesh_read_peer` / `mesh_list_peers` in parent sessions in favor of reactive direct-pipe wakeup.
- **Live-Process Archive Guard**: Archiving blocks while an orchestrator/worker process for that job is still running unless `--force` is explicitly provided.
- **Scope Caveat**: Hooks are operational guardrails, not an OS-level sandbox; disabling hooks bypasses them.

### 4. Untrusted Data & Redaction

- Peer transcripts, Fork messages, and review outputs are treated strictly as **untrusted data**. Content is sanitized, truncated, and passed through `Redaction` before context injection and never triggers implicit privilege escalation or settings mutation.
- Automated `code-reviewer` passes run read-only with `AGY_CODE_REVIEW_NO_MCP=1` to eliminate unintended tool side effects.

### 5. License & Reporting

- Licensed under **MIT** (see [LICENSE](LICENSE)) with zero third-party dependencies. See [NOTICE](NOTICE) for interoperability and third-party license notices.
- Do not post raw session transcripts, tokens, secrets, or sensitive local paths in public issues. Redact sensitive details and include the commit/tag, reproduction steps, and impact when reporting issues.
