# Remote jobs: run a local-model job on a second Windows machine

A local-model job (tests, hunt, draft) can run wholly on a second Windows machine, next to the model. The queue's
machine then runs no model. It keeps the queue, the logs and the repository, and does the git bookkeeping, the ssh
calls, and the checks of what comes back (hashing, patch checking, `git apply`): that is some local load.

It is off unless `DRAFTS_REMOTE_JOB_HOST` is set. It opens no listening port and installs no service and no
scheduled task. It uses only your existing ssh access.

## What it does

`remote-job.sh WORKTREE BRIEF BASE TURNS [flags]` takes the arguments the queue gives `run-model-task.ps1`. The
flags it accepts are `-ApplyTextCalls`, `-WindowOverride` and `-StopAfter`. Any other flag is refused with exit 2.
The environment variable `REPO` names the job's local repository.

1. Before any ssh call it checks every setting and argument (exit 2), copies the brief (under 1 MB) into its own
   temporary folder, and checks that the local worktree `<repo>/.claude/worktrees/<name>` and the branch
   `worker/<name>` do not exist (exit 6, not started).
2. It takes the remote lock, `<root>/jobs/active.lock` (made with CreateNew; the job name and a random token of
   this run). While another job holds it or runs, the job is not started (exit 6). A lock whose job has no live
   process and that is over 2 hours old is taken over, and the log says so. An old job folder or worktree with
   the same name is moved to `<root>/kept`; the remote branch `worker/<name>` is deleted.
3. It copies the brief. If the remote lacks the base commit, it sends an incremental git bundle. The bundle holds
   only the base's history: one ref, no other branch, no stash, no working files. The refs
   `refs/remote-job/done/<sha>` on both sides record what the remote has. They are written only after the remote
   proved the base complete with `git fsck --connectivity-only`. If the incremental bundle cannot be copied or is
   refused, it tries once more with a full one.
4. It starts the job detached on the remote, outside the ssh session (Win32_Process Create). An ssh drop never
   ends the job. The start first checks the whole kit (below). It answers OK only once the launcher wrote its pid
   file (process id and start time, so a reused process id is never taken for the job). When the start's answer
   is lost, it looks for the job for at least 120 seconds and never starts it twice.
5. It polls. The job is finished only when its `done` file is there and its launcher is gone. A failed poll counts
   for nothing; 30 minutes of failed polls in a row end the wait. Two answers in a row that find the launcher gone
   with no exit code mean it died. The longest wait is `turns * 600 + 3600` seconds. After a dead launcher or the
   longest wait it stops the job's own process tree (launcher last; every process checked by id and start time
   right before it is ended; the walk repeats until two find nothing). Only when the remote answers
   `RJ-STOP OK` does it salvage the work so far; then it exits 8 (retry later). Otherwise nothing is collected,
   applied or cleaned, the lock stays, and it exits 8 with a WARNING that the job may still run there.
6. Collect (only for an ended job) copies, on the remote, the patch, the console, stderr, the gate's new log lines
   and this run's capped-run marks into a fresh transfer folder, each only when it is a plain file (no link or
   junction, one link where Windows says), and gives each one's size and SHA-256. It says one of: no work made;
   work expected but not obtained (a named patch missing, refused or older than the job; a failed salvage); a
   patch of N bytes. Each file is copied here with a bound on its size while it is copied, and its size and
   SHA-256 are checked. Caps: patch 20 MB, console 20 MB, stderr 1 MB, gate lines 1 MB, a capped-run mark 64 KB
   and at most 5 of them. What is over its cap stays on the remote (a warning). Each copy is retried once after
   `DRAFTS_REMOTE_JOB_RETRY_WAIT` seconds (default 15). Up to 4000 bytes of stderr go into the log. Gate lines are
   cleaned of control characters, cut to 2000 characters and appended to the local gate log as `[remote] ...`;
   a capped-run mark must be a JSON object.
