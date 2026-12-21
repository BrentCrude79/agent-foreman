# Per-job cost

`job_cost.py` reports how many Claude cost units each local-model queue
job took, from local files only. It reads:

- `--transcripts` (or `AF_TRANSCRIPTS`): a folder of `*.jsonl` Claude
  Code session transcripts, searched recursively. A missing required
  location is an error.
- `--queue` (or `AF_QUEUE`): the drafts queue folder with `done/`,
  `held/`, `pending/`, `running/`, `cancelled/` and `failed/` subfolders
  of `*.job` files, plus optional `fq-run-*.log` files.
- `--repo` (or `AF_REPO`, optional): for the commit lines.
- `--api-ledger` (or `AF_API_LEDGER`, optional): an API ledger CSV.

## Flags

```
python -I job_cost.py --since 2026-12-13 [--until 2026-12-20]
  --transcripts DIR --queue DIR [--out DIR] [--weights FILE]
  [--pin-names PIN1,PIN2] [--repo DIR] [--api-ledger FILE]
```

`--out` defaults to `./job-cost-<since>`. `--weights FILE` (JSON with
`rates` and `weights`) replaces the built-in rates (input 1, cache
write 1.25, cache read 0.1, output 5) and model weights (opus 1.0,
sonnet 0.6, haiku 0.2, fable 1.0). `--pin-names` folds pin names into
job families; `-kN` continuations always fold.

## Units

A call naming a job in its tool inputs is `direct`. A call naming no
job but following an earlier call in the same turn (a turn ends at the
next real user or peer message) is `carried`. Direct and carried units
stay in separate columns everywhere. A call naming several jobs splits
its units evenly. Calls by non-Claude models are skipped.

## Output

`job-cost.csv` and `job-cost.md` in `--out`, plain ASCII.

Example `job-cost.csv`:

```
job,queue_state,direct_units,carried_units,of_which_subagent,calls,first_utc,last_utc,master_commits,master_lines_added,local_runs,local_turns,denied_calls
dr-x-1221,done,60,60,0,2,12-14 12:00,12-14 12:00,0,0,0,0,0
```

Example `job-cost.md` excerpt:

```
# Per-job Claude cost, local-queue jobs, 2026-12-13 to 2026-12-20

Transcript files read: 1. Claude units in window: 0.0M; tied to a local job directly: 0.0M (83%), by carry within a turn: 0.0M (17%).

| job | state | direct M | carried M | calls | master commits | lines added | local runs | denied calls |
|---|---|---|---|---|---|---|---|---|
| dr-x-1221 | done | 0.00 | 0.00 | 2 | 0 | 0 | 0 | 0 |
```

## Tests

From this folder: `python -I -m unittest`
