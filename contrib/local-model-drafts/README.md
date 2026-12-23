# Local-model drafts

A standing pipeline that lets a small local model draft Go tests (and read logs) in throwaway git worktrees while a
stronger model or a human stays in charge. The pipeline queues jobs, runs the model with a static safety gate in
front of every command, grades the result, and leaves finished work for review. It never runs by itself: you start
it, and it stops when a `STOP` file appears.

These files are shipped as a copy for reference and adaptation. Read the scripts and the gate before you trust them.
A static gate is not a sandbox (see "What a static gate cannot stop").

Needs: Windows with PowerShell 5.1, Git Bash, Python 3, Go, git, and an OpenAI-compatible local model server on a
loopback address. A remote test host (ssh, Windows) is optional.

## Files

| File | What it does |
|---|---|
| `drafts.env.example` | Settings: copy it to `drafts.env` (not shipped, and ignored by git). The environment wins over the file, except in the shims (see "Settings"). |
| `drafts-env.sh` | `load_drafts_env` reads `drafts.env` for the bash scripts; `load_drafts_env_literal` reads it, as typed, for the shims. |
| `drafts_enqueue.py` | Validates one job and writes its `.job` file into `pending/`; with `--targets FILE`, fans one request out into one job per target (see "Fan-out and fan-in"). No model involved. |
| `drafts_fanin.py` | Builds one report (`groups/<id>.report.md`) over the jobs of a fan-out group. Read-only except for that file. |
| `drafts-queue.sh` | The runner: `run`, `combine <tag>`, `status`. Picks jobs, waits for the window, runs the model, grades, continues, tops up. |
| `drafts-lib.sh` | Helpers the runner and tests share: gated `go`, git without hooks or fsmonitor, worktree checks, hunt checks. |
| `drafts_gate.py` | The static gate: `check <worktree>` and `shim go\|gofmt`. Fails closed. |
| `shim/go`, `shim/gofmt` | What the model's shell sees as `go` and `gofmt`. Each calls the gate, scrubs the environment, then runs the real tool (`DRAFTS_GO`, `DRAFTS_GOFMT`). |
| `drafts_grade.py` | Grades a finished job: runs the gate first, then vet, the tests, coverage, forbidden-text and kind-specific rules. |
| `remote_grade.py` | Runs the grading steps on the remote test host (`DRAFTS_REMOTE_HOST`); falls back to local when it is down. |
| `remote-job/` | Runs a whole job on a second Windows machine, next to the model (`DRAFTS_REMOTE_JOB_HOST`); see its README. |
| `remote-gotest/remote-gotest.sh`, `run-go.ps1`, `grade-go.ps1` | Ship a snapshot of a checkout to the remote host and run go or the grade steps there. The remote folder is `agent-foreman-build`. |
| `gate_blocked_files.py` | Lists non-test Go files the gate already refuses, so briefs can say which files the model cannot touch. |
| `relay-due.sh` | Lists finished results not yet passed on (`mark ID..` records them). |
| `wait-window.ps1` | Waits until the window rule opens; `-Check` prints one JSON line and exits 0 (open) or 8 (closed). Starts nothing. |
| `yield-guard.ps1` | Runs `DRAFTS_YIELD_HOOK` while a job runs and, when the hook says to give way, ends every process tree the job started. |
| `drafts-server.ps1` | PowerShell helpers: settings, the window rule, game detection, model start and stop. |
| `run-model-task.ps1` | Runs one model task in a worktree, with the shims first on `PATH` and no Claude Code setting sources. |
| `textcall.ps1` | Carries out a Write or Edit the model returned as plain text, only inside the job's worktree (never in `.git` or `.claude`). |
| `lists/*.txt` | The gate and grader lists (generic examples; add your own). |
| `test-*.sh`, `test_*.py` | The tests (see "Tests"). |

## Settings

Copy `drafts.env.example` to `drafts.env` beside the scripts (no `drafts.env` ships; git ignores it), or, for the
runner, point `DRAFTS_ENV` at another file. Lines are `KEY=VALUE` or `KEY="VALUE"`; `$HOME` and `~` expand; no
command substitution.

The shims, and the gate when a shim runs it (`shim` mode), read only the `drafts.env` beside the scripts, take
the first line for each key exactly as typed, and ignore the environment, `DRAFTS_ENV` included. That is on
purpose: a variable on the model's command line must never be able to point the gate at other lists, other
worktree roots, another Python, another go or another git. So `DRAFTS_PYTHON`, `DRAFTS_GO`, `DRAFTS_GOFMT`,
`DRAFTS_GIT`, the gate's three lists, `DRAFTS_WORKTREES` (or `DRAFTS_REPOS`) and `DRAFTS_GATE_LOG` (when set) must
be absolute paths there, without `$` or `~` (a relative or unexpanded value counts as unset, and the shim refuses).
The runner, the graders and the gate's `check` mode keep environment overrides, for tests and one-off runs.

