# Calibration kit

This kit measures reviewers. A reviewer can be any model or any person.

You plant known defects in small review cases. You add clean cases as controls. Each reviewer gets the cases blind, one case per job. Then the kit scores every reply against a key. It answers three questions: which reviewer finds what, at what cost, and with how many false alarms. It keeps the tables between runs.

The kit never runs a model. It never changes a repository. It needs Python 3.9 or later and nothing else. It works the same on Windows, macOS and Linux. All files are UTF-8 with LF line ends. It uses no network, no shell and no subprocess.

## Try it

Run these from this folder. They use the made-up example in `example/`.

```
python calibrate.py check --pack example/pack --key example/key/key.json
python calibrate.py brief --pack example/pack --case ttl-cache
python calibrate.py score --pack example/pack --key example/key/key.json --reply example/reply-model-a.txt --reviewer model-a --seconds 40 --cost 0.02 --grades example/grades-example.json --out runs
python calibrate.py table --out runs
```

`check` tests the pack and the key. `brief` prints what one reviewer is given. `score` scores a reply file and keeps the run in `runs/`. `table` prints the tables for all kept runs. Keep your own `runs/` folder out of git.

Run `score` once without `--grades` first. It lists the findings that matched no planted defect. Read them. Write your verdicts in a grades file like `example/grades-example.json`. Then run `score` again with `--grades`.

## Layout

```
my-pack/                 what a reviewer may see
  cases/
    cache-ttl.md         one file per case, the file name is the case id
    slug-clean.md
somewhere-else/
  key.json               the key, never inside my-pack
```

A case id is 1 to 40 characters of `a-z`, `0-9` and `-`. A case file is plain Markdown. Show the code with its file path and with a line number at the start of each line, as in `example/pack/cases/`. The key's `line` values are those numbers.

The key file:

```
{"version": 1,
 "cases": {
   "cache-ttl": {"defects": [
     {"id": "ttl-unit-mixup", "file": "cache/cache.go", "line": 27, "line_end": 27,
      "severity": "P2", "points": 2, "note": "one plain sentence about the defect"}
   ]},
   "slug-clean": {"defects": []}
 }}
```

- `id`: 1 to 40 characters of `a-z`, `0-9` and `-`. Unique in the whole key.
- `file`, `line`: where the defect is, as the case text shows it. `line_end` is optional, for a range.
- `severity`: `P1`, `P2` or `P3`.
- `points`: a whole number above zero. The default is 2 for P1 and P2, and 1 for P3.
- `note`: your own words, kept for you. It must not appear in any case.
- A case with an empty `defects` list is a clean control. A pack needs at least one.

A key with an unknown version, a duplicate defect id, a wrong type or an unknown field is refused with one line that names the case. That is exit code 2.

`check` fails (exit code 1) when:

- the key file is inside the pack folder (resolved paths are compared, so `..` does not help);
- a case has no key entry, or a key entry has no case;
- a case id is not `[a-z0-9-]{1,40}`;
- a defect id, or a note of 12 or more characters, appears in any case file (spaces and case are ignored);
- there is no clean control.

Give defects distinctive ids, such as `ttl-unit-mixup`. A short common word as an id will be found in a case and fail the check.

## Plant defects well

- Keep each defect small. One behaviour, one place.
- Make it realistic. Use the kind of slip a tired person makes, not a puzzle.
- Plant one defect per case at first. It makes the scoring clear.
- Do not mark it. No comment, no odd name.
- Write the clean controls to look just as suspicious. Give them a flag variable, a tight loop, an odd-looking condition. A control that looks plain tells you nothing about false alarms.
- Write the case yourself. Do not copy text from a project where the reviewer may have seen the fix.
- Test the pack on yourself first. If you cannot find the defect in a minute, it is too hard or unfair.

## Keep it blind

- The key stays outside anything a reviewer can read. Never put it in the prompt. Never put it in a repository the job can open.
- `brief` takes no key and never reads one. Use its output as the prompt, and add nothing from the key.
- Do not tell the reviewer how many defects there are, or which case is the control.
- Retire a pack once its key has been seen by a reviewer, or once a model may have been trained on it. Plant a new one.

## One case per job

Give each reviewer one case in each job. Do not give a whole pack in one prompt. A wider job finds less: the reviewer spreads its attention and the tables turn into a test of stamina. One case per job also gives you a clean time and cost for each case. Add the seconds and cost of all the jobs for one reviewer when you run `score`.

Run `brief` for each case. A reviewer answers in this form:

```
CASE <id>
FOUND: P1 path/to/file.go:123 | one-line statement
END CASE
```

A case with nothing to report is answered with `NOTHING` between `CASE <id>` and `END CASE`.

You may pass several `--reply` files to one `score`. Replies may have Markdown bold, bullets, backticks, Windows line ends, line ranges such as `file.go:12-20`, Windows path separators and extra text around the blocks. Text outside the blocks is ignored.

## How scoring works

- A finding matches a defect when the file agrees and the line is within `--slack` lines (default 5) of the defect's lines. Files agree when whole path components match from the right, at least the file name. When both paths are longer, they must agree on all the shared components.
- One finding matches at most one defect, and the reverse. The closest line wins. A tie goes to the defect that is first in the key. The order of the replies does not change the result. Exact repeats of one finding count once.
- A hit with the wrong severity still earns its points. The severity call is counted separately: right, too low, too high.
- A finding in a keyed case that matches nothing is `unkeyed`. It may be a real find. The kit lists it for a person to grade. By itself it is not a false alarm.
- A finding in a clean control is a false alarm.
- A case with no block, or with a block that cannot be read, is `not answered`. It is never treated as `NOTHING`. A block with no `END CASE` line cannot be read.
- If a case has more than one block, the last one counts and a warning is printed.
- A grades file is a JSON list of `{"case", "file", "line", "verdict"}`. The verdict is `real` or `false_alarm`. A `real` one is counted as an extra. A `false_alarm` one is counted as a false alarm. The rest stay `ungraded`.

## What is kept

`score --out DIR` writes one file for each run: `<reviewer>-<UTC time>.json`. It never overwrites a file. If the name exists it adds `-2`, `-3`. The file is written to a temporary file in the same folder and then renamed.

A run holds the SHA-256 of the pack's cases and of the key, the totals, and the case ids and defect ids that were hit or missed. It holds no note text and no reply text. Line ends do not change the pack hash.

## How to read the table

`table --out DIR` prints one table for each pack and key hash pair, with the best score first. Runs on different packs are never put in one table. `--pack DIR` shows only the runs on that pack.

Below each table you get which defect ids each run hit and missed, and a table of every pair of reviewers: how many defects the two find together. Pairs matter because a team is chosen from pairs. Two reviewers who find the same defects add little. Two who find different ones add a lot.

Be careful with the numbers.

- A small pack gives rough numbers. A difference of one or two defects is noise.
- Run each reviewer more than once if you can. A model gives different answers on different days.
- Scores fit one pack on one date. A new model version, a new prompt or a new pack is a new measurement.
- Cost has no unit in the kit. Use one unit for all runs.
- Look at false alarms and `not answered` as well as points. A reviewer that finds a lot and cries wolf is costly to read.

## Limits and exit codes

- A reply, key, case or grades file over 4 MB is refused. A pack with more than 500 cases is refused.
- Exit code 0: fine. 1: the check failed. 2: wrong use or unreadable input, including a key that is wrongly formed. Errors are one line on stderr, with no traceback.

## Tests

```
python -m unittest test_calibrate -v
```

Run it from this folder.
