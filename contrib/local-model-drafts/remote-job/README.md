# Remote jobs: run a local-model job on a second Windows machine

A local-model job (tests, hunt, draft) can run wholly on a second Windows machine, next to the model. The queue's
machine then carries no load. It keeps the queue, the logs and the repository, and does only git bookkeeping and
ssh calls.

It is off unless `DRAFTS_REMOTE_JOB_HOST` is set. It opens no listening port and installs no service and no
scheduled task. It uses only your existing ssh access.

## What it does

`remote-job.sh WORKTREE BRIEF BASE TURNS [flags]` takes the arguments the queue gives `run-model-task.ps1`. The
flags it accepts are `-ApplyTextCalls`, `-WindowOverride` and `-StopAfter`. Any other flag is refused with exit 2.
The environment variable `REPO` names the job's local repository.

1. It checks every setting and argument before any ssh call.
2. It asks the remote whether another job is running. Only one job runs at a time. An old job folder or worktree
   with the same name is moved to `<root>/kept`. Nothing is deleted there.
3. It copies the brief. If the remote lacks the base commit, it sends an incremental git bundle. The bundle holds
   only the base's history: one ref, no other branch, no stash, no working files. The refs
   `refs/remote-job/done/<sha>` on both sides record what the remote has. They are written only after the remote
   confirmed the commit with `git cat-file -t`. If the remote refuses the incremental bundle, it tries once more
   with a full one.
4. It starts the job detached on the remote, outside the ssh session (Win32_Process Create). An ssh drop never
   ends the job. The job writes its console, a pid file and, last, its exit code. The pid file holds the process
   id and its start time, so a reused process id is never taken for the job.
5. It polls. A failed poll is only retried. Two polls in a row that find the launcher gone with no exit code mean
   the launcher died. The longest wait is `turns * 600 + 3600` seconds. After a dead launcher or the longest wait it
   stops only the job's own process tree, salvages the work so far and exits 8 (retry later).
6. After every end it copies back the console, up to 4000 bytes of stderr, the patch and the gate's new log lines.
   It also copies the capped-run marks the queue's continuation step looks for. The patch copy is retried once
   after 15 seconds and its size is checked against the remote's. A patch over 20 MB stays on the remote.
7. `patch_check.py` checks the patch (see "What is trusted"). Then the usual local worktree is made at the base and
   the patch is applied with `git apply --index --binary`. Afterwards the index is checked again for links and
   gitlinks.
8. It prints the job's log with local paths in its `Worktree:`, `Patch:` and `Clean up:` lines. The queue needs no
   other change.
9. Only when the patch was applied (or there was none) with no warning, it removes the remote worktree and the job
   folder. The path it removes is built from the checked name and must be inside
   `<root>/repo/.claude/worktrees`.

A refused or failed patch is kept in the local state folder, where the log names it. The log then ends with one
`WARNING:` line, and exit 0 becomes 3. The remote is not cleaned, so you can look at it.

## Setup

On the remote machine (Windows, Windows PowerShell 5.1 or later, git, Git for Windows bash, Python 3, Go, Claude
Code, the model server):

1. Make sure you can reach it with `ssh <alias>` using a key, with no password prompt. Its host key must already be
   in your `known_hosts`. Host-key checking is never weakened.
2. Pick a root folder, for example `C:/drafts-remote`. Write `<root>/drafts.env` yourself on the remote. It is the
   model runner's and gate's settings file there (see `../drafts.env.example`). Set at least:
   `DRAFTS_PYTHON`, `DRAFTS_GO`, `DRAFTS_GOFMT`, `DRAFTS_GIT` (remote paths),
   `DRAFTS_WORKTREES="<root>/repo/.claude/worktrees"`, `DRAFTS_GATE_LOG` (an absolute path outside `<root>/kit`),
   the `DRAFTS_LIST_*` gate lists as `<root>/kit/lists/...`, and your model settings.
3. Put the model server's key on the remote yourself, in a file outside `<root>/kit`, and name it with
   `DRAFTS_MODEL_KEY_FILE` in `<root>/drafts.env`. Nothing here ever copies a key or a `.env` file from this machine.