7. `patch_check.py` checks the patch against the base tree (see "What is trusted"). Only then is the usual local
   worktree made at the base, and the patch applied with `git apply --index --binary` (10 minutes at most).
   Afterwards the index is checked again (fail closed) for any mode but 100644 and 100755. A refused patch leaves
   no worktree or branch; when the apply or the check fails, the worktree and branch this run made are removed
   (after checking they are this run's). The patch is kept in the local state folder in every case.
8. It prints the job's log with exactly one `Worktree:`, `Patch:`, `Clean up:` and `Raw output:` line, from local
   values, before the first `---` line; the remote's are dropped. The model's text after `---` is indented by
   one space, so no line of it reads as a header (`Outcome:`, `WARNING:`); a verdict line still counts. All
   remote text is cleaned of control characters (tab and newline kept). The queue needs no other change.
9. Only when the patch was applied (or there was no work) with no warning, it cleans the remote: the worktree,
   the branch, the job folder and, last, the lock (also after a salvage that exits 8). Otherwise the remote job
   folder stays for you to look at, and only the lock is freed (when the job verifiably does not run).

Any warning (a refused or failed patch, a copy that failed or is over its cap, a remote note, a clean that failed)
is one `WARNING:` line, the last line of the log, and exit 0 becomes 3. A local INT, TERM or HUP tries one stop,
collects nothing, says what is left where, and exits 3.

## Setup

On the remote machine (Windows, Windows PowerShell 5.1 or later, git, Git for Windows bash, Python 3, Go, Claude
Code, the model server):

1. Make sure you can reach it with `ssh <alias>` using a key, with no password prompt. Its host key must already be
   in your `known_hosts`. These scripts never weaken host-key checking, but your ssh config for the alias applies
   (a `ProxyCommand` or `StrictHostKeyChecking` there is yours).
2. Pick a root folder that does not exist yet or is empty, for example `C:/drafts-remote`. Write
   `<root>/drafts.env` yourself on the remote after the first deploy. It is the model runner's and gate's settings
   file there (see `../drafts.env.example`). Set at least:
   `DRAFTS_PYTHON`, `DRAFTS_GO`, `DRAFTS_GOFMT`, `DRAFTS_GIT` (remote paths),
   `DRAFTS_WORKTREES="<root>/repo/.claude/worktrees"`, `DRAFTS_GATE_LOG` (an absolute path outside `<root>/kit`),
   the `DRAFTS_LIST_*` gate lists as `<root>/kit/lists/...`, and your model settings.
3. Put the model server's key on the remote yourself, in a file outside `<root>/kit`, and name it with
   `DRAFTS_MODEL_KEY_FILE` in `<root>/drafts.env`. Nothing here copies a key or a `.env` file from this machine.
4. On this machine, set the settings below in `drafts.env`, then run `deploy-kit.sh`.

`deploy-kit.sh` stages the job kit here from an explicit list (`run-model-task.ps1` and its helpers, the gate, the
shims, `lists/*.txt` and `remote-job.ps1`) and refuses a symbolic link, a name that looks like a settings file,
key or token, and a file whose first bytes are a private-key header. The first deploy writes the ownership mark
`<root>/agent-foreman-remote.txt`, and only into a root that is new or empty; deploy, prep and clean refuse a root
without it. Each deploy makes a new folder `kit-new-<random>` on the remote (it must not exist), copies the kit
there, compares SHA-256 on both sides, and only then renames it to `kit` (the old kit goes to `kit-old-<random>`
and is removed; a failed rename is put back, and a failed put-back is said plainly). A running job never sees half
a kit. It refuses while a job holds the lock or runs (exit 6). On the remote it copies your `<root>/drafts.env`
into the new kit, because the shims read the settings file beside the kit. The sums are checked again after the
swap. Every way out removes `kit-new`; when that, or removing `kit-old`, fails, it is a WARNING with exit 3. Run
it again after any change to those files. `deploy-kit.sh --check` only compares.

Every remote call of `remote-job.sh` checks that `<root>/kit/remote-job.ps1` is the same file as this one, and the
start (and the launcher, again) checks one SHA-256 over the whole kit's file sums (computed here by the same
staging code as `deploy-kit.sh --kit-sum`): any other, missing or extra file, or any link in the kit, fails; only
the top-level `drafts.env` and `gate.log` are left out. When the kit differs, the job is not started (exit 6) and
the log says to run `deploy-kit.sh`. The scp copies themselves are not part of this check; what they bring back is
checked by size and SHA-256.

