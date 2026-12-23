#!/usr/bin/env bash
# remote-job.sh - run one local-model job (tests, hunt, draft) wholly on a second Windows machine, next to the model,
# so the queue's machine carries no load. fq_run_job (drafts-lib.sh) calls it in place of run-model-task.ps1 when
# DRAFTS_REMOTE_JOB_HOST is set (see README.md, last section):
#   remote-job.sh WORKTREE BRIEF BASE TURNS [-ApplyTextCalls] [-WindowOverride] [-StopAfter]
# REPO (environment) is the job's local repository, as in drafts-lib.sh. Settings: drafts.env (README.md).
# This machine keeps the queue, the logs and the repository. It sends an incremental git bundle of the base and the
# brief, starts the job DETACHED on the remote, polls it, copies back the console, the patch and the gate's log
# lines, checks the patch (patch_check.py) and applies it into the usual local worktree, so the queue's gate and
# grading work unchanged. Output: the job's log, with local paths in its Worktree:, Patch: and Clean up: lines.
# Exit: 0 fine; 2 wrong use; 3 failed or a warning; 6 not started; 7 sync failed; 8 retry later; else the job's own.
# Tests only: DRAFTS_REMOTE_JOB_RETRY_WAIT (seconds before the one copy-back retry, default 15).
set -u
set -o pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TOOLS=$(cd "$HERE/.." && pwd)
say() { echo "remote-job: $*"; }
usage() { echo "remote-job: $*"; exit 2; }
plain() { printf '%s' "$1" | tr -cd 'A-Za-z0-9 ._:/()=,-' | cut -c1-200; }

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

# ---------- settings (R1) and arguments (R2): all checked before any ssh call ----------
if [ -f "$TOOLS/drafts-env.sh" ]; then
  . "$TOOLS/drafts-env.sh"
  load_drafts_env "$TOOLS" 2>/dev/null
fi
HOST=${DRAFTS_REMOTE_JOB_HOST:-}
RROOT=${DRAFTS_REMOTE_JOB_ROOT:-}
POLL=${DRAFTS_REMOTE_JOB_POLL:-20}
RETRY_WAIT=${DRAFTS_REMOTE_JOB_RETRY_WAIT:-15}
[ -n "$HOST" ] || usage "remote jobs are off: DRAFTS_REMOTE_JOB_HOST is not set"
re_host='^[A-Za-z0-9._-]+$'
{ [[ $HOST =~ $re_host ]] && [[ $HOST != -* ]]; } || usage "DRAFTS_REMOTE_JOB_HOST must be an ssh host alias (letters, digits, . _ -; not starting with -)"
re_root='^[A-Za-z]:(/[A-Za-z0-9._-]+)+$'
re_dots='(^|/)[.]+(/|$)'
re_enddot='[.](/|$)'
{ [[ $RROOT =~ $re_root ]] && ! [[ $RROOT =~ $re_dots ]] && ! [[ $RROOT =~ $re_enddot ]]; } ||
  usage "DRAFTS_REMOTE_JOB_ROOT must be an absolute Windows folder like C:/name/name (letters, digits, . _ -; no . or .. part)"
