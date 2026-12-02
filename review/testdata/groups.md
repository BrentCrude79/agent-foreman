# Review: queue persistence, round 2 (example)

## P1

None.

## P2-1. The retry marker is written on any error, not only after a failed flush

- **Where:** `queue_flush.go:40-55`, `:200-214`; `store/marker.go:12-20`.

The marker is written before the error is classified, so a clean shutdown error leaves a stale marker.

## P2-2. Compaction ends every reader on each no-op pass

- **Where:** `store/compact.go:88-97`, together with `store/readers.go:30-31, 44-45`.

A pass that removes nothing still bumps the generation.

## P3-1. A refused retry clears the backoff counter without proof of progress

- **Where:** `api/retry.go:301-309`.

## P3-2. Byte forms and the length prefix: no defect, one hardening note

The length prefix is checked on both paths; a comment would help the next reader.

## Focus 2: the recheck

`flushAfterFailure` reads the marker under the queue mutex.

## Three riskiest spots checked

1. The marker write.

## Not checked

The benchmark harness.