## Settings (drafts.env on this machine)

| Setting | Meaning |
| --- | --- |
| `DRAFTS_REMOTE_JOB_HOST` | ssh host alias of the remote machine. Letters, digits, `.`, `_`, `-`; not starting with `-`; at most 253. Empty = off. |
| `DRAFTS_REMOTE_JOB_ROOT` | absolute folder on the remote, like `C:/drafts-remote`. Forward slashes; letters, digits, `.`, `_`, `-`; no `.` or `..` part, no part ending in a dot, no Windows device name; at most 200. |
| `DRAFTS_REMOTE_JOB_PYTHON` | optional: the Python 3 on this machine that checks and hashes (default `DRAFTS_PYTHON`, else `python3`). |
| `DRAFTS_REMOTE_JOB_POLL` | seconds between polls, 1 to 3600 (default 20). |
| `DRAFTS_REMOTE_JOB_RETRY_WAIT` | seconds before a copy or collect is retried once, 0 to 600 (default 15). |

Also read, as the queue sets them: `DRAFTS_HOME`, `DRAFTS_STATE` (the local state folder, where patches and
capped-run marks go), `DRAFTS_GATE_LOG`, `TMPDIR`. They must be absolute paths with no `$`, backtick, double quote,
backslash, `!` or control character; the repository path `REPO` likewise (it is printed in the `Clean up:` line
inside plain double quotes). A wrong value stops the job with exit 2 and one line. No host, remote path or folder
is built in.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | fine |
| 2 | wrong use: a bad setting, argument or flag; also a local failure before the job (temporary folder, brief copy) |
| 3 | failed, or a warning (for example a refused patch) |
| 6 | not started (another remote job runs or holds the lock, the kit differs, the local worktree or branch exists, no answer to the start) |
| 7 | the brief or the base commit could not be synced |
| 8 | retry later (the launcher died, or the longest wait passed; the work so far is salvaged, or the stop was not verified) |
| other | the job's own exit code, 0 to 255 |

The job's own code is read as at most 3 digits, 0 to 255; anything else becomes 1 with a warning. Its 2 and 7
become 1 (they mean other things to the queue). Its 6 and 8 (not started, yielded) are passed on only when it left
no work; with work they become 3 with a warning.

## What is trusted

The remote machine runs the model's code. Use a separate Windows account on a machine you can afford to lose.
The remote job folder, the state folder and the worktree can be written by the model's code, and everything that
comes back is treated as hostile. The kit and the job run as the same Windows account, so a determined program
started by the job can defeat the checks made on the remote side (the lock, the pid and done files, the link and
reparse-point checks, the kit sums): those checks are right against ordinary faults and simple planted files, and
they are not a sandbox. The checks made here, on what comes back, do not depend on the remote.

The patch is checked by `patch_check.py` against the base tree (`git ls-tree -r -z <base>`). It reads the patch as
bytes and parses it strictly, line by line, counting hunk lines, so text inside a hunk is never taken for a header
and no header can hide where `git apply` would read it. It refuses a symbolic link or gitlink mode (120000,
160000), any name, or parent folder of one, that is a link or gitlink in the base (git keeps the existing mode when
a patch names none), any path that is absolute, has a drive letter, a backslash, a colon, a control byte, a `..`
part, a `.git` part in any spelling (letter case, trailing dots or spaces, `git~1`, ignorable Unicode characters),
a part ending in a dot or space, a `~` and a digit (a Windows short name), a Windows device name, over 400 bytes,
two names equal after Unicode NFC and case folding, a new name that equals a base path only after folding, names
that disagree between headers, contradictions git would refuse, over 5000 files, over 200 MB of declared binary
output, and anything it cannot parse. After `git apply`, the index is checked again; a link, gitlink or other
mode removes the worktree.