case $POLL in ''|*[!0-9]*) usage "DRAFTS_REMOTE_JOB_POLL must be a number of seconds" ;; esac
[ ${#POLL} -le 4 ] && POLL=$((10#$POLL)) && [ "$POLL" -ge 1 ] && [ "$POLL" -le 3600 ] || usage "DRAFTS_REMOTE_JOB_POLL must be 1 to 3600 seconds"
case $RETRY_WAIT in ''|*[!0-9]*) usage "DRAFTS_REMOTE_JOB_RETRY_WAIT must be a number of seconds" ;; esac
[ ${#RETRY_WAIT} -le 4 ] || usage "DRAFTS_REMOTE_JOB_RETRY_WAIT must be 0 to 9999 seconds"
RETRY_WAIT=$((10#$RETRY_WAIT))

re_name='^[a-z0-9][a-z0-9-]{0,80}$'
[[ $WT =~ $re_name ]] || usage "bad worktree name (lower-case letters, digits and -, at most 81)"
case $TURNS in ''|*[!0-9]*) usage "bad turns (1 to 999)" ;; esac
[ ${#TURNS} -le 3 ] && TURNS=$((10#$TURNS)) && [ "$TURNS" -ge 1 ] || usage "bad turns (1 to 999)"
re_sha='^[0-9a-f]{40}$'
[[ $BASE =~ $re_sha ]] || usage "bad base (a full 40-hex commit)"
lgit() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
[ -n "${REPO:-}" ] && [ -d "$REPO" ] || usage "REPO (the job's local repository) is not set or not a folder"
REPO=$(cd "$REPO" && pwd)
[ "$(lgit -C "$REPO" cat-file -t "$BASE" 2>/dev/null)" = commit ] || usage "base $BASE is not a commit in $REPO"
SHA=$BASE
BRIEF_U=$BRIEF
case $BRIEF in [A-Za-z]:*) command -v cygpath > /dev/null 2>&1 && BRIEF_U=$(cygpath -u "$BRIEF") ;; esac
[ -f "$BRIEF_U" ] || usage "the brief is not a file: $(plain "$BRIEF")"
bsize=$(wc -c < "$BRIEF_U" | tr -d ' ')
[ "$bsize" -lt 1048576 ] || usage "the brief is 1 MB or more"
PYN=${DRAFTS_REMOTE_JOB_PYTHON:-${DRAFTS_PYTHON:-python3}}
PY=$(command -v "$PYN" 2>/dev/null) || usage "no Python 3 (DRAFTS_REMOTE_JOB_PYTHON or DRAFTS_PYTHON)"
command -v timeout > /dev/null 2>&1 || usage "the timeout command is missing"
command -v ssh > /dev/null 2>&1 && command -v scp > /dev/null 2>&1 || usage "ssh or scp is missing"
KIT_PS=$HERE/remote-job.ps1
[ -f "$KIT_PS" ] || usage "missing $KIT_PS"
KITHASH=$("$PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$KIT_PS") ||
  usage "cannot hash $KIT_PS"
[[ $KITHASH =~ ^[0-9a-f]{64}$ ]] || usage "cannot hash $KIT_PS"
HOME_DIR=${DRAFTS_HOME:-$HOME/.agent-foreman/drafts}
ST=${DRAFTS_STATE:-$HOME_DIR/state}
GATE_LOG=${DRAFTS_GATE_LOG:-$TOOLS/gate.log}
W=$REPO/.claude/worktrees/$WT
REF=refs/remote-job
RJ=$RROOT/jobs/$WT   # the job's folder on the remote (scp form)

# ---------- one temporary folder, removed on exit ----------
TMP=$(mktemp -d "${TMPDIR:-/tmp}/remote-job.XXXXXX") || usage "mktemp failed"
TIPREF=""
cleanup() {
  [ -n "$TIPREF" ] && lgit -C "$REPO" update-ref -d "$TIPREF" > /dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT
mkdir -p "$ST" || usage "cannot make the state folder $ST"

# ---------- ssh and scp (R3): batch mode, time-outs, keep-alives, stdin from /dev/null ----------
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
& ([scriptblock]::Create($t)) -Verb '@VERB@' -Root '@ROOT@' -Name '@NAME@' -Sha '@SHA@' -Turns @TURNS@ -Flags '@FLAGS@' @EXTRA@
EOF
[ -n "$BOOT_T" ] || usage "internal: no remote command text"
enc() { "$PY" -I -c 'import base64, sys; sys.stdout.write(base64.b64encode(sys.stdin.read().encode("utf-16-le")).decode("ascii"))'; }
# rps SECONDS VERB [-Salvage]: one verb on the remote; prints its answer lines (CR removed).
rps() {
  local t=$1 v=$2 x=${3:-} c
  case $v in prep|has|fetch|start|poll|stop|collect|clean) ;; *) return 2 ;; esac
  case $x in ''|-Salvage) ;; *) return 2 ;; esac
  c=${BOOT_T//@ROOT@/$RROOT}
  c=${c//@HASH@/$KITHASH}
  c=${c//@VERB@/$v}
  c=${c//@NAME@/$WT}
  c=${c//@SHA@/$SHA}
  c=${c//@TURNS@/$TURNS}
  c=${c//@FLAGS@/$FLAGS}
  c=${c//@EXTRA@/$x}
  timeout "$t" ssh "${SSHO[@]}" "$HOST" "powershell -NoProfile -NonInteractive -EncodedCommand $(printf '%s' "$c" | enc)" \
    < /dev/null 2>> "$TMP/ssh.err" | awk '{ sub(/[[:cntrl:]]+$/, ""); print }'
}
# rcp SECONDS FROM TO: one scp.
rcp() { timeout "$1" scp "${SSHO[@]}" "$2" "$3" < /dev/null > /dev/null 2>> "$TMP/scp.err"; }
answer() { printf '%s\n' "$1" | grep -a -m1 "^$2" ; }
kit_note() {
  case $1 in
    *"RJ-KIT missing"*) echo "the job kit is not on the remote (run deploy-kit.sh)" ;;
    *"RJ-KIT differs"*) echo "the remote's remote-job.ps1 differs from this one (run deploy-kit.sh)" ;;
    *) echo "no answer from $HOST" ;;
  esac
}
not_started() { echo "NOT STARTED - remote job on $HOST: $*"; exit 6; }

# ---------- 1. the remote is free, and a clean slate for this job name ----------
out=$(rps 120 prep)
line=$(answer "$out" 'RJ-PREP ')
case $line in
  "RJ-PREP OK") ;;
  "RJ-PREP BUSY"*) not_started "another remote job is running ($(plain "${line#RJ-PREP BUSY }")); one job at a time" ;;
  "RJ-PREP FAIL"*) not_started "$(plain "${line#RJ-PREP FAIL }")" ;;
  *) not_started "$(kit_note "$out")" ;;
esac

# ---------- 2. the brief, then the base (R4) ----------
cp "$BRIEF_U" "$TMP/brief.md" || usage "cannot read the brief"
if ! rcp 300 "$TMP/brief.md" "$HOST:$RJ/brief.md"; then
  echo "NOT STARTED - remote job on $HOST: the brief could not be copied"; exit 7
fi
has_commit() { [ "$(answer "$(rps 60 has)" 'RJ-HAS ')" = "RJ-HAS commit" ]; }
# One bundle of the base's history only: the one ref refs/remote-job/tip/<name>, less what the remote has (the
# newest 50 done refs), or (full) everything the base reaches.
sync_base() {
  local kind n heads out line
  TIPREF=$REF/tip/$WT
  lgit -C "$REPO" update-ref "$TIPREF" "$SHA" || { say "update-ref failed"; return 1; }
  for kind in incremental full; do
    set -- "$TIPREF"
    if [ $kind = incremental ]; then
      lgit -C "$REPO" for-each-ref --sort=-committerdate --count=50 --format='%(objectname)' "$REF/done/" > "$TMP/done.list" 2>/dev/null
      while read -r n; do [[ $n =~ $re_sha ]] && set -- "$@" "^$n"; done < "$TMP/done.list"
    fi
    rm -f "$TMP/sync.bundle"
    if ! lgit -C "$REPO" bundle create "$TMP/sync.bundle" "$@" > "$TMP/bundle.out" 2>&1; then
      say "the $kind bundle could not be made: $(plain "$(tail -1 "$TMP/bundle.out")")"
      [ $kind = incremental ] && continue
      return 1
    fi
    heads=$(lgit -C "$REPO" bundle list-heads "$TMP/sync.bundle" 2>/dev/null | awk '{print $2}')
    [ "$heads" = "$TIPREF" ] || { say "the bundle holds other refs; not sent"; return 1; }
    rcp 1800 "$TMP/sync.bundle" "$HOST:$RJ/sync.bundle" || { say "the bundle could not be copied"; return 1; }
    out=$(rps 900 fetch)
    line=$(answer "$out" 'RJ-FETCH ')
    if [ "$line" = "RJ-FETCH OK" ] && has_commit; then
      lgit -C "$REPO" update-ref "$REF/done/$SHA" "$SHA"
      say "base ${SHA:0:12} synced ($kind bundle, $(wc -c < "$TMP/sync.bundle" | tr -d ' ') bytes)"
      return 0
    fi
    say "the remote refused the $kind bundle: $(plain "${line:-$(kit_note "$out")}")"
  done
  return 1
}
if has_commit; then
  say "base ${SHA:0:12} is already on the remote"
  # the remote just confirmed it (git cat-file -t): later bundles may leave it out
  lgit -C "$REPO" update-ref "$REF/done/$SHA" "$SHA" > /dev/null 2>&1
else
  sync_base || { echo "NOT STARTED - remote job on $HOST: the base commit could not be synced"; exit 7; }
fi
[ -n "$TIPREF" ] && lgit -C "$REPO" update-ref -d "$TIPREF" > /dev/null 2>&1
TIPREF=""

# ---------- 3. start, detached (R5) ----------
poll() { answer "$(rps 60 poll)" 'RJ-STATE ' | grep -a -E '^RJ-STATE (DONE -?[0-9]+|RUNNING|STARTING|DEAD|NONE)$' | cut -c10-; }
out=$(rps 120 start)
line=$(answer "$out" 'RJ-START ')
case $line in
  "RJ-START OK"*) say "started on $HOST (launcher process ${line#RJ-START OK })" ;;
  "RJ-START BUSY"*) not_started "another remote job is running; one job at a time" ;;
  "RJ-START FAIL"*) not_started "$(plain "${line#RJ-START FAIL }")" ;;
  *)
    # The answer may be lost while the job did start: look for its pid and console before calling it not started.
    # The start is never sent again.
    say "no answer to the start call; looking for the job"
    found=""
    for i in 1 2 3 4; do
      sleep "$POLL"
      p=$(poll)
      # STARTING: the start call ran and wrote its marker; the wait below turns a launcher that never came into DEAD.
      case $p in DONE*|RUNNING|STARTING) found=$p; break ;; esac
    done
    [ -n "$found" ] || not_started "the start call got no answer and no job is there ($(kit_note "$out"))"
    say "the job is there ($found)"
    ;;
esac

# ---------- 4. wait (R6) ----------
t0=$(date +%s)
maxw=$((TURNS * 600 + 3600))
dead=0; rc=""; how=""
while :; do
  p=$(poll)
  case $p in
    DONE*) rc=${p#DONE }; how=done; break ;;
    DEAD|NONE) dead=$((dead + 1)); [ $dead -ge 2 ] && { how=dead; break; } ;;
    RUNNING|STARTING) dead=0 ;;
    *) ;;   # a failed poll is only a retry
  esac
  [ $(( $(date +%s) - t0 )) -ge $maxw ] && { how=timeout; break; }
  sleep "$POLL"