| Key | Meaning |
|---|---|
| `DRAFTS_HOME` | Root of `queue/`, `runs/`, `briefs/`, `state/` (default `$HOME/.agent-foreman/drafts`). The state folder (`DRAFTS_STATE` overrides it; tests use that) must be on a drive and outside the repository: the runner makes a relative one a full path against the folder it starts in, and refuses a UNC path or one inside the repository. |
| `DRAFTS_REPOS` | `key=path` pairs; the first key is the default repository. |
| `DRAFTS_WORKTREES` | Worktree roots the gate accepts, separated by `\|`. When empty, the roots derive from `DRAFTS_REPOS` as `<repo>/.claude/worktrees`. No roots refuses everything. |
| `DRAFTS_PKG_ROOTS` | Top-level folders a job's package may live under, separated by `\|`. |
| `DRAFTS_SLOW_PKGS` | Packages with slow suites: the model is told to use `-run`; grading treats them as heavy. |
| `DRAFTS_PROGRESS` | `1` (default): every brief gets a standard section asking for `fq-progress.md` blocks; `0`: no section. |
| `DRAFTS_REPORT_POINT` | Percent of its turns a job runs with, `50` to `100` (default `85`; `100` turns the report point off; any other value stops the runner at start with one line). |
| `DRAFTS_REPORT_TURNS` | Turns of a report-only continuation (default `12`). |
| `DRAFTS_FANOUT` | `on` (default), `areas` or `off`: the shape `drafts_enqueue.py --targets` gives a request. `DRAFTS_FANOUT_<AGENT>` sets it for one lane. |
| `DRAFTS_PYTHON` | Python 3 (run with `-I`); an absolute path, as the shims require. |
| `DRAFTS_GO`, `DRAFTS_GOFMT` | The real go and gofmt executables the shims run. The shims refuse without them. |
| `DRAFTS_GIT` | The real git, by absolute path. The gate, `gate_blocked_files.py` and the runner run git only through it (the runner takes only a `.exe`, and never one inside the repository, also when it looks on `PATH`), the gate from the scripts' folder, never by a bare name (Windows looks for a bare name in the current folder first). The shims refuse without it; elsewhere, when unset, the first `git` in an absolute `PATH` folder is used. |
| `DRAFTS_GATE_LOG` | The gate's log, one line per command it judged; the runner counts its lines to see that a job's commands went through the gate. Default: `gate.log` beside the scripts, for the shims and the runner alike. |
| `DRAFTS_CLAUDE_SETTINGS` | Optional settings file for the model's Claude Code (`--settings`), by full path with a drive letter and outside the repository (the runner refuses a relative path or one inside it: Claude Code starts in the worktree, where the model could write such a file). Claude Code is handed the full path of a copy taken when the run starts, kept in the state folder and held open by the runner until the run ends, so that nothing else can change, move or delete it meanwhile. Claude Code starts with `--setting-sources=`, so no user, project or local settings file applies (a `.claude` folder in the worktree included); this file is the only one. |
| `DRAFTS_MODEL`, `DRAFTS_MODEL_URL` | Model name and a loopback URL. |
| `DRAFTS_MODEL_LAUNCH`, `DRAFTS_MODEL_STOP` | Commands you supply to start (exit 0 = ready) and unload the model. |
| `DRAFTS_MODEL_KEY_FILE` | File holding the server key; never printed. |
| `DRAFTS_MODEL_PROCESSES` | The model's own process names (not counted as a game). |
| `DRAFTS_YIELD_HOOK` | Command checked while a job runs; exit 0 = give way and retry later. |
| `DRAFTS_REMOTE_HOST` | ssh host of the remote test host. Empty = grade locally. |
| `DRAFTS_REMOTE_TEST_ENV` | Optional `NAME=VALUE` set on the remote test run (capital name; value of letters, digits, `._-`). It is set before the run's go settings, which win, and may not name a `GO*` or `CGO_*` variable, `PATH`, `CC`, `CXX` or a proxy variable. |
| `DRAFTS_REMOTE_JOB_HOST`, `DRAFTS_REMOTE_JOB_ROOT` | ssh alias of, and absolute folder on, a second Windows machine that runs whole jobs. Empty host = jobs run here. |
| `DRAFTS_QUIET_START`, `DRAFTS_QUIET_END` | Quiet hours `HH:MM`: no job starts inside, a running job ends when they begin. Empty = none. |
| `DRAFTS_NIGHT_START`, `DRAFTS_NIGHT_END` | Night window hours reported by `wait-window.ps1 -Check`. |
| `DRAFTS_MIN_FREE_VRAM_MB` | Free graphics memory needed before the model starts. |
| `DRAFTS_GAME_CHECK` | `on` pauses the model when a game or a program over 3 GB of graphics memory runs. |
| `DRAFTS_SETENV_PREFIX` | The gate allows `t.Setenv` only for names with this prefix, set to `t.TempDir()`. |
| `DRAFTS_LIST_REFUSED_NAMES`, `_REFUSED_LITERALS`, `_ALLOWED_LITERALS`, `_FORBIDDEN_RAW`, `_REMOTE_SKIP` | The list files. A missing or unreadable list makes the gate or grader refuse. |

