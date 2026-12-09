# Antigravity Session Mesh (`agy-session-mesh`)

Zero-dependency Swift 6.2 plugin for Antigravity providing worktree-aware cross-session peer rosters, isolated Git Worktree Fork-Fix loops with automated `code-reviewer` re-review, and a native Stdio MCP server.

See [README.zh-CN.md](README.zh-CN.md) for full Chinese documentation.

## Build & Install
```sh
make test
make install
./bin/agy-session-mesh doctor
agy plugin validate . --strict
```
