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
  Without a header, the first three columns are `timestamp, job,
  cost_usd`. With one, the columns are found by name (`timestamp`,
  `job` or `name`, `cost_usd`). Only rows in `[since, until)`
  naming a known job family add to that family's `api_usd` column.
  A given path that does not exist is an error (exit 2).

## Flags

```
python -I job_cost.py --since 2026-12-13 [--until 2026-12-20]
  --transcripts DIR --queue DIR [--out DIR] [--weights FILE]
  [--pin-names PIN1,PIN2] [--repo DIR] [--api-ledger FILE]
  [--branch master] [--skip-older-files]
```

`--out` defaults to `./job-cost-<since>`. `--weights FILE` (JSON with
`rates` and `weights`) replaces the built-in rates (input 1, cache
write 1.25, cache read 0.1, output 5) and model weights (opus 1.0,
sonnet 0.6, haiku 0.2, fable 1.0). `rates` must be exactly four
numbers and `weights` a mapping of name to number, each from 0 to
1000000; any other shape or key is an error. The longest weight name
found in a model's name wins. `--pin-names`
folds pin names into job families (matched case-sensitively as
given); trailing `-kN` continuations always fold. `--branch` (default
`master`) selects the branch for `git log`; a non-zero `git` exit
is an error. `--skip-older-files` skips transcripts last modified
before `--since`. It is much faster on a large folder, but it misses
calls in files whose modified time was changed (a restored copy, for
example), so it is off by default. `--until` is exclusive and must be after `--since`.
Exit 0 on success; exit 2 with an error line on stderr on any bad
input (missing or non-git `--repo`, bad `--weights`, bad window,
symlinked `--out`, missing or unreadable `--api-ledger`, unwritable `--out`).

## Units

A call naming a job in its tool inputs is `direct`. A call naming no
job but following an earlier counted Claude call in the same turn (a
turn ends at the next real user or peer message) is `carried`: user
prompts and non-counted calls never set carry. Direct, carried and
subagent units stay in separate columns everywhere. A call naming
several jobs splits its units evenly. Calls by non-Claude models are
skipped; an unknown Claude model gets weight 1.0 and is listed once
on stderr. In a `subagents/` transcript, a call naming no job is
attributed from the first prompt of that transcript into
`subagent_units`, never as `direct`; explicit tool-input job ids
always win. A call copied into a second transcript (a resumed
session) counts once. Files that cannot be read, invalid job ids and
bad ledger rows are counted on stderr, never printed. Malformed transcript lines are skipped and counted on
stderr. Local runs come from `fq-run-*.log` END lines (deduplicated,
known jobs only): the year comes from a full date in the line, from
the log file name (moving on a year when the log runs past New Year),
or from the window when the date fits it in exactly
one year. Any other line is skipped, never guessed. Log times are read
in the time zone of `--since` (UTC when it has none). "Claude units in
window" covers every counted Claude call, tied to a job or not; the
direct, carried and subagent totals are parts of it.

## Output

`job-cost.csv` and `job-cost.md` in `--out`. Both are
written in full before either replaces the last run's file.

Example `job-cost.csv`:

```
job,queue_state,direct_units,carried_units,subagent_units,calls,first_utc,last_utc,master_commits,master_lines_added,local_runs,local_turns,denied_calls,api_usd
dr-x-1221,done,60,60,0,2,2026-12-14 12:00,2026-12-14 12:00,0,0,0,0,0,0.0
```

Example `job-cost.md` excerpt:

```
# Per-job Claude cost, local-queue jobs, 2026-12-13 to 2026-12-20

Transcript files read: 1. Claude units in window: 0.0M; tied to a local job directly: 0.0M (50%), by carry within a turn: 0.0M (50%), by a subagent's first prompt: 0.0M (0%).

| job | state | direct M | carried M | subagent M | calls | master commits | lines added | local runs | denied calls | api_usd |
|---|---|---|---|---|---|---|---|---|---|---|
| dr-x-1221 | done | 0.00 | 0.00 | 0.00 | 2 | 0 | 0 | 0 | 0 | 0.00 |
```

## Known limits

Streaming duplicate lines keep the first line's timestamp, and
carry depends on file order rather than chronology. The Markdown
table is capped at 80 rows, jobs with Claude calls first. The
transcript, job file and run log formats are the ones this kit's
queue and current Claude Code write; a changed format shows up as
skipped lines or missing jobs.

## Tests

From this folder: `python -I -m unittest`
