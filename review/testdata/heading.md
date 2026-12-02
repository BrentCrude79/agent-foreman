# Review report - widget cache expiry (example)

## Verdict

The cache expiry change is sound apart from three hardening notes.

## Findings

### P3-1 - Expiry is not re-checked after a slow reload
`pkg/cache/expiry.go:120-138` and `150-159`.

The reload path reads the clock once before the load and reuses it after.
A slow load can leave an entry that is already expired marked as fresh.

### P3-2 - Eviction callback ignores the entry's owner
`pkg/cache/evict.go:44-52`.

The callback is keyed by name only, so two owners with the same name share one callback slot.

### P3-3 - Stats endpoint compares the token without a constant-time check (safe today)
`web/src/stats.ts:210-221` (`isStatsRequestAllowed`:
the token is a random 32-byte value, so this is a note, not a bug).

## Three riskiest spots

1. The reload path.