done

# ---------- 5. copy back (R7), after every end ----------
notes=""
note() { notes="${notes:+$notes; }$*"; }
copy_back() {  # $1 remote file under the job folder, $2 local file: one retry after RETRY_WAIT
  rm -f "$2"
  rcp 600 "$HOST:$RJ/$1" "$2" && return 0
  sleep "$RETRY_WAIT"
  rm -f "$2"
  rcp 600 "$HOST:$RJ/$1" "$2"
}
# UTF-16 (BOM, or many NUL bytes) or UTF-8 in, UTF-8 without CR out.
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
open(sys.argv[2], "w", encoding="utf-8", newline="").write(t.replace(chr(13), ""))
' "$1" "$2"
}
if [ "$how" != done ]; then
  out=$(rps 120 stop)
  say "stopping the job's own processes: $(plain "$(answer "$out" 'RJ-STOP ')")"
  cx=-Salvage
else
  cx=""
fi
out=$(rps 300 collect $cx)
if [ -z "$(answer "$out" 'RJ-COLLECT OK')" ]; then
  sleep "$RETRY_WAIT"
  out=$(rps 300 collect $cx)
fi
collected=0; [ -n "$(answer "$out" 'RJ-COLLECT OK')" ] && collected=1
printf '%s\n' "$out" | grep -a '^RJ-NOTE ' | while IFS= read -r l; do say "remote: $(plain "${l#RJ-NOTE }")"; done

: > "$TMP/console.txt"
if copy_back console.txt "$TMP/console.raw"; then conv "$TMP/console.raw" "$TMP/console.txt"; else note "the job's console could not be copied back"; fi
if rcp 300 "$HOST:$RJ/console.err" "$TMP/err.raw" && [ -s "$TMP/err.raw" ]; then
  conv "$TMP/err.raw" "$TMP/err.txt"
  { echo "--- stderr (remote) ---"; head -c 4000 "$TMP/err.txt"; echo; } > "$TMP/err.block"
fi
if [ $collected = 1 ] && rcp 300 "$HOST:$RJ/gate.lines" "$TMP/gate.raw"; then
  conv "$TMP/gate.raw" "$TMP/gate.txt"
  if [ -s "$TMP/gate.txt" ]; then
    mkdir -p "$(dirname "$GATE_LOG")" && sed 's/^/[remote] /' "$TMP/gate.txt" >> "$GATE_LOG"
  fi
fi
re_capped="^run-$WT-[0-9]{8}-[0-9]{6}-capped[.]json\$"
for c in $(printf '%s\n' "$out" | grep -a '^RJ-CAPPED ' | cut -c11-); do
  [[ $c =~ $re_capped ]] || continue
  [ -f "$ST/$c" ] || rcp 300 "$HOST:$RROOT/state/$c" "$ST/$c" || say "the capped-run mark $c could not be copied"
done

# The patch: the remote's size first; over 20 MB it stays there.
LIMIT=$((20 * 1024 * 1024))
lpatch=""; rsize=""
pl=$(answer "$out" 'RJ-PATCH ')
case $pl in
  "RJ-PATCH NONE") rsize=none ;;
  "RJ-PATCH "*) rsize=${pl#RJ-PATCH }; [[ $rsize =~ ^[0-9]{1,12}$ ]] || rsize="" ;;
esac
if [ $collected = 0 ] || [ -z "$rsize" ]; then
  note "the job's patch could not be found on the remote; its work is only there ($RJ)"
elif [ "$rsize" != none ] && [ "$rsize" -gt $LIMIT ]; then
  note "the patch is over 20 MB ($rsize bytes); not copied, not applied; it is only on the remote ($RJ/job.patch)"
elif [ "$rsize" != none ] && [ "$rsize" -gt 0 ]; then
  got=""
  for i in 1 2; do
    rm -f "$TMP/job.patch"
    if rcp 1800 "$HOST:$RJ/job.patch" "$TMP/job.patch" && [ "$(wc -c < "$TMP/job.patch" | tr -d ' ')" = "$rsize" ]; then got=1; break; fi
    [ $i = 1 ] && sleep "$RETRY_WAIT"
  done
  if [ -n "$got" ]; then
    lpatch=$ST/$WT-$(date +%Y%m%d-%H%M%S)-remote.patch
    mv "$TMP/job.patch" "$lpatch" || { lpatch=""; note "the patch could not be stored in $ST"; }
  else
    note "the patch could not be copied back (twice, or its size differs from the remote's $rsize bytes); its work is only on the remote ($RJ/job.patch)"
  fi
fi

# ---------- 6. patch-back (R8): check, the usual local worktree at the base, apply, check again ----------
applied=""
if [ -e "$W" ]; then
  note "the local worktree $W already exists; the patch was not applied there"
elif ! lgit -C "$REPO" worktree add -q -b "worker/$WT" "$W" "$SHA" > "$TMP/wt.out" 2>&1; then
  note "could not create the local worktree $W: $(plain "$(tail -1 "$TMP/wt.out")")"
elif [ -n "$lpatch" ]; then
  if ! chk=$("$PY" -I "$HERE/patch_check.py" "$lpatch" 2>&1); then
    note "the patch was refused ($(plain "${chk#refused: }")); not applied"
  elif ! lgit -C "$W" apply --index --binary --whitespace=nowarn "$lpatch" > "$TMP/apply.out" 2>&1; then
    note "the patch did not apply: $(plain "$(head -1 "$TMP/apply.out")")"
  elif lgit -C "$W" diff --cached --raw | awk '$1 ~ /^:(120000|160000)$/ || $2 ~ /^(120000|160000)$/ { bad = 1 } END { exit (bad ? 0 : 1) }'; then
    lgit -C "$W" reset -q --hard > /dev/null 2>&1
    lgit -C "$W" clean -fdq > /dev/null 2>&1
    note "the applied patch holds a symbolic link or gitlink; the worktree was reset; not applied"
  else
    applied=1
  fi
fi
[ -n "$lpatch" ] && [ -z "$applied" ] && note "its work is only in $lpatch"

# ---------- 7. the log, with local paths ----------
case $rc in ''|*[!0-9-]*) rc="" ;; esac
if [ "$how" = done ] && [ -n "$rc" ] && { [ "$rc" -lt 0 ] || [ "$rc" -gt 255 ]; }; then
  say "the job's exit code $rc is out of range; taken as a failure"; rc=3
fi
if [ "$how" = done ] && [ ! -s "$TMP/console.txt" ]; then
  how=nolog
fi
WLINE="Worktree: $W  (branch worker/$WT, base $SHA; ran on $HOST, $RROOT)"
PLINE="Patch: ${lpatch:-(none)}"
CLINE="Clean up: git -C \"$REPO\" worktree remove --force \"$W\"; git -C \"$REPO\" branch -D worker/$WT"
case $how in
  done)
    # Only the run's own lines before the first "---" are rewritten; the model's text after it is left as it is.
    WLINE=$WLINE PLINE=$PLINE CLINE=$CLINE awk '
      !sep && $0 == "---" { sep = 1 }
      !sep && /^Worktree: / { print ENVIRON["WLINE"]; w = 1; next }
      !sep && /^Patch: / { print ENVIRON["PLINE"]; p = 1; next }
      !sep && /^Clean up: / { print ENVIRON["CLINE"]; next }
      !sep && /^Raw output: / { print "Raw output (on the remote): " substr($0, 13); next }
      { print }
      END { if (!w) print ENVIRON["WLINE"]; if (!p) print ENVIRON["PLINE"] }
    ' "$TMP/console.txt"
    ;;
  *)
    if [ -s "$TMP/console.txt" ]; then echo "--- console so far (remote) ---"; cat "$TMP/console.txt"; echo "--- end of console ---"; fi
    case $how in
      nolog) echo "Yielded: the job ended on the remote (exit $rc) but its log could not be copied back. Retry the job later." ;;
      dead) echo "Yielded: the job's launcher on the remote is gone with no exit code (a restart, a power cut or a killed launcher); its work so far is salvaged. Retry the job later." ;;
      *) echo "Yielded: the job on the remote did not finish within $((maxw / 60)) minutes; it was stopped and its work so far salvaged. Retry the job later." ;;
    esac
    echo "Outcome: yielded (remote job: $how)"
    echo "$WLINE"
    echo "$PLINE"
    rc=8
    ;;
esac
[ -f "$TMP/err.block" ] && cat "$TMP/err.block"
[ -n "$rc" ] || rc=3
if [ -n "$notes" ]; then
  echo "WARNING: remote-job: $notes"
  [ "$rc" = 0 ] && rc=3
fi

# ---------- 8. clean the remote (R9): only when the patch was applied (or there was none) with no warning ----------
if [ -z "$notes" ] && { [ -n "$applied" ] || [ "$rsize" = none ] || [ "$rsize" = 0 ]; }; then
  out=$(rps 300 clean)
  [ "$(answer "$out" 'RJ-CLEAN ')" = "RJ-CLEAN OK" ] || say "the remote job folder was not cleaned: $(plain "$(answer "$out" 'RJ-CLEAN ')")"
fi
exit "$rc"
