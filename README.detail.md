# Agent Session Mesh — Detailed Technical Reference (`agent-session-mesh`)

[Overview (English)](README.md) | [详细技术手册 (简体中文)](README.detail.zh-CN.md) | [Release Notes](RELEASE_NOTES.md) | [Security](SECURITY.md) | [Notice](NOTICE) | [License](LICENSE)

Zero-dependency **Swift 6.2** (Swift 5 language mode, macOS 26) multi-session coordination, lossless dirty-tree **Git Worktree Fork-Fix** orchestration, bidirectional **DirectPipe** messaging, and native **Stdio MCP Server** tooling across the **Google Antigravity (`agy-session-mesh`)** and **`cc-haha` (`session-mesh`)** ecosystems.

---

## Table of Contents

1. [Overview & Dual-Ecosystem Repository Lineage](#1-overview--dual-ecosystem-repository-lineage)
2. [High-Level Architecture & 10-State Job Lifecycle](#2-high-level-architecture--10-state-job-lifecycle)
3. [Worktree-Aware Peer Roster & Hook Engine](#3-worktree-aware-peer-roster--hook-engine)
4. [Lossless Dirty-Tree Isolation (`WorktreeManager`)](#4-lossless-dirty-tree-isolation-worktreemanager)
5. [Dual-Mode Fork Execution & Model / Orchestrator Routing](#5-dual-mode-fork-execution--model--orchestrator-routing)
6. [Task Kinds, 5-Mode Cluster Orchestration & Verification Deduplication](#6-task-kinds-5-mode-cluster-orchestration--verification-deduplication)
7. [Dual-Engine Bidirectional Direct-Pipe Messaging & Guaranteed Active Replies](#7-dual-engine-bidirectional-direct-pipe-messaging--guaranteed-active-replies)
8. [Clean PR Preparation, 4-Strategy Integration & Keep-or-Archive Lifecycle](#8-clean-pr-preparation-4-strategy-integration--keep-or-archive-lifecycle)
9. [Defense-in-Depth Security & `PreToolUse` Guardrails](#9-defense-in-depth-security--pretooluse-guardrails)
10. [Complete Native Stdio MCP Server Reference](#10-complete-native-stdio-mcp-server-reference)
11. [Complete CLI Reference, Installer Scopes & `doctor` Integrity Checks](#11-complete-cli-reference-installer-scopes--doctor-integrity-checks)
12. [Environment Variables, Runtime Directory Layout & Build/Test Workflow](#12-environment-variables-runtime-directory-layout--buildtest-workflow)

---

## 1. Overview & Dual-Ecosystem Repository Lineage

**Agent Session Mesh** enables concurrent AI coding sessions in the same Git repository to discover one another, isolate non-trivial edits in clean or dirty-snapshotted Git worktrees, communicate synchronously or asynchronously over a crash-safe bidirectional message pipe, pass automated verification gates, and merge verified results back into `main` without polluting the parent workspace.

### Repository Evolution & Branch Matrix

Formerly published as `cc-haha-session-mesh`, this repository now hosts **`agent-session-mesh`** across two distinct ecosystem lineages:

| Branch | Target Ecosystem | Latest Tag | Runtime & Surface | Core Scope |
| :--- | :--- | :--- | :--- | :--- |
| **`main`** (default) | **Google Antigravity** (`agy-session-mesh`) | `v2.0.0` | `agy-session-mesh` CLI + Native Plugin + Stdio MCP Server + 4 Hooks | Worktree-aware roster, lossless dirty-tree Fork-Fix, 5-mode cluster orchestration, GUI/CLI dual-mode runner, automated `code-reviewer` / `claude-verifier` gates, bidirectional DirectPipe, Keep-or-Archive lifecycle |
| **[`cc-haha`](https://github.com/TrustedInstaller64/agent-session-mesh/tree/cc-haha)** (archived) | **cc-haha** (`session-mesh`) | `cc-haha-v0.1.1` / `v0.1.0` | `session-mesh` CLI + 5 Hooks + Skill | 2-hour 8-peer same-project roster via local API & `state.json`, read-only `ReadSession`, native `SendSessionMessage` / `WaitSessions` (no file inbox), 8-section spawn template, `PreToolUse` blocking recursive `CreateSession` / `CreateSessions` |

> **Backwards-Compatibility Guarantee on `main`**: Although the repository is named `agent-session-mesh`, the Swift package/target (`agy-session-mesh`, `SessionMeshCore`), compiled executable (`agy-session-mesh`), plugin identifier (`agy-session-mesh`), and runtime root (`~/.gemini/session-mesh/`) retain their `agy-session-mesh` identifiers for 100% compatibility with existing local Antigravity installations.

### macOS Background Resiliency

On macOS, detached background workers and LaunchAgent-hosted hooks can encounter `Operation canceled` errors when `git` mmaps iCloud Drive dataless files. At process entry (`main.swift`, `SessionMeshCLI.run`, `ForkFixRunner.executeJob`, `mergeJob`, `sendFollowUp`), `Shell.enableDatalessMaterialization()` invokes:

```swift
// IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES = 3
// IOPOL_SCOPE_PROCESS = 0
// IOPOL_MATERIALIZE_DATALESS_FILES_ON = 2
_ = Darwin.setiopolicy_np(3, 0, 2)
```

This ensures every background worker, hook invocation, and worktree Git operation transparently materializes dataless files on demand.

---

## 2. High-Level Architecture & 10-State Job Lifecycle

### Component Architecture

```mermaid
flowchart TD
    Parent["Parent Session (Main Workspace)"]
    Hooks["Hook Engine (hook-start / hook-prompt / hook-stop / hook-guard)"]
    MCP["Stdio MCP Server / CLI (agy-session-mesh)"]
    Store["Locked State Stores (fork-jobs.json & hook-roster.json)"]
    WT["WorktreeManager (Dirty Snapshot + fix/mesh-jobId)"]
    Runner["Dual-Mode ForkFixRunner (run-job)"]
    GUI["Mode 1: Explicit Desktop GUI (CreateConversation + waitForExplicitTurn)"]
    CLI["Mode 2: Headless CLI Fallback (agy --output-format stream-json)"]
    Gate{"Verification Gate (shouldSkipExternalReview)"}
    Reviewer["External code-reviewer (AGY_CODE_REVIEW_NO_MCP=1, --sandbox)"]
    Verifier["Built-in claude-verifier (Fail-Closed VERDICT: PASS)"]
    Pipe["Dual-Engine DirectPipe (LanguageServerService + JSONL Mailbox)"]
    PR["WorktreeMerger (merge / patch / pr + Archive)"]

    Parent -->|"MCP tool call / CLI"| MCP
    Parent <-->|"SessionStart / PreInvocation / Stop / PreToolUse"| Hooks
    Hooks <--> Store
    Hooks <-->|"Inject roster & pipe / auto-reply"| Pipe
    MCP -->|"spawnBackgroundJob (wait:false) or executeJob (wait:true)"| Runner
    MCP -->|"mesh_send_peer / mesh_merge_fork / mesh_archive_fork"| Pipe
    MCP --> PR
    Runner --> WT
    WT -->|"Isolated Worktree + baselineCommit"| Runner
    Runner -->|"LS reachable & !preferCLI"| GUI
    Runner -->|"Fallback or AGY_SESSION_MESH_FORCE_CLI=1"| CLI
    GUI --> Gate
    CLI --> Gate
    Gate -->|"single / team / swarm"| Reviewer
    Gate -->|"swarm-team / ultracode"| Verifier
    Reviewer -->|"REQUEST_CHANGES (round < maxRounds)"| Runner
    Verifier -->|"Missing PASS or FAIL (round < maxRounds)"| Runner
    Reviewer -->|"APPROVE / COMMENT (no high-conf blockers)"| PR
    Verifier -->|"VERDICT: PASS"| PR
    GUI <-->|"SendAgentMessage / SendUserCascadeMessage + pipes/cid.jsonl"| Pipe
    PR -->|"Report + Keep-or-Archive"| Pipe
```

### The 10 `ForkJobState` Lifecycle States

Every Fork-Fix job persisted in `fork-jobs.json` transitions through a well-defined 10-state machine (`ForkJobState` in `Sources/SessionMeshCore/MeshModels.swift`):

```mermaid
stateDiagram-v2
    [*] --> queued
    queued --> preparing_worktree
    preparing_worktree --> fixing
    preparing_worktree --> failed
    preparing_worktree --> canceled
    fixing --> reviewing
    fixing --> needs_attention: "manual stop (cancelling) or retry exhausted"
    fixing --> failed
    fixing --> canceled
    reviewing --> fixing: "blocking findings and round < maxRounds"
    reviewing --> ready_to_merge: "approved (autoCreatePR: false or local PR ready)"
    reviewing --> pr_created: "approved + remote gh pr create"
    reviewing --> merged: "approved + autoMerge: true"
    reviewing --> needs_attention: "maxRounds reached or unapproved"
    reviewing --> failed
    reviewing --> canceled
    ready_to_merge --> merged: "mesh_merge_fork (merge / auto)"
    ready_to_merge --> pr_created: "mesh_merge_fork (pr)"
    ready_to_merge --> fixing: "follow-up directive"
    ready_to_merge --> canceled
    needs_attention --> fixing: "follow-up directive"
    needs_attention --> merged: "mesh_merge_fork (merge / auto)"
    needs_attention --> pr_created: "mesh_merge_fork (pr)"
    needs_attention --> canceled
    merged --> [*]
    pr_created --> [*]
    failed --> [*]
    canceled --> [*]
```

| Category | State Raw Value | `isActive` | `isTerminal` | Description |
| :--- | :--- | :--- | :--- | :--- |
| **Active** | `queued` | `true` | `false` | Job persisted to `fork-jobs.json`; waiting for worker startup. |
| **Active** | `preparing_worktree` | `true` | `false` | Capturing dirty-tree snapshot, creating `fix/mesh-<jobId>` worktree and `baselineCommit`. |
| **Active** | `fixing` | `true` | `false` | Fork session (GUI or CLI) is actively implementing changes or follow-up fixes. |
| **Active** | `reviewing` | `true` | `false` | Verification gate (`code-reviewer` or `claude-verifier`) is evaluating net changes. |
| **Actionable** | `ready_to_merge` | `false` | `false` | Approved and ready for Parent inspection/integration (may include local `fix/pr-<jobId>` branch & `.patch`). |
| **Actionable** | `needs_attention` | `false` | `false` | Halted for parent intervention (`maxRounds` reached, manual desktop `RUN_STATE_CANCELLING`, or verification failure); worktree preserved. |
| **Terminal** | `merged` | `false` | `true` | Changes merged cleanly or applied via patch into the parent repository; worktree reclaimed unless `--keep-worktree` was set. |
| **Terminal** | `pr_created` | `false` | `true` | Remote branch pushed and GitHub Pull Request created via `gh pr create`. |
| **Terminal** | `failed` | `false` | `true` | Unrecoverable Git, execution, or timeout failure (`error` field populated and reported to parent). |
| **Terminal** | `canceled` | `false` | `true` | Canceled via `agy-session-mesh cancel`; child/worker process trees terminated and worktree cleaned up. |

---

## 3. Worktree-Aware Peer Roster & Hook Engine

### Four Hook Entry Points (`hooks.json`)

The plugin registers four deterministic Antigravity lifecycle hooks executed via `./bin/agy-session-mesh <subcommand>` (5s timeout per hook; all hook entry points always exit `0` so host execution is never destabilized; non-guard hooks short-circuit to `{}` under `AGY_CODE_REVIEW_NO_MCP=1`):

1. **`hook-start` (`SessionStart`)**:
   - Persists Language Server connection details (`ANTIGRAVITY_LS_ADDRESS`, `ANTIGRAVITY_CSRF_TOKEN`, `ANTIGRAVITY_LS_VERSION`) to `ls-endpoint.json` (`0600`) when running in a non-Fork, non-review environment.
   - Updates the local session entry in `hook-roster.json` (or removes it if the session is a subagent).
   - Injects `[mesh-roster]` (peers + active forks + `[mesh-policy]`) and drains pending `[⚡ MESH-DIRECT-PIPE]` messages—**including `when_idle` messages** (`includeWhenIdle: true`).
2. **`hook-prompt` (`PreInvocation`, also maps `UserPromptSubmit`)**:
   - Computes `Roster.stableDigestInput` (project root + peer `id`/`state`/`title` + fork `jobId`/`state`/`currentRound`/`verdict`, **intentionally stripping `last_seen` timestamps**), hashes it with 64-bit FNV-1a (`simpleDigest`), and injects `[mesh-roster]` **only when the stable digest changes** from `lastInjectedDigest`—preserving prompt cache and avoiding context bloat across turns.
   - Injects pending `direct` pipe messages (`includeWhenIdle: false`) that have not yet appeared in `transcript.jsonl`.
3. **`hook-stop` (`Stop`)**:
   - Skips continuation checks if `terminationReason` is non-continuable: `USER_CANCELED`, `ERROR`, `MAX_INVOCATIONS`, `MAX_FORCED_INVOCATIONS`, or `MAX_TOKEN_BUDGET_EXCEEDED`.
   - Drains unread pipe messages (`includeWhenIdle: true`, `waitForLSWindowOnStop: true` with up to a `2.0s` grace window waiting for LS delivery into `transcript.jsonl`). If unread messages remain, returns `{"decision":"continue","reason":"[⚡ MESH-DIRECT-PIPE] ..."}` to keep the session alive and deliver them immediately.
   - For top-level Fork sessions (`forkConversationId == sessionId`, excluding subagents and descendant workers), invokes `deliverForkTurnCompletionReplyIfNeeded` to automatically extract and deliver the latest turn's substantive reply to the parent session if the Fork forgot to call `mesh_send_peer`.
4. **`hook-guard` (`PreToolUse`)**:
   - Matched against `.*mesh_(fork_fix|merge_fork|archive_fork|send_peer).*|call_mcp_tool|invoke_subagent|schedule|run_command|mcp_agy-fast_fast_run_checks|run_checks|write_file|edit_file|create_file|delete_file|replace_file_content|multi_replace_file_content|mcp_agy-fast_fast_apply_edits|apply_edits`.
   - Executes **even when `AGY_CODE_REVIEW_NO_MCP=1`**, enforcing anti-polling, anti-recursion, privilege separation, cascade worktree write protection, and cross-job messaging guardrails (detailed in [Section 9](#9-defense-in-depth-security--pretooluse-guardrails)).

### Unified Git Common-Dir Identity (`ProjectIdentity`)

`ProjectIdentity.projectRoot(for:)` runs `git -C <dir> rev-parse --git-common-dir` and resolves `.git` (handling submodules under `.git/modules/` via `--show-toplevel`) so the main working tree and every linked Git worktree normalize to the exact same canonical `projectRoot` (symlink-resolved).

### Dual-Source Session Discovery & Noise Filtering

- **Merged Sources**: Combines `hook-roster.json` (`24h` retention, max `256` records, protected by `FileLock`) with live `/product.v1.ConversationService/ListConversations` (`pageSize: 50`).
- **Active Window & Caps**: `Roster.peers` surfaces up to **8** peers seen within the last **2 hours** (`7200s`), sorted newest first; `Roster.activeForks` surfaces up to **4** non-terminal, unarchived Fork jobs for the same repository.
- **Noise Filtering**: Automatically excludes self (`currentSessionId`), untitled sessions (preventing untitled subagent churn from polluting `hook-roster.json`), archived conversations (`annotations.archived == true`), child subagents (`parentSessionId != nil` or `rootConversationId != nil`), Fork workers (`isForkWorker`, `fork-fix` tag, `[Fork mf-...]` title prefix, or `workDir` inside `worktrees/`), and all known `forkConversationId` + cached cluster `descendantConversationIds`.

---

## 4. Lossless Dirty-Tree Isolation (`WorktreeManager`)

`WorktreeManager.prepareWorktree` creates an isolated branch `fix/mesh-<jobId>` at `~/.gemini/session-mesh/worktrees/<repoSlug>-<jobId>` (`0700` worktrees root; `repoSlug` sanitized to max 32 `[A-Za-z0-9_-]` chars) **with zero mutation to the parent working tree or Git index**:

1. **Base & Stash Snapshot**: Records `baseCommit` (`HEAD`) and `baseBranch`, then runs `git stash create` in `repoRoot`. Because `git stash create` only builds a dangling commit object without altering the working tree or index, the parent session stays completely untouched.
2. **Index-Preserving Apply**: Creates the worktree with `git worktree add -b fix/mesh-<jobId> <worktreePath> <baseCommit>`, then applies the snapshot via `git stash apply --index <sha>` (falling back to `git stash apply <sha>` if index conflicts arise).
3. **Untracked & Deleted File Parity**:
   - Copies non-`.DS_Store` untracked files (`git ls-files --others --exclude-standard -z`) up to **`10 MiB`** (`maxUntrackedFileSize = 10 * 1024 * 1024`) per file, plus relative symlinks strictly confined within the source repo root.
   - Mirrors tracked deletions (`listDeletedTrackedFiles`: unstaged `git ls-files --deleted -z` combined with staged `git diff --name-only --diff-filter=D --cached -z`) inside the worktree via `removeDeletedTrackedFiles`.
4. **Baseline Commit (`baselineCommit`)**: If any dirty changes were captured, commits them inside the worktree with `--no-verify` (`chore(mesh): working tree baseline snapshot`, falling back to `user.name=agy-session-mesh` / `user.email=mesh@local` if unset) and records `hadDirtyBaseline = true`.
5. **Strict Net-Delta Accounting**: All subsequent `git diff --stat`, `git diff --binary`, `code-reviewer` snapshots, `.patch` exports, and PR branches compare **`baselineCommit..HEAD`**—guaranteeing unrelated uncommitted parent edits never leak into reviews, patches, or remote PRs.

---

## 5. Dual-Mode Fork Execution & Model / Orchestrator Routing

When `ForkFixRunner.executeJob` starts a job, it automatically selects between **Explicit Desktop GUI** and **Headless CLI Fallback**:

### Mode 1: Explicit Desktop GUI Session (`executionMode: "gui"`)

Selected by default whenever an Antigravity Language Server endpoint is reachable and CLI mode is not forced.

- **Endpoint Discovery & Hub Protection (`ConversationAPI.EndpointConfig`)**:
  - Reads `ANTIGRAVITY_LS_ADDRESS`, `ANTIGRAVITY_CSRF_TOKEN`, and optional `ANTIGRAVITY_LS_VERSION` and caches them in `~/.gemini/session-mesh/state/ls-endpoint.json` (`0600`).
  - Prioritizes Desktop 2.0 Hub endpoints (detected when `ANTIGRAVITY_LS_VERSION` contains `"hub"` or `AGY_BROWSER_ACTIVE_PORT_FILE` is non-empty). Non-Hub sub-environments will **not** overwrite an already reachable cached endpoint (`cached.isReachable(timeout: 0.6)`), and Fork / `AGY_CODE_REVIEW_NO_MCP=1` environments never persist endpoints.
- **Desktop Conversation Creation**:
  - Resolves `projectId` via explicit `projectId` parameter, `workspaceUris` matching across `ListConversations`, or `GetConversation` on `parentConversationId`.
  - Calls `/product.v1.ConversationService/CreateConversation` with title `🌿 [Fork <jobId>] <title>`, tags `["session-mesh", "fork-fix", "job:<jobId>", "cluster:<mode>"]`, resolved desktop model, and the Fork prompt seeded with a `TranscriptDigest` (`256 KiB` tail scan, up to `1800` chars) of the parent session's latest goals and conclusions.
- **Deep Turn-Completion Tracker (`waitForExplicitTurn`, default `1800s` timeout)**:
  - Tails the Fork's `transcript.jsonl` (`~/.gemini/{antigravity,antigravity-cli,antigravity-ide}/brain/<cid>/.system_generated/logs/transcript.jsonl`) alongside `GetConversation` (`runState` polling at `explicitPollInterval = 1.0s`):
  - **Plan↔Execute Handoff Grace Window**: Detects `enter_plan_mode` / `exit_plan_mode` tool calls and opens a handoff grace window (`phaseHandoffGrace`, up to `15.0s`), preventing transient `RUN_STATE_IDLE` pauses between planning and execution turns from triggering premature review (cleared immediately once substantive tools or non-interim text appear).
  - **Live Child Subagents**: Parses `Created the following subagent:` (`conversationId`) into `pendingSubagents` and polls `GetConversation` on each subagent until `sender=` / `Subagent <id> has gone idle` or idle grace expires.
  - **Background Tasks & Long-Running Workflows**: Tracks `pendingTasks` (`defaultTaskSoftTimeout = 120.0s`) and `pendingWorkflows` (`defaultWorkflowSoftTimeout = 180.0s`, plus `run_workflow` launch grace up to `10.0s`), probing live OS processes via `/bin/ps -ax -o pid=,command=` while explicitly ignoring spectator commands (`agy-session-mesh`, `ps`, `tail`, `cat`, `less`, `more`, `head`, `grep`, `egrep`, `fgrep`, `rg`, `awk`, `sed`, `wc`, `ls`, `find`, `stat`, `lsof`).
  - **Manual User Stop (`RUN_STATE_CANCELLING`)**: Immediately exits wait cleanly, skips automated review, preserves the isolated worktree, sets state to `needs_attention`, and notifies the parent.

### Mode 2: Headless CLI Streaming Fallback (`executionMode: "cli"`)

Automatically used if LS is unreachable or `CreateConversation` fails—or explicitly forced via `AGY_SESSION_MESH_FORCE_CLI=1` or custom `AGY_SESSION_MESH_AGY_BIN`.

- **Invocation**: Executes `agy` with `--mode accept-edits --dangerously-skip-permissions --disable-slash-commands --output-format stream-json --print=<prompt>` inside the worktree with `AGY_SESSION_MESH_ROLE=fork` and `AGY_SESSION_MESH_JOB_ID=<jobId>`.
- **Stream Parsing & Watchdogs (`AgyStreamParser`)**:
  - Parses `step_update`, `result`, and `response` JSON lines (up to `4 MiB` line buffer, `256K` chars per step), extracting `forkConversationId` early and streaming tool progress into `fork-jobs.json`.
  - Enforces total timeout (`900s` default for fix turns; `2400s` / `900s` for review) and optional `idleTimeout`, cancellation polling (`shouldCancel`), and post-order recursive process-tree termination (`SIGTERM`, then `SIGKILL` after ~1s).
- **Tamper-Checked Headless No-Browser Shims (`Shell.headlessNoBrowserEnvironment`)**:
  - Creates `~/.gemini/session-mesh/headless-bin` (`0700`, `O_NOFOLLOW | O_DIRECTORY`) containing verified `0700` regular-file shims for `open` and `xdg-open` (`#!/bin/sh\nexit 0\n`, verified for symlink-free regular file, matching `geteuid()`, `0700` mode, and exact content), prepends it to `PATH`, and sets `BROWSER=/usr/bin/true`.
- **Deep-Merged `--settings` Isolation**:
  - `mergingCLISettingsArguments` deep-merges any existing `--settings` JSON with `headlessForkSettings`:
    ```json
    {
      "permissions": {
        "allow": ["mcp__mesh__*", "mcp__agy-session-mesh_mesh__*"],
        "deny": ["mcp__*"]
      }
    }
    ```
  - Multi-round retries and follow-ups resume the exact same conversation via `--resume <forkConversationId>`.

### Model & Orchestrator Specification Routing

Both `ConversationAPI.resolveDesktopModelId` (GUI) and `ForkFixRunner.cliModelArguments` (CLI) support uniform model routing:

| `model` Spec Input | Desktop GUI (`CreateConversation`) | Headless CLI Fork (`runFixTurn`) | External `code-reviewer` (`forReview: true`) |
| :--- | :--- | :--- | :--- |
| `nil` / `""` / `inherit` / `auto` / `follow` / `default` | Uses host default | Omitted (uses host default) | Omitted (uses host default) |
| Standard model ID (e.g. `gemini-4-hydrogen-xhigh`, `claude-opus-5-5-high`) | Passed verbatim as `model` | `--model <id>` | `--model <id>` |
| `orchestrator:<planner>` | `neon` → `gemini-pro-orchestrator-neon`; `argon` → `gemini-pro-orchestrator-argon`; `carbon` → `gemini-pro-orchestrator`; else `<planner>` | `--model <mapped-orch-id> --settings '{"orchestrator":{"planner":"<planner>"}}'` | `--model <planner>` |
| `orchestrator:<planner>+<executor>` | Maps `<executor>` (`neon`/`hydrogen` → `gemini-pro-orchestrator-neon`; `argon` → `gemini-pro-orchestrator-argon`; `carbon` → `gemini-pro-orchestrator`; fallback `neon`) | `--model <mapped-orch-id> --settings '{"orchestrator":{"modelId":"<executor>","planner":"<planner>"}}'` | `--model <planner>` |

---

## 6. Task Kinds, 5-Mode Cluster Orchestration & Verification Deduplication

### 4 Task Kinds (`taskKind`)

- **`review_fix`**: Repairs structured review findings (`id`, `severity` [`critical` | `major` | `minor`], `category`, `title`, `file`, `line`, `why`, `fix`, `confidence` [`high` | `medium`, default `high`]).
  - **Pre-Worktree Path Ownership Validation (`validateFindingsBelongToWorkspace`)**: Before creating any worktree, strips `file://`, `#L10-L20`, `:line` suffixes, and `./`, canonicalizes paths, and checks disk existence (or parent directory for new files) and `git cat-file -e HEAD:<rel>` to block cross-repo or path-escaped findings.
- **`general_fix`** (default when `findings` is empty): Bug investigation and targeted fix.
- **`feature`**: Scoped feature implementation driven by `acceptanceCriteria`.
- **`refactor`**: Architectural refactoring constrained by `acceptanceCriteria`.

Every Fork and retry prompt injects **Surgical Fix discipline**, restricting edits strictly to the root cause and original scope without unrequested cross-module rewrites.

### 5-Mode Cluster Orchestration (`clusterMode`) & Verification Gate Matrix

| `clusterMode` | Badge | Orchestration Behavior in Fork Prompt | Default `shouldSkipExternalReview` | Verification Gate |
| :--- | :--- | :--- | :--- | :--- |
| `single` | `单兵` | Direct single-agent execution inside the isolated worktree | `false` | External read-only `code-reviewer` |
| `team` | `👥 team` | Loads `~/.gemini/config/skills/team/SKILL.md` (`team_ctl.py`); locks all `claude-worker` / `claude-explore` briefs to `worktreePath` | `false` | External read-only `code-reviewer` |
| `swarm` | `🌐 swarm` | Loads `~/.gemini/config/skills/native-swarm-bridge/SKILL.md`; directs all parallel workers and merges strictly into `worktreePath` | `false` | External read-only `code-reviewer` |
| `swarm-team` | `🐝 swarm-team` | Loads `~/.gemini/config/skills/swarm-team/SKILL.md`; DAG board in Artifact dir, edits in `worktreePath`, requires `claude-verifier` `VERDICT: PASS` | **`true`** (deduplicated) | Built-in `claude-verifier` (`VERDICT: PASS`) |
| `ultracode` | `⚡ ultracode` | Loads `~/.gemini/config/skills/ultracode/SKILL.md`; runs `run_workflow` on `ultracode.py` with `Cwd` & `Args.worktreePath`, requires `VERDICT: PASS` | **`true`** (deduplicated) | Built-in `claude-verifier` (`VERDICT: PASS`) |

*(Passing `skipExternalReview` explicitly overrides the automatic `clusterMode.usesBuiltInVerifier` default.)*

> [!NOTE]
> The external skill paths referenced by `team` / `swarm` / `swarm-team` / `ultracode` (`~/.gemini/config/skills/...`) as well as the `code-reviewer` and `claude-verifier` subagent definitions are host Antigravity environment extensions rather than built-in assets bundled inside this repository (this repository ships only `skills/session-mesh/SKILL.md`).

### Automated Verification & Multi-Round Retry (`maxRounds`: `1–3`, default `2`)

1. **External `code-reviewer` Gate (`runReviewPhase`)**:
   - Invokes `agy --agent code-reviewer --sandbox --disable-slash-commands --output-format stream-json` with `AGY_CODE_REVIEW_NO_MCP=1`, `--settings '{"permissions":{"deny":["mcp__*"]}}'`, inline git diff (up to `42,000` chars, secrets redacted), and numbered file snapshots (up to `20` files × `650` lines/file, `90,000` chars max).
   - Enforces Maintainer anti-over-review calibration (exempting reasonable boundaries, defensive thresholds, untouched scripts/fixtures, and non-blocking style nitpicks).
   - Primary timeout is `2400s` (`idleTimeout: 480s`); if a custom review model exits non-zero, automatically falls back to the default fast model (`timeout: 900s`, `idleTimeout: 300s`).
   - `AgyStreamParser.extractReviewReport` extracts raw, fenced, or balanced JSON verdicts (`APPROVE`, `COMMENT`, `REQUEST_CHANGES`). Blocking items require `(severity == "critical" || severity == "major") && confidence == "high"`; a `REQUEST_CHANGES` report whose findings are all `minor` or `medium` confidence is automatically calibrated down to `COMMENT` (`isApproved == true`).
2. **Built-in `claude-verifier` Gate (`evaluateBuiltInVerifierPhase`, Fail-Closed)**:
   - Evaluates both `job.fixSummary` and the Fork transcript's `latestAssistantConclusion` (`maxChars: 4000`).
   - Rejects any occurrence of `Ultracode 实施阶段阻断`, `VERDICT: FAIL/PARTIAL/REQUEST_CHANGES`, or JSON `"(FINAL_)?VERDICT": "(FAIL|FAILED|PARTIAL|REQUEST_CHANGES|REJECT|BLOCKED)"`, and **requires** an explicit `VERDICT: PASS`, `VERDICT=PASS`, `FINAL VERDICT: PASS`, `FINAL_VERDICT: PASS`, or JSON `"(FINAL_)?VERDICT": "PASS"` (strict Fail-Closed).
3. **Retry Loop**: If unapproved and `round < maxRounds`, automatically dispatches `SpawnTemplate.buildRetryPrompt` back into the same Fork conversation (via DirectPipe `directive` in GUI mode, or `--resume` in CLI mode). If `maxRounds` is exhausted (or LS retry delivery fails), transitions to `needs_attention` and wakes the parent.

---

## 7. Dual-Engine Bidirectional Direct-Pipe Messaging & Guaranteed Active Replies

### Dual Transport (`ConversationAPI` + `DirectPipeStore`)

1. **Live Loopback Language Server Transport**:
   - Tries `/exa.language_server_pb.LanguageServerService/SendAgentMessage` (`recipient`, `senderId`, `displayTitle`, `content`) first.
   - Falls back automatically to `/exa.language_server_pb.LanguageServerService/SendUserCascadeMessage` (`cascadeId`, `messageText`, `items`, `deliveryStrategy`: `MESSAGE_DELIVERY_STRATEGY_NEXT_INVOCATION` for `direct` or `MESSAGE_DELIVERY_STRATEGY_WHEN_IDLE` for `when_idle`, `continueExecution: true`).
2. **Lock-Protected Persistent JSONL Mailboxes (`DirectPipeStore`)**:
   - Every message (`msgId`: `mp-<8hex>`) is atomically enqueued into `~/.gemini/session-mesh/state/pipes/<toCid>.jsonl` (`0600` file, `0700` dir, `FileLock` exclusive `flock`, capped at `100` messages per mailbox).

### 4 Message Kinds & Synchronous Question/Answer Blocking

| `kind` | Typical Direction | Default For | Semantics |
| :--- | :--- | :--- | :--- |
| `directive` | Main → Fork | Main → Fork | Course correction, review feedback, or follow-up work. On idle CLI forks (`replyTo == nil`), seamlessly triggers `sendFollowUp` (`--resume` + optional `runReview`). |
| `question` | Fork → Main | Fork → Main | Blocking architecture/product question; supports synchronous `waitReplySeconds` (`0–300s`). |
| `answer` | Main → Fork | — | Reply to a Fork `question` referencing `replyTo: "<msgId>"` (Tier 1 factual questions answered directly by Main; Tier 2 product trade-offs escalated via `ask_question` first). |
| `sync` | Either | — | Progress update, turn-completion reply, or terminal report (`isTerminalReport: true`). |

- **Synchronous `waitReplySeconds` (`1–300s`, `0.15s` poll interval)**: A running Fork calls `mesh_send_peer(targetId: "parent", jobId: "<id>", kind: "question", waitReplySeconds: 120, message: "...")`, waking the parent immediately and blocking until the parent's matching `answer` (`replyTo == msgId`) arrives in the Fork's mailbox (returning it inline as `replyMessage`, or returning gracefully with `note` on timeout/cancel).
- **GUI Follow-Up Tracking (`monitorOnly`)**: When sending follow-ups to a GUI Fork externally, `agy-session-mesh send --job-id <id> --monitor-only` anchors on `TranscriptDigest.offsetAfterLatestUserTurn` and waits via `waitForExplicitTurn` + optional re-review.

### Zero-Duplicate Transcript Deduplication & `<3s` Working-Parent Fallback

- Every injected message embeds its unique `msgId=<id>` tag inside `[⚡ MESH-DIRECT-PIPE msgId=... from=...:jobId kind=...]`.
- Before injecting via `PreInvocation` or `Stop`, `DirectPipeStore.consumePendingForHook` reads the trailing `128 KiB` (`transcriptTailBytes`) of `transcript.jsonl`:
  - **Already Delivered by LS**: If `msgId` is already present in `transcript.jsonl`, it marks `deliveredViaHookAt` without re-injecting—eliminating duplicates.
  - **`<3s` LS Window & Busy-Parent Fallback**: If `deliveredViaLS == true` and less than `3.0s` (`lsDeliveryFallbackDelay`) has passed since creation, `PreInvocation` holds off (while `Stop` waits up to `2.0s` `maxStopLSGraceWait` polling `transcript.jsonl` every `0.1s`). If the parent was mid-turn and LS did not materialize the message in `transcript.jsonl` within `3.0s`, the hook immediately injects `[⚡ MESH-DIRECT-PIPE]` (and `Stop` returns `{"decision":"continue"}`).

### Guaranteed Active Reply & `Stop` Hook Auto-Extraction (`HookHandlers+AutoReply`)

- Every Fork initial and retry prompt mandates an explicit `mesh_send_peer(targetId: "parent", jobId: "<jobId>", kind: "sync", delivery: "direct", message: "...")` before ending the turn.
- If a top-level Fork ends its turn without sending one, `hook-stop` executes `deliverForkTurnCompletionReplyIfNeeded`:
  1. Parses the latest turn from `transcript.jsonl` (`extractLatestTurnSubstantiveReply`), ignoring subagents, turns ending in `enter_plan_mode`/`exit_plan_mode`, and stripping interim/exit noise (`cleanSubstantiveReplyText`).
  2. Enforces **dual idempotency** via `lastAutoReplySignature`: skips if a `manual:<msgId>` reply already covered the latest inbound turn or if `auto:<inboundMsgId>@<offset>#<digest>` was already delivered.
  3. Checks `hasLiveExternalWorker(job:)` (`workerPid` or `childPid` alive via `kill(pid, 0)`): if the external orchestrator is still running (e.g., about to start `code-reviewer`), automatically prepends `[阶段完成回执：...]` so the parent retains the Fork while awaiting the final report.
  4. Delivers the sanitized reply (up to `1800` chars) over both LS and DirectPipe.

---

## 8. Clean PR Preparation, 4-Strategy Integration & Keep-or-Archive Lifecycle

### Clean PR / Local Branch Preparation on Approval (`autoCreatePR`, default `true`)

Upon approval (when `autoMerge == false` and `autoCreatePR ?? true`), `WorktreeManager.preparePullRequestOnApproval`:

- **With Remote + `gh` CLI**: Pushes and runs `gh pr create` (moving job state to `pr_created` and populating `prUrl` / `prBranch`), gracefully falling back to a local PR branch + patch if offline or unauthenticated.
- **Offline / Local Repo**: Exports `~/.gemini/session-mesh/state/patches/<jobId>.patch` and creates local branch `fix/pr-<jobId>`, leaving state at `ready_to_merge`.
- **Dirty-Baseline Sanitization**: If `hadDirtyBaseline == true`, `WorktreeMerger+PR` creates a temporary clean worktree at `baseCommit` (`.pr-<jobId>` or `.local-pr-<jobId>`), applies **only** the Fork's net patch (`baselineCommit..HEAD`) onto `fix/pr-<jobId>`, commits, and pushes/creates the PR from that clean branch—ensuring uncommitted local parent files are **never** pushed to `origin`.

### 4 Merge Strategies (`mesh_merge_fork` / `agy-session-mesh merge`)

| Strategy | Behavior |
| :--- | :--- |
| `auto` (default) / `merge` | Uses clean `git merge --no-ff --no-verify` when `!hadDirtyBaseline`, parent working tree is clean, and parent remains on `baseBranch` (automatically calling `git merge --abort` on conflict). Otherwise applies the binary-capable net diff via `git apply --check` (plus `--check --3way` when parent is clean), **idempotently excluding files already deleted in the parent workspace** (`inspectPatchPaths` + `--exclude=<path>`) so `git apply` never throws false `No such file` errors. Cleans up worktree & branch unless `keepWorktree: true`. |
| `pr` | Pushes sanitized clean branch to `origin` and runs `gh pr create` with optional `prTitle`, `prBody`, and `baseBranch`. |
| `patch` | Exports standalone binary-capable patch to `~/.gemini/session-mesh/state/patches/<jobId>.patch` without modifying the parent working tree (`state` stays `ready_to_merge`). |

### Mandatory Keep-or-Archive Decision & Cascade Archiving

Every Fork report and DirectPipe reply instructs the parent session to explicitly decide in the same turn (except interim `[阶段完成回执：...]` receipts while external review is active) whether to **Keep** or **Archive** the Fork:

- **One-Step Merge + Archive**: `mesh_merge_fork(..., archiveConversation: true)` (or CLI `merge --archive`) integrates code, reclaims the worktree, and archives the Fork conversation in a single call. (Non-GUI CLI forks also auto-archive on merge/cancel.)
- **Cancel + Archive**: `agy-session-mesh cancel --job-id <id> --archive` terminates active processes, removes the worktree, and archives the conversation.
- **Single-Job Archive (`mesh_archive_fork(jobId: "<id>", force: true)`)**: Archives via `/product.v1.ConversationService/UpdateConversation` (`annotations: {"archived": true}`). Requires `force: true` for non-terminal jobs (such as finished GUI sessions whose changes aren't merged), while **blocking if `workerPid` or `childPid` is still alive**.
- **Batch Archive (`mesh_archive_fork(allCompleted: true)`)**: Archives all unarchived terminal (`merged`, `pr_created`, `failed`, `canceled`) Fork conversations scoped by `workspacePath` or `parentConversationId` (defaulting `parentConversationId` to `ANTIGRAVITY_CONVERSATION_ID` when neither is supplied).
- **Cascade Archiving**: `archiveJobConversationsIfPossible` automatically archives both `forkConversationId` and every ID recorded in `descendantConversationIds` so cluster sub-conversations do not clutter the desktop sidebar.

---

## 9. Defense-in-Depth Security & `PreToolUse` Guardrails

For full trust-boundary documentation, see [SECURITY.md](SECURITY.md). All `PreToolUse` checks execute in `HookHandlers+Guard.swift`, `HookHandlers+GuardChecks.swift`, and `HookHandlers+CommandGuard.swift`:

1. **Anti-Polling Timer Guard (`checkMainForkPollingSchedule`)**:
   - In non-Fork parent sessions, denies one-shot `schedule` timers (`CronExpression` empty) whose `Prompt` references active job IDs (`mf-xxxx`), `mesh_read_peer`, `mesh_list_peers`, `session-mesh`, `agy-session-mesh`, `fork-jobs`, or Fork polling intent (`poll`/`status`/`progress`/`ready_to_merge`/etc. paired with `fork`, while exempting `github`/`gitlab`/`bitbucket`/`upstream fork`). Recurring `CronExpression` jobs and unrelated timers are allowed.
2. **Anti-Recursion & Privilege Separation**:
   - Triple-enforced across `PreToolUse`, `MCPTools`, and `SessionMeshCLIFork`: Fork sessions and their cluster descendants cannot invoke `mesh_fork_fix`, `mesh_merge_fork`, `mesh_archive_fork`, CLI `fork-fix` / `merge` / `archive` / `cancel` / `install` / `uninstall`, or duplicate `invoke_subagent(TypeName: "code-reviewer")` (while permitting `claude-verifier`, `claude-worker`, `claude-explore`, etc.).
3. **Cascade Main-Workspace Write Protection (Fail-Closed)**:
   - Identifies Fork ownership across `AGY_SESSION_MESH_JOB_ID`, `forkConversationId`, cached `descendantConversationIds`, worktree CWD, `parentConversationId`/`rootConversationId`, and up to 3-hop `ConversationAPI.resolveAncestorChain` lookups (auto-caching up to 64 discovered cluster worker IDs into `descendantConversationIds`).
   - **File-Mutation Tools** (`write_file`, `edit_file`, `create_file`, `delete_file`, `replace_file_content`, `multi_replace_file_content`, `mcp_agy-fast_fast_apply_edits`, `apply_edits`): Denies any target path inside the protected main workspace outside the assigned worktree, and **fails closed** if a Fork write call has no verifiable target path.
   - **Command Tools** (`run_command`, `run_checks`, `mcp_agy-fast_fast_run_checks`): Inspects commands containing write primitives (`>`, `rm`, `mv`, `cp`, `mkdir`, `rmdir`, `touch`, `truncate`, `dd`, `install`, `ln`, `chmod`, `chown`, `patch`, `tee`, `rsync`, `sed/perl/ruby -i`, mutating `git` subcommands, `python`/`node`/`ruby`/`perl`/`swift` file writes, `make install`) and blocks any reference, `cd`, `git -C`, or unprefixed execution inside the main workspace (also failing closed if `commandInvocations` cannot be parsed while CWD is in the main workspace).
4. **Cross-Job Anti-Spoofing & Strict Messaging Whitelist**:
   - Fork calls to `mesh_send_peer` / `agy-session-mesh send` must supply `targetId` (e.g., `"parent"` or bound parent/job ID), cannot spoof `--role != fork`, cannot send `kind=directive|answer` or `--monitor-only`, and cannot pass a conflicting `jobId` belonging to another task.
5. **Untrusted Data & Secret Redaction (`Redaction`)**:
   - Peer transcripts, messages, and review outputs are treated strictly as untrusted data. `Redaction` strips Unicode control characters, bounds multiline lengths, and scrubs secrets matching `sk-[A-Za-z0-9\-_]{20,}`, `gh[pousr]_[A-Za-z0-9_]{16,}`, `AIza[0-9A-Za-z\-_]{30,}`, `Bearer <token>`, and `token`/`api_key`/`apikey`/`secret`/`password` assignments.
6. **Filesystem & Lock Hardening**:
   - Runtime directories are `0700`; state, pipe, and log files are `0600` written via `O_CREAT | O_EXCL | O_NOFOLLOW` temp files + `fsync` + atomic `rename`, serialized by `flock(LOCK_EX)` locks (`AtomicFile.swift`).
   - *Boundary Caveat*: `PreToolUse` hooks are operational guardrails rather than an OS-level sandbox; disabling hooks bypasses them.

---

## 10. Complete Native Stdio MCP Server Reference

`agy-session-mesh mcp-serve` runs `MCPServer.serveStdio()`:
- **Dual Framing Auto-Detection**: Transparently handles both **NDJSON** (newline-delimited JSON) and **LSP `Content-Length`** framing (up to `16 MiB` payload limit, `64 KiB` header-line cap, `SIGPIPE` ignored).
- **Review Sandbox No-Op Mode**: When `AGY_CODE_REVIEW_NO_MCP=1` is set, `initialize` reports `serverInfo.name = "agy-session-mesh-noop"` with empty capabilities, `tools/list` returns `[]`, and `tools/call` returns an error.
- **Supported JSON-RPC Methods**: `initialize`, `ping`, `resources/list`, `prompts/list`, `tools/list`, `tools/call`.

### Exposed MCP Tools (6 Tools)

#### 1. `mesh_list_peers`
Lists active same-repo peer sessions and Fork jobs.
- **Parameters**:
  - `workspacePath` (`string`, optional): Repository workspace path (defaults to current working directory).
  - `includeCompletedForks` (`boolean`, optional, default `true`): Whether to include terminal Fork jobs.

#### 2. `mesh_read_peer`
Reads a peer session's `TranscriptDigest` summary or a Fork job's execution summary, review verdict, `diffStat`, and recent DirectPipe exchanges.
- **Parameters**:
  - `targetId` (`string`, **required**): Peer `conversationId` or Fork `jobId` (e.g., `mf-xxxx`).
  - `maxChars` (`integer`, optional, default `2400`, clamped `400–8000`): Maximum response characters.

#### 3. `mesh_fork_fix`
Creates a lossless dirty-tree snapshot and isolated Git worktree, then dispatches a Fork session (GUI or CLI fallback) to execute and verify the task.
- **Parameters**:
  - `workspacePath` (`string`, **required**): Target Git repository workspace path.
  - `parentConversationId` (`string`, optional): Caller's Conversation ID. When omitted, reads `ANTIGRAVITY_CONVERSATION_ID` or automatically infers it if a single running, non-subagent, non-worktree main session matches `projectRoot` (within 180s roster / 120s LS window).
  - `title` (`string`, optional): Short task title (max 80 chars).
  - `goal` (`string`, optional): Task goal description.
  - `note` (`string`, optional): Additional instructions or constraints.
  - `taskKind` (`string`, optional, enum: `review_fix` | `general_fix` | `feature` | `refactor`): Defaults to `review_fix` if `findings` is non-empty, otherwise `general_fix`.
  - `clusterMode` (`string`, optional, enum: `single` | `team` | `swarm` | `swarm-team` | `ultracode`, default `single`).
  - `acceptanceCriteria` (`string[]`, optional): Acceptance checklist for `feature`/`refactor`/`general_fix`.
  - `skipExternalReview` (`boolean`, optional): Overrides automatic `clusterMode.usesBuiltInVerifier` deduplication (`true` by default for `swarm-team` and `ultracode`).
  - `findings` (`object[]`, optional): Structured findings (`id`, `severity` [`critical` | `major` | `minor`], `category`, `title`, `file`, `line`, `why`, `fix`, `confidence` [`high` | `medium`]). Validated against workspace ownership before worktree creation.
  - `model` (`string`, **required**): Official model ID, family shorthand / human-readable name (e.g. `Gemini Carbon`, `Claude Opus 5.5`), `orchestrator:<planner>[+<executor>]`, or `"inherit"` (inherits from parent `transcript.jsonl`, falling back to `gemini-4-carbon-high` when unavailable).
  - `thinkingLevel` (`string`, **required**, enum: `low` | `medium` | `high` | `xhigh` | `inherit`): Thinking depth (`xhigh` automatically clamps to `high` for Carbon and Claude).
  - `modelLabel` (`string`, optional): Custom display label for the selected model.
  - `projectId` (`string`, optional): Explicit desktop Project ID.
  - `language` (`string`, optional, default `"zh"`): `"zh"` or `"en"`.
  - `maxRounds` (`integer`, optional, default `2`, clamped `1–3`): Maximum fix/verify cycles.
  - `autoMerge` (`boolean`, optional, default `false`): Auto-merge immediately upon approval.
  - `autoCreatePR` (`boolean`, optional, default `true`): Prepare remote GH PR or local `fix/pr-<jobId>` branch upon approval.
  - `wait` (`boolean`, optional, default `false`): Asynchronous dispatch returns `orchestrationNotice` instructing the top-level parent to end its turn and await reactive wakeup; set `wait: true` inside `run_workflow` scripts when synchronous completion is needed.

#### 4. `mesh_send_peer`
Sends a bidirectional DirectPipe message between the Parent session and a Fork session.
- **Parameters**:
  - `message` (`string`, **required**): Message body.
  - `targetId` (`string`, required unless `jobId` is passed by Parent): Parent passes Fork `jobId` (or `forkConversationId`); Fork passes `"parent"`.
  - `jobId` (`string`, optional): Alias for `targetId` from Parent; **recommended from Fork** alongside `targetId: "parent"` so shared MCP servers disambiguate concurrent Forks accurately.
  - `kind` (`string`, optional, enum: `directive` | `question` | `answer` | `sync`): Defaults to `directive` (Parent → Fork) or `question` (Fork → Parent).
  - `replyTo` (`string`, optional): `msgId` (`mp-xxxx`) being answered.
  - `delivery` (`string`, optional, enum: `direct` | `when_idle`, default `direct`).
  - `waitReplySeconds` (`integer`, optional, default `0`, max `300`): Synchronously blocks waiting for a matching `answer` with `replyTo == msgId`.
  - `runReview` (`boolean`, optional, default `true`): Whether to re-run the verification gate after a CLI follow-up fix.

#### 5. `mesh_merge_fork`
Integrates a verified Fork branch into the parent repository or publishes a GitHub PR, reclaims the temporary worktree, and optionally archives the Fork conversation.
- **Parameters**:
  - `jobId` (`string`, **required**): Target Fork `jobId`.
  - `strategy` (`string`, optional, enum: `auto` | `merge` | `pr` | `patch`, default `"auto"`).
  - `prTitle` (`string`, optional), `prBody` (`string`, optional), `baseBranch` (`string`, optional): PR metadata for `strategy: "pr"`.
  - `keepWorktree` (`boolean`, optional, default `false`).
  - `force` (`boolean`, optional, default `false`): Allow merging jobs not yet in `ready_to_merge` / `needs_attention` / `pr_created`.
  - `archiveConversation` (`boolean`, optional, default `false`): Set `true` for one-step merge + conversation archiving (including `descendantConversationIds`).

#### 6. `mesh_archive_fork`
Archives a single Fork conversation (and its cluster descendants) or batch-archives all completed Fork conversations.
- **Parameters**:
  - `jobId` (`string`, optional): Target Fork `jobId` or `forkConversationId` (mutually exclusive with `allCompleted: true`).
  - `allCompleted` (`boolean`, optional, default `false`): Batch-archives all unarchived terminal jobs (`merged`, `pr_created`, `failed`, `canceled`).
  - `workspacePath` (`string`, optional): Scope filter for `allCompleted`.
  - `parentConversationId` (`string`, optional): Scope filter for `allCompleted` (defaults to `ANTIGRAVITY_CONVERSATION_ID` when `workspacePath` is omitted).
  - `force` (`boolean`, optional, default `false`): Allows archiving finished non-terminal GUI Forks without merging, while **still blocking if `workerPid` or `childPid` is alive**.

---

## 11. Complete CLI Reference, Installer Scopes & `doctor` Integrity Checks

### All 16 CLI Commands (`agy-session-mesh`)

| Command | Arguments & Flags | Purpose |
| :--- | :--- | :--- |
| `install` | `[--dry-run \| --check] [--scope user\|project]` | Atomically installs runtime binary, plugin binary, and Antigravity plugin bundle (backing up existing plugin first). |
| `uninstall` | `[--dry-run \| --check] [--scope user\|project]` | Backs up and removes the plugin directory for the selected scope. |
| `doctor` | *(none)* | Runs the 8-point integrity, permissions, toolchain, SHA-256 drift, and JSON store diagnostic check. |
| `mcp-serve` | *(none)* | Starts the Stdio MCP Server (`MCPServer.serveStdio()`). |
| `fork-fix` | `[--input-json <path\|->] [--workspace <path>] [--cid <cid>] [--title <t>] [--goal <text>] [--note <text>] [--task-kind <k>] [--cluster-mode <m>] [--model <spec>] [--model-label <l>] [--project-id <id>] [--language zh\|en] [--max-rounds <1-3>] [--auto-merge] [--auto-pr] [--wait]` | Creates and dispatches a Fork-Fix job (async `run-job` worker by default; synchronous with `--wait`). Blocked inside Fork sessions. |
| `run-job` | `--job-id <id>` | Internal background worker entry point executing `ForkFixRunner.executeJob(jobId:)`. |
| `send` | `[--job-id <id> \| --target-id <id>] [--message <text>] [--kind <k>] [--reply-to <msgId>] [--delivery direct\|when_idle] [--wait-reply <sec>] [--role <r>] [--no-review] [--monitor-only]` | Sends a DirectPipe message (`sendPeerMessage`) or triggers a follow-up / GUI monitor (`sendFollowUp`). |
| `merge` | `--job-id <id> [--strategy auto\|merge\|pr\|patch] [--pr-title <t>] [--pr-body <b>] [--base-branch <br>] [--keep-worktree] [--force] [--archive]` | Merges or publishes a Fork job (`mergeJob`), optionally archiving the Fork conversation (`--archive`). Blocked inside Fork sessions. |
| `archive` | `[--job-id <id> \| --all-completed] [--workspace <path>] [--cid <cid>] [--force]` | Archives one Fork conversation (with optional `--force`) or batch-archives completed jobs (`--all-completed`). Blocked inside Fork sessions. |
| `notify-parent` | `--job-id <id> [--mark-reported] [--send-ls]` | Builds the Markdown parent report and optionally delivers it via LS + DirectPipe and marks `reportedToParentAt`. |
| `cancel` | `--job-id <id> [--archive]` | Marks job `canceled`, terminates `childPid`/`workerPid` process trees, cleans up the worktree, and optionally archives the conversation. Blocked inside Fork sessions. |
| `status` | `[--job-id <id>] [--cid <cid>] [--workspace <path>] [--json]` | Prints JSON job record(s) from `fork-jobs.json`. |
| `hook-start` | *(reads stdin JSON)* | Internal `SessionStart` hook handler. |
| `hook-prompt` | *(reads stdin JSON)* | Internal `PreInvocation` / `UserPromptSubmit` hook handler. |
| `hook-stop` | *(reads stdin JSON)* | Internal `Stop` hook handler. |
| `hook-guard` | *(reads stdin JSON)* | Internal `PreToolUse` guardrail handler. |

### Dual-Scope Atomic Installer (`Installer`)

- **`--scope user`** (default): Installs plugin assets to `~/.gemini/config/plugins/agy-session-mesh` (override via `AGY_SESSION_MESH_PLUGIN_DIR`).
- **`--scope project`**: Installs plugin assets to `<cwd>/.agents/plugins/agy-session-mesh`.
- **Backup & Atomic Deployment**: Backs up any existing plugin folder to `~/.gemini/session-mesh/backup/plugin-<ISO8601>/` before atomically copying the binary (`0755`) to both `~/.gemini/session-mesh/bin/agy-session-mesh` and `<plugin>/bin/agy-session-mesh`, and writing `plugin.json`, `hooks.json`, `mcp_config.json`, `assets/logo.svg`, `rules/AGENTS.md`, and `skills/session-mesh/SKILL.md` (`0644`). Supports `--dry-run` and `--check` (exiting `1` on `--check` if incomplete).

### 8-Point `doctor` Diagnostics (`Doctor`)

`agy-session-mesh doctor` verifies 8 checks and exits `1` if any `FAIL` occurs:
1. **`Git CLI`**: Verifies `git` is executable (`/opt/homebrew/bin/git`, `/usr/bin/git`, or `PATH`).
2. **`Antigravity CLI (agy)`**: Verifies `agy` is executable (honors `AGY_SESSION_MESH_AGY_BIN`, `~/.local/bin/agy`, `/opt/homebrew/bin/agy`, `/usr/local/bin/agy`).
3. **`GitHub CLI (gh)`**: Optional check (`WARN` if missing, needed only for `pr` strategy).
4. **`Runtime directory`**: Confirms `~/.gemini/session-mesh` exists as a directory with strict `0700` permissions.
5. **`Runtime binary`**: Confirms `~/.gemini/session-mesh/bin/agy-session-mesh` exists and is executable.
6. **`Plugin bundle`**: Confirms all 6 required files (`plugin.json`, `hooks.json`, `mcp_config.json`, `rules/AGENTS.md`, `skills/session-mesh/SKILL.md`, `bin/agy-session-mesh`) exist and JSON files parse cleanly.
7. **`Artifact SHA-256`**: Cross-checks SHA-256 digests across the runtime binary, plugin binary, built/reference binary (if executable), and installed `hooks.json` against embedded `PluginAssets.hooksJSON` to catch stale installs or drift.
8. **`Fork job store`**: Decodes `~/.gemini/session-mesh/state/fork-jobs.json` against `[ForkJobRecord]` schema.

---

## 12. Environment Variables, Runtime Directory Layout & Build/Test Workflow

### Environment Variables

| Variable | Owner | Description |
| :--- | :--- | :--- |
| `AGY_SESSION_MESH_HOME` | User / Test | Overrides runtime root (defaults to `~/.gemini/session-mesh`). |
| `AGY_SESSION_MESH_PLUGIN_DIR` | User / Test | Overrides `--scope user` plugin install path (defaults to `~/.gemini/config/plugins/agy-session-mesh`). |
| `AGY_SESSION_MESH_AGY_BIN` | User / Test | Overrides `agy` executable path and forces CLI execution mode in default `ForkFixRunner`. |
| `AGY_SESSION_MESH_FORCE_CLI` | User | Set to `1` to bypass explicit desktop GUI creation and force headless `agy` CLI execution. |
| `AGY_SESSION_MESH_ROLE` | Internal | Set to `fork` inside headless Fork/review child processes to enforce Fork isolation. |
| `AGY_SESSION_MESH_JOB_ID` | Internal | Binds a headless Fork/review child process to its exact `mf-xxxxxxxx` job ID. |
| `AGY_CODE_REVIEW_NO_MCP` | Internal | Set to `1` during `code-reviewer` runs; switches `MCPServer` to `agy-session-mesh-noop` and short-circuits non-guard hooks while keeping `hook-guard` active. |
| `ANTIGRAVITY_CONVERSATION_ID` | Host | Current session conversation ID injected by Antigravity. |
| `ANTIGRAVITY_PARENT_CONVERSATION_ID` | Host | Direct parent conversation ID for spawned subagents. |
| `ANTIGRAVITY_ROOT_CONVERSATION_ID` | Host | Root conversation ID for nested subagent trees. |
| `ANTIGRAVITY_LS_ADDRESS` | Host | Local loopback `host:port` of the Antigravity Language Server. |
| `ANTIGRAVITY_CSRF_TOKEN` | Host | CSRF header (`x-antigravity-csrf-token`) for local Language Server Connect-RPC calls. |
| `ANTIGRAVITY_LS_VERSION` | Host | Language Server version string (`hub` substring prioritizes Desktop 2.0 Hub endpoint caching). |
| `AGY_BROWSER_ACTIVE_PORT_FILE` | Host | Presence indicates Desktop 2.0 Hub context when prioritizing LS endpoint caching. |

### Runtime Directory Layout (`~/.gemini/session-mesh/`)

```text
~/.gemini/session-mesh/          # 0700 (override via AGY_SESSION_MESH_HOME)
├── bin/
│   └── agy-session-mesh         # 0755 installed runtime binary
├── headless-bin/                # 0700 tamper-checked no-op open/xdg-open shims
│   ├── open
│   └── xdg-open
├── state/
│   ├── fork-jobs.json           # 0600 (+ .lock) up to 100 ForkJobRecord entries
│   ├── hook-roster.json         # 0600 (+ .lock) 24h TTL, up to 256 sessions
│   ├── ls-endpoint.json         # 0600 cached LS address, token, version
│   ├── patches/
│   │   └── mf-xxxxxxxx.patch    # Exported net incremental binary-capable patches
│   └── pipes/
│       └── <cid>.jsonl          # 0600 (+ .lock) per-conversation DirectPipe mailbox (max 100)
├── worktrees/                   # 0700 isolated worktrees: <repoSlug>-mf-xxxxxxxx
├── backup/                      # 0700 timestamped plugin backups: plugin-<ISO8601>/
└── logs/                        # 0700
    ├── errors.log               # 0600 rotated at 256 KiB -> errors.log.1
    └── job-mf-xxxxxxxx.log      # 0600 detached run-job worker stdout/stderr
```

### Repository Source Tree

```text
agy-session-mesh/
├── Package.swift                              # swift-tools-version: 6.2, Swift 5 mode, macOS 26
├── Makefile                                   # targets: build, test, install, doctor, clean
├── plugin.json / hooks.json / mcp_config.json # Native Antigravity plugin manifests
├── assets/logo.svg
├── rules/AGENTS.md                            # Aggressive Fork routing & Keep-or-Archive policy
├── skills/session-mesh/SKILL.md               # Antigravity skill definition
├── Sources/
│   ├── agy-session-mesh/main.swift            # Entry point (enables dataless materialization)
│   └── SessionMeshCore/                       # Core library: CLI, MCP, Hooks, Worktree, Pipe, Runner
└── Tests/
    └── SessionMeshCoreTests/                  # 56 unit tests across 17 test suites (+ test helpers & mock LS)
```

### Build, Test, Install & Validate

**Requirements**: macOS 26, Swift 6.2 toolchain, zero third-party dependencies (`git` required; `agy` required for execution; `gh` optional for remote PR creation).

```sh
# Run the unit test suite
make test

# Build release binary to bin/agy-session-mesh
make build

# Install runtime binary + user-scoped Antigravity plugin (use --scope project for repo-local)
./bin/agy-session-mesh install --scope user

# Run 8-point integrity & SHA-256 verification
./bin/agy-session-mesh doctor

# Validate Antigravity plugin manifests strictly
agy plugin validate . --strict
```

### Using the Archived `cc-haha` Edition

To inspect or build the preserved `cc-haha` desktop integration (`session-mesh` v0.1.x):

```sh
git checkout cc-haha
# or check out the frozen archive tag:
git checkout cc-haha-v0.1.1
```

---

## Documentation & Legal

- Overview README (English / 简体中文): [README.md](README.md) · [README.zh-CN.md](README.zh-CN.md)
- Detailed Chinese technical manual: [README.detail.zh-CN.md](README.detail.zh-CN.md)
- Release notes (`v2.0.0` & `v0.1.0`): [RELEASE_NOTES.md](RELEASE_NOTES.md)
- Security boundaries & guardrails: [SECURITY.md](SECURITY.md)
- Interoperability & third-party notices: [NOTICE](NOTICE)
- Open-source license: [MIT](LICENSE)
