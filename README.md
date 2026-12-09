# Agent Session Mesh (`agent-session-mesh`)

[English](README.md) | [简体中文](README.zh-CN.md) | [Release Notes](RELEASE_NOTES.md) | [Security](SECURITY.md) | [Notice](NOTICE)

Zero-dependency **Swift 6.2** cross-session coordination, isolated **Git Worktree Fork-Fix** orchestration, and native **Stdio MCP Server** tooling across the **Antigravity (`agy-session-mesh`)** and **`cc-haha` (`session-mesh`)** ecosystems.

> **Repository Evolution**: Formerly `cc-haha-session-mesh`. The `main` branch now hosts **Antigravity Session Mesh v2.0 (`agy-session-mesh`)**, while the original **`cc-haha`** implementation is preserved intact on the dedicated [`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha) branch (`cc-haha-v0.1.1` / `v0.1.0`). Internal Swift targets, CLI binary, and plugin identifiers remain `agy-session-mesh` for full backwards compatibility with local Antigravity installations.

## Ecosystem & Branch Matrix

| Branch | Target Ecosystem | Latest Tag | CLI / Runtime | Scope |
| :--- | :--- | :--- | :--- | :--- |
| **`main`** (default) | **Google Antigravity** (`agy-session-mesh`) | `v2.0.0` | `agy-session-mesh` + Native Plugin + Stdio MCP Server | Worktree peer roster, 5-mode isolated Fork-Fix, automated `code-reviewer`, direct-pipe wakeup & archive lifecycle |
| **[`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)** (archived) | **cc-haha** (`session-mesh`) | `cc-haha-v0.1.1` (`v0.1.0`) | `session-mesh` + Hooks & Skill | Same-project session discovery, context reading, native messaging & safe child-session creation |

---

## Key Capabilities (`main` — Antigravity v2.0)

1. **Worktree-Aware Peer Roster & Hook Engine**
   Responds to `SessionStart`, `PreInvocation`, `Stop`, and `PreToolUse` hooks (`hook-start` / `hook-prompt` / `hook-stop` / `hook-guard`). Unifies all worktrees of the same Git repository via `git rev-parse --git-common-dir`, injects live `[mesh-roster]` and `[mesh-fork]` context, and enforces anti-recursion, worktree write boundaries, cross-job `jobId` ownership, and anti-polling guardrails.
2. **Lossless Dirty-Tree Fork-Fix & 5-Mode Cluster Orchestration (`WorktreeManager`)**
   Snapshots dirty working trees without touching the parent index or workspace (`git stash create` + untracked file replication) into isolated worktrees under `~/.gemini/session-mesh/worktrees/` on branch `fix/mesh-<jobId>`. Supports five orchestration modes via `clusterMode`:
   - `single`: focused 1–3 file fix or scoped task (external `code-reviewer`)
   - `team`: role-separated multi-module DAG workflow (external `code-reviewer`)
   - `swarm`: parallel independent slice updates (external `code-reviewer`)
   - `swarm-team`: cross-module collaborative swarm with shared board (reuses built-in `claude-verifier`)
   - `ultracode`: high-risk core refactoring or concurrency/algorithm work (reuses built-in `claude-verifier`)
3. **Automated `code-reviewer` Re-Review Loop & Safe Integration**
   Runs read-only re-review with `AGY_CODE_REVIEW_NO_MCP=1` and automatically `--resume`s the same Fork session when `critical`/`major` blockers are found (up to 2 rounds). Verified work merges back via clean `git merge --no-ff`, lossless 3-way `patch` apply for dirty parent trees, or `gh` Pull Request (`--strategy pr`).
4. **Bidirectional Direct-Pipe Messaging & Guaranteed Active Replies**
   Combines `SendAgentMessage` and local DirectPipe to wake parent sessions whether idle or actively running. Every Fork turn guarantees an active completion/progress reply (with a `<3s` `Stop` fallback guard), paired with a mandatory Keep-or-Archive decision and one-step merge + conversation archiving (`archiveConversation: true`).
5. **Native Stdio MCP Server (`mcp-serve`)**
   Exposes 6 first-class tools directly to Antigravity sessions:
   - `mesh_list_peers` — list active same-repo sessions and running Fork jobs
   - `mesh_read_peer` — inspect peer/Fork summaries, diffs, and latest reports
   - `mesh_fork_fix` — dispatch an isolated Git Worktree Fork-Fix job with cluster mode selection
   - `mesh_send_peer` — send `question` / `answer` / `directive` / `sync` messages over DirectPipe
   - `mesh_merge_fork` — integrate a verified Fork into the parent branch (`auto` / `merge` / `patch` / `pr`) and optionally archive
   - `mesh_archive_fork` — archive completed/canceled Fork conversations individually or in bulk

## CLI Quick Reference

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

## Build, Test & Install

**Requirements**: macOS 26, Swift 6.2 toolchain, zero third-party dependencies.

```sh
make test
make build
./bin/agy-session-mesh install --scope user
./bin/agy-session-mesh doctor
agy plugin validate . --strict
```

## Using the Archived `cc-haha` Edition

If you need the original `cc-haha` desktop integration (`session-mesh` v0.1.x):

```sh
git checkout cc-haha
# or checkout the frozen archive tag:
git checkout cc-haha-v0.1.1
```

## Documentation & Legal

- Chinese documentation: [README.zh-CN.md](README.zh-CN.md)
- Release history (`v2.0.0` & `v0.1.0`): [RELEASE_NOTES.md](RELEASE_NOTES.md)
- Security & isolation boundaries: [SECURITY.md](SECURITY.md)
- Interoperability & third-party notices: [NOTICE](NOTICE)
- License: [MIT](LICENSE)
