#!/usr/bin/env bash
# Standing queue runner for local-model drafts. See README.md.
# Usage:
#   bash drafts-queue.sh [run] [--dry-run]    run until <queue>/STOP exists
#   bash drafts-queue.sh combine <tag>        one local commit of every accepted test in done/ since the last combine
#   bash drafts-queue.sh status               counts, the next job, the gate's JSON line
# Never runs by itself, never starts a scheduled task. Does not edit the gate scripts; it only CALLS
# wait-window.ps1 -Check. Settings come from drafts.env (see drafts.env.example); a variable already in the
# environment wins. Environment (tests / dry run): DRAFTS_ROOT DRAFTS_RUNS DRAFTS_BRIEFS DRAFTS_RUN DRAFTS_GATE
# DRAFTS_GRADE DRAFTS_TOPUP DRAFTS_COMBINE DRAFTS_NOW(HHMM) DRAFTS_EPOCH DRAFTS_POLL DRAFTS_RETRY DRAFTS_MAXLOOPS
# DRAFTS_HEAVY DRAFTS_GATE_LOG DRAFTS_PYTHON DRAFTS_REPO PEAK_LEAD_MIN. Two runners on one queue: DRAFTS_AGENT
# DRAFTS_FIRST DRAFTS_AGENTS (see drafts.env.example). Tests only: DRAFTS_LOCK_WAIT DRAFTS_HOSTNAME (runner lock).
# Progress file and report point: DRAFTS_PROGRESS (1 = every brief gets the fq-progress.md section; 0 = off),
# DRAFTS_REPORT_POINT (50..100, default 85: a job runs with that percent of its turns; 100 = off), DRAFTS_REPORT_TURNS
# (turns of a report-only continuation, default 12). Fan-out: DRAFTS_FANOUT is read by drafts_enqueue.py.
set -u
T=${DRAFTS_TOOLS:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}   # DRAFTS_TOOLS: tests only
. "$T/drafts-env.sh" || exit 2
load_drafts_env "$T"
HOME_DIR=${DRAFTS_HOME:-$HOME/.agent-foreman/drafts}
# The repository table: DRAFTS_REPOS="key=path key2=path2"; the first key is the default repository. A job may name
# another key in an 11th field; another repository is for logtriage jobs only (no grading, no coverage). run_one
# sets REPO and REPO_WIN for the job (bash dynamic scope reaches the helpers).
DEFAULT_REPO=""; for _kv in ${DRAFTS_REPOS:-}; do DEFAULT_REPO=${_kv%%=*}; break; done
repo_path() {
  local kv
  for kv in ${DRAFTS_REPOS:-}; do
    [ "${kv%%=*}" = "$1" ] || continue
    if [ "$1" = "$DEFAULT_REPO" ] && [ -n "${DRAFTS_REPO:-}" ]; then echo "$DRAFTS_REPO"; else echo "${kv#*=}"; fi   # DRAFTS_REPO: tests only
    return 0
  done
  return 1
}
repo_win() { local p; p=$(repo_path "$1") || return 1; cygpath -w "$p" 2>/dev/null || echo "$p"; }
REPO=$(repo_path "$DEFAULT_REPO" 2>/dev/null || true)
ST=${DRAFTS_STATE:-$HOME_DIR/state}   # the model runner's state folder (capped.json marks); DRAFTS_STATE: tests only
PKG_ROOTS=${DRAFTS_PKG_ROOTS:-internal|cmd}   # top-level folders a job's package may live under
# It becomes part of the job-field patterns, so it must be plain folder names: refused otherwise.
_re_roots='^[A-Za-z0-9_-]+([|][A-Za-z0-9_-]+)*$'
[[ $PKG_ROOTS =~ $_re_roots ]] || { echo "DRAFTS_PKG_ROOTS must be folder names separated by | (letters, digits, _ and -): '$PKG_ROOTS'"; exit 2; }
# The chain limit (continuation links per draft): DRAFTS_CHAIN_MAX, default 3. DRAFTS_CONT_MAX is read as a second
# name when DRAFTS_CHAIN_MAX is unset. It must be a positive integer up to 99; anything else warns on stderr and gives
# the default. Prints the value.
cont_max_value() {
  local name=DRAFTS_CHAIN_MAX raw=${DRAFTS_CHAIN_MAX:-} re='^0*([1-9][0-9]?)$'
  if [ -z "$raw" ] && [ -n "${DRAFTS_CONT_MAX:-}" ]; then name=DRAFTS_CONT_MAX; raw=$DRAFTS_CONT_MAX; fi
  if [ -z "$raw" ]; then echo 3; return 0; fi
  if [[ $raw =~ $re ]]; then echo "${BASH_REMATCH[1]}"; return 0; fi
  echo "warning: $name must be a positive integer up to 99; using default 3" >&2
  echo 3
}
CONT_MAX=$(cont_max_value)
# The report point: a job (not a draft, not a report-only continuation) runs with REPORT_POINT percent of its turns, and
# when it ends at that cap with no report, one report-only continuation is queued. 100 turns the feature off. A value that
# is not a whole number from 50 to 100 is refused here.
_re_point='^[0-9]{1,3}$'; REPORT_POINT=${DRAFTS_REPORT_POINT:-85}
if ! [[ $REPORT_POINT =~ $_re_point ]] || [ $((10#$REPORT_POINT)) -lt 50 ] || [ $((10#$REPORT_POINT)) -gt 100 ]; then
  echo "DRAFTS_REPORT_POINT must be a whole number from 50 to 100 (100 turns the report point off): '$REPORT_POINT'"; exit 2
fi
REPORT_POINT=$((10#$REPORT_POINT))
# Turns of a report-only continuation: a whole number from 1 to 9999; anything else warns and gives the default 12.
_re_rt='^[0-9]{1,4}$'; REPORT_TURNS=${DRAFTS_REPORT_TURNS:-12}
if ! [[ $REPORT_TURNS =~ $_re_rt ]] || [ $((10#$REPORT_TURNS)) -lt 1 ]; then
  echo "warning: DRAFTS_REPORT_TURNS must be a whole number from 1 to 9999; using default 12" >&2
  REPORT_TURNS=12
fi
REPORT_TURNS=$((10#$REPORT_TURNS))
CUT_BRANCH=""   # the drafts-cut/ branch fq_save_cutoff made last (empty when it saved nothing)
CUT_BASE=""     # the base commit of the job run_one is running (fq_commit_draft checks fq-progress.md against it)
COMMIT_WHY=""   # a readable reason fq_commit_draft refused a commit (added to the hold reasons)
QROOT=${DRAFTS_ROOT:-$HOME_DIR/queue}
# Two runners share one queue: DRAFTS_AGENT names this one (main by default), DRAFTS_FIRST lists the lane
# classes this agent takes first (S1 S2 S3 = no preference), DRAFTS_AGENTS lists every agent that may pin a job.
AGENT=${DRAFTS_AGENT:-main}
FIRST=${DRAFTS_FIRST:-"S1 S2 S3"}
AGENTS=${DRAFTS_AGENTS:-}
[[ $AGENT =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "DRAFTS_AGENT must be a plain agent name (letters, digits, -): '$AGENT'"; exit 2; }
for _a in $AGENTS; do [[ $_a =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "DRAFTS_AGENTS entries must be plain agent names: '$_a'"; exit 2; }; done
STOPFILE=$QROOT/STOP
[ "$AGENT" = main ] || STOPFILE=$QROOT/STOP-$AGENT
RUNS=${DRAFTS_RUNS:-$HOME_DIR/runs/fq}
RUNS_TOP=$(dirname "$RUNS")
BDIR=${DRAFTS_BRIEFS:-$HOME_DIR/briefs}
B=$(cygpath -w "$BDIR" 2>/dev/null || echo "$BDIR")
WAIT=$(cygpath -w "$T/wait-window.ps1" 2>/dev/null || echo "$T/wait-window.ps1")
GATE_LOG=${DRAFTS_GATE_LOG:-$T/gate.log}   # the shims' default too: gate.log beside the scripts
PY=$(command -v "${DRAFTS_PYTHON:-python3}" 2>/dev/null || true)
[ -x "$PY" ] || { echo "Python (DRAFTS_PYTHON) not found"; exit 2; }
# Draft jobs inherit this PATH; a store stub named python must never answer for the real one.
export PATH="$(dirname "$PY"):$PATH"
LOGFILE=$QROOT/queue.log
POLL=${DRAFTS_POLL:-60}
RETRY=${DRAFTS_RETRY:-600}
HEAVY_PKGS=${DRAFTS_HEAVY-}   # packages whose grading runs the whole package suite (space separated; default none)
# The quiet window (DRAFTS_QUIET_START / DRAFTS_QUIET_END as HH:MM; both empty = no window): no new job starts inside
# it, nor in the PEAK_LEAD_MIN minutes before it.
QUIET_ON=0; QUIET_START_MIN=0; QUIET_END_MIN=0
PEAK_LEAD_MIN=${PEAK_LEAD_MIN:-25}
hm_min() { local re='^([01]?[0-9]|2[0-3]):([0-5][0-9])$'; [[ $1 =~ $re ]] || return 1; echo $(( 10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]} )); }
if [ -n "${DRAFTS_QUIET_START:-}${DRAFTS_QUIET_END:-}" ]; then
  QUIET_START_MIN=$(hm_min "${DRAFTS_QUIET_START:-}") && QUIET_END_MIN=$(hm_min "${DRAFTS_QUIET_END:-}") \
    || { echo "DRAFTS_QUIET_START and DRAFTS_QUIET_END must both be HH:MM"; exit 2; }
  QUIET_ON=1
fi
TOPUP_EVERY=1800              # 30 min: keep the queue filled while meaningful work exists
TOPUP_MAX=12                  # queue capacity
TOPUP_LOW=4                   # top up when fewer than this many jobs are pending
export DRAFTS_ROOT=$QROOT DRAFTS_BRIEFS=$BDIR

MODE=run; DRY=0; COMBINE_TAG=""
while [ $# -gt 0 ]; do
  case $1 in
    run|status) MODE=$1; shift ;;
    combine) MODE=combine; COMBINE_TAG=${2:-}; shift; [ $# -gt 0 ] && shift ;;
    --dry-run) DRY=1; shift ;;
    *) echo "unknown argument $1"; exit 2 ;;
  esac
done
if [ $DRY = 1 ]; then
  # A dry run never touches a model, the gate scripts, git or the real queue.
  [ "$QROOT" = "$HOME_DIR/queue" ] && { echo "refused: --dry-run needs DRAFTS_ROOT pointing at a test folder"; exit 2; }
  [ -z "${DRAFTS_GATE:-}" ] && { echo "refused: --dry-run needs DRAFTS_GATE"; exit 2; }
  [ "$MODE" = run ] && { [ -z "${DRAFTS_RUN:-}" ] || [ -z "${DRAFTS_GRADE:-}" ]; } && { echo "refused: --dry-run needs DRAFTS_RUN and DRAFTS_GRADE"; exit 2; }
fi
[ "$MODE" != status ] && [ -z "$DEFAULT_REPO" ] && { echo "DRAFTS_REPOS is not set (key=path, first key = default repository)"; exit 2; }
for d in pending running done held; do mkdir -p "$QROOT/$d"; done
mkdir -p "$RUNS"
. "$T/drafts-lib.sh"

# ---------- helpers ----------
now_min() { local h=${DRAFTS_NOW:-$(date +%H%M)}; h=$((10#$h)); echo $(( (h / 100) * 60 + h % 100 )); }
now_epoch() { echo "${DRAFTS_EPOCH:-$(date +%s)}"; }
# True from PEAK_LEAD_MIN before the quiet window starts until it ends (a window may cross midnight).
late_start() { echo $(( (QUIET_START_MIN - PEAK_LEAD_MIN + 1440) % 1440 )); }
late() {
  [ "$QUIET_ON" = 1 ] || return 1
  local m s; m=$(now_min); s=$(late_start)
  if [ "$s" -le "$QUIET_END_MIN" ]; then [ "$m" -ge "$s" ] && [ "$m" -lt "$QUIET_END_MIN" ]
  else [ "$m" -ge "$s" ] || [ "$m" -lt "$QUIET_END_MIN" ]; fi
}
late_msg() { printf 'after %02d:%02d: no new job until %s' $(( $(late_start) / 60 )) $(( $(late_start) % 60 )) "$DRAFTS_QUIET_END"; }
fq_sleep() { sleep "$1"; }
LASTMSG=""
log_once() { [ "$LASTMSG" = "$1" ] && return; LASTMSG=$1; fq_log "$1"; }

GATE_JSON=""; GATE_RC=1; GATE_OPEN=0; GATE_NIGHT=0; GATE_AWAY=0; GATE_GAME=0; GATE_WHY=""
gate_check() {
  local re_json='^\{.*"ok".*\}$' re_n='"night"[[:space:]]*:[[:space:]]*true' re_a='"away"[[:space:]]*:[[:space:]]*true' re_g='"game"[[:space:]]*:[[:space:]]*"[^"]+'
  if [ -n "${DRAFTS_GATE:-}" ]; then GATE_JSON=$("$DRAFTS_GATE" 2>&1); GATE_RC=$?
  else
    local _gtmp; _gtmp=$(mktemp)
    powershell.exe -NoProfile -File "$WAIT" -Check > "$_gtmp" 2>&1; GATE_RC=$?
    GATE_JSON=$(tr -d '\r' < "$_gtmp" | tail -1); rm -f "$_gtmp"
  fi
  GATE_OPEN=0; GATE_NIGHT=0; GATE_AWAY=0; GATE_GAME=0
  if ! [[ $GATE_JSON =~ $re_json ]]; then
    GATE_WHY="gate closed: -Check printed no JSON (switch missing?): $(echo "$GATE_JSON" | head -c 120)"
    return 1
  fi
  [[ $GATE_JSON =~ $re_n ]] && GATE_NIGHT=1
  [[ $GATE_JSON =~ $re_a ]] && GATE_AWAY=1
  [[ $GATE_JSON =~ $re_g ]] && GATE_GAME=1
  if [ "$GATE_RC" -eq 0 ]; then GATE_OPEN=1; return 0; fi
  GATE_WHY="gate closed (rc=$GATE_RC): $GATE_JSON"
  return 1
}

is_heavy_pkg() { local p; for p in $HEAVY_PKGS; do [ "$1" = "$p" ] && return 0; done; return 1; }
heavy_grading() { case $1 in cover|testgap|fixtest) is_heavy_pkg "$2" ;; *) return 1 ;; esac; }

pending_names() { ls "$QROOT/pending" 2>/dev/null | LC_ALL=C sort | grep -E '^[123]-[01]-[0-9]{14}-[a-z0-9-]+\.job$'; }

# The agent a job id is pinned to: the first agent in AGENTS (DRAFTS_AGENTS) whose -<agent>- appears in the id,
# or nothing. An id holding two listed agents' pins belongs to the first listed one, never to both.
pin_owner() { # $1 id
  local _a
  for _a in $AGENTS; do case $1 in *-"$_a"-*) echo "$_a"; return 0 ;; esac; done
  return 0
}

is_pinned_to() { [ "$(pin_owner "$1")" = "$2" ]; }   # $1 id, $2 agent (never empty)

# Claim one job. mv alone is not an atomic claim on Windows (Git Bash): two mv calls of the same file can both
# succeed. mkdir is atomic everywhere, so the runner first takes a claim folder named for the job (one mkdir wins
# it) and holds it for the few commands of the claim; the mv stays as a second check. While it holds the claim
# folder nobody else moves the job, so the agent marker is written before the mv: a job in running/ always has
# its marker, and a late loser (the job already gone from pending/) never touches the winner's marker.
# The marker records the claiming agent beside the claimed job, so a later startup can tell its own running/ jobs from
# another runner's without trusting a foreign pid.
claim_job() { # $1 = file name
  local f=$1 mk=$QROOT/running/$1.agent
  claim_take "$f" || return 1
  if [ ! -f "$QROOT/pending/$f" ]; then claim_drop "$f"; return 1; fi
  # The marker must be on disk before the job moves: a job in running/ is never left unmarked.
  if ! echo "$AGENT" 2>/dev/null > "$mk"; then
    rm -f "$mk" 2>/dev/null; claim_drop "$f"
    fq_log "could not write the agent marker for $f; not claimed"
    return 1
  fi
  mv "$QROOT/pending/$f" "$QROOT/running/$f" 2>/dev/null || { rm -f "$mk" 2>/dev/null; claim_drop "$f"; return 1; }
  claim_drop "$f"
  return 0
}

# The claim folder. A claim folder older than CLAIM_STALE_MIN minutes was left by a runner that died in the middle
# of a claim. The machines' clocks are assumed to agree within that (a skew larger than 30 minutes would make fresh
# claims look stale). A stale folder is never removed with rmdir: two runners that both saw it stale could each
# remove it, the later one deleting the earlier one's fresh claim. It is renamed to a unique name instead; one
# rename wins, and only the winner removes it and goes on to mkdir (a loser returns 1). The folder holds an owner
# file (agent name and a nonce); the remover reads the nonce first and checks it, and the age, once more right
# before the rename, so a folder another runner has just replaced is left alone.
CLAIM_STALE_MIN=30
CLAIM_NONCE=""
claim_take() { # $1 = file name; 0 = this runner now holds the claim folder, 1 = it does not
  local cm=$QROOT/claims/$1 n1 gone
  mkdir -p "$QROOT/claims"
  if [ -d "$cm" ]; then
    n1=$(cat "$cm/owner" 2>/dev/null)
    [ -n "$(find "$cm" -maxdepth 0 -mmin +$CLAIM_STALE_MIN 2>/dev/null)" ] || return 1
    # Immediately before the rename: still the same claim (same nonce) and still stale?
    [ "$(cat "$cm/owner" 2>/dev/null)" = "$n1" ] || return 1
    [ -n "$(find "$cm" -maxdepth 0 -mmin +$CLAIM_STALE_MIN 2>/dev/null)" ] || return 1
    gone=$cm.stale.$$.$RANDOM
    mv "$cm" "$gone" 2>/dev/null || return 1   # a loser: another runner renamed it first
    rm -rf "$gone"
  fi
  mkdir "$cm" 2>/dev/null || return 1
  CLAIM_NONCE="${BASHPID:-$$}-$RANDOM-$RANDOM-$(date +%s)"
  if echo "$AGENT $CLAIM_NONCE" 2>/dev/null > "$cm/owner"; then return 0; fi
  rm -f "$cm/owner"; rmdir "$cm" 2>/dev/null
  return 1
}

# Give the claim folder back, only while it still holds this runner's nonce (never another runner's claim).
claim_drop() { # $1 = file name
  local cm=$QROOT/claims/$1
  [ "$(cat "$cm/owner" 2>/dev/null)" = "$AGENT $CLAIM_NONCE" ] || return 0
  rm -f "$cm/owner"
  rmdir "$cm" 2>/dev/null
  # (a claim another runner has taken over, because this one went stale, is left alone)
  return 0
}

# Put a running job back in pending. The marker goes first: once the job is in pending/ another runner may claim
# it and write its own marker, which this runner must not delete. If the move fails the job is still in running/,
# so the marker (this agent's) goes back: a job is never left in running/ unmarked.
requeue_job() { # $1 = file name
  local mk=$QROOT/running/$1.agent
  rm -f "$mk"
  if mv "$QROOT/running/$1" "$QROOT/pending/$1" 2>/dev/null; then return 0; fi
  echo "$AGENT" 2>/dev/null > "$mk"
  fq_log "could not move $1 back to pending/; it stays in running/ with its marker"
  return 1
}

# Jobs a crashed runner left in running/ go back to pending, but only this agent's own: a running/<job>.agent
# file naming another agent belongs to a live runner on another machine, whose pid means nothing here. A job
# with no marker predates the markers, when main was the only runner: it is main's.
recover_running() {
  local f owner
  for f in "$QROOT/running/"*.job; do
    [ -f "$f" ] || continue
    if [ -f "$f.agent" ]; then
      # CR, spaces and tabs are stripped before the compare. A marker that exists but is empty is nobody's: it may be
      # a runner's write in progress, so the job is left alone (only a missing marker means main).
      owner=$(head -n 1 "$f.agent" 2>/dev/null | tr -d '[:space:]')
      if [ -z "$owner" ]; then fq_log "running/$(basename "$f") has an empty agent marker; left alone"; continue; fi
    else
      owner=main
    fi
    [ -n "$owner" ] || continue
    [ "$owner" = "$AGENT" ] || continue
    fq_log "recovered $(basename "$f") from running/"
    requeue_job "$(basename "$f")"
    # (requeue_job dropped the marker already)
  done
}

# The job's security grade from the first 80 lines of its brief (the brief is the job line's 3rd field, under
# $BDIR): a Grade line (Grade: S2, **Grade S3**, Grade: **S2** ...) or a line starting with S1/S2/S3. No grade
# line means S1, and the runner logs it once per job.
lane_class() {
  local jobf=$1 brief g id base _id _kind _rest
  [ -f "$1" ] && jobf=$1 || jobf="$QROOT/pending/$1"
  base=$(basename "$jobf"); id=${base#*-*-*-}; id=${id%.job}
  brief=""
  if [ -f "$jobf" ]; then
    # The brief is the job line's 3rd field, read the way parse_job reads it (IFS fields, not a fixed split).
    # A brief name holding / or .. is refused: it is never joined onto $BDIR.
    read -r _id _kind brief _rest < "$jobf" 2>/dev/null
    case $brief in */*|*..*) brief="" ;; esac
  fi
  g=""
  if [ -n "$brief" ] && [ -f "$BDIR/$brief" ]; then
    # Strip CR first, so a CRLF line end does not hide a grade at the end of the line; the line-start form
    # takes a tab, a hyphen, a space, a comma, a dot, a ), a : or a * after the grade.
    g=$(head -n 80 "$BDIR/$brief" 2>/dev/null | tr -d '\r' | grep -a -oE 'Grade:?[[:space:]]*[*]*[[:space:]]*S[123]|^[*]*S[123]([-[:space:],.)*:]|$)' | head -1 | grep -oE 'S[123]' | head -1)
  fi
  case $g in S1|S2|S3) echo "$g"; return 0 ;; esac
  # Once per job: lane_class runs in a subshell (command substitution), so the log file itself is the record.
  # Anchor the id (start of line or after a space, the date prefix), so the warning for xa does not
  # suppress the one for a. Two runners can both warn once at the same moment; that race is acceptable.
  # The warning goes to the log only: fq_log's stdout is discarded, so a caller capturing this function's
  # output (lane_order) sees exactly the class, never the log line.
  if [ -z "${LOGFILE:-}" ] || ! grep -qE "(^| )${id}: the brief has no grade line; treated as S1" "$LOGFILE" 2>/dev/null; then
    fq_log "$id: the brief has no grade line; treated as S1" > /dev/null
  fi
  echo S1
}

# Pending jobs in this agent's order: jobs pinned to this agent and jobs of its DRAFTS_FIRST classes first,
# then all others. Inside each group the pending_names order.
lane_order() {
  local f c own=() oth=() _fid _first _fc
  while IFS= read -r f; do
    _fid=${f#*-*-*-}; _fid=${_fid%.job}
    # Pinned to this agent (the first-listed owner rule, is_pinned_to) goes first, whatever its class.
    if is_pinned_to "$_fid" "$AGENT"; then own+=("$f"); continue; fi
    c=$(lane_class "$f")
    _first=0
    for _fc in $FIRST; do [ "$_fc" = "$c" ] && _first=1; done
    if [ "$_first" = 1 ]; then own+=("$f"); else oth+=("$f"); fi
  done < <(pending_names)
  local _f
  for _f in ${own[@]+"${own[@]}"}; do echo "$_f"; done   # the + form keeps an empty array safe under set -u
  for _f in ${oth[@]+"${oth[@]}"}; do echo "$_f"; done
}

# Parse and validate a job file. Sets J_id J_kind J_brief J_base J_turns J_pkg J_other J_tags J_files J_re.
# Every field is checked here again: nothing from a file reaches a command unchecked.
parse_job() {  # $1 = path, $2 = file name
  local extra="" fid
  J_id=""; J_kind=""; J_brief=""; J_base=""; J_turns=""; J_pkg=""; J_other=""; J_tags=""; J_files=""; J_re=""; J_repo=""
  read -r J_id J_kind J_brief J_base J_turns J_pkg J_other J_tags J_files J_re J_repo extra < "$1" 2>/dev/null || [ -n "$J_re" ] || return 1
  [ -n "$extra" ] && return 1
  # No 11th field = the default repository; another key must be in repo_path's table and the job a logtriage.
  [ -z "$J_repo" ] && J_repo=$DEFAULT_REPO
  repo_path "$J_repo" > /dev/null || return 1
  if [ "$J_repo" != "$DEFAULT_REPO" ]; then
    [ "$J_kind" = logtriage ] || return 1
  fi
  local r_id='^[a-z0-9-]+$' r_hex='^[0-9a-f]{7,40}$' r_brief='^[A-Za-z0-9._-]+\.md$' r_turns='^[0-9]{1,4}$'
  local r_pkg="^($PKG_ROOTS)/[A-Za-z0-9._/-]+\$" r_tags='^[A-Za-z0-9_]+(,[A-Za-z0-9_]+)*$' r_files='^[A-Za-z0-9._/,-]+$'
  local r_re='^[A-Za-z0-9_^$|()./*+?-]+$'
  [[ $J_id =~ $r_id ]] || return 1
  fid=${2#*-*-*-}; fid=${fid%.job}
  [ "$fid" = "$J_id" ] || return 1
  case $J_kind in hunt|cover|testgap|fixtest|logtriage) ;; *) return 1 ;; esac
  [[ $J_brief =~ $r_brief ]] || return 1
  [[ $J_base =~ $r_hex ]] || return 1
  [[ $J_turns =~ $r_turns ]] || return 1
  if [ "$J_repo" = "$DEFAULT_REPO" ] || [ "$J_pkg" != - ]; then [[ $J_pkg =~ $r_pkg ]] || return 1; fi   # another repository may give "-"
  case $J_pkg in *..*) return 1 ;; esac
  [ "$J_other" = - ] || [[ $J_other =~ $r_hex ]] || return 1
  [ "$J_tags" = - ] || [[ $J_tags =~ $r_tags ]] || return 1
  [ "$J_files" = - ] || { [[ $J_files =~ $r_files ]] && case $J_files in *..*) false ;; esac; } || return 1
  [ "$J_re" = - ] || [[ $J_re =~ $r_re ]] || return 1
  return 0
}

# Hold a job. A job held from running/ takes its claim marker with it (and gets it back if the move fails: a job is
# never left in running/ unmarked). A job held from pending/ has no marker of its own: running/<name>.agent may
# belong to another runner that has just claimed a job of the same name, so it is never touched there.
hold_file() {  # $1 = path in pending/running, $2 = reason, $3 = id
  local base mk=""; base=$(basename "$1")
  case $1 in "$QROOT/running/"*) mk=$QROOT/running/$base.agent ;; esac
  [ -z "$mk" ] || rm -f "$mk"
  mkdir -p "$RUNS/$3"; echo "$2" > "$RUNS/$3/reason.txt"
  if ! mv "$1" "$QROOT/held/$base" 2>/dev/null; then
    [ -z "$mk" ] || echo "$AGENT" 2>/dev/null > "$mk"
    fq_log "could not move $base to held/ ($2); left where it was"
    return 1
  fi
  fq_log "held $3: $2"
  # A held fan-out target changes its group's report (a function the old tests do not load is simply not called).
  if [ "$(type -t fq_fanin_after)" = function ]; then fq_fanin_after "$3"; fi
  return 0
}

# Move a finished job from running/ to done/. The claim marker goes only after the move worked. When the move fails the
# marker stays (a job is never left in running/ unmarked), a line is logged and 1 is returned: the caller logs no success.
fq_to_done() {  # $1 file name, $2 id
  if mv "$QROOT/running/$1" "$QROOT/done/$1" 2>/dev/null && [ -f "$QROOT/done/$1" ] && [ ! -f "$QROOT/running/$1" ]; then
    rm -f "$QROOT/running/$1.agent"
    return 0
  fi
  fq_log "${2:-$1}: could not move $1 from running/ to done/; it stays in running/ with its claim marker"
  return 1
}

# Hold a job that is still in pending/: only if the file is still there (another runner may have claimed it
# meanwhile), and only while this runner holds the job's claim folder (the same helper as claim_job). $3 is the
# id, or empty for a malformed line (it has no run folder).
hold_pending() {  # $1 = file name, $2 = reason, $3 = id or empty
  local f=$1 p=$QROOT/pending/$1
  [ -f "$p" ] || return 1
  claim_take "$f" || return 1
  if [ -f "$p" ]; then
    if [ -n "$3" ]; then hold_file "$p" "$2" "$3"
    elif mv "$p" "$QROOT/held/$f" 2>/dev/null; then fq_log "held $f: $2"
    else fq_log "could not move $f to held/ ($2); left in pending"
    fi
  fi
  claim_drop "$f"
  return 0
}

cover_json_for() { echo "$RUNS/$1/cover.json"; }

PICK=""
pick_job() {
  local f p fid _a _pinned _pw
  PICK=""
  while IFS= read -r f; do
    # First, before every other check: a job pinned to another agent is not this agent's, even when its
    # line is malformed. The id comes from the file name, as parse_job reads it, not from the line.
    fid=${f#*-*-*-}; fid=${fid%.job}
    _pinned=0
    for _a in $AGENTS; do
      [ "$_a" = "$AGENT" ] && continue
      if is_pinned_to "$fid" "$_a"; then _pinned=1; break; fi
    done
    [ "$_pinned" = 1 ] && continue
    p=$QROOT/pending/$f; [ -f "$p" ] || continue   # another runner may have taken it since the listing
    if ! parse_job "$p" "$f"; then
      hold_pending "$f" "malformed job file" ""; continue
      # (held, or left in pending when another runner holds its claim folder)
    fi
    # A report-only continuation is not picked while its parent is still in running/: the parent must be done first
    # (skipped for this round). A queue folder that cannot be listed skips it too.
    if [ "$(type -t fq_is_continuation)" = function ] && fq_is_continuation "$J_id"; then
      _pw=$(fq_job_where "${J_id%-rpt}") || { log_once "report-only continuation $J_id waits: a queue folder cannot be listed"; continue; }
      [ "$_pw" = running ] && continue
    fi
    if [ "$GATE_NIGHT" = 0 ] && [ "$GATE_AWAY" = 0 ] && heavy_grading "$J_kind" "$J_pkg"; then
      log_once "deferred heavy-package job(s) while the user is present and it is not night (first: $J_id)"
      continue
    fi
    case $J_kind in cover|testgap)
      if [ ! -f "$(cover_json_for "$J_id")" ]; then hold_pending "$f" "no coverage sweep at $RUNS/$J_id/cover.json" "$J_id"; continue; fi ;;
    esac
    [ -f "$BDIR/$J_brief" ] || { hold_pending "$f" "brief $J_brief is gone" "$J_id"; continue; }
    # Claim it here: a job that cannot be claimed (another runner holds its claim folder) is skipped and the next one
    # tried; when none can be claimed pick_job fails and the main loop sleeps POLL like an empty queue.
    claim_job "$f" || { fq_log "could not claim $f; trying the next job"; continue; }
    PICK=$f; return 0
  done < <(lane_order)
  return 1
}

# ---------- grader bookkeeping (one at a time, beside the next model job) ----------
GPID=""; GID=""; GKIND=""; GRD=""; GFILE=""; GPKG=""; GBASE=""
finalize_grader() {
  [ -z "$GPID" ] && return 0
  wait "$GPID"
  [ -f "$GRD/$GID.gradelog" ] && cat "$GRD/$GID.gradelog" >> "$LOGFILE"
  local v; v=$(fq_verdict "$GKIND" "$GID" "$GRD")
  local name; name=$(basename "$GFILE")
  if [ "$v" = ACCEPT ]; then mv "$GFILE" "$QROOT/done/$name"; else mv "$GFILE" "$QROOT/held/$name"; fi
  rm -f "$QROOT/running/$name.agent"
  # An accepted cover/testgap test is copied out of its worktree by `combine`, so that worktree stays until then.
  # HELD = the remote host stayed busy, so nothing was graded: the finished work stays in its worktree too.
  if [ "$v" = HELD ]; then
    fq_log "$GID: not graded, the remote host was busy; its work is kept in $(fq_wt_path "$GID")"
  elif [ "$v" != ACCEPT ] || [ "$GKIND" = fixtest ]; then fq_cleanup_wt "$GID"; fi
  fq_log "result $GID $GKIND $GPKG $v"
  GPID=""
}
poll_grader() { [ -n "$GPID" ] && ! kill -0 "$GPID" 2>/dev/null && finalize_grader; return 0; }

# ---------- one job ----------
EMPTY=0; STOPNOW=0

# A game shows right before a grader or a hunt replay would start. The job is not finished: its worktree is not
# deleted and it does not go to done/. Its work is saved on drafts-cut/ first (the next start of the job removes the
# worktree), then the job goes back to pending. A work that cannot be saved holds the job, worktree kept.
# args: file name, id, what is deferred
defer_for_game() {
  local f=$1 id=$2 what=$3
  if ! fq_save_cutoff "$id"; then
    fq_log "game signal on: $id's $what deferred, but its work could not be saved; held, worktree kept"
    hold_file "$QROOT/running/$f" "game signal on and the work could not be saved${COMMIT_WHY:+ ($COMMIT_WHY)}" "$id"
    return 0
  fi
  fq_log "game signal on: $id's $what deferred; work saved, worktree kept, job back to pending"
  requeue_job "$f"
  return 0
}

run_one() {  # $1 = file name (already parsed: J_*)
  local f=$1 id=$J_id kind=$J_kind brief=$J_brief base=$J_base turns=$J_turns pkg=$J_pkg other=$J_other
  local tags=$J_tags files=$J_files re=$J_re repo=$J_repo
  # This job's repository; the helpers it calls see these (dynamic scope), the main loop keeps the default one.
  local REPO REPO_WIN; REPO=$(repo_path "$repo"); REPO_WIN=$(repo_win "$repo")
  local RD=$RUNS/$id L
  mkdir -p "$RD"; L=$RD/$id.log
  CUT_BRANCH=""; CUT_BASE=$base; COMMIT_WHY=""
  # A test that loads run_one alone has no fq_to_done: the plain move then.
  if [ "$(type -t fq_to_done)" != function ]; then
    fq_to_done() { mv "$QROOT/running/$1" "$QROOT/done/$1" && rm -f "$QROOT/running/$1.agent"; }
  fi
  # Is this job a report-only continuation? (only when its parent's report-cut.txt names it)
  local isrpt=0 progfail=0
  if [ "$(type -t fq_is_continuation)" = function ] && fq_is_continuation "$id"; then isrpt=1; fi
  # (pick_job claimed the job already: a job that cannot be claimed is never handed to run_one)
  # The report point of this job was taken in an earlier run (a crash left the parent in running/ after its continuation
  # was queued): it is handled. Not run again, not an empty result: moved to done/.
  if [ "$(type -t fq_cut_handled)" = function ] && fq_cut_handled "$id" "$base" "$f"; then
    fq_log "$id: its report point was taken before ($RD/report-cut.txt names $id-rpt, which is queued); not run again, moved to done"
    fq_cleanup_wt "$id"
    fq_to_done "$f" "$id"
    return
  fi
  fq_cleanup_wt "$id"
  local g0; g0=$(gatelines)
  local _agent_suf=""; [ "$AGENT" != main ] && _agent_suf=" agent $AGENT"
  fq_log "start $id ($pkg at $base$( [ "$repo" = "$DEFAULT_REPO" ] || echo ", repository $repo"))$_agent_suf"
  # The report point: the job runs with a reduced turn cap (fq_report_cap is in drafts-lib.sh; a test that loads run_one
  # alone does not have it, and the job then runs with all its turns).
  local runturns=$turns
  if [ "$(type -t fq_report_cap)" = function ]; then runturns=$(fq_report_cap "$id" "$turns" "${REPORT_POINT:-100}"); fi
  [ "$runturns" = "$turns" ] || fq_log "$id: report point ${REPORT_POINT:-100}%: runs with $runturns of its $turns turns"
  fq_run_job "$id" "$brief" "$base" "$runturns" "$kind" "$L"
  local rc=$?
  # Whatever the outcome, the progress file leaves the worktree first (it never reaches a commit, a patch or a gate). A
  # current file that could not be saved (progfail) keeps the worktree when a report would be built from it (see below).
  if [ "$(type -t fq_save_progress)" = function ]; then fq_save_progress "$id" "$RD" "$rc" || progfail=1; fi
  fq_log "end $id rc=$rc $(grep -a '^Outcome:' "$L" | tail -1)"
  if [ $rc -eq 8 ]; then
    # Low-memory / yield refusal from run-model-task.ps1: retry later, no attempt counted (EMPTY unchanged).
    # Partial work is saved BEFORE the cleanup below, which removes the worktree and its branch. A save that fails
    # while a worktree is there holds the job with the worktree kept: the cleanup never runs over unsaved work.
    # (No worktree at all means the run was refused before it started: nothing to save.)
    if ! fq_save_cutoff "$id"; then
      if [ -d "$(fq_wt_path "$id")" ]; then
        fq_log "low memory / yield (exit 8): $id's partial work could not be saved; held, worktree kept, not rerun"
        hold_file "$QROOT/running/$f" "low-memory exit and the partial work could not be saved${COMMIT_WHY:+ ($COMMIT_WHY)}" "$id"
        return
      fi
      fq_log "low memory / yield (exit 8): $id has no worktree; nothing was saved"
    fi
    fq_log "low memory / yield (exit 8): $id goes back to pending unchanged, retry later, no attempt counted; next try in ${RETRY}s (a game signal must stay quiet for 10 minutes)"
    fq_cleanup_wt "$id"; requeue_job "$f"
    fq_sleep "$RETRY"; return
  fi
  if [ $rc -eq 6 ] || [ $rc -eq 7 ]; then
    fq_log "exit $rc (6 = not enough free graphics memory, 7 = another local job running): $id back to pending, retry in ${RETRY}s"
    fq_cleanup_wt "$id"; requeue_job "$f"
    fq_sleep "$RETRY"; return
  fi
  # A cut-off non-draft job (hunt or test-writing) saves its partial work on drafts-cut/ before anything else,
  # so a rerun never throws it away. A failed save holds the job, it is not rerun.
  if [ $rc -eq 3 ]; then
    case $kind in hunt|cover|testgap|fixtest)
      fq_save_cutoff "$id" || { fq_log "cut-off: $id's partial work could not be saved; held, not rerun"; hold_file "$QROOT/running/$f" "cut-off work could not be saved${COMMIT_WHY:+ ($COMMIT_WHY)}" "$id"; return; } ;;
    esac
  fi
  # A turn-limit run is graded like a finished one when it left changes.
  if [ $rc -eq 3 ] && [ "$kind" != hunt ] && [ "$kind" != logtriage ] && fq_has_changes "$id" "$L"; then
    fq_log "$id hit the turn limit with changes; graded anyway"
    rc=0
  fi
  local got; got=$(fq_got "$kind" "$rc" "$L")
  if [ -z "$got" ]; then
    # The progress file of this run could not be saved: a report built now would use stale or no progress text, and the
    # cleanup below would delete the only current copy. Held, worktree kept (not counted as an empty result). A
    # continuation does not use its own progress file (its parent's is used), so it is not held for this.
    if [ $progfail = 1 ] && [ $isrpt = 0 ]; then
      fq_log "$id: its progress file could not be saved; held with the worktree kept, no report built from stale text"
      hold_file "$QROOT/running/$f" "the progress file could not be saved; worktree kept" "$id"
      return
    fi
    # A job cut at its report-point cap with no report gets ONE report-only continuation (not an empty result: the
    # stop-after-3 counter is not touched). A refusal falls through to the empty-result handling below.
    if [ "$(type -t fq_report_cut)" = function ] && [ "${REPORT_POINT:-100}" -lt 100 ] && fq_report_applies "$id" && fq_cut_at_cap "$rc" "$L"; then
      if fq_report_cut "$f" "$id" "$brief" "$base" "$pkg" "$repo"; then return; fi
    fi
    # A report-only continuation that came back empty gets a mechanical report from its parent's progress blocks (no
    # model call); with no STEP block at all it is held as empty, as any job is.
    if [ $isrpt = 1 ]; then
      if [ "$(type -t fq_report_mechanical_job)" = function ] && fq_report_mechanical_job "$f" "$id" "$pkg" "$kind"; then
        EMPTY=$((EMPTY + 1))
        fq_log "$id came back empty (rc=$rc; $EMPTY in a row); its mechanical report was written from the progress blocks"
        if [ $EMPTY -ge 3 ]; then fq_log "stop: three empty results in a row; last was $id"; STOPNOW=1; fi
        return
      fi
    fi
    EMPTY=$((EMPTY + 1))
    fq_log "$id came back empty (rc=$rc; $EMPTY in a row)"
    fq_cleanup_wt "$id"
    hold_file "$QROOT/running/$f" "empty result (rc=$rc)" "$id"
    if [ $EMPTY -ge 3 ]; then
      fq_log "stop: three empty results in a row; last was $id"
      STOPNOW=1
    fi
    return
  fi
  EMPTY=0
  # A draft (dr-*, a logtriage job that writes code) that left changes gets the same checks as the test-writing
  # kinds; one that changed nothing has nothing to judge (and may rightly have run no go command).
  local gated=0 rptjob=0 cont=""
  if [ $isrpt = 1 ]; then rptjob=1; cont=" (report-only continuation of ${id%-rpt})"; fi
  if [ $rptjob = 1 ]; then
    # A report-only continuation answers in text: no test file, no go command through the gate is asked of it. It must
    # not change files at all: one that did is held with its worktree kept.
    if fq_has_changes "$id" "$L"; then
      fq_log "held: $id (report-only) changed files; worktree kept"
      hold_file "$QROOT/running/$f" "report-only job changed files; worktree kept" "$id"
      return
    fi
  elif [ "$kind" != logtriage ]; then gated=1
  else case $id in dr-*) fq_has_changes "$id" "$L" && gated=1 ;; esac
  fi
  if [ $gated = 1 ]; then
    if [ "$(gatelines)" -le "$g0" ]; then
      fq_cleanup_wt "$id"
      hold_file "$QROOT/running/$f" "no command went through the safety gate" "$id"
      # A test-writing job must run go, so no gate line means the shims may not be in use: stop the queue. A draft
      # may write code and run out of turns before running go; holding that one job is enough.
      if [ "$kind" = logtriage ]; then
        fq_log "held: $id (a draft) changed files but ran no command through the safety gate"
      else
        fq_log "stop: $id ran no command through the safety gate; the gate may not be in use"
        STOPNOW=1
      fi
      return
    fi
    if ! fq_file_gate "$id" "$RD/$id.gate"; then
      fq_log "gate refused $id's files, nothing of it run: $(head -c 300 "$RD/$id.gate")"
      fq_cleanup_wt "$id"
      hold_file "$QROOT/running/$f" "safety gate refused the files" "$id"
      return
    fi
  fi
  # Read-only review (CG-9): a non-draft logtriage job is collected only when fq_review_ok says so, always: a run
  # that changed files is held with fq_review_ok's reason ("changes in the worktree"), not skipped past it.
  if [ "$kind" = logtriage ]; then
    case $id in dr-*) ;; *)
      local reason
      if ! reason=$(fq_review_ok "$id" "$rc" "$L" "$L"); then
        fq_cleanup_wt "$id"
        hold_file "$QROOT/running/$f" "read-only review held: $reason" "$id"
        return
      fi
      ;;
    esac
  fi
  case $kind in
    hunt)
      if [ $rptjob = 1 ]; then
        # no replay: the answer is text
        { echo "== verdict"; echo "$got"; echo "== report-only continuation of ${id%-rpt}: no replay"; } > "$RD/$id.checks"
      else
        # The game signal is read again right before the replay: a game may have started during the run.
        gate_check
        if [ "${GATE_GAME:-0}" = 1 ]; then defer_for_game "$f" "$id" "hunt replay"; return; fi
        fq_hunt_checks "$id" "$base" "$pkg" "$other" "$tags" "$RD" "$got"
      fi
      fq_cleanup_wt "$id"
      fq_to_done "$f" "$id" || return   # a failed move is logged and the marker kept: no success line
      fq_log "result $id hunt $pkg collected: $(grep -a -E '^(ok|FAIL|--- FAIL)' "$RD/$id.checks" | head -4 | tr '\n' ' ') $got$cont"
      ;;
    logtriage)
      if ! cp "$L" "$RD/report.md" 2>/dev/null || [ ! -s "$RD/report.md" ]; then
        fq_log "$id: could not copy the log to $RD/report.md; held"
        hold_file "$QROOT/running/$f" "the report could not be written" "$id"
        return
      fi
      fq_to_done "$f" "$id" || return
      fq_log "result $id logtriage report at $RD/report.md$cont"
      fq_continue "$id" "$brief" "$turns" "$pkg" "$RD/report.md" "$repo"
      ;;
    cover|testgap|fixtest)
      finalize_grader        # at most one grader at a time
      gate_check
      if [ "${GATE_GAME:-0}" = 1 ]; then defer_for_game "$f" "$id" "grading"; return; fi
      local W; W=$(fq_wt_path "$id")
      ( fq_grade_wait "$kind" "$id" "$pkg" "$files" "$re" "$(cover_json_for "$id")" "$W" "$RD" ) > "$RD/$id.gradelog" 2>&1 &
      GPID=$!; GID=$id; GKIND=$kind; GRD=$RD; GFILE=$QROOT/running/$f; GPKG=$pkg; GBASE=$base
      fq_lowprio "$GPID"
      ;;
  esac
}

# ---------- commit a finished draft (CG-12) ----------
# Stage FIRST (coverage outputs and the progress file are left out by pathspec excludes at add time, never staged and
# unstaged again), then gate the worktree, then refuse unless the files on disk still equal the staged ones: no
# unstaged change and no untracked file. A refusal unstages everything.
# Returns 0 = committed, 1 = refused or failed, 2 = the safety gate refused a file, 3 = nothing to commit (a clean
# tree, or only files that are left out).
fq_commit_draft() {  # $1 id, $2 message
  local id=$1 msg=${2:-"Draft $1 (ran out of turns; a continuation follows; never merged as is)"}
  local W; W=$(fq_wt_path "$id")
  COMMIT_WHY=""   # why a commit was refused, when the reason is one a person should read (the hold reasons add it)
  [ -d "$W" ] || return 1
  fq_wt_git_ok "$W" || { fq_log "$id: its worktree's .git does not point into the repository; not committed"; return 1; }
  local Wg; Wg=$(fq_git -C "$W" rev-parse --show-toplevel 2>/dev/null); [ -n "$Wg" ] && W=$Wg
  # A worktree whose HEAD already holds fq-progress.md while the job's base does not (CUT_BASE, set by run_one): the file
  # is in a commit of the kept branch already, which this runner never allows. Refused, so the job is held.
  if [ -n "${CUT_BASE:-}" ] && fq_git -C "$W" cat-file -e HEAD:fq-progress.md > /dev/null 2>&1 \
     && ! fq_git -C "$W" cat-file -e "$CUT_BASE:fq-progress.md" > /dev/null 2>&1; then
    COMMIT_WHY="fq-progress.md is already in the worktree's commits and not in the base"
    fq_log "$id: $COMMIT_WHY; not committed"; return 1
  fi
  # The model runner stages every file after a run, the progress file included, and the excludes below only keep it out
  # of what is added: take it out of the index first, so it never reaches the commit. A reset that fails, or a progress
  # file that is still staged afterwards, refuses the commit.
  if ! fq_git -C "$W" reset -q HEAD -- fq-progress.md > /dev/null 2>&1; then
    COMMIT_WHY="fq-progress.md could not be taken out of the index"
    fq_log "$id: $COMMIT_WHY; not committed"; return 1
  fi
  local -a EXC=(':(exclude)*.out' ':(exclude)*.cov' ':(exclude)*.cover' ':(exclude)*.coverprofile' ':(exclude)fq-progress.md')
  if ! fq_git -C "$W" add -A -- . ${EXC[@]+"${EXC[@]}"} > /dev/null 2>&1; then
    fq_git -C "$W" reset -q HEAD -- . > /dev/null 2>&1 || true
    fq_log "$id: git add failed; not committed"; return 1
  fi
  local _pg
  if ! _pg=$(fq_git -C "$W" diff --cached --name-only -- fq-progress.md 2>/dev/null) || [ -n "$_pg" ]; then
    fq_git -C "$W" reset -q HEAD -- . > /dev/null 2>&1 || true
    COMMIT_WHY="fq-progress.md is still in the index"
    fq_log "$id: $COMMIT_WHY; not committed"; return 1
  fi
  local drc
  fq_git -C "$W" diff --cached --quiet; drc=$?
  if [ $drc -eq 0 ]; then fq_log "$id: nothing to commit (no changes, or only files that are left out)"; return 3; fi
  [ $drc -eq 1 ] || { fq_git -C "$W" reset -q HEAD -- . > /dev/null 2>&1 || true; fq_log "$id: git diff failed; not committed"; return 1; }
  # No symlinks or gitlinks, and no .gitmodules or .gitattributes, among the staged entries (git diff --cached --raw -z:
  # ":<old mode> <new mode> <old sha> <new sha> <status>", then the path, or two paths for a rename or copy).
  local bad=0 entry _mode _status _p _p2
  while IFS= read -r -d '' entry; do
    _mode=$(printf '%s' "$entry" | cut -d' ' -f2)
    _status=$(printf '%s' "$entry" | cut -d' ' -f5 | cut -c1)
    if [ "$_mode" = 120000 ] || [ "$_mode" = 160000 ]; then bad=1; fi
    if [ "$_status" = R ] || [ "$_status" = C ]; then
      IFS= read -r -d '' _p || { bad=1; break; }
      case $_p in .gitmodules|.gitattributes|*/.gitmodules|*/.gitattributes) bad=1 ;; esac
      IFS= read -r -d '' _p2 || { bad=1; break; }
      case $_p2 in .gitmodules|.gitattributes|*/.gitmodules|*/.gitattributes) bad=1 ;; esac
    else
      IFS= read -r -d '' _p || { bad=1; break; }
      case $_p in .gitmodules|.gitattributes|*/.gitmodules|*/.gitattributes) bad=1 ;; esac
    fi
  done < <(fq_git -C "$W" diff --cached --raw -z)
  if [ "$bad" != 0 ]; then
    fq_git -C "$W" reset -q HEAD -- . > /dev/null 2>&1 || true
    fq_log "$id: staged a symlink or gitlink, or .gitmodules or .gitattributes; not committed"; return 1
  fi
  if ! "$PY" -I "$T/drafts_gate.py" check "$W" > /dev/null 2>&1; then
    fq_git -C "$W" reset -q HEAD -- . > /dev/null 2>&1 || true
    fq_log "$id: the safety gate refuses a file it changed; not committed"; return 2
  fi
  # Test seam: runs after the gate and before the final check. Honoured in dry/test mode only, never otherwise.
  if [ "${DRY:-0}" = 1 ] && [ -n "${FQ_COMMIT_HOOK:-}" ]; then eval "$FQ_COMMIT_HOOK"; fi
  # The commit is what the gate judged: the files on disk equal the staged ones.
  local others
  if ! fq_git -C "$W" diff --quiet -- . ${EXC[@]+"${EXC[@]}"} || ! others=$(fq_git -C "$W" ls-files --others --exclude-standard -z -- . ${EXC[@]+"${EXC[@]}"} 2>/dev/null) || [ -n "$others" ]; then
    fq_git -C "$W" reset -q HEAD -- . > /dev/null 2>&1 || true
    fq_log "$id: staged file set changed after the gate judged it; not committed"; return 1
  fi
  if ! fq_git -C "$W" commit -q --no-verify -m "$msg" > /dev/null 2>&1; then
    fq_git -C "$W" reset -q HEAD -- . > /dev/null 2>&1 || true
    fq_log "$id: git commit failed; not committed"; return 1
  fi
  return 0
}
# Save a cut-off non-draft job's partial work on drafts-cut/<id>-<stamp> before it reruns (CG-7). 0 = saved, or nothing
# to save; 1 = not saved. The worktree and its .git are checked before any git runs in it. The stamp has seconds; a
# branch name that exists gets a -2, -3 ... suffix and is never overwritten.
fq_save_cutoff() {  # $1 id, $2 stamp (date +%Y%m%d-%H%M%S in real runs)
  local id=$1 stamp=${2:-$(date +%Y%m%d-%H%M%S)} sha sha_full W _st _rc _crc
  CUT_BRANCH=""   # set below when a branch is made (the report point names it)
  COMMIT_WHY=""
  W=$(fq_wt_path "$id")
  [ -d "$W" ] || { fq_log "cut-off: $id's worktree is missing; not saved"; return 1; }
  fq_wt_git_ok "$W" || { fq_log "cut-off: $id's worktree's .git does not point into the repository; not saved"; return 1; }
  _st=$(fq_git -C "$W" status --porcelain --untracked-files=all -z 2>/dev/null); _rc=$?
  [ "$_rc" -eq 0 ] || { fq_log "cut-off: $id's git status failed; not saved"; return 1; }
  [ -n "$_st" ] || { fq_log "cut-off: $id left no changes; nothing to save"; return 0; }
  fq_commit_draft "$id" "Cut-off $id: partial work saved before rerun"; _crc=$?
  if [ $_crc -eq 3 ]; then
    fq_log "cut-off: $id left only coverage outputs or the progress file, which are never saved; nothing to save"
    return 0
  fi
  [ $_crc -eq 0 ] || { fq_log "cut-off: $id's work was not committed; not saved"; return 1; }
  sha_full=$(fq_git -C "$W" rev-parse HEAD 2>/dev/null) || return 1
  [ -n "$sha_full" ] || return 1
  sha=$(fq_git -C "$W" rev-parse --short HEAD 2>/dev/null) || return 1
  local cutbranch="drafts-cut/$id-$stamp" n=2
  while fq_git -C "$REPO" show-ref --verify --quiet "refs/heads/$cutbranch" > /dev/null 2>&1; do
    cutbranch="drafts-cut/$id-$stamp-$n"; n=$((n + 1))
  done
  if ! fq_git -C "$REPO" branch "$cutbranch" "$sha_full" > /dev/null 2>&1; then
    fq_log "cut-off: $id's branch write failed for commit $sha_full; worker branch kept, not saved"
    return 1
  fi
  # Put the work back as uncommitted changes, so the grading and replay that follow still see what the run changed;
  # the saved commit stays on its branch.
  if ! fq_git -C "$W" reset -q HEAD~1 > /dev/null 2>&1; then
    fq_log "cut-off: $id's work is saved on $cutbranch (commit $sha) but could not be put back as changes; not saved"
    return 1
  fi
  CUT_BRANCH=$cutbranch
  fq_log "cut-off: $id's partial work saved on $cutbranch (commit $sha)"
  return 0
}
# ---------- continuation drafts ----------
# A draft (dr-*) that used all its turns, wrote its report through the 20-turn wrap-up (the
# -capped.json run-model-task.ps1 leaves) and left changes gets a continuation: its work is committed on its
# worker branch (local branch drafts/draft-<id> marks it; never master, never pushed), and <root>-k<n> is queued
# at that commit, prio 1, with the same turns and a brief made of the continuation note, the first brief and
# this run's report. At most CONT_MAX links per draft; a chain that runs out again is left for Claude.
fq_continue() {  # $1 id, $2 brief, $3 turns, $4 pkg, $5 report, $6 repo key (default: the default repository)
  local id=$1 brief=$2 turns=$3 pkg=$4 report=$5 repo=${6:-$DEFAULT_REPO} root n=0 nid nb W sha rootbrief rj crc=0 re='^(.+)-k([0-9]+)$'
  local D8='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]' D6='[0-9][0-9][0-9][0-9][0-9][0-9]'
  local G
  case $id in dr-*) ;; *) return 0 ;; esac
  # The stamp digits keep dr-a from matching dr-a-k1's file.
  ls "$ST"/run-cc-fq-"$id"-$D8-$D6-capped.json > /dev/null 2>&1 || return 0
  root=$id
  if [[ $id =~ $re ]]; then root=${BASH_REMATCH[1]}; n=$((10#${BASH_REMATCH[2]})); fi
  if [ $n -ge $CONT_MAX ]; then
    # (the job is already in done/ when this runs)
    fq_log "continuation: $id ran out of turns again; chain limit ($CONT_MAX links) reached, done: not continued; Claude grades it as it is"
    return 0
  fi
  W=$(fq_wt_path "$id")
  [ -d "$W" ] || { fq_log "continuation: $id's worktree is gone; not continued"; return 0; }
  rootbrief=$brief
  if [ "$root" != "$id" ]; then
    rj=$(ls "$QROOT"/done/[0-9]-[0-9]-$D8$D6-"$root".job 2>/dev/null | head -1)
    rootbrief=""; [ -n "$rj" ] && rootbrief=$(cut -d' ' -f3 "$rj")
  fi
  [ -n "$rootbrief" ] && [ -f "$BDIR/$rootbrief" ] || { fq_log "continuation: $id's first brief ($rootbrief) is gone; not continued"; return 0; }
  # (an unreadable or empty first brief, or report, would make a continuation without its task: not continued)
  { [ -r "$BDIR/$rootbrief" ] && [ -s "$BDIR/$rootbrief" ] && [ -r "$report" ] && [ -s "$report" ]; } \
    || { fq_log "continuation: $id's first brief ($rootbrief) or its report is unreadable or empty; not continued"; return 0; }
  # Before any git runs in the model's worktree, its .git must be a plain file that points at this worktree's own
  # folder in the repository; the runner's git there runs with no hooks and no fsmonitor. The same check as every
  # other runner git (fq_wt_git_ok, drafts-lib.sh).
  fq_wt_git_ok "$W" || { fq_log "continuation: $id: its worktree's .git does not point into the repository; not continued, nothing committed"; return 0; }
  G=(fq_git -C "$W")
  [ -n "$("${G[@]}" status --porcelain --untracked-files=all -z 2>/dev/null)" ] || { fq_log "continuation: $id left no changes; not continued"; return 0; }
  # The gate judges the changes before the commit (fq_commit_draft), and the commit is refused unless the files on
  # disk still equal the staged ones. The next link starts from this commit, so the gate would never see the work
  # again after it: a refusal ends the chain (the reason is not logged: it may quote a refused literal).
  fq_commit_draft "$id" "Draft $id (ran out of turns; a continuation follows; never merged as is)" || {
    crc=$?
    case $crc in
      2) ;;
      3) fq_log "continuation: $id left no changes to commit (only files that are left out); not continued" ;;
      *) fq_log "continuation: $id: could not commit its work; not continued" ;;
    esac
    return 0; }
  sha=$("${G[@]}" rev-parse --short HEAD 2>/dev/null)
  [ -n "$sha" ] || { fq_log "continuation: $id: no commit; not continued"; return 0; }
  if ! fq_git -C "$REPO" branch -f "drafts/draft-$id" "$sha" > /dev/null 2>&1; then
    fq_log "continuation: $id: could not write branch drafts/draft-$id ($sha); chain stopped"; return 0
  fi
  nid=$root-k$((n + 1)); nb=draft-$nid.md
  {
    echo "CONTINUATION job (the runner queues continuation drafts). Your earlier run of this same brief ($id) used all its turns. Its work, and the work of the runs before it, is already in this worktree (base $sha, local branch drafts/draft-$id), and its final report is at the end of this brief. Do NOT redo or rewrite work that is finished. First read the files that report lists as changed. Then do only what it lists as not done or left undone, plus any brief item it does not mention. Keep every TODO marker as it is, unless the brief settles it. Search with the Grep tool and list folders with the Glob tool. Your final message follows the brief's format, and also says which of the earlier report's undone items you finished."
    echo; echo "---- THE BRIEF ----"; echo; cat "$BDIR/$rootbrief" \
      && echo && echo "---- YOUR EARLIER RUN'S FINAL REPORT ($id) ----" && echo && cat "$report"
  } > "$BDIR/.$nb.tmp" && mv -f "$BDIR/.$nb.tmp" "$BDIR/$nb" || {
    rm -f "$BDIR/.$nb.tmp" 2>/dev/null
    fq_log "continuation: $id: could not write the continuation brief; not continued"; return 0
  }
  if "$PY" -I "$T/drafts_enqueue.py" --prio 1 --open --kind logtriage --id "$nid" --brief "$nb" --base "$sha" \
       --turns "$turns" --pkg "$pkg" --repo "$repo" >> "$LOGFILE" 2>&1; then
    fq_log "continuation: $id ran out of turns; queued $nid (base $sha, branch drafts/draft-$id, prio 1, $turns turns)"
  else
    fq_log "continuation: $id: queuing $nid failed; chain stopped"
  fi
}

# ---------- report point ----------
# A job that ends at its (reduced) turn cap with no usable report gets ONE report-only continuation <id>-rpt: same base,
# package and repository key, REPORT_TURNS turns, kind hunt (logtriage in another repository, the only kind allowed
# there), first in line. Its brief carries the first run's progress blocks (untrusted text, kept as data). Order, so that
# a crash between two steps loses no work and queues nothing twice:
#   (a) the partial work is committed and kept on drafts-cut/<id>-<stamp> (fq_save_cutoff); a failed commit holds the
#       job with its worktree kept and queues nothing;
#   (b) the brief is written through .tmp and mv;
#   (c) report-cut.txt in the run folder says what is intended (state: intended): the continuation, the kept branch, the
#       base, the parent's job file name. It comes BEFORE the enqueue, so the continuation is never queued without it (a
#       job named <id>-rpt is a continuation only when the parent's report-cut.txt names it);
#   (d) the continuation is queued by the enqueuer (--continuation);
#   (e) the worktree is cleaned up;  (f) the parent job moves to done (checked; a failed move keeps the claim marker).
# A crash after (d) leaves the parent in running/; the restart finds report-cut.txt naming <id>-rpt for the same base and
# job file, with <id>-rpt queued: the parent is handled, moved to done, never run again (run_one, and here).
# Returns 0 = handled (queued, already handled, or held with the worktree kept); 1 = refused or failed before anything was
# queued: the caller goes on as for an empty result. args: file name, id, brief, base, pkg, repository key
fq_report_cut() {
  local f=$1 id=$2 brief=$3 base=$4 pkg=$5 repo=$6
  local rid=$id-rpt RD=$RUNS/$id W rkind=hunt cutb where re_id='^[a-z0-9-]+$' rbrief tmp note
  W=$(fq_wt_path "$id")
  if [ ${#rid} -gt 60 ] || ! [[ $rid =~ $re_id ]]; then
    fq_log "$id: no report-only continuation: $rid is not a plain id of at most 60 characters"; return 1
  fi
  if ! where=$(fq_job_where "$rid"); then
    fq_log "$id: a queue folder cannot be listed, so it is not known whether $rid exists; nothing queued, held, worktree kept"
    hold_file "$QROOT/running/$f" "a queue folder could not be listed; no report-only continuation queued" "$id"
    return 0
  fi
  if [ -n "$where" ]; then
    if fq_cut_handled "$id" "$base" "$f"; then
      # The continuation was queued by an earlier run of this job (report-cut.txt says so): this job is handled.
      fq_log "$id: its report-only continuation $rid is already in $where/ and report-cut.txt names it; the job is done (worktree kept)"
      fq_to_done "$f" "$id"
      return 0
    fi
    fq_log "$id: no report-only continuation: $rid is already in $where/"; return 1
  fi
  case $brief in */*|*..*) brief="" ;; esac
  if [ -z "$brief" ] || [ ! -f "$BDIR/$brief" ]; then fq_log "$id: no report-only continuation: the original brief is gone"; return 1; fi
  # (a) A hunt-like kind cut by the turn cap was saved already by run_one (CUT_BRANCH); do not save it twice.
  if [ -d "$W" ] && [ -z "${CUT_BRANCH:-}" ]; then
    if ! fq_save_cutoff "$id"; then
      fq_log "$id: cut at its turn limit and its partial work could not be saved; held, worktree kept, no report-only job queued"
      hold_file "$QROOT/running/$f" "cut at the turn limit and the partial work could not be saved${COMMIT_WHY:+ ($COMMIT_WHY)}" "$id"
      return 0
    fi
  fi
  cutb=${CUT_BRANCH:-}
  # (b)
  rbrief=$rid.md; tmp=$BDIR/.$rbrief.tmp
  if ! fq_report_brief "$BDIR/$brief" "$id" "$RD/progress.md" "$tmp" || ! mv -f "$tmp" "$BDIR/$rbrief" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null
    fq_log "$id: could not write the report-only brief; not continued"; return 1
  fi
  # (c) the note first: the continuation is a continuation only because this file names it
  mkdir -p "$RD" 2>/dev/null
  note=$RD/report-cut.txt
  # (written, then moved, in two plain steps: bash 3.2 does not negate the status of a group whose redirection failed)
  local wrote=0
  if [ ! -d "$note" ] && { printf 'continuation: %s\n' "$rid"; printf 'branch: %s\n' "${cutb:-none}"; printf 'base: %s\n' "$base"
         printf 'job: %s\n' "$f"; printf 'state: intended\n'; } > "$note.tmp" 2>/dev/null; then
    if mv -f "$note.tmp" "$note" 2>/dev/null && [ -f "$note" ]; then wrote=1; fi
  fi
  if [ $wrote = 0 ]; then
    rm -f "$note.tmp" "$BDIR/$rbrief" 2>/dev/null
    fq_log "$id: could not write report-cut.txt; no report-only continuation queued"; return 1
  fi
  # (d)
  [ "$repo" = "$DEFAULT_REPO" ] || rkind=logtriage
  if ! "$PY" -I "$T/drafts_enqueue.py" --prio 1 --open --kind "$rkind" --id "$rid" --brief "$rbrief" --base "$base" \
       --turns "$REPORT_TURNS" --pkg "$pkg" --repo "$repo" --continuation >> "$LOGFILE" 2>&1; then
    # The brief and the note go only when no job of that id exists (the enqueuer may have written the job and then failed).
    if ! where=$(fq_job_where "$rid"); then
      fq_log "$id: queuing $rid failed and a queue folder cannot be listed; brief and report-cut.txt kept; held, worktree kept"
      hold_file "$QROOT/running/$f" "queuing the report-only continuation failed and the queue could not be listed" "$id"
      return 0
    fi
    if [ -z "$where" ]; then
      rm -f "$BDIR/$rbrief" "$note" 2>/dev/null
      fq_log "$id: queuing $rid failed; not continued"; return 1
    fi
    fq_log "$id: the enqueuer reported a failure but $rid is in $where/; treated as queued (brief and report-cut.txt kept)"
  fi
  # (e) (f)
  fq_cleanup_wt "$id"
  fq_to_done "$f" "$id" || return 0   # the continuation is queued; the parent stays in running/ with its marker (logged)
  fq_log "$id: cut at its turn limit with no report; queued $rid (report only, $REPORT_TURNS turns, first in line); partial work: ${cutb:-none}"
  return 0
}

# A report-only continuation (<id>-rpt) that came back empty: a mechanical report from its parent's progress blocks, no
# model call (fq_mechanical_report, drafts-lib.sh). The job is collected into done/ with the report in its run folder
# (report.md). Returns 1 when the parent left no STEP block at all: nothing is written and the caller holds the job as
# empty, as for any job. args: file name, id, pkg, kind
fq_report_mechanical_job() {
  local f=$1 id=$2 pkg=$3 kind=$4 parent=${2%-rpt} RD=$RUNS/$2 PD=$RUNS/${2%-rpt}
  local branch="" statf="" b verdict re_cut='^drafts-cut/[a-z0-9-]+-[0-9]{8}-[0-9]{6}(-[0-9]+)?$'
  if [ -f "$PD/report-cut.txt" ] && [ ! -L "$PD/report-cut.txt" ]; then
    b=$(sed -n 's/^branch: //p' "$PD/report-cut.txt" | head -n 1 | tr -d '\r')
    # the branch must be one this parent's cut made (drafts-cut/<parent>-<stamp>), not another job's
    if [[ $b =~ $re_cut ]]; then case $b in "drafts-cut/$parent-"*) branch=$b ;; esac; fi
  fi
  mkdir -p "$RD"
  if [ -n "$branch" ]; then
    statf=$RD/.diffstat.tmp
    fq_git -C "$REPO" show --stat --format= --no-ext-diff "$branch" 2>/dev/null | head -n 60 > "$statf"
  fi
  if ! fq_mechanical_report "$parent" "$PD/progress.md" "$branch" "$statf" "$RD/report.md.tmp"; then
    rm -f "$RD/report.md.tmp" ${statf:+"$statf"}
    return 1
  fi
  [ -z "$statf" ] || rm -f "$statf"
  if ! mv -f "$RD/report.md.tmp" "$RD/report.md" 2>/dev/null; then
    rm -f "$RD/report.md.tmp"; fq_log "$id: could not write the mechanical report; held as empty"; return 1
  fi
  verdict=$(head -n 1 "$RD/report.md")
  { echo "== verdict"; echo "$verdict"; echo "== mechanical report from the progress blocks of $parent (no replay)"; } > "$RD/$id.checks"
  fq_cleanup_wt "$id"
  # a failed move is logged by fq_to_done, the marker stays; no success line, and the caller holds the job as empty
  fq_to_done "$f" "$id" || return 1
  fq_log "result $id $kind $pkg collected (mechanical report, PARTIAL; report-only continuation of $parent): $verdict"
  return 0
}

# ---------- fan-in ----------
# After a fan-out target (<group>-tNN, or its report-only continuation <group>-tNN-rpt) that has a group file has finished
# or been held, the group's report is rebuilt (drafts_fanin.py; safe to run at any time). A failure is logged and never
# touches the job. $2 = done: act only when the job is in done/ (the main loop asks that way; hold_file does not).
fq_fanin_after() {  # $1 id, $2 (optional) required folder
  local id=${1%-rpt} gid re='^(.+)-t[0-9]{2}$'
  [[ $id =~ $re ]] || return 0
  gid=${BASH_REMATCH[1]}
  [ -f "$HOME_DIR/groups/$gid.json" ] || return 0
  if [ -n "${2:-}" ] && [ "$(fq_job_where "$1")" != "$2" ]; then return 0; fi
  "$PY" -I "$T/drafts_fanin.py" --home "$HOME_DIR" --queue "$QROOT" --runs "$RUNS" --group "$gid" >> "$LOGFILE" 2>&1
  case $? in 0|3) ;; *) fq_log "fan-in for group $gid failed; the job is not affected" ;; esac
  return 0
}

# ---------- top-up (filler) ----------
LAST_TOPUP_FILE=$QROOT/topup.last
# A sweep that enqueued nothing writes "<base> <epoch>" here; no new sweep runs while the base branch is
# unchanged, for up to ZERO_RETRY seconds.
ZERO_TOPUP_FILE=$QROOT/topup.zero
ZERO_RETRY=21600
TOPUP_PID=""; ZERO_LOGGED=""
topup_master() { echo "${DRAFTS_TOPUP_BASE:-$(fq_git -C "$REPO" rev-parse --short "${DRAFTS_BASE_BRANCH:-master}" 2>/dev/null)}"; }
topup_due() {
  local last=0 now zbase="" zat=0 master; now=$(now_epoch)
  [ -f "$LAST_TOPUP_FILE" ] && last=$(cat "$LAST_TOPUP_FILE" 2>/dev/null); case $last in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -lt $TOPUP_EVERY ] && return 1
  if [ -f "$ZERO_TOPUP_FILE" ]; then
    read -r zbase zat < "$ZERO_TOPUP_FILE" 2>/dev/null; case $zat in ''|*[!0-9]*) zat=0 ;; esac
    master=$(topup_master)
    if [ -n "$zbase" ] && [ "$zbase" = "$master" ] && [ $((now - zat)) -lt $ZERO_RETRY ]; then
      [ "$ZERO_LOGGED" = "$zbase" ] || { fq_log "top-up: skipped; the last sweep at master $zbase found no work (next sweep when master moves, or after 6 h)"; ZERO_LOGGED=$zbase; }
      return 1
    fi
  fi
  return 0
}
# The sweep runs in the background while the model works; at most one at a time. The runner waits for it before it
# exits.
topup_start() {
  [ "${GATE_GAME:-0}" = 1 ] && { fq_log "top-up: game signal on; waiting"; return 0; }
  if [ -n "$TOPUP_PID" ]; then
    kill -0 "$TOPUP_PID" 2>/dev/null && return 0
    wait "$TOPUP_PID" 2>/dev/null; TOPUP_PID=""
  fi
  topup_due || return 0
  topup &
  TOPUP_PID=$!
}
topup() {
  local now; now=$(now_epoch)
  [ "${GATE_GAME:-0}" = 1 ] && { fq_log "top-up: game signal on; waiting"; return 1; }
  topup_due || return 1
  echo "$now" > "$LAST_TOPUP_FILE"          # recorded first: a failed sweep is not retried for 6 hours
  local tag base TD light=1 maxgen=12 lines n=0 heavyskip=0
  tag="q$(date +%m%d%H)"
  [ -n "${DRAFTS_TOPUP:-}" ] || { fq_log "top-up: DRAFTS_TOPUP is not set; no sweep to run"; return 1; }
  [ "$GATE_NIGHT" = 1 ] || [ "$GATE_AWAY" = 1 ] && { light=0; maxgen=12; }
  TD=$RUNS/topup-$tag; mkdir -p "$TD"
  fq_log "top-up: fewer than $TOPUP_LOW jobs pending and the gate is open; sweep and briefs for tag $tag (light packages only: $light)"
  # The hook prints one job per line: "<id> <kind> <brief> <pkg> <files> <re>"; it may leave cover.json and base.txt in $TD.
  lines=$("$DRAFTS_TOPUP" "$tag" "$maxgen" "$TD")
  [ -z "${base:-}" ] && base=$(cat "$TD/base.txt" 2>/dev/null || echo "")
  [ -z "$base" ] && base=${DRAFTS_TOPUP_BASE:-}
  local id kindw brief pkg files re
  while read -r id kindw brief pkg files re; do
    [ -z "$id" ] && continue
    [ $n -ge $TOPUP_MAX ] && break
    if [ "$light" = 1 ] && is_heavy_pkg "$pkg"; then fq_log "top-up: $id skipped (heavy package $pkg while the user is present)"; heavyskip=$((heavyskip + 1)); continue; fi
    if ls "$QROOT/pending" "$QROOT/running" 2>/dev/null | grep -q -- "-$id\.job$"; then continue; fi
    [ -f "$TD/cover.json" ] && { mkdir -p "$RUNS/$id"; cp "$TD/cover.json" "$RUNS/$id/cover.json"; }
    if "$PY" -I "$T/drafts_enqueue.py" --prio 3 --kind cover --id "$id" --brief "$brief" --base "$base" --turns 180 \
         --pkg "$pkg" --files "$files" --re "$re" >> "$LOGFILE" 2>&1; then n=$((n + 1)); fi
  done <<< "$lines"
  fq_log "top-up: $n cover job(s) enqueued at prio 3"
  # A sweep that skipped heavy packages found work a later (night) sweep can run, so it writes no zero-yield mark.
  if [ $n -gt 0 ] || [ $heavyskip -gt 0 ]; then rm -f "$ZERO_TOPUP_FILE"; else echo "${base:-$(topup_master)} $now" > "$ZERO_TOPUP_FILE"; fi   # the commit the sweep ran on
  [ $n -gt 0 ]
}

# ---------- commands ----------
cmd_status() {
  local p r h d
  p=$(pending_names | wc -l | tr -d " "); r=$(ls "$QROOT/running" 2>/dev/null | grep -c '\.job$')   # the .agent markers beside the jobs are not jobs
  h=$(ls "$QROOT/held" 2>/dev/null | wc -l | tr -d " "); d=$(ls "$QROOT/done" 2>/dev/null | wc -l | tr -d " ")
  echo "pending $p, running $r, held $h, done $d"
  local nx cn; nx=$(pending_names | head -1)
  # A report-only continuation (<id>-rpt) is marked, and counted when any is pending.
  case $nx in *-rpt.job) echo "next: $nx (report-only continuation of $(basename "${nx#*-*-*-}" .job | sed 's/-rpt$//'))" ;; *) echo "next: $nx" ;; esac
  cn=$(pending_names | grep -c -- '-rpt\.job$')
  [ "${cn:-0}" -eq 0 ] || echo "report-only continuations pending: $cn"
  [ -f "$STOPFILE" ] && echo "STOP file present"
  gate_check; echo "gate: ${GATE_JSON:-none} (rc=$GATE_RC)"
}

cmd_combine() {
  local tag=$COMBINE_TAG
  [[ $tag =~ ^[a-z0-9]{2,24}$ ]] || { echo "combine needs a tag [a-z0-9]{2,24}"; return 2; }
  local listf=$QROOT/combined.list; touch "$listf"
  local CD=$RUNS_TOP/fqc-$tag f id kind base="" ids=() pkgs="" res="" n=0 nb=0 firstbase=""
  mkdir -p "$CD"; : > "$CD/night.tmp"
  while IFS= read -r f; do
    parse_job "$QROOT/done/$f" "$f" || continue
    case $J_kind in cover|testgap) ;; *) continue ;; esac
    grep -qx "$J_id" "$listf" && continue
    [ "$(fq_verdict "$J_kind" "$J_id" "$RUNS/$J_id")" = ACCEPT ] || continue
    cp "$RUNS/$J_id/$J_id.grade.json" "$CD/"
    ids+=("$J_id"); base=$J_base; res="$res|$J_re"; n=$((n + 1))
    [ -z "$firstbase" ] && firstbase=$J_base
    [ "$J_base" != "$firstbase" ] && nb=1
  done < <(ls "$QROOT/done" 2>/dev/null | LC_ALL=C sort | grep -E '^[123]-[01]-[0-9]{14}-[a-z0-9-]+\.job$')
  [ $n -eq 0 ] && { echo "nothing accepted since the last combine"; return 0; }
  [ $nb = 1 ] && fq_log "combine $tag: jobs have different bases; using the newest ($base); the package runs below decide"
  # console file for the summary hook: this queue's start/end/result lines for these jobs
  for id in "${ids[@]}"; do grep -a -E " (start|end) $id[ (]|^[0-9-]+ [0-9:]+ $id " "$LOGFILE" >> "$RUNS_TOP/fqc-$tag.console.txt"; done
  local out
  if [ -n "${DRAFTS_COMBINE:-}" ]; then out=$("$DRAFTS_COMBINE" "$CD" "$base" "$tag" 2>&1)
  else
    out=$("$PY" -I "$T/drafts_grade.py" combine "$CD" "$base" "$tag" 2>&1)
    fq_git -C "$REPO" branch -m "worker/drafts-auto-$tag" "worker/drafts-queue-$tag" >> "$LOGFILE" 2>&1
  fi
  echo "$out" | tee -a "$LOGFILE"
  # drafts_grade.py combine only runs tests named TestF<tag>...; the jobs have their own tags, so run each job's
  # own test pattern in the combined tree here and append the result to the summary.
  if [ -z "${DRAFTS_COMBINE:-}" ]; then
    local W=$REPO/.claude/worktrees/cc-fa$tag-combined ver="" jid jp jr
    for jid in "${ids[@]}"; do
      jp=$(grep -o '"pkg": *"[^"]*"' "$RUNS/$jid/$jid.grade.json" | head -1 | sed 's/.*: *"//; s/"$//')
      jr=$(awk -v i="$jid" 'NF>=10 && $1==i {print $10}' "$QROOT/done/"*-"$jid.job" 2>/dev/null | head -1)
      local r_jp="^($PKG_ROOTS)/[A-Za-z0-9._/-]+\$" r_jr='^[A-Za-z0-9_^$|()./*+?-]+$'
      [[ $jp =~ $r_jp ]] && [[ $jr =~ $r_jr ]] || continue
      if gatedgo -C "$W" test -count=1 -run "$jr" "./$jp/" > /dev/null 2>&1; then ver="$ver- $jid ($jp $jr): ok"$'\n'
      else ver="$ver- $jid ($jp $jr): FAIL"$'\n'; fi
    done
    { echo; echo "## Queue verification of each job's own tests in the combined tree"; printf '%s' "$ver"; } >> "$CD/summary.md"
  fi
  case $out in *"commit NONE"*) fq_log "combine $tag: no commit made; jobs stay unrecorded"; return 1 ;; esac
  for id in "${ids[@]}"; do echo "$id" >> "$listf"; fq_cleanup_wt "$id"; done
  fq_log "combine $tag: ${#ids[@]} accepted job(s) on worker/drafts-queue-$tag; summaries in $CD"
  return 0
}

# The runner lock folder holds a pid file "hostname pid". A second runner that finds the lock waits up to LOCK_WAIT
# seconds (re-reading each second) while the pid file is missing or empty, because the first runner may be in its
# first instant, between mkdir and the write. It then steals the lock only when the host is this machine's and the pid
# is dead (or the pid file stayed empty); a lock from another host, or one it cannot read, is never stolen. The steal
# is a rename to a unique name, so two runners cannot both remove-and-recreate it.
LOCK_WAIT=${DRAFTS_LOCK_WAIT:-5}   # DRAFTS_LOCK_WAIT: tests only
case $LOCK_WAIT in ''|*[!0-9]*) LOCK_WAIT=5 ;; esac
lock_host() {
  local h=${DRAFTS_HOSTNAME:-}   # DRAFTS_HOSTNAME: tests only
  [ -n "$h" ] || h=$(hostname 2>/dev/null)
  [ -n "$h" ] || h=unknown
  printf '%s' "$h" | tr -d '[:space:]'
}
lock_pid_line() { head -n 1 "$1/pid" 2>/dev/null | tr -d '\r'; }   # $1 = lock folder
steal_runner_lock() {  # $1 = lock folder that exists; exits 9 unless it was stale and is now this runner's new folder
  local lock=$1 host content="" ohost="" opid="" rest="" i=0 gone
  host=$(lock_host)
  while :; do
    content=$(lock_pid_line "$lock")
    [ -n "${content//[[:space:]]/}" ] && break
    [ "$i" -ge "$LOCK_WAIT" ] && break
    sleep 1; i=$((i + 1))
  done
  if [ -z "${content//[[:space:]]/}" ]; then
    fq_log "runner lock $lock has no pid after ${LOCK_WAIT}s; treated as stale"
  else
    read -r ohost opid rest <<< "$content"
    case $opid in ''|*[!0-9]*) opid="" ;; esac
    if [ -z "$opid" ] || [ -n "$rest" ] || [ "$ohost" != "$host" ]; then
      echo "runner lock $lock is held by '$content' (host and pid): not this machine ($host), or not a pid. It is never removed automatically. If that runner is gone, remove it by hand: rm -rf '$lock'"
      exit 9
    fi
    if kill -0 "$opid" 2>/dev/null; then echo "another runner is alive (pid $opid on $host); refusing"; exit 9; fi
    fq_log "stale runner lock (pid $opid is dead) removed"
  fi
  [ "$(lock_pid_line "$lock")" = "$content" ] || { echo "runner lock $lock changed while it was checked; refusing"; exit 9; }
  gone=$lock.stale.$$.$RANDOM
  mv "$lock" "$gone" 2>/dev/null || { echo "another runner took the stale lock $lock first; refusing"; exit 9; }
  rm -rf "$gone"
  mkdir "$lock" 2>/dev/null || { echo "another runner made the lock $lock first; refusing"; exit 9; }
}

cmd_run() {
  local lock=$QROOT/runner.lock
  [ "$AGENT" = main ] || lock=$QROOT/runner-$AGENT.lock
  if ! mkdir "$lock" 2>/dev/null; then
    steal_runner_lock "$lock"
    # steal_runner_lock exits 9 unless the lock was this machine's and dead (or empty for good); when it returns,
    # the stale one is gone and this runner has made the lock folder anew.
  fi
  # "host pid", written to a temp file and renamed, so the pid file is never seen half-written.
  echo "$(lock_host) $$" > "$lock/pid.$$" && mv "$lock/pid.$$" "$lock/pid" || { echo "cannot write the runner lock in $lock"; exit 9; }
  # The value is put in now: lock is local, and the EXIT trap runs after this function has returned.
  trap "rm -rf '$lock'" EXIT
  # Jobs a crashed runner left in running/ go back to pending, this agent's own only (recover_running).
  recover_running
  fq_log "runner started (pid $$, dry=$DRY)"
  local loops=0
  while :; do
    loops=$((loops + 1))
    if [ -n "${DRAFTS_MAXLOOPS:-}" ] && [ $loops -gt "$DRAFTS_MAXLOOPS" ]; then fq_log "loop limit reached (test)"; break; fi
    if [ -f "$STOPFILE" ]; then fq_log "STOP file seen: no new job"; rm -f "$STOPFILE"; break; fi
    if [ -f "$QROOT/PAUSED" ]; then fq_log "PAUSED file seen: no new job"; break; fi
    [ $STOPNOW = 1 ] && break
    if ! gate_check; then log_once "$GATE_WHY"; fq_sleep "$POLL"; continue; fi
    if [ "${GATE_GAME:-0}" = 1 ]; then log_once "game signal on: grading and top-up wait"; fq_sleep "$POLL"; continue; fi
    poll_grader
    if late; then log_once "$(late_msg)"; fq_sleep "$POLL"; continue; fi
    LASTMSG=""
    # Keep the queue filled. Top up as soon as fewer than TOPUP_LOW jobs are pending (at most once per TOPUP_EVERY),
    # not only after the queue has drained. The sweep runs in the background (topup_start), so it does not hold
    # the model idle.
    if [ "$(pending_names | wc -l)" -lt "$TOPUP_LOW" ]; then topup_start; fi
    # Check STOP, the gate, the game signal and the no-start rule again right before a start (a top-up can run past a
    # window end or past the no-start time, and a game can start meanwhile).
    if [ -f "$STOPFILE" ]; then fq_log "STOP file seen after the top-up: no new job"; rm -f "$STOPFILE"; break; fi
    if [ -f "$QROOT/PAUSED" ]; then fq_log "PAUSED file seen: no new job"; break; fi
    if ! gate_check; then log_once "$GATE_WHY"; fq_sleep "$POLL"; continue; fi
    if [ "${GATE_GAME:-0}" = 1 ]; then log_once "game signal on: grading and top-up wait"; fq_sleep "$POLL"; continue; fi
    if late; then log_once "$(late_msg)"; fq_sleep "$POLL"; continue; fi
    if pick_job; then
      run_one "$PICK"
      _fid=${PICK#*-*-*-}; _fid=${_fid%.job}
      fq_fanin_after "$_fid" done   # a held job triggers it in hold_file
    else
      fq_sleep "$POLL"
    fi
  done
  if [ -n "$TOPUP_PID" ] && kill -0 "$TOPUP_PID" 2>/dev/null; then
    fq_log "waiting for the running top-up sweep to finish before stopping"; wait "$TOPUP_PID" 2>/dev/null
  fi
  # A grade that only waits for a busy remote host stops waiting; one that is running finishes.
  [ -n "$GPID" ] && : > "$GRD/$GID.nowait"
  finalize_grader
  fq_log "runner stopped"
}

case $MODE in
  run) cmd_run ;;
  status) cmd_status ;;
  combine) cmd_combine ;;
esac