Copy the shipped `lists/` folder somewhere of your own, name each file by its absolute path in `DRAFTS_LIST_*`, and
add your own entries: file-name patterns the model may not touch, literals it may not write, literals that are
allowed anyway, text that must never appear in a draft, and files the remote snapshot leaves out. The shipped
entries are generic examples only.

Other environment variables exist for tests and dry runs; the header of `drafts-queue.sh` lists them.

## Jobs

`drafts_enqueue.py` writes one file per job:

    pending/<prio>-<open>-<yyyymmddHHMMSS>-<id>.job

`prio` is 1, 2 or 3 (lower runs first). `open` is 0 for an open-area job (sorts first inside its class) or 1.
Priority is by file name, so the queue sorts by name. The folders are `pending/`, `running/`, `done/` and `held/`.
The file is one line of ten space-separated fields, `-` where a kind uses none:

    id kind brief base turns pkg other tags files re

An optional 11th field is a repository key from `DRAFTS_REPOS`; other repositories are for `logtriage` jobs only.
Kinds: `hunt`, `cover`, `testgap`, `fixtest`, `logtriage`. A `cover` or `testgap` id must end in two digits (the
grader derives the test file name from it) and needs `files` and `re`.

Control files: `STOP` ends the runner after the current job; `PAUSED` stops new jobs from starting; `runner.lock`
keeps two runners from running at once.

