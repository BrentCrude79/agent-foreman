#!/usr/bin/env bash
# Run one go command on the remote test host (DRAFTS_REMOTE_HOST, an ssh host) against a snapshot of a local
# checkout or worktree. Ships tracked + untracked-not-ignored files only (gitignored secrets never leave this
# machine), minus whatever the list DRAFTS_LIST_REMOTE_SKIP excludes.
#
# usage: remote-gotest.sh <src-dir> <label> [--rev <commit>] [--dir <subdir>] [--cgo] -- <go args...>
# --cgo turns cgo on (llvm-mingw clang) for -race.
# --rev ships exactly that commit (git archive) instead of the working tree;
# use it for a main checkout that holds untracked files.
# e.g.:  remote-gotest.sh /path/to/repo master-pkg --rev HEAD -- test ./internal/x/ -count=1 -timeout 30m
# The full output is also saved to $DRAFTS_HOME/runs/remote-<label>.log.
# A test switch can be set on the remote side with DRAFTS_REMOTE_TEST_ENV=NAME=VALUE.
set -o pipefail
SRC=$1; LABEL=$2; shift 2
DIR=.; REV=; CGO=
while [ $# -gt 0 ]; do
  case "$1" in
    --cgo) CGO=' -Cgo'; shift;;
    --rev) REV=$2; shift 2;;
    --dir) DIR=$2; shift 2;;
    --) shift; break;;
    *) break;;
  esac
