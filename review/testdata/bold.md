# Review r7 - cache settings, round 7 (independent reviewer)

## Findings

**P2-1 - Refusal bypassed when a verified snapshot cuts the held entry's history.**
`pkg/widget/cache.go:41-52` deletes every record below `floor` and clears the snapshot's links before the held entry is compared.

**P3-2 - the "received" flag can be missed after a real failure (transient loss).**
`pkg/widget/loader.go:26-39`: `owned = st.flagged || flagged` (`flagged` is the compare-and-set result).

**P3-3 - status line can go stale, and never shows beside the held notice.**
`pkg/widget/report.go:235-250`.

**P3-4 - one path still neither commits the counter nor raises.**
`pkg/widget/loader.go:90-93`: when `openBatch` fails, the fallback writes the marker only.

## Focus items verified

1. The merge order.

## Unfinished

Nothing.