Two runners can share one queue folder (two local models, perhaps on two machines). Each sets `DRAFTS_AGENT` (default
`main`); its start log lines end with `agent <name>`, its stop file is `STOP-<name>` and its lock `runner-<name>.lock`
(`main` keeps `STOP` and `runner.lock`). `DRAFTS_FIRST` lists the security grades (S1, S2, S3, read from the first 80
lines of the job's brief; no grade line means S1, logged once per job) the agent takes first. `DRAFTS_AGENTS` lists the
agents that may pin a job: an id holding `-<agent>-` runs only on that agent (the first listed one owns an id with two
pins). A job is claimed with an atomic `mkdir` in `claims/` before it moves to `running/`, because a plain `mv` can
let two runners win on Windows; `running/<job>.agent` names the claiming agent, and a restarting runner puts back only
its own running jobs.

Every runner on one queue must use the same `DRAFTS_AGENTS` list in the same order (the first listed agent owns an id
holding two pins). Agent names should not contain each other in a way that confuses the pin pattern: the pin is
`-<agent>-` with the dashes, so agents `b` and `bb` are fine (`-b-` does not match `-bb-`). A claim folder older than
30 minutes counts as left by a dead runner, so the machines' clocks must agree within that. The runner lock holds
`hostname pid`; a lock from another machine is never removed automatically (the runner prints the `rm -rf` to run by
hand once that runner is gone, and exits 9).

## Progress file and report point

A run may be stopped at any time (turn cap, quiet hours, a game), and a small model that is cut off has usually said
nothing yet. So every brief the runner hands out is the original plus a standard section (`## Progress file (added by
the runner)`) asking the model to append a block to `fq-progress.md` in its worktree after each item, case or step:
`STEP <n>: FOUND <one line>`, `STEP <n>: NOTHING <one line>` or `STEP <n>: DONE <one line>`, then a few lines of
evidence. The combined brief is written to the run folder (`brief-sent.md`); the original in `briefs/` is never
changed. A brief that already mentions `fq-progress.md` gets no second section; `DRAFTS_PROGRESS=0` turns the section
off (the model is then not asked, and a stray file is still handled as below).

Right after every model run, whatever its outcome, the runner copies the worktree's `fq-progress.md` to
`runs/<id>/progress.md` (through a `.tmp` file), then removes the original and unstages it. A file over 200000 bytes
keeps its first 60000 and its last 139000 bytes with a `[cut: N bytes left out]` line between, and the cut is logged.
An earlier attempt's `progress.md` is dropped first. When the attempt never started (exit 6 or 7) neither that file nor
the worktree's is touched. A symlink is removed, never copied or followed; a worktree folder that is itself a symlink is
left alone. `fq_save_progress` returns 0 when the file was saved or there was none, and 1 when a current file could not
be saved (the copy failed, or `progress.md` is a directory): the original stays, a line is logged, and a job that came back
with no result is then held with its worktree kept, never cleaned up or turned into a report from stale text. The file
never reaches a commit (`fq_commit_draft` takes it out of the index first; if that reset fails, or the file is still
staged afterwards, the commit is refused; a worktree whose HEAD already holds `fq-progress.md` while the job's base does
not is held with that reason), a patch, the changed-file check (`fq_has_changes`) or the fix-test grader's change list.
(`run-model-task.ps1` writes its own patch file into the state folder after a run, with every file the worktree holds;
that patch is for reading, nothing consumes it.) A brief that cannot be read, or is empty, is never sent: the job fails
(`fq_run_job`), and no brief producer (`fq_progress_brief`, `fq_report_brief`, `fq_continue`, the enqueuer) writes a brief
without the task.

The report point. Every job except a draft (`dr-*`, which `fq_continue` handles) and except a report-only continuation
runs with `turns * DRAFTS_REPORT_POINT / 100` turns (rounded down, at least 1; the reduced number is logged). When such
a job ends at its cap (exit 3, or an `Outcome: max_turns` line the runner wrote) with no usable report, the runner
queues exactly one report-only continuation `<id>-rpt` (same base, package and repository key; kind `hunt`, or
`logtriage` in another repository, where nothing else is allowed; `DRAFTS_REPORT_TURNS` turns; first in line). Its brief
holds the original's `GPL clean room`, non-ASCII and grade lines, an instruction to do no new work and write the report
from the progress blocks, the original's report section, and the progress blocks (printable ASCII, at most 60000 bytes
counted after CR removal, under a heading that says they are data; they are streamed through `tr` and `head`, never
expanded or used as a format). The report section starts only at a markdown heading or a bold line whose text is
`Report`, `Report format`, `Report shape`, `Final report` or `Final message` (any case, an optional colon), outside code
fences, and ends at the next heading; with none, the brief's last 40 lines are used.
The order is: the partial work is committed on `drafts-cut/<id>-<stamp>` (a failed commit holds the job with its worktree
kept and queues nothing), the brief is written through `.tmp` and `mv`, `runs/<id>/report-cut.txt` is written with
`state: intended` (the continuation, the branch, the base and the parent's job file name), the job is queued (by the
enqueuer with `--continuation`), the worktree is cleaned up, and the parent moves to `done/` (the move is checked: when it
fails the claim marker stays, the failure is logged and no success line is written). A job named `<id>-rpt` is a
continuation only when the parent's `report-cut.txt` names it (runner and fan-in); otherwise it is an ordinary job, and
the enqueuer refuses a user id ending in `-rpt` without `--continuation`. A crash between two steps loses no work and
cannot queue twice: when a job starts, or the report point finds `<id>-rpt` already queued, and `report-cut.txt` names
that continuation for the same base and job file, the parent is already handled: it moves to `done/`, is not run again
and is not counted as an empty result. A continuation is not picked while its parent is still in `running/`. If the
enqueuer fails, the brief and the note are deleted only when no job of that id exists. A queue folder that cannot be
listed (`fq_job_where` returns 1) means "not known": nothing is queued and the job is held. This is not an empty result
for the stop-after-three counter. The runner refuses, and handles the job as an empty result, when the id would be over
60 characters, when `<id>-rpt` is already pending, running, done or held (and not named as above), or when the original
brief is gone or empty. A report-only job is never chained, is not failed for lacking a test file (no replay, no gate-line
demand; it must change no file), shows as a continuation in `status` and in its `result` log line. If it too comes back
empty, the runner writes a mechanical report from the parent's `progress.md` with no model call (`FOUND:` from the first
`STEP n: FOUND`, else `NOTHING: (mechanical, PARTIAL) ...`, the kept branch and its diff stat, the blocks quoted; a line
holding the template text `<one line>` is not a block); with no `STEP` block at all the job is held as empty.
`DRAFTS_REPORT_POINT=100` turns all of this off.