done
[ -d "$SRC" ] && [ -n "$LABEL" ] && [ $# -gt 0 ] || { echo "usage: remote-gotest.sh <src-dir> <label> [--dir d] -- <go args>"; exit 2; }
case "$LABEL" in *[!A-Za-z0-9._-]*) echo "bad label"; exit 2;; esac
# --dir becomes part of the remote command text and --rev a git argument here, so both are checked before anything
# runs. --dir: a relative folder inside the snapshot (letters, digits, . _ / -; no .. part). --rev: a commit or ref.
_re_dir='^[A-Za-z0-9._/-]+$'
[[ $DIR =~ $_re_dir ]] && [[ $DIR != /* ]] && [[ /$DIR/ != */../* ]] || { echo "bad --dir: a relative folder inside the snapshot"; exit 2; }
_re_rev='^[A-Za-z0-9._/^~-]+$'
[ -z "$REV" ] || { [[ $REV =~ $_re_rev ]] && [[ $REV != -* ]]; } || { echo "bad --rev"; exit 2; }

HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/../drafts-env.sh"; load_drafts_env "$HERE/.."
HOME_DIR=${DRAFTS_HOME:-$HOME/.agent-foreman/drafts}
HOST=${DRAFTS_REMOTE_HOST:-}
[ -n "$HOST" ] || { echo "no remote test host: set DRAFTS_REMOTE_HOST"; exit 2; }
SKIPLIST=${DRAFTS_LIST_REMOTE_SKIP:-}
[ -n "$SKIPLIST" ] && [ -r "$SKIPLIST" ] || { echo "missing skip list: set DRAFTS_LIST_REMOTE_SKIP"; exit 2; }
# The same pattern as remote_grade.py's skip_pattern(): the list's fragments joined with |.
SKIP=$(grep -v -E '^[[:space:]]*(#|$)' "$SKIPLIST" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | paste -sd'|' -)
[ -n "$SKIP" ] || { echo "empty skip list"; exit 2; }
# The remote test switch: NAME=VALUE with the same rules as run-go.ps1 (capital name, never a go, cgo, compiler,
# PATH or proxy variable), checked before anything is sent.
if [ -n "${DRAFTS_REMOTE_TEST_ENV:-}" ]; then
  _re_te='^[A-Z][A-Z0-9_]{1,63}=[A-Za-z0-9._-]{0,64}$'
  _te_name=${DRAFTS_REMOTE_TEST_ENV%%=*}
  [[ $DRAFTS_REMOTE_TEST_ENV =~ $_re_te ]] || { echo "bad DRAFTS_REMOTE_TEST_ENV"; exit 2; }
  case ${_te_name^^} in
    GO*|CGO_*|PATH|CC|CXX|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY|NO_PROXY) echo "bad DRAFTS_REMOTE_TEST_ENV: $_te_name may not be set"; exit 2;;
  esac
fi

REMOTE_DIR=agent-foreman-build
WORK=${TMPDIR:-/tmp}/remote-gotest.$$
mkdir -p "$WORK" "$HOME_DIR/runs" || exit 2
trap 'rm -rf "$WORK"' EXIT
LOG=$HOME_DIR/runs/remote-$LABEL.log
TAR=$WORK/src-$LABEL.tar
enc() { iconv -f utf-8 -t utf-16le | base64 | tr -d '\r\n'; }
quiet() { grep -v -E 'post-quantum|store now|upgraded|CLIXML|Objs' ; }

# Files to ship. Gitignored files are excluded by --exclude-standard; the grep is a second guard in case one is
# ever tracked or un-ignored by mistake. Case-blind (grep -i): the remote host ignores case, so Key_Private.go
# or X.KEY must be skipped too.
# keep: the NUL-separated names on stdin without the skipped ones. macOS's grep has no NUL mode (its -z unpacks), so
# the names go one per line; a name holding a newline could slip past the pattern, so it stops the run.
keep() {
  cat > "$WORK/names"
  [ "$(tr -cd '\n' < "$WORK/names" | wc -c)" -eq 0 ] || { echo "a file name holds a newline: nothing is sent" >&2; return 2; }
  tr '\0' '\n' < "$WORK/names" | { grep -v -i -E "$SKIP" || [ $? -eq 1 ]; } | tr '\n' '\0'
}
IGN=""; tar --version 2>/dev/null | grep -q GNU && IGN=--ignore-failed-read
if [ -n "$REV" ]; then
  # Committed tree only: the file list at REV minus the skip pattern, so the same exclusions apply.
  git -C "$SRC" ls-tree -r -z --name-only "$REV" | keep > "$WORK/list" || exit 2
  [ -s "$WORK/list" ] && < "$WORK/list" git -C "$SRC" archive --format=tar -o "$TAR" --pathspec-from-file=- --pathspec-file-nul "$REV"
else
  git -C "$SRC" ls-files -co --exclude-standard -z | keep > "$WORK/list" || exit 2
  [ -s "$WORK/list" ] && tar -C "$SRC" $IGN -cf "$TAR" --null -T - < "$WORK/list" 2>/dev/null
fi
[ -s "$TAR" ] || { echo "empty snapshot"; exit 2; }

scp -q "$TAR" "$HOST:$REMOTE_DIR/incoming/src-$LABEL.tar" 2>&1 | quiet
scp_rc=${PIPESTATUS[0]}
rm -f "$TAR"
# a failed copy must not run: an older snapshot left on the host would be tested as this one
[ "$scp_rc" -eq 0 ] || { echo "copy to the remote host failed (scp exit $scp_rc)"; exit 2; }

# The go arguments travel as base64 JSON, built with node (or python3 if node is missing).
if command -v node >/dev/null 2>&1; then
  ARGS_B64=$(node -e "process.stdout.write(Buffer.from(JSON.stringify(process.argv.slice(1))).toString('base64'))" -- "$@")
else
  ARGS_B64=$(${DRAFTS_PYTHON:-python3} -I -c "import sys,json,base64;sys.stdout.write(base64.b64encode(json.dumps(sys.argv[1:]).encode()).decode())" "$@")
fi
DIRW=${DIR//\//\\}
TESTENV=${DRAFTS_REMOTE_TEST_ENV:-}   # checked above; travels as data on stdin, never pasted into script text
# Wait for the shared job.lock on the remote host, in seconds: a whole number 0-14400, default 0.
LOCKWAIT=${DRAFTS_REMOTE_LOCK_WAIT:-0}
case $LOCKWAIT in ''|*[!0-9]*) echo "bad DRAFTS_REMOTE_LOCK_WAIT: using 0"; LOCKWAIT=0 ;; *) LOCKWAIT=$((10#$LOCKWAIT)); [ "$LOCKWAIT" -le 14400 ] || { echo "bad DRAFTS_REMOTE_LOCK_WAIT: using 0"; LOCKWAIT=0; } ;; esac
# The remote side runs as an inline script block inside -EncodedCommand, never as a .ps1 file: the execution
# policy is never bypassed. The block is this folder's run-go.ps1, sent fresh with every run. The encoded
# command is this fixed launcher; the runner text and its parameters come on stdin, NUL-separated, so the
# arguments stay data and are never pasted into script text.
RUNNER="$HERE/run-go.ps1"
[ -s "$RUNNER" ] || { echo "missing $RUNNER"; exit 2; }
BOOT='$t=[Console]::In.ReadToEnd();$p=$t.Split([char]0);& ([scriptblock]::Create($p[0])) -Label $p[1] -ArgsB64 $p[2] -Dir $p[3] -TestEnv $p[4] -LockWait $p[5] -Cgo:($p[6] -eq "1"); exit $LASTEXITCODE'
# The fields are piped straight to ssh: a shell variable cannot hold the NUL separators, so no PAYLOAD variable.
{ printf '%s\0' "$(tr -d '\r' < "$RUNNER")"; printf '%s\0%s\0%s\0%s\0%s\0%s' "$LABEL" "$ARGS_B64" "$DIRW" "$TESTENV" "$LOCKWAIT" "${CGO:+1}"; } | ssh -q "$HOST" "powershell -NoProfile -NonInteractive -EncodedCommand $(printf '%s' "$BOOT" | enc)" 2>&1 | quiet | tee "$LOG"
code=${PIPESTATUS[1]}
echo "remote-gotest: ssh exit=$code (log $LOG)"
if [ "$code" = 4 ]; then echo "remote host busy: retry later"; fi
exit "$code"
