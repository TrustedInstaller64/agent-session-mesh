# Agent Session Mesh (`agent-session-mesh`)

[简体中文](README.zh-CN.md) | [Detailed Reference](README.detail.md) | [Release Notes](RELEASE_NOTES.md) | [Security](SECURITY.md) | [Notice](NOTICE) | [License](LICENSE)

## Overview

`agent-session-mesh` is a zero-dependency **Swift 6.2** (Swift 5 language mode, macOS 26) multi-session coordinator for concurrent AI coding sessions in the same Git repository. When multiple coding tasks run in parallel inside one repository, uncommitted edits can overwrite each other or interrupt the main workspace.

This tool addresses that coordination problem by discovering active peer sessions, isolating task execution in separate Git worktrees, verifying diffs before integration, and managing message delivery and branch cleanup between parent and worker conversations.

| Branch | Ecosystem | Latest Tag | Runtime & Compatibility |
| :--- | :--- | :--- | :--- |
| **`main`** (default) | **Google Antigravity** (`agy-session-mesh`) | `v2.0.0` | Provides the `agy-session-mesh` CLI, native plugin, Stdio MCP server (`mcp-serve`), and 4 lifecycle hooks. |
| **[`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)** (archived) | **cc-haha** (`session-mesh`) | `cc-haha-v0.1.1` / `v0.1.0` | Preserves the archived `cc-haha` desktop integration (`session-mesh` CLI, 5 hooks, and skill). |

For backwards compatibility on `main`, the compiled binary, Swift targets, plugin identifier, and `~/.gemini/session-mesh/` runtime paths retain the `agy-session-mesh` naming used by existing Antigravity installations.

---

## How It Works

The coordinator keeps the parent workspace unchanged while a dedicated Fork branch conversation executes, verifies, and prepares changes for parent review.

```mermaid
flowchart LR
    Main["Main Session (Parent Workspace)"] -->|"mesh_fork_fix"| Snapshot["Worktree Snapshot (fix/mesh-jobId)"]
    Snapshot -->|"TranscriptDigest"| Fork["Fork Branch Conversation"]
    Fork <-->|"DirectPipe Q&A and Sync"| Main
    Fork -->|"baselineCommit..HEAD"| Gate["Verification Gate"]
    Gate -->|"Rework within maxRounds"| Fork
    Gate -->|"Report"| Decision["Main Review, Merge, and Archive"]
```

During `SessionStart` and `PreInvocation`, the hooks resolve the canonical repository root via `git rev-parse --git-common-dir` and inject a `[mesh-roster]` summary listing up to `8` active peer sessions within a 2-hour window and up to `4` active Fork jobs. When the parent session dispatches non-trivial work through `mesh_fork_fix`, `WorktreeManager` clones any uncommitted changes into an isolated worktree without modifying the parent working tree or index, and launches a Fork conversation seeded with parent context.

While the Fork runs, the parent session stays free in the main workspace, and both conversations MAY exchange messages over DirectPipe without timer polling. Once finished edits pass the automated verification gate scoped to `baselineCommit..HEAD`, the Fork sends a completion report so the parent session can inspect the diff summary, integrate approved changes, and decide whether to retain or archive the Fork conversation.

---

## Fork Branch Conversations & Live Collaboration

### Desktop Conversation Creation, True Model Inheritance & CLI Fallback

By default, when the local Antigravity Language Server is reachable and `AGY_SESSION_MESH_FORCE_CLI` is not `"1"`, the runner creates a visible Fork branch conversation titled `🌿 [Fork mf-xxxx] <title>` in the same project. It seeds that conversation with a condensed parent summary from `TranscriptDigest` (recent user goals and latest assistant conclusions, up to `1,800` characters by default).

Enabling a Fork MUST explicitly specify the model and thinking level in user confirmation prompts, `mesh_fork_fix` required parameters (`model` and `thinkingLevel`), and dispatch notifications. `ModelSpecResolver` normalizes official model IDs, family shorthands, human-readable display names, and thinking levels (`low` / `medium` / `high` / `xhigh` / `inherit`, automatically clamping `xhigh` to `high` for Carbon and Claude) into valid space-free official IDs. Passing `model: "inherit"` invokes `TranscriptDigest.extractLatestModelSpec` over the trailing `256 KiB` of the parent's `transcript.jsonl` to inherit single-model or dual-model `orchestrator:<planner>+<executor>` specs (safely falling back to `gemini-4-carbon-high` when no local transcript exists)—preventing `CreateConversation` from omitting `model` and falling back to the server default `flash` (Hydrogen)—while surfacing the resolved model and thinking level across dispatch notices, progress logs, prompts, `mesh_list_peers`, `mesh_read_peer`, and completion reports.

If the desktop Language Server is unreachable or `AGY_SESSION_MESH_FORCE_CLI=1` is set, the runner executes the task through the headless `agy` CLI instead. Manual cancellation in the desktop UI (`RUN_STATE_CANCELLING`) pauses the job in `needs_attention` while preserving all edits inside the isolated worktree.

### Bidirectional DirectPipe Messaging

During execution, the parent conversation and the Fork conversation exchange `directive`, `question`, `answer`, and `sync` messages through `mesh_send_peer`. Delivery relies on Language Server RPC (`SendAgentMessage`, falling back to `SendUserCascadeMessage`) paired with per-conversation JSONL mailboxes under `~/.gemini/session-mesh/state/pipes/`. By default, `delivery` is set to `"direct"`, which delivers messages between running steps or wakes an idle session; callers MAY also specify `"when_idle"`.

When a Fork conversation encounters an ambiguity, it MAY send a `question` (`targetId: "parent"` with `jobId`) and set `waitReplySeconds` (`1` to `300` seconds; `0` by default) to pause and receive the parent conversation's `answer` within the same step. After dispatching `mesh_fork_fix` with default `wait: false`, a top-level parent session SHOULD end its turn and wait for automatic wakeup because `PreToolUse` denies `schedule` polling timers targeting active Fork jobs. If a Fork turn finishes without an explicit `sync` message, the `Stop` hook extracts the latest substantive reply from `transcript.jsonl` and forwards it to the parent conversation.

### Parent-Controlled Retention & Conversation Archiving

Fork conversations MUST NOT spawn nested forks, merge code, or archive themselves, because `PreToolUse` (`hook-guard`) and runtime guards deny `mesh_fork_fix`, `mesh_merge_fork`, and `mesh_archive_fork` inside Fork sessions and their subagents. After receiving any Fork reply, the parent conversation MUST explicitly decide how to handle that Fork:

- **Retention**: If follow-up `directive` instructions are needed or unmerged worktree changes remain, the parent conversation SHOULD retain the Fork conversation for continued execution.
- **One-step merge and archive**: If changes are approved and no follow-up is needed, the parent conversation MAY call `mesh_merge_fork(..., archiveConversation: true)` (or CLI `merge --archive`) to integrate code, clean up the worktree, and archive the conversation together.
- **Standalone and batch archiving**: If no code merge is needed or jobs have already concluded, the parent conversation MAY call `mesh_archive_fork` for a single job (`jobId`, accepting `force: true` for non-terminal desktop conversations) or in batch mode (`allCompleted: true`), which cascades across `descendantConversationIds` while refusing forced archiving if background worker processes (`workerPid` or `childPid`) are still alive.

---

## Workspace Isolation, Execution Modes & Verification

### Lossless Dirty-Tree Snapshot

`WorktreeManager` prepares an isolated branch `fix/mesh-<jobId>` under `~/.gemini/session-mesh/worktrees/` before the Fork executes. It captures uncommitted tracked modifications via `git stash create`, copies untracked files up to `10 MiB` (`maxUntrackedFileSize`), and mirrors tracked deletions into a local `baselineCommit`, leaving the parent working tree and index unchanged. All diffs, verification checks, exported `.patch` files, and clean PR branches (`fix/pr-<jobId>`) are computed strictly across `baselineCommit..HEAD` so uncommitted parent edits never leak into Fork output or remote pushes.

### Task Kinds, Cluster Modes & Integration

Callers MAY specify `taskKind` as `review_fix` (default when `findings` are supplied, validating paths against the target repository before worktree creation), `general_fix` (default otherwise), `feature`, or `refactor`. Verification runs for up to `maxRounds` (`1` to `3`, default `2`), after which an approved job (`APPROVE`, non-blocking `COMMENT`, or `VERDICT: PASS`) prepares a local `fix/pr-<jobId>` branch and `.patch` or opens a remote PR if `autoCreatePR` is enabled (default `true`) and `gh` plus a Git remote are available. Integration via `mesh_merge_fork` supports `auto` (default), `merge`, `pr`, and `patch` strategies, while `PreToolUse` guards block Fork writes outside the assigned worktree.

| `clusterMode` | Execution Pattern | Default Verification Gate |
| :--- | :--- | :--- |
| `single` (default) | Single-agent execution inside the isolated worktree | External `code-reviewer` |
| `team` | Dependency-ordered multi-agent coordination | External `code-reviewer` |
| `swarm` | Parallel independent worker execution | External `code-reviewer` |
| `swarm-team` | Coupled cross-module agent collaboration | Built-in `claude-verifier` (`VERDICT: PASS`) |
| `ultracode` | Five-stage workflow execution | Built-in `claude-verifier` (`VERDICT: PASS`) |

### Host Extension Boundary

The `single` mode executes directly within this package, whereas `team`, `swarm`, `swarm-team`, and `ultracode` instruct the Fork session to read host skills located under `~/.gemini/config/skills/`. Automated verification invokes either the external `code-reviewer` subagent (`single`, `team`, `swarm`) or evaluates `VERDICT: PASS` output from the built-in `claude-verifier` subagent (`swarm-team`, `ultracode`) configured in the host Antigravity environment. Those host skills and subagents are not bundled in this repository; if `code-reviewer` is not installed, callers MAY pass `skipExternalReview: true` to evaluate `VERDICT: PASS` completion output instead.

---

## MCP Tools & CLI Quick Reference

### Stdio MCP Tools (`agy-session-mesh mcp-serve`)

| Tool | Description |
| :--- | :--- |
| `mesh_list_peers` | Lists active same-repo peer sessions and project Fork jobs, including state, cluster mode, model & thinking level, and PR status. |
| `mesh_read_peer` | Reads a peer's `TranscriptDigest` summary or a Fork job's status, model & thinking level, review verdict, `diffStat`, and recent DirectPipe messages. |
| `mesh_fork_fix` | Snapshots dirty workspace state onto `fix/mesh-<jobId>` and dispatches a desktop or CLI Fork job with required `model` and `thinkingLevel` (`inherit` supported) and automated verification. |
| `mesh_send_peer` | Exchanges `directive`, `question` (`waitReplySeconds` `0`–`300`), `answer`, or `sync` messages over DirectPipe. |
| `mesh_merge_fork` | Integrates a verified Fork (`auto`, `merge`, `pr`, or `patch`), reclaims the worktree unless `keepWorktree` is set, and optionally archives. |
| `mesh_archive_fork` | Archives a single Fork conversation (including `descendantConversationIds`) or batch-archives completed jobs (`allCompleted: true`). |

### Primary CLI Commands

```sh
# Install and verify environment health
agy-session-mesh install --scope user
agy-session-mesh doctor

# Dispatch, message, and inspect Fork jobs
agy-session-mesh fork-fix --workspace . --goal "..." --model inherit --thinking-level inherit --cluster-mode single
agy-session-mesh send --job-id mf-xxxxxxxx --kind directive --message "..."
agy-session-mesh status --workspace . --json

# Integrate, archive, or cancel Fork jobs
agy-session-mesh merge --job-id mf-xxxxxxxx --strategy auto --archive
agy-session-mesh archive --all-completed
agy-session-mesh cancel --job-id mf-xxxxxxxx --archive
```

Full parameter schemas for all `16` CLI commands and `14` environment variables are documented in [README.detail.md](README.detail.md).

---

## Installation & Documentation

Building and running `agy-session-mesh` requires **macOS 26**, the **Swift 6.2** toolchain, `git`, and the `agy` CLI (`gh` CLI is optional and used only when publishing remote GitHub pull requests). The package has zero third-party Swift dependencies.

```sh
make test                                      # Run unit tests
make build                                     # Build release binary to bin/agy-session-mesh
./bin/agy-session-mesh install --scope user    # Install runtime binary and user-scoped plugin
./bin/agy-session-mesh doctor                  # Verify toolchain, permissions, SHA-256, and stores
```

By default, `install --scope user` deploys the runtime binary and plugin bundle into `~/.gemini/config/plugins/agy-session-mesh`, while `--scope project` installs into `.agents/plugins/agy-session-mesh` inside a repository (backing up any existing plugin directory first, with `--dry-run` and `--check` supported). To inspect or build the archived `cc-haha` edition (`session-mesh`), switch to its preserved branch or release tag:

```sh
git checkout cc-haha
git checkout cc-haha-v0.1.1
```

### Related Documentation

- Detailed technical reference: [README.detail.md](README.detail.md)
- Simplified Chinese overview and reference: [README.zh-CN.md](README.zh-CN.md) · [README.detail.zh-CN.md](README.detail.zh-CN.md)
- Release history (`v2.0.0` and `v0.1.0`): [RELEASE_NOTES.md](RELEASE_NOTES.md)
- Security model and `PreToolUse` guardrails: [SECURITY.md](SECURITY.md)
- Interoperability notices and license: [NOTICE](NOTICE) · [MIT License](LICENSE)