## Fan-out and fan-in

`drafts_enqueue.py --kind hunt|logtriage --id G --brief B.md --base HEX --turns N --targets FILE` turns one request into
several jobs. FILE is UTF-8 text, one target per line as `<package path><TAB><one-line target>`; blank lines and `#` lines
are ignored; 1 to 50 targets; each package follows the `--pkg` rules; a control character, a duplicate (same package and
target) or a target over 300 characters is refused with its line number. `--pkg` and `--targets` are not given together; a
plain request works as before. The jobs are `G-t01`, `G-t02`, ..., each with its own brief `G-tNN.md` (the original, then
`## Your one target (added by the enqueuer)`, the package and the target). The original brief is never changed, and an
empty original is refused. Everything is checked first (a queue folder that cannot be listed refuses the request). Then the
group is reserved with an exclusive create of `groups/G.json.new`, so a second enqueue of the same id is refused; briefs
and temporary files are created exclusively under names with a random part; the briefs and the final `groups/G.json`
(version, id, kind, base, targets with their job ids) are in place before any job file is visible. The job files are then
renamed into `pending/` one after another: **the jobs become visible one after another, not all at once**, and a runner
may start the first while the last is still being renamed. If a write fails (or the enqueue is interrupted), a job already
in `pending/` is renamed back to a hidden name first; if that fails a runner has claimed it, so its brief and the group
file stay, and the message says exactly which jobs are queued and which files could not be removed (exit 4; it never says
"nothing was queued" when that is not certain). A `groups/G.json.new` left behind by a dead enqueue, older than 10
minutes and with no job of that id in any queue folder, is taken over together with its briefs. A crash after the group
file was placed but before every job was renamed leaves the group file: remove it and the briefs by hand before reusing
the id. There is no directory fsync on Windows. The targets file is written by you or reviewed by you: its text goes into
the briefs the model reads, so treat it as instructions to the model, not as data.

`DRAFTS_FANOUT` (or `--fanout`) picks the shape, and can be set per lane with `DRAFTS_FANOUT_<AGENT>`:

- `on` (default), for local models: one job per target. A small model covers one thing well and loses the thread when
  given a list: its context fills with earlier targets, it stops after the first finding, and a cut-off loses every
  target that was still to come. One target per job finds more, and a cut loses only that target.
- `areas`, for paid or quota-limited models: targets of the same area (the first two path components of the package)
  share one job, unrelated areas get their own. Fewer sessions, each with the context of one area.
- `off`: one job with every target listed in its brief.

`drafts_fanin.py --home DIR --group G` writes `groups/G.report.md` (through a temporary file and a replace): a table of
target, job and state (found, nothing, held, no verdict, waiting), then each job's result block in target order (a block
over 20000 characters is cut with a note). A job that has a report-only continuation is represented by it, when the job's
own `report-cut.txt` names it. `no verdict` is a finished job whose result has no `FOUND:` or `NOTHING:` line, or that left
no report at all (a blank `report.md` falls back to the log); it is listed, and `Complete:` says how many targets have none.
Exit 0 = complete, 3 = some job is still waiting, 1 = bad input. The group file must hold what the enqueuer writes: at most
50 targets, job ids `G-tNN` of this group, no duplicate target, a package of at most 200 and a target of at most 300
characters, and at most 4 MiB. Result text is only ever data: fenced, never executed, never used as a path.
The runner calls it after a job whose id ends in `-tNN` (or `-tNN-rpt`) and that has a group file finishes or is held; a
failure there is logged and never affects the job.

## Continuations, top-up, combine

A draft (`dr-*`) that runs out of turns is queued again as `<root>-k<n>`, up to `DRAFTS_CHAIN_MAX` links (default 3;
`DRAFTS_CONT_MAX` is read as a second name when it is unset; a whole number from 1 to 99), so the model continues in
its own worktree. A chain that runs out again is left for the reviewer as it stands. Only the last link of a chain
is relayed.

Top-up fills idle time. A sweep that finds no work writes a zero-yield mark (`topup.zero`: base commit and time),
and no new sweep runs until the base branch moves or six hours pass.

`drafts-queue.sh combine <tag>` makes one local commit of every accepted test in `done/` since the last combine.
Nothing is ever pushed.

## What the gate checks