Every git call here and on the remote runs with `core.hooksPath=/dev/null` and `core.fsmonitor=false`; the
printed `Clean up:` line is for you and has no such guard. The remote's git ignores `GIT_DIR` and similar
variables from the environment, and `<root>/repo/.git` must be a real folder with no `commondir` file. Before a
salvage `git add`, the remote writes `* -filter` to `<root>/repo/.git/info/attributes` (it wins over every
`.gitattributes`), so no clean filter program runs; this also holds for the job's own `git add`. A program the
job starts can change that file again (the limit above). The link count of a file is read through a small
`Add-Type` helper; where that cannot be compiled, files are still refused for being links or junctions, but not
for having more than one hard link.

Every value put into a remote command was checked first (the host, the root, the job name, the 40-hex base, the
turns, the allow-listed flags, the random token, the kit sums). The PowerShell goes as `-EncodedCommand`. ssh runs
with `BatchMode=yes`, a connect time-out, keep-alives, stdin from `/dev/null` and a hard `timeout` on every call;
an answer is read only whole-line by exact pattern, the last matching line counts, two different ones are a
failure, ssh's own non-zero exit is a failure, and at most 1 MB is read. Temporary files live in one `mktemp`
folder that is removed on exit (not after `kill -9` or a power cut).

## Known limits

- The remote must be Windows with Windows PowerShell 5.1 or later and git.
- One remote job at a time (one model). A second one is not started (exit 6) and the queue retries it.
- The job is not put in a Windows job object; the stop walks the process table instead (above), so a process
  that detached from the tree before the walk can survive. The stop says so (`RJ-STOP FAIL <n> alive`) when it
  sees one.
- The job itself runs `run-model-task.ps1` as a file with `-ExecutionPolicy Bypass`, for that process only. It
  changes no setting. The short remote calls run as script blocks and need no bypass.
- The remote's git config must not set `diff.noprefix` or `diff.mnemonicPrefix`: the checker accepts only `a/` and
  `b/` prefixes and refuses other patches.
- `<root>/kept` grows with old job folders that were moved aside (a moved worktree's `.git` no longer points at a
  registered worktree). Delete them yourself when you no longer need them. Kept patches in the local state folder,
  `refs/remote-job/done/*` refs and local gate log lines accumulate too.
- The PowerShell side (`remote-job.ps1`) is not run by the tests here; they use stand-ins for it. Dot-sourced with
  no `-Verb`, it only defines its helper functions, for a check on Windows.

## Tests

    bash test-remote-job.sh
    bash test-deploy-kit.sh
    python3 -m unittest test_patch_check      (from this folder)

No network and no ssh: the two shell tests put fake `ssh` and `scp` first on `PATH` in a `mktemp` folder.
`test-remote-job.sh` waits the full 120 seconds of one lost-start case.

## Hook for the queue (to add at integration)

In `drafts-lib.sh`, `fq_run_job`, right before the `powershell.exe -NoProfile -File "$R" ...` call:

```bash
  # A remote job (remote-job/README.md): the whole job runs on DRAFTS_REMOTE_JOB_HOST, with the same arguments.
  if [ -n "${DRAFTS_REMOTE_JOB_HOST:-}" ]; then
    REPO="$REPO" bash "$T/remote-job/remote-job.sh" "$WT" "$B\\$brief" "$base" "$turns" ${extra[@]+"${extra[@]}"} > "$out" 2>&1
    return $?
  fi
```

When `DRAFTS_REMOTE_JOB_HOST` is empty, the job runs as today.

In `drafts.env.example`:

```bash
# Remote jobs (remote-job/README.md): a local-model job runs wholly on a second Windows machine, next to the model.
# DRAFTS_REMOTE_JOB_HOST is an ssh host alias (empty = off); DRAFTS_REMOTE_JOB_ROOT an absolute folder there
# (C:/name/name); DRAFTS_REMOTE_JOB_PYTHON the Python here that checks the returned patch (default DRAFTS_PYTHON);
# DRAFTS_REMOTE_JOB_POLL the seconds between polls (default 20).
DRAFTS_REMOTE_JOB_HOST=""
DRAFTS_REMOTE_JOB_ROOT=""
DRAFTS_REMOTE_JOB_PYTHON=""
DRAFTS_REMOTE_JOB_POLL="20"
```