4. On this machine, set the settings below in `drafts.env`, then run `deploy-kit.sh`.

`deploy-kit.sh` copies the job kit to `<root>/kit`: `run-model-task.ps1` and its helpers, the gate, the shims, the
lists and `remote-job.ps1`. It copies into a new folder, compares SHA-256 on both sides, says what changed, and only
then renames the new folder to `kit`. So a running job never sees half a kit. It refuses while a remote job is
running. On the remote it copies your `<root>/drafts.env` into the new kit, because the shims read the settings file
beside the kit. Run it again after any change to those files. `deploy-kit.sh --check` only compares.

Every remote call checks that `<root>/kit/remote-job.ps1` is the same file as this one. When it differs, the job is
not started (exit 6) and the log says to run `deploy-kit.sh`.

## Settings (drafts.env on this machine)

| Setting | Meaning |
| --- | --- |
| `DRAFTS_REMOTE_JOB_HOST` | ssh host alias of the remote machine. Letters, digits, `.`, `_`, `-`; not starting with `-`. Empty = off. |
| `DRAFTS_REMOTE_JOB_ROOT` | absolute folder on the remote, like `C:/drafts-remote`. Forward slashes; letters, digits, `.`, `_`, `-`; no `.` or `..` part and no part ending in a dot. |
| `DRAFTS_REMOTE_JOB_PYTHON` | optional: the Python 3 on this machine that runs `patch_check.py` (default `DRAFTS_PYTHON`, else `python3`). |
| `DRAFTS_REMOTE_JOB_POLL` | seconds between polls, 1 to 3600 (default 20). |

A wrong value stops the job with exit 2 and one plain line. Nothing else is configured; no host, path or folder is
built in.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | fine |
| 2 | wrong use: a bad setting, argument or flag |
| 3 | failed, or a warning (for example a refused patch) |
| 6 | not started (another remote job runs, the kit differs, no answer to the start) |
| 7 | the brief or the base commit could not be synced |
| 8 | retry later (the launcher died, or the longest wait passed; the work so far is salvaged) |
| other | the job's own exit code |

## What is trusted

The remote machine runs the model's code; treat it like the machine that runs local jobs today. The patch it sends
back is treated as untrusted. `patch_check.py` reads it as bytes and parses it strictly, line by line, counting hunk
lines, so text inside a hunk is never taken for a header and no header can hide where `git apply` would read it. It
refuses a symbolic link or gitlink mode (120000, 160000), any path that is absolute, has a drive letter, a
backslash, a colon, a control byte, a `..` part, or a `.git` part in any spelling (letter case, trailing dots or
spaces, `git~1`, ignorable Unicode characters), names that disagree between headers, and anything it cannot parse.
After `git apply`, the index is checked again; a link or gitlink there resets the worktree. Every git call here and
on the remote runs with `core.hooksPath=/dev/null` and `core.fsmonitor=false`.

Every value put into a remote command was checked first (the host, the root, the job name, the 40-hex base, the
turns, the allow-listed flags). The PowerShell goes as `-EncodedCommand`. ssh runs with `BatchMode=yes`, a connect
time-out, keep-alives, stdin from `/dev/null` and a hard `timeout` on every call. Temporary files live in one
`mktemp` folder that is removed on exit.

## Known limits

- The remote must be Windows with Windows PowerShell 5.1 or later and git.
- One remote job at a time (one model). A second one is not started (exit 6) and the queue retries it.
- The job itself runs `run-model-task.ps1` as a file with `-ExecutionPolicy Bypass`, for that process only. It
  changes no setting. The short remote calls run as script blocks and need no bypass.
- The remote's git config must not set `diff.noprefix` or `diff.mnemonicPrefix`: the checker accepts only `a/` and
  `b/` prefixes and refuses other patches.
- `<root>/kept` grows with old job folders that were moved aside. Delete them yourself when you no longer need them.
- The PowerShell side (`remote-job.ps1`) is not covered by the tests here; they use a stand-in for it.

## Tests

    bash test-remote-job.sh
    python3 -m unittest test_patch_check      (from this folder)

No network and no ssh: `test-remote-job.sh` puts fake `ssh` and `scp` first on `PATH` in a `mktemp` folder.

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