`drafts_gate.py` checks the command line and every file the worktree changed, before any of the model's code runs
(its own commands, the runner's checks, the graders, fuzzing). In summary:

- only `go test|vet|build|list|doc|env|version` and `gofmt`, only inside a configured worktree root; `go doc` and
  `go env` take no absolute path; no path go or gofmt takes (a package, a file, `-C`, `-coverprofile`, each
  `-coverpkg` pattern) may name a file in `.git` or `.claude`, `go.mod` or a name from the list; no
  path part may be a Windows device name (`NUL`, `COM1`, `con.txt`, ...), start with a space, or end in a dot or
  space;
- a worktree whose `.git` does not point at its own folder in the repository is refused;
- imports of `os/exec`, `syscall`, `unsafe`, `plugin`, cgo, `net/rpc`, `net/smtp`, `log/syslog`, `os/user`,
  `golang.org/x/sys`, `golang.org/x/net` and `internal/syscall` are refused; `net/http` is allowed only for handler
  tests with `httptest` recorders, never a client, server, listener, dial or `ProxyFromEnvironment`; `crypto/tls`
  `Dial`, `DialWithDialer`, `Dialer`, `Listen` and `NewListener` and `net/textproto` `Dial` are refused
  (`tls.Config` and the other value types stay allowed); `os.Hostname`, `os.TempDir` and the environment readers
  are refused (`t.TempDir()` is the test's temp folder); `os`, `net`, `net/http`, `httptest`, `crypto/tls`,
  `net/textproto`, `io/ioutil` and `path/filepath` may not be dot-imported; `reflect`'s `UnsafePointer` and
  `UnsafeAddr` are refused, as identifiers and as a literal (or a `+` run of literals) that is exactly the name
  (`MethodByName("UnsafePointer")`); a literal that names a testing flag that writes a file (`"test.cpuprofile"`,
  `"-test.outputdir=x"`: `outputdir`, `artifacts`, `coverprofile`, `gocoverdir`, the profiles, `trace`,
  `testlogfile`, `fuzzcachedir`) is refused, since `flag.Set` or `os.Args` in `TestMain` sets it where no
  command-line check sees it;
- file calls (`os` and `io/ioutil` calls that open, list or create a path, `filepath`'s `Walk`, `WalkDir`, `Glob`
  and `EvalSymlinks`, and `net/http`'s `ServeFile` and `Dir` conversion): a path that starts with a literal at a root
  or a drive (`/x`, `\x`, `C:x`) is refused (an empty literal never leads: `filepath.Join("", "/x")` is `/x`), and
  so is a root or a drive inside a function or composite literal in the path (`func() string { return "/x" }()`,
  `[]string{"/x"}[0]`); a path may not climb above the worktree root through `..` parts (no more than the file's
  folder is deep, since `go test` runs in the package folder); the gate reads only string literals in a path, so a
  rune literal, a number converted to a string (`string(58)`) and a sliced literal (`"x/etc"[1:]`) are refused
  there, and so is a call or a conversion between the literals of a `+` run where folding it could change the
  verdict: after a leading part that may be empty or one letter (`"" + f() + "x"` and `"C" + f() + "/x"` could make
  a root or a drive) or beside a path part made of dots only (`"." + f() + "./x"` could make `..`); elsewhere, as in
  `"testdata/" + t.Name() + ".golden"`, such a call passes. This is a tripwire for a part that a literal begins and
  the call completes, not a proof about the path: `f() + "" + g()` can still make `..`. Known false refusals: a
  one-letter lead before a call (`"s" + strconv.Itoa(i) + ".txt"`), and a grouped operand, which reads as a call
  (`"v" + (name) + ".x"`); use a longer literal or a name bound first. A call that creates or writes takes only a path built
  from `t.TempDir()` (directly or through a name), never one that starts with a literal or holds `..` in a literal;
  a file call used as a value (`f := os.WriteFile`, or the call's `(` on the next line) is refused. A call that
  transforms a literal (`filepath.Base("/etc/x")`, `strings.TrimPrefix("/etc/x", "/etc/")`) is judged by its first
  literal, so it is refused although its result is relative;
- a package selector is read with any space, newline or comment around the dot (`os . Getenv`,
  `t./* */Setenv`), and never inside a string or rune literal (`"no net. Skipping"` is not code);
- a file whose brackets do not balance outside strings, runes and comments is refused: the gate cannot read it (and
  Go would not compile it);
- `t.Setenv` only for the configured prefix, set to `t.TempDir()` or to a variable declared `x := t.TempDir()` in the
  statement just before the call (other such Setenv calls may stand between them, one `;` or newline apart); every
  `Setenv` in the file must be such a call. In a file that calls Setenv, `testing` must be the standard package
  imported under its own name, `t` may only be declared as a `*testing.T`, `*testing.B` or `*testing.F` parameter
  (never with `:=`, `var` or `const`), and no file may declare a package-level `t`;
- file names and literals from the lists; a string literal is judged both as written and as Go decodes it (`\x`,
  `\u`, `\U`, octal and simple escapes), and so is each run of literals joined by `+` (`"C" + ":/x"`, which Go folds
  into one constant), also through a conversion (`"C" + string(":") + "/x"`; a call with one argument between
  literals may be a conversion, so the run is judged both folded and not, and a run with more than 12 of them is
  refused); a literal that is only a drive (`"C:"`) is refused in a file call's path and in any argument of
  `filepath.Join` or `path.Join` (elsewhere, such as a key prefix `"d:" + id`, it passes); an escape the gate cannot
  read refuses. An allow-list entry is an exact written form: it never lifts the built-in drive, UNC or `.ssh`
  rules, and it spares a value's decoded form only when that is the same text;
- go runs with `GOWORK=off`, `GOENV=off`, `GOFLAGS=-mod=readonly -buildvcs=false`; variables that make go run another
  program, or steer git, are dropped; git runs by absolute path (`DRAFTS_GIT`), from the scripts' folder, with no
  hooks and no fsmonitor.

Every check fails closed: an unreadable list, an unparsable file or a missing setting is a refusal.

Around the model:

- Claude Code starts with `--setting-sources=` (no user, project or local settings, so a `.claude` folder the model
  writes in its worktree changes nothing) and `--settings` only when `DRAFTS_CLAUDE_SETTINGS` names a file. This was
  probed: with the empty value, a project's `settings.local.json` and a plugin the user had enabled were both
  dropped; `--bare` alone drops neither.
  `textcall.ps1` never writes into `.git` or `.claude`, through an 8.3 short name (`CLAUDE~1`) or a link, or to a
  Windows device name (`con`, `aux.go`), and the gate
  refuses a changed file under `.claude`.
- The default allow rules are the go and gofmt shims only; the model searches with the Grep and Glob tools.
  `Bash(grep *)` and `Bash(ls *)` are not in the defaults because they reach outside the worktree with no shim in
  front of them: add them only after probing that your Claude Code version's path checks keep them inside the
  worktree.
- The gate relies on Claude Code refusing an allow-rule match past a variable assignment. Probed (headless, one
  `Bash(go env *)` rule): `PATH=`, `GOCACHE=`, `HOME=` and `BASH_ENV=` before the command were refused; `GOOS=` ran,
  because Claude Code strips its own short list of known-safe variables. The go shim unsets `GOCACHEPROG`,
  `GOROOT`, `GOTOOLDIR`, `GOAUTH`, `GOEXPERIMENT`, `GODEBUG`, `GOOS`, `GOARCH`, the architecture-level variables
  (`GOARM`, `GOAMD64`, `GOARM64`, `GO386`, `GOMIPS`, `GOMIPS64`, `GOPPC64`, `GORISCV64`, `GOWASM`), `GOFIPS140`,
  `CC`, `CXX` and every `GIT_*` and `DRAFTS_*` variable, and forces `GOFLAGS`, `GOPROXY`, `GOTOOLCHAIN`,
  `CGO_ENABLED`, `GOSUMDB`, `GOWORK`, `GOENV`, `GO111MODULE` and the HTTP proxy variables; a safe-listed variable
  it does not name passes through. Repeat the probe after a Claude Code upgrade: a model that could set `PATH` on
  its command could run a `go` of its own instead of the shim.
- An allow rule of your own (`DRAFTS_CLAUDE_SETTINGS`) must never accept a `VAR=value` prefix before the command,
  for example through a leading wildcard (`Bash(* go test *)`) or a variable in the pattern (`Bash(GOFLAGS=* go *)`):
  a prefix such as `PATH=` or `BASH_ENV=` acts before the shim runs, and the shim cannot undo it.
- Next to a `t.Setenv`, `t` may only be a `*testing.T`, `*testing.B` or `*testing.F` parameter. A
  `t testing.TB` helper is refused: a type that embeds `*testing.T` satisfies `testing.TB` with a `TempDir` of its
  own.
- When the yield hook says to give way, `yield-guard.ps1` ends every process tree the job's process started (not only
  ones named `claude`), leaving only itself and the console host. Ending nothing is an error, and its marker says so.
- The run lock is a file created and held in one step, so two runs cannot both start.
- A malformed or half-set quiet-hours setting (one that is not `HH:MM` from 00:00 to 23:59) counts as quiet hours on
  the PowerShell side (no job starts, a running job yields); the queue runner refuses to start with it (exit 2).
- A draft (`dr-*`) that left changes gets the same post-run checks as the test-writing kinds: no gate line in the
  log stops the runner, and a file the gate refuses holds the job. A draft that changed nothing has nothing to check.
- `remote-gotest.sh` and `run-go.ps1` take only a plain relative `--dir` inside the snapshot (no `..`, no absolute
  path), and `--rev` only as a commit or ref.

### What a static gate cannot stop

A static gate stops accidents and crude tricks, not a determined attack; use the sandbox ladder. The gate reads
source text. It refuses a file call whose path starts with a literal at a root or a drive or climbs above the
worktree, and a write whose path starts with a literal or holds `..` in a literal; it cannot stop a test that
writes to, or reads from, a path built from data at run time (a name bound to a literal elsewhere, a named constant,
a function's result, a byte slice), opens a file through another package that takes a file name, builds other names
from data, or reaches a resource through code it cannot see. Decided (12-09): a path built by an expression the
gate cannot fold passes, just as a path held in a variable does. That covers a parenthesised or generic conversion
(`(string)(":")`, `Id[string](":")`), a byte-slice conversion (`(string)([]byte{47, ...})`), a slice or index of a
literal (`string("x/etc")[1:]`, `[]string{"x/etc"}[0][1:]`), a function literal, a call with more than one
argument, or a call that holds a literal, in a `+` run (`"C" + strings.Repeat(":", 1) + "/x"`, `"C" + f("b") + "/x"`), and an implicit `http.Dir` conversion
(`var d http.Dir = "/"`, a `"/"` passed to an `http.Dir` parameter or field). The path rules catch careless paths,
not a determined author; the sandbox is the boundary for that. A type alias or a type parameter that stands for
`http.Dir` is not read as a file call. A testing flag that writes a file is refused only when its name is a literal
or a `+` run of literals: a flag name built from data, or with a call between its literals
(`"test." + f() + "cpuprofile"`), is a known limit, and so is a ruled method name built that way
(`"Unsafe" + f() + "Pointer"`). Known limit: `net.Interface` is allowed
as a value type, and a method
call on a value (`net.Interface{Index: 1}.Addrs()`) is not a package selector, so the gate does not see it read a
network adapter. Likewise `reflect` can reach `t.Setenv` through a method name built at run time
(`strings.Join([]string{"Set", "env"}, "")`) or a method chosen by index, and `UnsafePointer` or `UnsafeAddr`
the same way; the gate refuses a literal, or a run of literals joined by `+`, that is exactly `"Setenv"`,
`"UnsafePointer"` or `"UnsafeAddr"`. `t.Chdir` is not ruled.

The sandbox ladder, from least to most isolation: a separate low-privilege account for the runner and the model; a
container with no network and only the worktree mounted; a VM with no network and no shared folders. Climb it as far
as the model and its input are untrusted. The gate is a seatbelt, not a boundary.

## Reviewers

Grading is mechanical. The review of a draft is done by a person or another model; for example GLM or Meta Muse
can serve as reviewers. They are examples only; nothing in the code depends on them.

## Tests

Run each from this folder with bash. Set `DRAFTS_PYTHON` to a working Python 3 (and `DRAFTS_GO` if go is not on
`PATH`). They use temp folders only and never start a model, `claude` or ssh (except
`test_remote_grade.py --live`, which runs the remote grader over ssh on purpose).

    bash test-envh.sh  bash test-gate-shim.sh  bash test-rst-git.sh  bash test-fixtest-remote.sh
    bash test-gate-bypass.sh  bash test-gate-ignored.sh  bash test-gate-note.sh
    bash test-continue.sh  bash test-topup-zero.sh  bash test-ps-guards.sh  bash test-runner-guards.sh
    bash test-progress.sh  bash test-reportcut.sh  bash test-fanout.sh  python -I test_drafts_fanin.py
    python -I test_remote_grade.py     (add --live only with a real DRAFTS_REMOTE_HOST)
    python -I test_drafts_grade_forbidden.py

Each of `test-progress.sh`, `test-reportcut.sh`, `test-fanout.sh` and `test_drafts_fanin.py` prints its passes, failures
and skips; a skip is a case the machine cannot run (for example no symlinks, or a folder that stays writable after
`chmod`) and is never counted as a pass.
