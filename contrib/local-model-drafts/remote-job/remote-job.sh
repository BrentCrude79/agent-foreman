#!/usr/bin/env bash
# remote-job.sh - run one local-model job (tests, hunt, draft) wholly on a second Windows machine, next to the model,
# so the queue's machine carries no load. fq_run_job (drafts-lib.sh) calls it in place of run-model-task.ps1 when
# DRAFTS_REMOTE_JOB_HOST is set (see README.md, last section):
#   remote-job.sh WORKTREE BRIEF BASE TURNS [-ApplyTextCalls] [-WindowOverride] [-StopAfter]
# REPO (environment) is the job's local repository, as in drafts-lib.sh. Settings: drafts.env (README.md).
# This machine keeps the queue, the logs and the repository. It takes the remote lock, sends an incremental git
# bundle of the base and the brief, starts the job DETACHED on the remote, polls it, copies back (bounded, size
# and SHA-256 checked) the console, stderr, the patch, the gate's log lines and the capped-run marks, checks the
# patch (patch_check.py, against the base tree) and applies it into the usual local worktree, so the queue's gate
# and grading work unchanged. Output: the job's log, with local Worktree:, Patch:, Clean up: and Raw output: lines.
# Exit: 0 fine; 2 wrong use; 3 failed or a warning; 6 not started; 7 sync failed; 8 retry later; else the job's own.
set -u
set -o pipefail
# git here reads no repository, index, object store or namespace named by the environment.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_NAMESPACE GIT_ALTERNATE_OBJECT_DIRECTORIES
HERE=$(cd "$(dirname "$0")" && pwd)
TOOLS=$(cd "$HERE/.." && pwd)
say() { echo "remote-job: $*"; }
usage() { echo "remote-job: $*"; exit 2; }
plain() { printf '%s' "$1" | LC_ALL=C tr -cd 'A-Za-z0-9 ._:/()=,-' | cut -c1-200; }
# A path printed inside plain double quotes, or used where a shell or a log reads it, may not hold these.
unsafe_path() { case $1 in *'$'*|*'`'*|*'"'*|*'\'*|*'!'*) return 0 ;; esac; [[ $1 =~ [[:cntrl:]] ]]; }
abs_path() { case $1 in /*|[A-Za-z]:/*) return 0 ;; *) return 1 ;; esac; }

[ $# -ge 4 ] || usage "usage: remote-job.sh WORKTREE BRIEF BASE TURNS [-ApplyTextCalls] [-WindowOverride] [-StopAfter]"
WT=$1 BRIEF=$2 BASE=$3 TURNS=$4
shift 4
FLAGS=""
for x in "$@"; do
  case $x in
    -ApplyTextCalls|-WindowOverride|-StopAfter) case " $FLAGS " in *" $x "*) ;; *) FLAGS="${FLAGS:+$FLAGS }$x" ;; esac ;;
    *) usage "unknown flag: $(plain "$x" | cut -c1-40)" ;;
  esac
done

# ---------- settings and arguments: all checked before any ssh call ----------
if [ -f "$TOOLS/drafts-env.sh" ]; then
  . "$TOOLS/drafts-env.sh" || usage "cannot read drafts-env.sh"
  load_drafts_env "$TOOLS" 2>/dev/null || usage "cannot read drafts.env"
fi
HOST=${DRAFTS_REMOTE_JOB_HOST:-}
RROOT=${DRAFTS_REMOTE_JOB_ROOT:-}
POLL=${DRAFTS_REMOTE_JOB_POLL:-20}
RETRY_WAIT=${DRAFTS_REMOTE_JOB_RETRY_WAIT:-15}
[ -n "$HOST" ] || usage "remote jobs are off: DRAFTS_REMOTE_JOB_HOST is not set"
re_host='^[A-Za-z0-9._-]+$'
{ [[ $HOST =~ $re_host ]] && [[ $HOST != -* ]] && [ ${#HOST} -le 253 ]; } ||
  usage "DRAFTS_REMOTE_JOB_HOST must be an ssh host alias (letters, digits, . _ -; not starting with -; at most 253)"
re_root='^[A-Za-z]:(/[A-Za-z0-9._-]+)+$'
re_dots='(^|/)[.]+(/|$)'
re_enddot='[.](/|$)'
re_dev='/([Cc][Oo][Nn]|[Pp][Rr][Nn]|[Aa][Uu][Xx]|[Nn][Uu][Ll]|[Cc][Oo][Mm][1-9]|[Ll][Pp][Tt][1-9])([.][^/]*)?(/|$)'
{ [[ $RROOT =~ $re_root ]] && ! [[ $RROOT =~ $re_dots ]] && ! [[ $RROOT =~ $re_enddot ]] && ! [[ $RROOT =~ $re_dev ]] &&
  [ ${#RROOT} -le 200 ]; } ||
  usage "DRAFTS_REMOTE_JOB_ROOT must be an absolute Windows folder like C:/name/name (letters, digits, . _ -; no . or .. part, no part ending in a dot, no device name; at most 200)"
case $POLL in ''|*[!0-9]*) usage "DRAFTS_REMOTE_JOB_POLL must be a number of seconds" ;; esac
[ ${#POLL} -le 4 ] && POLL=$((10#$POLL)) && [ "$POLL" -ge 1 ] && [ "$POLL" -le 3600 ] || usage "DRAFTS_REMOTE_JOB_POLL must be 1 to 3600 seconds"
case $RETRY_WAIT in ''|*[!0-9]*) usage "DRAFTS_REMOTE_JOB_RETRY_WAIT must be a number of seconds" ;; esac
[ ${#RETRY_WAIT} -le 3 ] && RETRY_WAIT=$((10#$RETRY_WAIT)) && [ "$RETRY_WAIT" -le 600 ] ||
  usage "DRAFTS_REMOTE_JOB_RETRY_WAIT must be 0 to 600 seconds"

re_name='^[a-z0-9][a-z0-9-]{0,80}$'
re_devname='^(con|prn|aux|nul|com[1-9]|lpt[1-9])$'
{ [[ $WT =~ $re_name ]] && ! [[ $WT =~ $re_devname ]]; } || usage "bad worktree name (lower-case letters, digits and -, at most 81; not a device name)"
case $TURNS in ''|*[!0-9]*) usage "bad turns (1 to 999)" ;; esac
[ ${#TURNS} -le 3 ] && TURNS=$((10#$TURNS)) && [ "$TURNS" -ge 1 ] || usage "bad turns (1 to 999)"
re_sha='^[0-9a-f]{40}$'
[[ $BASE =~ $re_sha ]] || usage "bad base (a full 40-hex commit)"
lgit() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
[ -n "${REPO:-}" ] && [ -d "$REPO" ] || usage "REPO (the job's local repository) is not set or not a folder"
REPO=$(cd -- "$REPO" && pwd) || usage "REPO cannot be entered"
! unsafe_path "$REPO" || usage "REPO holds a character plain double quotes do not quote (\$ \` \" \\ !) or a control character"
[ "$(lgit -C "$REPO" cat-file -t "$BASE" 2>/dev/null)" = commit ] || usage "base $BASE is not a commit in REPO"
SHA=$BASE
BRIEF_U=$BRIEF
case $BRIEF in [A-Za-z]:*) command -v cygpath > /dev/null 2>&1 && BRIEF_U=$(cygpath -u "$BRIEF") ;; esac
case $BRIEF_U in /*) ;; *) BRIEF_U=./$BRIEF_U ;; esac
[ -f "$BRIEF_U" ] || usage "the brief is not a file: $(plain "$BRIEF")"
PYN=${DRAFTS_REMOTE_JOB_PYTHON:-${DRAFTS_PYTHON:-python3}}
PY=$(command -v -- "$PYN" 2>/dev/null) || usage "no Python 3 (DRAFTS_REMOTE_JOB_PYTHON or DRAFTS_PYTHON)"
command -v timeout > /dev/null 2>&1 || usage "the timeout command is missing"
command -v ssh > /dev/null 2>&1 && command -v scp > /dev/null 2>&1 || usage "ssh or scp is missing"
KIT_PS=$HERE/remote-job.ps1
[ -f "$KIT_PS" ] || usage "missing $KIT_PS"
KITHASH=$("$PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$KIT_PS") ||
  usage "cannot hash remote-job.ps1"
[[ $KITHASH =~ ^[0-9a-f]{64}$ ]] || usage "cannot hash remote-job.ps1"
# The whole kit as deploy-kit.sh stages it: one SHA-256 over its sorted file sums; start checks it on the remote.
KITSUM=$(DRAFTS_REMOTE_JOB_PYTHON=$PY bash "$HERE/deploy-kit.sh" --kit-sum 2>&1) || usage "cannot sum the kit: $(plain "$KITSUM")"
[[ $KITSUM =~ ^[0-9a-f]{64}$ ]] || usage "cannot sum the kit"
TOKEN=$("$PY" -I -c 'import secrets; print(secrets.token_hex(16))') || usage "no random token"
[[ $TOKEN =~ ^[0-9a-f]{32}$ ]] || usage "no random token"
HOME_DIR=${DRAFTS_HOME:-$HOME/.agent-foreman/drafts}
ST=${DRAFTS_STATE:-$HOME_DIR/state}
GATE_LOG=${DRAFTS_GATE_LOG:-$TOOLS/gate.log}
TMPB=${TMPDIR:-/tmp}
for v in "$ST" "$GATE_LOG" "$TMPB"; do
  { abs_path "$v" && ! unsafe_path "$v"; } || usage "DRAFTS_STATE, DRAFTS_GATE_LOG and TMPDIR must be absolute paths with no \$ \` \" \\ ! or control character"
done
W=$REPO/.claude/worktrees/$WT
REF=refs/remote-job
RJ=$RROOT/jobs/$WT          # the job's folder on the remote (scp form)
RJDESC="$HOST:$RROOT/jobs/$WT"
COMMON=$(lgit -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || usage "cannot read REPO's git folder"

# ---------- the local worktree and branch must be free before anything starts on the remote ----------
if [ -e "$W" ] || [ -L "$W" ]; then echo "NOT STARTED - remote job: the local worktree $W already exists"; exit 6; fi
if lgit -C "$REPO" show-ref --verify --quiet "refs/heads/worker/$WT"; then
  echo "NOT STARTED - remote job: the local branch worker/$WT already exists"; exit 6
fi

# ---------- one temporary folder, removed on exit ----------
TMP=$(mktemp -d "${TMPB%/}/remote-job-${TOKEN:0:8}.XXXXXX") || usage "mktemp failed"
TMP=$(cd -- "$TMP" && pwd) || usage "mktemp failed"
TIPREF=""
LOCKED=0; STARTED=0; ENDED=0; MADE=0; lpatch=""
cleanup() {
  [ -n "$TIPREF" ] && lgit -C "$REPO" update-ref -d "$TIPREF" > /dev/null 2>&1
  rm -rf -- "$TMP"
}
trap cleanup EXIT
mkdir -p -- "$ST" || usage "cannot make the state folder $ST"
cp -- "$BRIEF_U" "$TMP/brief.md" || usage "cannot read the brief"
[ $(( $(wc -c < "$TMP/brief.md") )) -lt 1048576 ] || usage "the brief is 1 MB or more"
lgit -C "$REPO" ls-tree -r -z "$SHA" > "$TMP/base.tree" || usage "cannot list the base tree"

fsize() { [ -f "$1" ] || { echo 0; return 1; }; echo $(( $(wc -c < "$1") )); }
# "<size> <sha256>" of a file.
fsum() { "$PY" -I -c 'import hashlib, sys
b = open(sys.argv[1], "rb").read()
print("%d %s" % (len(b), hashlib.sha256(b).hexdigest()))' "$1"; }

# ---------- ssh and scp: batch mode, time-outs, keep-alives, stdin from /dev/null ----------
SSHO=(-q -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
# The remote command is this fixed text with validated values only. It runs <root>/kit/remote-job.ps1 as a script
# block after checking that its SHA-256 is this copy's.
BOOT_T=""
IFS= read -r -d '' BOOT_T <<'EOF' || true
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$f = '@ROOT@/kit/remote-job.ps1'; $b = $null
try { $b = [IO.File]::ReadAllBytes($f) } catch { }
if ($null -eq $b) { 'RJ-KIT missing'; exit 5 }
$h = -join ([Security.Cryptography.SHA256]::Create().ComputeHash($b) | ForEach-Object { $_.ToString('x2') })
if ($h -ne '@HASH@') { 'RJ-KIT differs'; exit 5 }
$t = [Text.Encoding]::UTF8.GetString($b).TrimStart([char]0xFEFF)
& ([scriptblock]::Create($t)) -Verb '@VERB@' -Root '@ROOT@' -Name '@NAME@' -Sha '@SHA@' -Turns @TURNS@ -Flags '@FLAGS@' -Token '@TOKEN@' -KitSum '@KITSUM@' -ScriptHash '@HASH@' @EXTRA@
EOF
[ -n "$BOOT_T" ] || usage "internal: no remote command text"
enc() { "$PY" -I -c 'import base64, sys; sys.stdout.write(base64.b64encode(sys.stdin.read().encode("utf-16-le")).decode("ascii"))'; }
ACAP=1048576
# rps SECONDS VERB [-Salvage]: one verb on the remote. Prints its answer with control characters removed (tab and
# newline kept). Fails when ssh fails (also the kit check's exit 5) or the answer is over 1 MB.
rps() {
  local t=$1 v=$2 x=${3:-} c rc
  case $v in prep|has|fetch|start|poll|stop|collect|clean|release) ;; *) return 2 ;; esac
  case $x in ''|-Salvage) ;; *) return 2 ;; esac
  c=${BOOT_T//@ROOT@/$RROOT}
  c=${c//@HASH@/$KITHASH}
  c=${c//@VERB@/$v}
  c=${c//@NAME@/$WT}
  c=${c//@SHA@/$SHA}
  c=${c//@TURNS@/$TURNS}
  c=${c//@FLAGS@/$FLAGS}
  c=${c//@TOKEN@/$TOKEN}
  c=${c//@KITSUM@/$KITSUM}
  c=${c//@EXTRA@/$x}
  timeout "$t" ssh "${SSHO[@]}" "$HOST" "powershell -NoProfile -NonInteractive -EncodedCommand $(printf '%s' "$c" | enc)" \
    < /dev/null 2>> "$TMP/ssh.err" | head -c $((ACAP + 1)) > "$TMP/ans.raw"
  rc=$?
  LC_ALL=C tr -d '\000-\010\013-\037\177' < "$TMP/ans.raw"
  [ "$rc" = 0 ] && [ "$(fsize "$TMP/ans.raw")" -le $ACAP ]
}
# rcp SECONDS FROM TO: one scp (uploads only; downloads go through bcp).
rcp() { timeout "$1" scp "${SSHO[@]}" "$2" "$3" < /dev/null > /dev/null 2>> "$TMP/scp.err"; }
# The download size is looked at every 0.2 seconds where sleep takes a fraction, else every second.
TICK=1
sleep 0.2 2> /dev/null && TICK=0.2
# bcp CAP SECONDS FROM TO: one scp download, stopped once the local file is seen past CAP bytes (the size is
# looked at while it copies, so a little more can land before the copy is stopped). 3 = over CAP; 1 = failed.
bcp() {
  local cap=$1 secs=$2 src=$3 dst=$4 pid
  rm -f -- "$dst"
  timeout "$secs" scp "${SSHO[@]}" "$src" "$dst" < /dev/null > /dev/null 2>> "$TMP/scp.err" &
  pid=$!
  while kill -0 "$pid" 2> /dev/null; do
    if [ -f "$dst" ] && [ "$(fsize "$dst")" -gt "$cap" ]; then
      kill "$pid" 2> /dev/null; wait "$pid" 2> /dev/null; rm -f -- "$dst"; return 3
    fi
    sleep "$TICK"
  done
  wait "$pid" || { [ -f "$dst" ] && [ "$(fsize "$dst")" -gt "$cap" ] && { rm -f -- "$dst"; return 3; }; rm -f -- "$dst"; return 1; }
  [ -f "$dst" ] || return 1
  [ "$(fsize "$dst")" -le "$cap" ] || { rm -f -- "$dst"; return 3; }
}
# answer TEXT ERE: the answer line that matches ERE as a whole line. Only the last one counts; two different
# matching lines are a failure.
answer() {
  local m
  m=$(printf '%s\n' "$1" | LC_ALL=C grep -a -E -x -e "$2") || return 1
  [ "$(printf '%s\n' "$m" | LC_ALL=C sort -u | wc -l | tr -d ' ')" = 1 ] || return 1
  printf '%s\n' "$m" | tail -n 1
}
kit_note() {
  if answer "$1" 'RJ-KIT missing' > /dev/null; then echo "the job kit is not on the remote (run deploy-kit.sh)"
  elif answer "$1" 'RJ-KIT differs' > /dev/null; then echo "the remote's remote-job.ps1 differs from this one (run deploy-kit.sh)"
  else echo "no answer from the remote"; fi
}
infos() { printf '%s\n' "$1" | LC_ALL=C grep -a -E -x -e 'RJ-INFO .{1,255}' | head -n 20 |
  while IFS= read -r l; do say "remote: $(plain "${l#RJ-INFO }")"; done; }
# Frees the remote lock when this run holds it and the job does not run there. 0 = freed (or never held).
release_lock() {
  local o line=""
  [ "$LOCKED" = 1 ] || return 0
  o=$(rps 120 release) && line=$(answer "$o" 'RJ-RELEASE (OK|OK none|BUSY|FAIL .{1,255})')
  case $line in "RJ-RELEASE OK"|"RJ-RELEASE OK none") LOCKED=0; return 0 ;; esac
  return 1
}
not_started() {  # CODE REASON: the job did not start; the remote lock is freed
  local code=$1
  shift
  if release_lock; then echo "NOT STARTED - remote job: $*"
  else echo "NOT STARTED - remote job: $* (the remote lock could not be freed; the next job waits for it, at most 2 hours)"; fi
  exit "$code"
}
# Local INT, TERM or HUP: one stop is tried, nothing is collected, and the log says what is left where. ASKED is
# the call whose answer is not read yet: after a prep the lock may be this run's (the release checks the token);
# after a start the job may run (one stop, then the release).
ASKED=""
LOCKDESC="$HOST:$RROOT/jobs/active.lock"
on_signal() {
  local o line="" left=""
  trap - INT TERM HUP
  if { [ "$STARTED" = 1 ] && [ "$ENDED" = 0 ]; } || [ "$ASKED" = start ]; then
    o=$(rps 180 stop) && line=$(answer "$o" 'RJ-STOP (OK [0-9]{1,6}|FAIL .{1,200})')
    case $line in
      "RJ-STOP OK "*) left="the job folder on the remote ($RJDESC), stopped" ;;
      *) left="a job may still be running on the remote, in $RJDESC (the stop was not confirmed)" ;;
    esac
    LOCKED=1
    release_lock || left="$left; the remote lock may be left, in $LOCKDESC (the next job waits for it, at most 2 hours)"
  elif [ "$ASKED" = prep ] || [ "$LOCKED" = 1 ]; then
    LOCKED=1
    release_lock || left="the remote lock may be left, in $LOCKDESC (the next job waits for it, at most 2 hours)"
  fi
  [ "$MADE" = 1 ] && left="${left:+$left; }the local worktree $W (branch worker/$WT)"
  [ -n "$lpatch" ] && left="${left:+$left; }the patch $lpatch"
  echo "WARNING: remote-job: interrupted; nothing more was collected; left: ${left:-nothing}"
  exit 3
}
trap on_signal INT TERM HUP

# ---------- 1. the remote lock, and a clean slate for this job name ----------
ASKED=prep
out=$(rps 300 prep); src=$?
infos "$out"
line=""
[ $src = 0 ] && line=$(answer "$out" 'RJ-PREP (OK|BUSY .{1,255}|FAIL .{1,255})')
case $line in
  "RJ-PREP OK") LOCKED=1; ASKED="" ;;
  "RJ-PREP BUSY "*) ASKED=""; not_started 6 "another remote job is running ($(plain "${line#RJ-PREP BUSY }")); one job at a time" ;;
  "RJ-PREP FAIL "*) ASKED=""; not_started 6 "$(plain "${line#RJ-PREP FAIL }")" ;;
  # The answer is lost: the lock may be this run's (the release checks the token). A kit that differs ran nothing.
  *) answer "$out" 'RJ-KIT (missing|differs)' > /dev/null || LOCKED=1; not_started 6 "$(kit_note "$out")" ;;
esac

# ---------- 2. the brief, then the base ----------
rcp 300 "$TMP/brief.md" "$HOST:$RJ/brief.md" || not_started 7 "the brief could not be copied"
has_commit() {
  local o
  o=$(rps 900 has) || return 1
  [ "$(answer "$o" 'RJ-HAS (commit|none|FAIL .{1,255})')" = "RJ-HAS commit" ]
}
# One bundle of the base's history only: the one ref refs/remote-job/tip/<name>-<token>, less what the remote has
# (the newest 50 done refs), or (full) everything the base reaches.
sync_base() {
  local kind n heads o line
  TIPREF=$REF/tip/$WT-$TOKEN
  lgit -C "$REPO" update-ref "$TIPREF" "$SHA" || { say "update-ref failed"; return 1; }
  for kind in incremental full; do
    set -- "$TIPREF"
    if [ $kind = incremental ]; then
      lgit -C "$REPO" for-each-ref --sort=-committerdate --count=50 --format='%(objectname)' "$REF/done/" > "$TMP/done.list" 2>/dev/null
      while read -r n; do [[ $n =~ $re_sha ]] && set -- "$@" "^$n"; done < "$TMP/done.list"
    fi
    rm -f -- "$TMP/sync.bundle"
    if ! timeout 1800 git -c core.hooksPath=/dev/null -c core.fsmonitor=false -C "$REPO" bundle create "$TMP/sync.bundle" "$@" \
         > "$TMP/bundle.out" 2>&1; then
      say "the $kind bundle could not be made: $(plain "$(tail -1 "$TMP/bundle.out")")"
      [ $kind = incremental ] && continue
      return 1
    fi
    heads=$(lgit -C "$REPO" bundle list-heads "$TMP/sync.bundle" 2>/dev/null | awk '{print $2}')
    [ "$heads" = "$TIPREF" ] || { say "the bundle holds other refs; not sent"; return 1; }
    if ! rcp 1800 "$TMP/sync.bundle" "$HOST:$RJ/sync.bundle"; then
      say "the $kind bundle could not be copied"
      [ $kind = incremental ] && continue
      return 1
    fi
    line=""
    o=$(rps 900 fetch) && line=$(answer "$o" 'RJ-FETCH (OK|FAIL .{1,255})')
    if [ "$line" = "RJ-FETCH OK" ] && has_commit; then
      lgit -C "$REPO" update-ref "$REF/done/$SHA" "$SHA"
      say "base ${SHA:0:12} synced ($kind bundle, $(fsize "$TMP/sync.bundle") bytes)"
      return 0
    fi
    say "the remote refused the $kind bundle: $(plain "${line:-$(kit_note "$o")}")"
  done
  return 1
}
if has_commit; then
  say "base ${SHA:0:12} is already on the remote"
  # the remote just proved it complete (git fsck --connectivity-only): later bundles may leave it out
  lgit -C "$REPO" update-ref "$REF/done/$SHA" "$SHA" > /dev/null 2>&1
else
  sync_base || not_started 7 "the base commit could not be synced"
fi
[ -n "$TIPREF" ] && lgit -C "$REPO" update-ref -d "$TIPREF" > /dev/null 2>&1
TIPREF=""

# ---------- 3. start, detached ----------
poll() {  # one poll: DONE <code> | RUNNING | STARTING | DEAD | NONE; fails when the poll failed
  local o
  o=$(rps 90 poll) || return 1
  answer "$o" 'RJ-STATE (DONE (-?[0-9]{1,30}|BAD)|RUNNING|STARTING|DEAD|NONE)' | cut -c10-
}
ASKED=start
out=$(rps 180 start); src=$?
line=""
[ $src = 0 ] && line=$(answer "$out" 'RJ-START (OK [0-9]{1,10}|BUSY .{1,255}|FAIL .{1,255})')
case $line in
  "RJ-START OK "*) STARTED=1; ASKED=""; say "started (launcher process ${line#RJ-START OK })" ;;
  "RJ-START BUSY "*) ASKED=""; not_started 6 "another remote job is running; one job at a time" ;;
  "RJ-START FAIL "*) ASKED=""; not_started 6 "$(plain "${line#RJ-START FAIL }")" ;;
  *)
    # The answer may be lost while the job did start: look for it for at least 120 seconds before calling it not
    # started. The start is never sent again.
    say "no answer to the start call; looking for the job"
    found=""; t1=$(date +%s); step=$POLL; [ "$step" -gt 15 ] && step=15
    while [ -z "$found" ]; do
      sleep "$step"
      p=$(poll) || p=""
      case $p in DONE*|RUNNING|STARTING) found=$p ;; esac
      [ $(( $(date +%s) - t1 )) -ge 120 ] && break
    done
    [ -n "$found" ] || not_started 6 "the start call got no answer and no job is there ($(kit_note "$out"))"
    STARTED=1; ASKED=""
    say "the job is there ($found)"
    ;;
esac

# ---------- 4. wait ----------
# A failed poll counts as nothing: not as running, not as one of the two dead polls in a row (it breaks the row).
# 30 minutes of failed polls in a row end the wait as a time-out.
t0=$(date +%s)
maxw=$((TURNS * 600 + 3600))
dead=0; rc=""; how=""; fail0=""
while :; do
  if p=$(poll) && [ -n "$p" ]; then
    fail0=""
    case $p in
      DONE*) rc=${p#DONE }; how=done; break ;;
      DEAD|NONE) dead=$((dead + 1)); [ $dead -ge 2 ] && { how=dead; break; } ;;
      *) dead=0 ;;
    esac
  else
    dead=0
    [ -n "$fail0" ] || fail0=$(date +%s)
    if [ $(( $(date +%s) - fail0 )) -ge 1800 ]; then say "30 minutes of failed polls"; how=timeout; break; fi
  fi
  [ $(( $(date +%s) - t0 )) -ge $maxw ] && { how=timeout; break; }
  sleep "$POLL"
done

notes=""
note() { notes="${notes:+$notes; }$*"; }
WLINE="Worktree: (none made here; nothing was applied)"
PLINE="Patch: (none)"
CLINE="Clean up: (nothing to clean here)"
RLINE="Raw output: (on the remote; not copied)"

# ---------- 5. after a dead launcher or the longest wait: stop the job's own tree, or collect nothing ----------
cx=""
if [ "$how" != done ]; then
  line=""
  out=$(rps 180 stop) && line=$(answer "$out" 'RJ-STOP (OK [0-9]{1,6}|FAIL .{1,200})')
  case $line in
    "RJ-STOP OK "*) say "stopped the job's own processes (${line#RJ-STOP OK })"; cx=-Salvage ;;
    *)
      ENDED=1
      echo "Yielded: the job on the remote ($how) could not be verified stopped; nothing was collected or applied. Retry the job later."
      echo "Outcome: yielded (remote job: $how, stop not verified)"
      echo "$WLINE"; echo "$PLINE"; echo "$CLINE"; echo "$RLINE"
      echo "WARNING: remote-job: the job may still be running on the remote, in $RJDESC (stop answer: $(plain "${line:-none}")); the remote lock is kept; look there before you run it again"
      exit 8
      ;;
  esac
fi
ENDED=1

# ---------- 6. collect: into a fresh transfer folder, each file with its size and SHA-256 ----------
COUT=""
collect() {
  local o line=""
  o=$(rps 600 collect $cx) && line=$(answer "$o" 'RJ-COLLECT (OK|FAIL .{1,255})')
  COUT=$o
  [ "$line" = "RJ-COLLECT OK" ]
}
collected=0
if collect; then collected=1; else sleep "$RETRY_WAIT"; collect && collected=1; fi
OUTD=""
if [ $collected = 1 ]; then
  OUTD=$(answer "$COUT" 'RJ-OUT out-[0-9a-f]{16}') && OUTD=${OUTD#RJ-OUT } || { OUTD=""; collected=0; }
fi
if [ $collected = 0 ]; then
  why=$(answer "$COUT" 'RJ-COLLECT FAIL .{1,255}') || why="no answer"
  note "the collect failed ($(plain "${why#RJ-COLLECT FAIL }")); the job's work is only on the remote ($RJDESC)"
fi
infos "$COUT"
printf '%s\n' "$COUT" | LC_ALL=C grep -a -E -x -e 'RJ-NOTE .{1,255}' > "$TMP/notes"
k=0
while IFS= read -r l && [ $k -lt 20 ]; do note "remote: $(plain "${l#RJ-NOTE }")"; k=$((k + 1)); done < "$TMP/notes"
[ "$(fsize "$TMP/notes")" -gt 0 ] && [ $(( $(wc -l < "$TMP/notes") )) -gt 20 ] && note "more remote notes"

CAP_PATCH=$((20 * 1024 * 1024)); CAP_CON=$((20 * 1024 * 1024)); CAP_ERR=1048576; CAP_GATE=1048576; CAP_MARK=65536
# The size and SHA-256 collect declared for one offered file: "<size> <sha>", or a failure.
filedecl() {
  local l q
  q=$(printf '%s' "$1" | sed 's/[.]/[.]/g')
  l=$(answer "$COUT" "RJ-FILE $q [0-9]{1,12} [0-9a-f]{64}") || return 1
  echo "${l#"RJ-FILE $1 "}"
}
# get NAME CAP LOCAL: one offered file of the transfer folder, bounded, its size and SHA-256 checked; one retry,
# but none after a transfer that went over the cap. 0 got it; 1 not offered; 2 over the cap; 3 the copy or its
# check failed.
get() {
  local nm=$1 cap=$2 dst=$3 d size sha i r
  d=$(filedecl "$nm") || return 1
  size=$((10#${d%% *})); sha=${d#* }
  [ "$size" -le "$cap" ] || return 2
  for i in 1 2; do
    bcp "$cap" 900 "$HOST:$RJ/$OUTD/$nm" "$dst"; r=$?
    if [ $r = 0 ] && [ "$(fsum "$dst")" = "$size $sha" ]; then return 0; fi
    rm -f -- "$dst"
    [ $r = 3 ] && return 3
    [ $i = 1 ] && sleep "$RETRY_WAIT"
  done
  return 3
}
# UTF-16 (BOM, or many NUL bytes) or UTF-8 in; UTF-8 out with no control character but tab and newline (also no
# C1 or bidirectional control).
conv() {
  "$PY" -I -c '
import codecs, sys
b = open(sys.argv[1], "rb").read()
if b.startswith(codecs.BOM_UTF16_LE) or b.startswith(codecs.BOM_UTF16_BE):
    t = b.decode("utf-16", "replace")
elif len(b) > 1 and b.count(bytes(1)) * 4 > len(b):
    t = b.decode("utf-16-le", "replace")
else:
    t = b.decode("utf-8-sig", "replace")
drop = list(range(0, 9)) + list(range(11, 32)) + [127] + list(range(128, 160)) + [0x200E, 0x200F] + \
    list(range(0x202A, 0x202F)) + list(range(0x2066, 0x206A))
t = t.translate(dict((c, None) for c in drop))
open(sys.argv[2], "w", encoding="utf-8", newline="").write(t)
' "$1" "$2"
}

: > "$TMP/console.txt"
if [ $collected = 1 ]; then
  get console.txt $CAP_CON "$TMP/console.raw"; r=$?
  case $r in
    0) conv "$TMP/console.raw" "$TMP/console.txt" || note "the job's console could not be read" ;;
    1) ;;
    2) note "the job's console is over 20 MB; not copied" ;;
    *) note "the job's console could not be copied back (or its size or SHA-256 differs)" ;;
  esac
  get console.err $CAP_ERR "$TMP/err.raw"; r=$?
  case $r in
    0) if [ -s "$TMP/err.raw" ] && conv "$TMP/err.raw" "$TMP/err.txt"; then
         { echo "--- stderr (remote) ---"; head -c 4000 "$TMP/err.txt" | sed 's/^/ /'; echo; } > "$TMP/err.block"
       fi ;;
    1) ;;
    2) note "the job's stderr is over 1 MB; not copied" ;;
    *) note "the job's stderr could not be copied back (or its size or SHA-256 differs)" ;;
  esac
  # The gate's lines: cleaned, at most 2000 characters each, each marked [remote].
  get gate.lines $CAP_GATE "$TMP/gate.raw"; r=$?
  case $r in
    0) if [ -L "$GATE_LOG" ]; then note "the gate log $GATE_LOG is a symbolic link; the remote gate lines were not added"
       elif ! { mkdir -p -- "$(dirname -- "$GATE_LOG")" && "$PY" -I -c '
import sys
t = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
drop = dict((c, None) for c in list(range(0, 9)) + list(range(10, 32)) + [127] + list(range(128, 160)) +
            [0x200E, 0x200F] + list(range(0x202A, 0x202F)) + list(range(0x2066, 0x206A)))
out = ["[remote] " + l.translate(drop)[:2000] + chr(10) for l in t.split(chr(10)) if l.strip()]
open(sys.argv[2], "a", encoding="utf-8", newline="").write("".join(out))
' "$TMP/gate.raw" "$GATE_LOG"; }; then note "the remote gate lines could not be added to $GATE_LOG"; fi ;;
    1) answer "$COUT" 'RJ-NOTE the gate.{1,255}' > /dev/null || note "the gate's new lines were not offered" ;;
    2) note "the gate's new lines are over 1 MB; not copied" ;;
    *) note "the gate's new lines could not be copied back (or their size or SHA-256 differs)" ;;
  esac
  # Capped-run marks of this run (the continuation step looks for them): at most 5, 64 KB, each a JSON object.
  re_capped="^run-$WT-[0-9]{8}-[0-9]{6}-capped[.]json\$"
  printf '%s\n' "$COUT" | LC_ALL=C grep -a -E -x -e 'RJ-FILE run-[a-z0-9-]{1,90}-[0-9]{8}-[0-9]{6}-capped[.]json [0-9]{1,12} [0-9a-f]{64}' |
    cut -d' ' -f2 | LC_ALL=C sort -u > "$TMP/capped"
  if [ $(( $(wc -l < "$TMP/capped") )) -gt 5 ]; then
    note "more than 5 capped-run marks were offered; none were copied"
  else
    while IFS= read -r c; do
      [[ $c =~ $re_capped ]] || { note "a capped-run mark of another job was offered: $(plain "$c")"; continue; }
      if [ -e "$ST/$c" ] || [ -L "$ST/$c" ]; then say "the capped-run mark $c is here already"; continue; fi
      if get "$c" $CAP_MARK "$TMP/mark.json" &&
         "$PY" -I -c 'import json, sys; sys.exit(0 if isinstance(json.loads(open(sys.argv[1], "rb").read().decode("utf-8-sig")), dict) else 1)' "$TMP/mark.json" 2> /dev/null &&
         cp -- "$TMP/mark.json" "$ST/.$c.$TOKEN" && mv -- "$ST/.$c.$TOKEN" "$ST/$c"; then
        :
      else
        rm -f -- "$ST/.$c.$TOKEN"
        note "the capped-run mark $c could not be copied (or is not a JSON object)"
      fi
    done < "$TMP/capped"
  fi
fi

# The patch: no work made (NONE), work expected but not obtained (LOST), or a patch of N bytes.
work=lost
pl=""; [ $collected = 1 ] && pl=$(answer "$COUT" 'RJ-PATCH (NONE|LOST .{1,255}|[0-9]{1,12})')
# No work, but a patch file offered all the same: nothing is taken from it, and it blocks the clean.
none_offered() {
  LC_ALL=C grep -a -q -e '^RJ-FILE job[.]patch ' <<< "$COUT" &&
    note "collect said there was no work but offered a patch file; nothing was taken from it; it is only on the remote ($RJDESC)"
}
case $pl in
  "RJ-PATCH NONE") work=none; none_offered ;;
  "RJ-PATCH LOST "*) note "the job's patch was expected but not obtained ($(plain "${pl#RJ-PATCH LOST }")); its work is only on the remote ($RJDESC)" ;;
  "RJ-PATCH "*)
    rsize=$((10#${pl#RJ-PATCH }))
    d=$(filedecl job.patch) || d=""
    if [ "$rsize" = 0 ]; then work=none; none_offered
    elif [ "$rsize" -gt $CAP_PATCH ]; then
      note "the patch is over 20 MB ($rsize bytes); not copied, not applied; it is only on the remote ($RJDESC)"
    elif [ -z "$d" ] || [ "$((10#${d%% *}))" != "$rsize" ]; then
      note "collect gave no matching size and SHA-256 for the patch; its work is only on the remote ($RJDESC)"
    elif get job.patch $CAP_PATCH "$TMP/job.patch"; then
      lpatch=$ST/$WT-$(date +%Y%m%d-%H%M%S)-${TOKEN:0:8}-remote.patch
      if mv -- "$TMP/job.patch" "$lpatch"; then work=got
      else lpatch=""; note "the patch could not be stored in $ST; its work is only on the remote ($RJDESC)"; fi
    else
      note "the patch could not be copied back (twice, or its size or SHA-256 differs); its work is only on the remote ($RJDESC)"
    fi
    ;;
  *) [ $collected = 1 ] && note "collect gave no patch answer; the job's work is only on the remote ($RJDESC)" ;;
esac

# ---------- the exit code, decided before anything is applied here or cleaned on the remote ----------
rawrc=$rc
JOBRC=""
if [ "$how" = done ]; then
  # No log after a good collect: with a patch it is a warning (3; the patch is still checked and applied), with
  # none it is retry later (8). A failed collect is a warning (3), not a retry: a remote that keeps failing it
  # would otherwise be retried forever.
  if [ ! -s "$TMP/console.txt" ] && [ $collected = 1 ]; then
    if [ "$work" = got ]; then note "the job's log could not be copied back (its patch was still checked and taken)"
    else how=nolog; fi
  fi
  case $rc in [0-9]|[0-9][0-9]|[0-9][0-9][0-9]) rc=$((10#$rc)) ;; *) rc=999 ;; esac
  JOBRC=$rc
  if [ "$rc" -gt 255 ]; then note "the job's exit code $(plain "$rawrc" | cut -c1-40) is out of range; taken as 1"; rc=1; fi
  case $rc in
    6|8) if [ "$work" != none ]; then note "the job ended with exit $rc (not started or yielded) but left work; taken as 3"; rc=3; fi ;;
    2|7) say "the job's exit code $rc is taken as 1 (2 and 7 mean other things to the queue)"; rc=1 ;;
  esac
fi
case $how in done) ;; *) rc=8 ;; esac

# ---------- 7. patch-back: check first, then the usual local worktree at the base, apply, check again ----------
# Only a worktree and branch this run made are ever removed, and only after checking they are this run's.
ours_wt() {
  [ "$MADE" = 1 ] && [ -f "$W/.git" ] && [ ! -L "$W/.git" ] &&
    [ "$(lgit -C "$W" rev-parse --path-format=absolute --git-dir 2>/dev/null)" = "$COMMON/worktrees/$WT" ] &&
    [ "$(lgit -C "$REPO" rev-parse -q --verify "refs/heads/worker/$WT^{commit}" 2>/dev/null)" = "$SHA" ]
}
drop_wt() {
  [ "$MADE" = 1 ] || return 0
  if ! ours_wt; then note "the local worktree $W is not the one this run made; left as it is"; return 1; fi
  lgit -C "$REPO" worktree remove --force "$W" > /dev/null 2>&1
  [ -d "$W" ] && rm -rf -- "$W"
  lgit -C "$REPO" worktree prune > /dev/null 2>&1
  lgit -C "$REPO" branch -D "worker/$WT" > /dev/null 2>&1
  if [ -e "$W" ] || lgit -C "$REPO" show-ref --verify --quiet "refs/heads/worker/$WT"; then
    note "the local worktree $W or branch worker/$WT this run made could not be removed"; return 1
  fi
  MADE=0
  say "removed the local worktree and branch this run made"
}
make_wt() {
  if [ -e "$W" ] || [ -L "$W" ] || lgit -C "$REPO" show-ref --verify --quiet "refs/heads/worker/$WT"; then
    note "the local worktree $W or branch worker/$WT appeared during the run; nothing was applied"; return 1
  fi
  if ! lgit -C "$REPO" worktree add -q -b "worker/$WT" "$W" "$SHA" > "$TMP/wt.out" 2>&1; then
    note "could not create the local worktree $W: $(plain "$(tail -1 "$TMP/wt.out")")"; return 1
  fi
  MADE=1
}
apply_patch() {
  local v
  if ! timeout 600 git -c core.hooksPath=/dev/null -c core.fsmonitor=false -C "$W" apply --index --binary \
       --whitespace=nowarn "$lpatch" > "$TMP/apply.out" 2>&1; then
    note "the patch did not apply: $(plain "$(head -1 "$TMP/apply.out")")"; drop_wt; return 1
  fi
  # Fail closed: the raw diff goes to a file, its exit status is tested, then every mode in it.
  if ! lgit -C "$W" diff --cached --raw --no-ext-diff --no-color > "$TMP/raw.out" 2> "$TMP/raw.err"; then
    note "the index could not be checked after the apply; not applied"; drop_wt; return 1
  fi
  v=$(awk 'substr($0, 1, 1) != ":" { bad = 1; next }
           { a = substr($1, 2); b = $2
             if ((a != "000000" && a != "100644" && a != "100755") || (b != "000000" && b != "100644" && b != "100755")) bad = 1 }
           END { print (bad ? "bad" : "clean") }' "$TMP/raw.out")
  if [ "$v" != clean ]; then
    note "the applied patch holds a symbolic link, a gitlink or an odd mode; not applied"; drop_wt; return 1
  fi
}
applied=""
if [ "$work" = lost ]; then
  :   # no worktree: the work is on the remote
elif [ "$work" = none ] && { [ "$rc" = 6 ] || [ "$rc" = 8 ]; }; then
  :   # no work, and not started or retry later: no worktree or branch, so the same job can be started again
elif [ -n "$lpatch" ] && ! chk=$("$PY" -I "$HERE/patch_check.py" --base-tree "$TMP/base.tree" "$lpatch" 2>&1); then
  note "the patch was refused ($(plain "${chk#refused: }")); not applied"
elif ! make_wt; then
  :
elif [ -n "$lpatch" ]; then
  apply_patch && applied=1
fi
[ -n "$lpatch" ] && [ -z "$applied" ] && note "its work is kept in $lpatch"

# ---------- 8. the remote is cleaned (or its lock freed), then the log ----------
if [ -z "$notes" ] && { [ -n "$applied" ] || [ "$work" = none ]; }; then
  line=""
  out=$(rps 300 clean) && line=$(answer "$out" 'RJ-CLEAN (OK|BUSY|FAIL .{1,255})')
  if [ "$line" = "RJ-CLEAN OK" ]; then LOCKED=0
  else
    note "the remote job folder was not cleaned ($(plain "${line:-no answer}")); it is on the remote ($RJDESC)"
    release_lock || note "the remote lock could not be freed; the next job waits for it (at most 2 hours)"
  fi
else
  release_lock || note "the remote lock could not be freed; the next job waits for it (at most 2 hours)"
fi
[ -n "$notes" ] && [ "$rc" = 0 ] && rc=3

if [ "$MADE" = 1 ]; then
  WLINE="Worktree: $W  (branch worker/$WT, base $SHA; the job ran on the remote)"
  CLINE="Clean up: git -C \"$REPO\" worktree remove --force \"$W\"; git -C \"$REPO\" branch -D worker/$WT"
fi
[ -n "$lpatch" ] && PLINE="Patch: $lpatch"
# Exactly one Worktree, Patch, Clean up and Raw output line, from local values, before the first "---"; the
# remote's are dropped. Before it, only the lines run-model-task.ps1 writes there stay at column 0, and of its
# Outcome lines only the last, and only when it fits the job's exit code as run-model-task.ps1 pairs them (ok 0,
# yielded 8, error, max_turns and no_changes 3); otherwise it is quoted and this script adds its own. Every other
# line before it is quoted with "| " (the queue's verdict reader strips leading spaces and markdown marks, not
# that). Every line of the model's text after it is indented by one space, so none reads as a header (the queue
# reads "Outcome:" lines anywhere) while a verdict line there still counts.
headers() { echo "$WLINE"; echo "$PLINE"; echo "$CLINE"; echo "$RLINE"; }
if [ "$how" = done ]; then
  if LC_ALL=C grep -a -q -x -e '---' "$TMP/console.txt"; then
    WLINE=$WLINE PLINE=$PLINE CLINE=$CLINE RLINE=$RLINE JOBRC=$JOBRC awk '
      NR == FNR { if ($0 == "---") s1 = 1; if (!s1 && $0 ~ /^Outcome: /) last = FNR; next }
      !sep && $0 == "---" {
        if (own) print "Outcome: error (remote job: the job'"'"'s Outcome line does not fit its exit code " ENVIRON["JOBRC"] ")"
        print ENVIRON["WLINE"]; print ENVIRON["PLINE"]; print ENVIRON["CLINE"]; print ENVIRON["RLINE"]
        print "---"; sep = 1; next }
      !sep && /^(Worktree|Patch|Clean up|Raw output)( [(]on the remote[)])?: / { next }
      !sep && FNR == last {
        rc = ENVIRON["JOBRC"]; w = ""
        if ($0 ~ /^Outcome: (ok|no_changes|max_turns|error|yielded) [(]/) { w = $2 }
        if ((w == "ok" && rc == "0") || (w == "yielded" && rc == "8") ||
            ((w == "error" || w == "max_turns" || w == "no_changes") && rc == "3")) { print; next }
        own = 1; print "| " $0; next }
      !sep && /^(NOT STARTED - |LOCAL JOB BUSY: |Model: |Exit code: |Warning: |Retry: |Yielded: |Game: |Stopping the model )/ { print; next }
      !sep && $0 == "Do this job yourself or later; do not retry in a loop." { print; next }
      !sep { print "| " $0; next }
      { print " " $0 }
    ' "$TMP/console.txt" "$TMP/console.txt"
  else
    headers; echo "---"; sed 's/^/ /' "$TMP/console.txt"
  fi
else
  if [ -s "$TMP/console.txt" ]; then echo "--- console so far (remote) ---"; sed 's/^/| /' "$TMP/console.txt"; echo "--- end of console ---"; fi
  case $how in
    nolog) echo "Yielded: the job ended on the remote (exit $(plain "$rawrc" | cut -c1-40)) but its log could not be copied back. Retry the job later." ;;
    dead) echo "Yielded: the job's launcher on the remote is gone with no exit code (a restart, a power cut or a killed launcher); it was stopped and its work so far salvaged. Retry the job later." ;;
    *) echo "Yielded: the job on the remote did not finish in time; it was stopped and its work so far salvaged. Retry the job later." ;;
  esac
  echo "Outcome: yielded (remote job: $how)"
  headers
fi
[ -f "$TMP/err.block" ] && cat "$TMP/err.block"
[ -n "$notes" ] && echo "WARNING: remote-job: $notes"
exit "$rc"
