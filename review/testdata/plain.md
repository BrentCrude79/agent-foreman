# Review: sample-branch (aaaa111..bbbb222)

## Findings

### P2 - Late notice may never be stored (queue.go, readEntry/examine) [inference]
`recordLate(prev, next, ...)` is called, then the non-stale branch returns with only `newer = true`, so the notice is lost.

### P3 - Deleting a widget orphans its cache file (widget_delete.go, removeFiles) [fact]
The delete path lists the new files only.

### P3 - Missing value is a throw; first-run behavior depends on the caller (loadConfig.ts, refreshConfig) [fact]
The caller does not catch it.

## Focus items verified

1. The new branch.
