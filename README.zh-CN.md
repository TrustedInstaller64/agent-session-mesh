# Antigravity Session Mesh (`agy-session-mesh`)

零第三方依赖的纯 Swift 6.2 Antigravity 跨会话协作与 **Fork 隔离修复 + 自动二次复审** 插件。

## 核心能力
1. **Worktree 感知跨会话名册（Hook 引擎）**：毫秒级响应 `SessionStart` / `PreInvocation` / `Stop` / `PreToolUse`，通过 `git rev-parse --git-common-dir` 将所有隔离 Worktree 归并至同一仓库根，自动向主会话注入 `[mesh-roster]` 与 `[mesh-fork]` 实时状态，并在 Fork 子会话中通过 `PreToolUse` 硬拦截递归调用 `mesh_fork_fix`。
2. **无损脏工作树克隆（`WorktreeManager`）**：利用 `git stash create`（主工作树与暂存区零变动）+ 未追踪文件复制，在 `~/.gemini/session-mesh/worktrees/` 切出独立分支 `fix/mesh-<jobId>` 并建立内部基线提交；复审通过后支持干净分支 `git merge --no-ff`、带脏主树的 `--check --3way` 无损增量补丁回写，以及远端仓库 `gh pr create` 提 PR。
3. **修复 ↔ `code-reviewer` 自动二次复审状态机**：拉起独立 Fork 修复会话（继承主会话上下文摘要与审查 Findings），修复后自动调用只读 `code-reviewer` 复审（设置 `AGY_CODE_REVIEW_NO_MCP=1` 零 MCP 干扰）；若存在 `critical`/`major` 阻塞项则自动 `--resume` 同一 Fork 会话重修（最多 2 轮）；默认通过后停在 `ready_to_merge` 等待用户或主分支确认合入（亦支持 `autoMerge: true`）。
4. **原生 Stdio MCP 服务端（`mcp-serve`）**：向主会话直接暴露 6 个工具：`mesh_list_peers`、`mesh_read_peer`、`mesh_fork_fix`、`mesh_send_peer`、`mesh_merge_fork`、`mesh_archive_fork`。

## 构建与安装
```sh
make test
make install
./bin/agy-session-mesh doctor
agy plugin validate . --strict
```
