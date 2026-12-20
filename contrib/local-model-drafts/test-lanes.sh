#!/usr/bin/env bash
# Tests for two-runner lanes: per-agent STOP/lock and start log, lane_class, lane_order, hard pins, the
# no-grade warning, the pick_job pin skip, and the gate exit status after a pipe.
#   bash test-lanes.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
# Uses temp folders only. Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-$HERE/drafts-queue.sh}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_PYTHON=${DRAFTS_PYTHON:-python3}

# ---- stubs for a dry run (no model, git, worktree or gate) ----
mkdir -p "$S/b" "$S/repo"
echo "Grade: S1" > "$S/b/b.md"   # every dry-run job below names brief b.md; it must exist or pick_job holds it
cat > "$S/wgate.sh" <<'EOF'
#!/bin/sh
echo '{"ok":true,"night":true,"away":true}'
exit 0
EOF
cat > "$S/run.sh" <<'EOF'
#!/bin/bash
for i in 1 2 3 4 5 6 7 8 9 10; do echo "Report line $i: the draft changed internal/a/a.go and left its open choices for review."; done
echo "Outcome: ok"
exit 0
EOF
cat > "$S/slowrun.sh" <<'EOF'
#!/bin/bash
sleep 1
for i in 1 2 3 4 5 6 7 8 9 10; do echo "Report line $i: the draft changed internal/a/a.go and left its open choices for review."; done
echo "Outcome: ok"
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$S/grade.sh"
chmod +x "$S/wgate.sh" "$S/run.sh" "$S/slowrun.sh" "$S/grade.sh"
export DRAFTS_HOME="$S/h" DRAFTS_ROOT="$S/q" DRAFTS_RUNS="$S/runs" DRAFTS_BRIEFS="$S/b" DRAFTS_STATE="$S/st"
export DRAFTS_REPOS="main=$S/repo" DRAFTS_GATE="$S/wgate.sh" DRAFTS_RUN="$S/run.sh" DRAFTS_GRADE="$S/grade.sh"
export DRAFTS_GATE_LOG="$S/gate.log" DRAFTS_MAXLOOPS=1 DRAFTS_POLL=0 DRAFTS_RETRY=0
unset DRAFTS_TOPUP DRAFTS_QUIET_START DRAFTS_QUIET_END DRAFTS_AGENT DRAFTS_FIRST DRAFTS_AGENTS
# drun AGENT ID: one dry-run loop, one logtriage job pending
drun() {
  rm -rf "$S/q" "$S/runs"; mkdir -p "$S/q/pending"
  echo "$2 logtriage b.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120000-$2.job"
  DRAFTS_AGENT=$1 bash "$SRC" run --dry-run > "$S/$2.out" 2>&1
}
# ---- functions loaded the way test-topup-zero.sh loads them ----
eval "$(sed -n '/^lane_class() {/,/^}/p; /^lane_order() {/,/^}/p; /^pick_job() {/,/^}/p; /^parse_job() {/,/^}/p; /^gate_check() {/,/^}/p; /^hold_file() {/,/^}/p; /^claim_job() {/,/^}/p; /^recover_running() {/,/^}/p; /^pin_owner() {/,/^}/p; /^requeue_job() {/,/^}/p' "$SRC")"
eval "$(sed -n '/^pending_names() /p; /^is_pinned_to() /p; /^cover_json_for() /p; /^is_heavy_pkg() /p; /^heavy_grading() /p; /^log_once() /p' "$SRC")"
type lane_class lane_order pick_job gate_check claim_job recover_running requeue_job is_pinned_to pin_owner > /dev/null 2>&1 || { echo "FAIL: a function under test (lane_class ... pin_owner) was not found in $SRC"; exit 1; }
QROOT=$S/qunit; BDIR=$S/bunit; LOGFILE=$S/unit.log; LASTMSG=""
WAIT=$S/wait-window.ps1   # gate_check reads $WAIT when DRAFTS_GATE is unset; set -u would abort on it
fq_log() { echo "$*" | tee -a "$LOGFILE"; }   # like drafts-lib.sh: the line also goes to stdout, so a leak into a captured value shows
DEFAULT_REPO=main; PKG_ROOTS="internal|cmd"; HEAVY_PKGS=""; GATE_NIGHT=1; GATE_AWAY=1
repo_path() { [ "$1" = main ] && echo "$S/repo" || return 1; }
mkdir -p "$QROOT/pending" "$QROOT/running" "$QROOT/done" "$QROOT/held" "$BDIR"
: > "$LOGFILE"
# mkjob STAMP ID BRIEF [FIRSTLINE]: a pending job whose brief starts with FIRSTLINE (or "body" when empty)
mkjob() {
  echo "$2 logtriage $3 abcdef1 40 internal/a - - - -" > "$QROOT/pending/$1-$2.job"
  echo "${4:-body}" > "$BDIR/$3"
}
resetq() { rm -rf "$QROOT/pending" "$QROOT/held"; mkdir -p "$QROOT/pending" "$QROOT/held"; : > "$LOGFILE"; }
# lane_class: each grade form
resetq; AGENT=main; FIRST="S1 S2 S3"; AGENTS=""
mkjob 1-0-20261201120001 lc-s2 b-lc-s2.md "Grade: S2"
[ "$(lane_class 1-0-20261201120001-lc-s2.job)" = S2 ] && ok || bad "lane_class Grade: S2"
mkjob 1-0-20261201120002 lc-s3 b-lc-s3.md "**Grade S3**"
[ "$(lane_class 1-0-20261201120002-lc-s3.job)" = S3 ] && ok || bad "lane_class **Grade S3**"
mkjob 1-0-20261201120003 lc-s1 b-lc-s1.md "S1: do the thing"
[ "$(lane_class 1-0-20261201120003-lc-s1.job)" = S1 ] && ok || bad "lane_class line starting S1"
grep -q "no grade line" "$LOGFILE" && bad "lane_class warned on a line starting S1" || ok
mkjob 1-0-20261201120004 lc-s2b b-lc-s2b.md "Grade: **S2**"
[ "$(lane_class 1-0-20261201120004-lc-s2b.job)" = S2 ] && ok || bad "lane_class Grade: **S2**"
mkjob 1-0-20261201120005 lc-s2c b-lc-s2c.md "Grade S2"
[ "$(lane_class 1-0-20261201120005-lc-s2c.job)" = S2 ] && ok || bad "lane_class Grade S2 without colon"
mkjob 1-0-20261201120006 lc-crlf b-lc-crlf.md "x"
printf 'S2\r\nbody\n' > "$BDIR/b-lc-crlf.md"
[ "$(lane_class 1-0-20261201120006-lc-crlf.job)" = S2 ] && ok || bad "lane_class CRLF line starting S2"
mkjob 1-0-20261201120007 lc-tab b-lc-tab.md "x"
printf 'S3\tfoo\n' > "$BDIR/b-lc-tab.md"
[ "$(lane_class 1-0-20261201120007-lc-tab.job)" = S3 ] && ok || bad "lane_class tab after S3"
mkjob 1-0-20261201120008 lc-hyph b-lc-hyph.md "x"
printf 'S2-foo\n' > "$BDIR/b-lc-hyph.md"
[ "$(lane_class 1-0-20261201120008-lc-hyph.job)" = S2 ] && ok || bad "lane_class hyphen after S2"
# A brief name holding / or .. is refused, never joined onto $BDIR.
echo "Grade: S2" > "$S/secret.md"   # $BDIR/../secret.md, one level above the briefs folder
echo "slash-brief logtriage ../secret.md abcdef1 40 internal/a - - - -" > "$QROOT/pending/1-0-20261201120009-slash-brief.job"
[ "$(lane_class 1-0-20261201120009-slash-brief.job)" = S1 ] && ok || bad "lane_class brief with .. should be refused"
mkdir -p "$BDIR/sub"; echo "Grade: S2" > "$BDIR/sub/secret.md"
echo "slash-brief logtriage sub/secret.md abcdef1 40 internal/a - - - -" > "$QROOT/pending/1-0-20261201120010-slash-brief.job"
[ "$(lane_class 1-0-20261201120010-slash-brief.job)" = S1 ] && ok || bad "lane_class brief with / should be refused"
resetq
mkjob 1-0-20261201120006 lc-ng b-lc-ng.md "no grade here"
[ "$(lane_class 1-0-20261201120006-lc-ng.job)" = S1 ] && ok || bad "lane_class no grade should be S1"
grep -q "^lc-ng: the brief has no grade line; treated as S1$" "$LOGFILE" && ok || bad "no-grade warning missing or wrong: $(cat "$LOGFILE")"
lane_class 1-0-20261201120006-lc-ng.job > /dev/null
[ "$(grep -c "lc-ng: the brief has no grade line" "$LOGFILE")" = 1 ] && ok || bad "no-grade warning logged more than once per job"
# First sight of a no-grade job: the class on stdout is exactly S1, and lane_order puts it in the first
# group (S2 job has the earlier name, so a polluted class would leave the S2 job first).
resetq; AGENT=main; FIRST="S1"; AGENTS=""
mkjob 1-0-20261201120001 ng-s2 b-ng-s2.md "Grade: S2"
mkjob 1-0-20261201120002 ng-first b-ng-first.md "no grade here"
[ "$(lane_class 1-0-20261201120002-ng-first.job)" = S1 ] && ok || bad "no-grade first sight class is not exactly S1"
[ "$(lane_order | head -1)" = "1-0-20261201120002-ng-first.job" ] && ok || bad "lane_order no-grade job not first with FIRST=S1: $(lane_order | tr '\n' ' ')"
# The warning for xa must not suppress the one for a.
resetq; AGENT=main; FIRST="S1 S2 S3"; AGENTS=""
mkjob 1-0-20261201120001 xa b-warn-xa.md "no grade here"
mkjob 1-0-20261201120002 a b-warn-a.md "no grade here"
lane_class 1-0-20261201120001-xa.job > /dev/null
lane_class 1-0-20261201120002-a.job > /dev/null
grep -q "^xa: the brief has no grade line" "$LOGFILE" && ok || bad "no-grade warning for xa missing"
grep -q "^a: the brief has no grade line" "$LOGFILE" && ok || bad "no-grade warning for a suppressed by xa"
resetq
mkjob 1-0-20261201120007 lc-late b-lc-late.md "filler"
for i in 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64 65 66 67 68 69 70 71 72 73 74 75 76 77 78 79 80 81; do echo "filler $i" >> "$BDIR/b-lc-late.md"; done
echo "Grade: S3" >> "$BDIR/b-lc-late.md"
[ "$(lane_class 1-0-20261201120007-lc-late.job)" = S1 ] && ok || bad "lane_class grade after 80 lines should be S1"
# lane_order: S2 S3 first, name order inside each group
resetq; AGENT=main; FIRST="S2 S3"; AGENTS=""
mkjob 1-0-20261201120001 lo-aaa b-lo-aaa.md "Grade: S1"
mkjob 1-0-20261201120002 lo-bbb b-lo-bbb.md "Grade: S2"
mkjob 1-0-20261201120003 lo-ccc b-lo-ccc.md "Grade: S3"
mkjob 1-0-20261201120004 lo-ddd b-lo-ddd.md "Grade: S2"
mkjob 1-0-20261201120005 lo-eee b-lo-eee.md "Grade: S1"
exp="1-0-20261201120002-lo-bbb.job
1-0-20261201120003-lo-ccc.job
1-0-20261201120004-lo-ddd.job
1-0-20261201120001-lo-aaa.job
1-0-20261201120005-lo-eee.job"
[ "$(lane_order)" = "$exp" ] && ok || bad "lane_order S2 S3 first: $(lane_order | tr '\n' ' ')"
# lane_order: a job pinned to this agent goes first even when its class is last
resetq; AGENT=b; FIRST="S2 S3"; AGENTS="b c"
mkjob 1-0-20261201120001 lo-pin b-lo-pin.md "Grade: S1"
mv "$QROOT/pending/1-0-20261201120001-lo-pin.job" "$QROOT/pending/1-0-20261201120001-pin-b-1.job"
echo "pin-b-1 logtriage b-lo-pin abcdef1 40 internal/a - - - -" > "$QROOT/pending/1-0-20261201120001-pin-b-1.job"
mkjob 1-0-20261201120002 lo-s2 b-lo-s2.md "Grade: S2"
mkjob 1-0-20261201120003 lo-s1 b-lo-s1.md "Grade: S1"
[ "$(lane_order | head -1)" = "1-0-20261201120001-pin-b-1.job" ] && ok || bad "lane_order pinned job not first: $(lane_order | tr '\n' ' ')"
# recover_running: only this agent's own running/ jobs go back to pending
resetq; AGENT=b; FIRST="S1 S2 S3"; AGENTS="b c"
echo "x" > "$QROOT/running/1-0-20261201120001-rec-b.job"; echo "b" > "$QROOT/running/1-0-20261201120001-rec-b.job.agent"
echo "x" > "$QROOT/running/1-0-20261201120002-rec-c.job"; echo "c" > "$QROOT/running/1-0-20261201120002-rec-c.job.agent"
recover_running
[ -f "$QROOT/pending/1-0-20261201120001-rec-b.job" ] && ok || bad "recover_running did not move agent b's own job"
[ -f "$QROOT/running/1-0-20261201120002-rec-c.job" ] && ok || bad "recover_running moved agent c's job for agent b"
[ -f "$QROOT/running/1-0-20261201120002-rec-c.job.agent" ] && ok || bad "recover_running removed agent c's claim marker"
# pick_job: a job pinned to another agent is skipped, and taken by its own agent
resetq; AGENT=b; FIRST="S1 S2 S3"; AGENTS="b c"; PICK=""
mkjob 1-0-20261201120001 pk-c-1 b-pk-c.md "Grade: S2"
mkjob 1-0-20261201120002 pk-plain b-pk-plain.md "Grade: S1"
pick_job && [ "$PICK" = "1-0-20261201120002-pk-plain.job" ] && ok || bad "pick_job did not skip the c-pinned job for agent b: PICK=$PICK"
AGENT=c; PICK=""; pick_job && [ "$PICK" = "1-0-20261201120001-pk-c-1.job" ] && ok || bad "pick_job did not take its own c-pinned job: PICK=$PICK"
# pick_job: the pin check comes first, so a malformed job pinned to c stays pending for agent b
resetq; AGENT=b; FIRST="S1 S2 S3"; AGENTS="b c"; PICK=""
echo "garbage" > "$QROOT/pending/1-0-20261201120001-mal-c-1.job"
mkjob 1-0-20261201120002 mal-plain b-mal-plain.md "Grade: S1"
pick_job && [ "$PICK" = "1-0-20261201120002-mal-plain.job" ] && ok || bad "pick_job malformed pinned job not skipped: PICK=$PICK"
[ -f "$QROOT/pending/1-0-20261201120001-mal-c-1.job" ] && ok || bad "pick_job held a malformed job pinned to another agent"
# First listed agent owns an id holding two pins: x-b-c-1 with AGENTS="b c" is b's, not c's
resetq; AGENT=b; FIRST="S1 S2 S3"; AGENTS="b c"; PICK=""
mkjob 1-0-20261201120001 x-b-c-1 b-first.md "Grade: S1"
pick_job && [ "$PICK" = "1-0-20261201120001-x-b-c-1.job" ] && ok || bad "first-listed b did not take x-b-c-1: PICK=$PICK"
AGENT=c; PICK=""; if pick_job; then bad "c took x-b-c-1, first-listed b's job"; else [ -z "$PICK" ] && ok || bad "c pick left PICK set"; fi
# pick_job follows lane_order: with FIRST S2 S3 the S2 job goes before the earlier S1 job
resetq; AGENT=b; FIRST="S2 S3"; AGENTS="b c"; PICK=""
mkjob 1-0-20261201120001 pk-s1 b-pk-s1.md "Grade: S1"
mkjob 1-0-20261201120002 pk-s2 b-pk-s2.md "Grade: S2"
pick_job && [ "$PICK" = "1-0-20261201120002-pk-s2.job" ] && ok || bad "pick_job did not follow lane_order: PICK=$PICK"
# gate_check: a check that exits 8 is closed, even though its JSON looks open
mkdir -p "$S/rbin"
cat > "$S/rbin/powershell.exe" <<'EOF'
#!/bin/sh
echo '{"ok":true,"night":true,"away":true}'
exit ${PS_EXIT:-0}
EOF
chmod +x "$S/rbin/powershell.exe"
unset DRAFTS_GATE
PS_EXIT=8 PATH="$S/rbin:$PATH" gate_check; rc=$?
[ $rc -ne 0 ] && [ "$GATE_OPEN" = 0 ] && [ "$GATE_RC" = 8 ] && ok || bad "gate_check exit 8 read as open (rc=$rc GATE_OPEN=$GATE_OPEN GATE_RC=$GATE_RC)"
PS_EXIT=0 PATH="$S/rbin:$PATH" gate_check; rc=$?
[ $rc -eq 0 ] && [ "$GATE_OPEN" = 1 ] && ok || bad "gate_check exit 0 read as closed (rc=$rc GATE_OPEN=$GATE_OPEN)"
export DRAFTS_GATE="$S/wgate.sh"
# Claim race: two claimers released at once on the same job, 40 rounds; exactly one wins each round (a plain mv as
# the claim lets both win on Windows Git Bash)
resetq; AGENT=b
claim_ok=1
for round in $(seq 1 40); do
  rm -rf "$QROOT/pending" "$QROOT/running" "$QROOT/claims"; mkdir -p "$QROOT/pending" "$QROOT/running"
  echo "x" > "$QROOT/pending/race1.job"; : > "$S/claim-winners"; rm -f "$S/go"
  ( for _i in 1 2 3 4 5 6 7 8 9 10 20 30 40 50; do [ -f "$S/go" ] && break; sleep 0.01; done; claim_job race1.job && echo 1 >> "$S/claim-winners" ) &
  p1=$!
  ( for _i in 1 2 3 4 5 6 7 8 9 10 20 30 40 50; do [ -f "$S/go" ] && break; sleep 0.01; done; claim_job race1.job && echo 1 >> "$S/claim-winners" ) &
  p2=$!
  touch "$S/go"
  wait $p1; wait $p2
  [ "$(wc -l < "$S/claim-winners")" = 1 ] || claim_ok=0
  [ -f "$QROOT/running/race1.job" ] || claim_ok=0
  [ "$(cat "$QROOT/running/race1.job.agent" 2>/dev/null)" = b ] || claim_ok=0
  [ ! -f "$QROOT/pending/race1.job" ] && [ -z "$(ls "$QROOT/claims" 2>/dev/null)" ] || claim_ok=0
done
[ $claim_ok = 1 ] && ok || bad "claim race: exactly one winner per round"
# claim_job: a claim folder another runner holds blocks the claim; one older than 5 minutes is cleared
rm -rf "$QROOT/pending" "$QROOT/running" "$QROOT/claims"; mkdir -p "$QROOT/pending" "$QROOT/running" "$QROOT/claims"
echo "x" > "$QROOT/pending/held1.job"; mkdir "$QROOT/claims/held1.job"
if claim_job held1.job; then bad "claim_job took a job whose claim folder is held"
else [ -f "$QROOT/pending/held1.job" ] && [ ! -f "$QROOT/running/held1.job.agent" ] && ok || bad "a refused claim moved the job or left a marker"; fi
touch -d '10 minutes ago' "$QROOT/claims/held1.job"
claim_job held1.job && [ -f "$QROOT/running/held1.job" ] && ok || bad "claim_job did not clear a stale claim folder"
[ ! -d "$QROOT/claims/held1.job" ] && ok || bad "claim folder left behind after a claim"
# a late loser (the job already left pending/) must not touch the winner's marker
echo "c" > "$QROOT/running/held1.job.agent"
if claim_job held1.job; then bad "claim_job took a job that is not in pending/"
else [ "$(cat "$QROOT/running/held1.job.agent")" = c ] && [ ! -d "$QROOT/claims/held1.job" ] && ok || bad "a late loser changed the winner's marker or kept the claim folder"; fi
# requeue_job drops the marker; recover_running: a job with no marker is main's, no other agent's
echo "x" > "$QROOT/running/1-0-20261201120001-nm.job"
AGENT=b; recover_running > /dev/null
[ -f "$QROOT/running/1-0-20261201120001-nm.job" ] && ok || bad "agent b recovered a job with no marker"
AGENT=main; recover_running > /dev/null
[ -f "$QROOT/pending/1-0-20261201120001-nm.job" ] && ok || bad "main did not recover a job with no marker"
requeue_job held1.job
[ -f "$QROOT/pending/held1.job" ] && [ ! -f "$QROOT/running/held1.job.agent" ] && ok || bad "requeue_job left the marker behind"
AGENT=b
# status counts jobs, not their markers
rm -rf "$S/q"; mkdir -p "$S/q/running"
echo "x" > "$S/q/running/1-0-20261201120000-st1.job"; echo "b" > "$S/q/running/1-0-20261201120000-st1.job.agent"
bash "$SRC" status 2>&1 | grep -q '^pending 0, running 1,' && ok || bad "status counted the marker as a running job: $(bash "$SRC" status 2>&1 | head -1)"
# dry run: the start log line names a non-main agent, and not main
drun b dr-b1
grep -q "start dr-b1 .* agent b" "$S/q/queue.log" && ok || bad "start log line missing agent b: $(grep start "$S/q/queue.log")"
drun main dr-m1
grep -q "start dr-m1" "$S/q/queue.log" && grep -q "agent main" "$S/q/queue.log" && bad "start log line named agent main" || ok
grep -q "start dr-m1" "$S/q/queue.log" || bad "main start log line missing"
# dry run: an agent stops on its own STOP file, and not on another agent's
rm -rf "$S/q" "$S/runs"; mkdir -p "$S/q/pending"
echo "dr-stop logtriage b.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120000-dr-stop.job"
touch "$S/q/STOP-b"
DRAFTS_AGENT=b DRAFTS_MAXLOOPS=2 bash "$SRC" run --dry-run > "$S/stop-b.out" 2>&1
grep -q "STOP file seen" "$S/q/queue.log" && [ ! -f "$S/q/STOP-b" ] && ok || bad "agent b did not stop on STOP-b: $(cat "$S/q/queue.log")"
rm -rf "$S/q" "$S/runs"; mkdir -p "$S/q/pending"
echo "dr-stop logtriage b.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120000-dr-stop.job"
touch "$S/q/STOP"
DRAFTS_AGENT=b bash "$SRC" run --dry-run > "$S/stop-main.out" 2>&1
grep -q "start dr-stop" "$S/q/queue.log" && ok || bad "agent b stopped on main's STOP: $(cat "$S/q/queue.log")"
# Environment (not shell variables): DRAFTS_FIRST and DRAFTS_AGENTS set for the runner process take effect
rm -rf "$S/q" "$S/runs"; mkdir -p "$S/q/pending"
echo "env-s1 logtriage b-env-s1.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120001-env-s1.job"
echo "Grade: S1" > "$S/b/b-env-s1.md"
echo "env-c-1 logtriage b-env-c.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120002-env-c-1.job"
echo "Grade: S1" > "$S/b/b-env-c.md"
echo "env-s2 logtriage b-env-s2.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120003-env-s2.job"
echo "Grade: S2" > "$S/b/b-env-s2.md"
DRAFTS_AGENT=b DRAFTS_FIRST="S2" DRAFTS_AGENTS="b c" DRAFTS_MAXLOOPS=2 bash "$SRC" run --dry-run > "$S/env.out" 2>&1
grep 'start env-' "$S/q/queue.log" | head -1 | grep -q 'start env-s2' && ok || bad "environment DRAFTS_FIRST did not put the S2 job first: $(grep 'start env' "$S/q/queue.log")"
grep -q 'start env-c-1' "$S/q/queue.log" && bad "environment DRAFTS_AGENTS did not skip the c-pinned job for agent b" || ok
# two runners at once on one queue: per-agent locks let both start, and exactly one claims the job
rm -rf "$S/q" "$S/runs"; mkdir -p "$S/q/pending"
echo "race1 logtriage b.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120000-race1.job"
DRAFTS_AGENT=main DRAFTS_RUN="$S/slowrun.sh" bash "$SRC" run --dry-run > "$S/race-main.out" 2>&1 &
p1=$!
DRAFTS_AGENT=b DRAFTS_RUN="$S/slowrun.sh" bash "$SRC" run --dry-run > "$S/race-b.out" 2>&1 &
p2=$!
wait $p1; rc1=$?; wait $p2; rc2=$?
[ $rc1 -ne 9 ] && [ $rc2 -ne 9 ] && ok || bad "a runner refused on the other's lock (rc $rc1 $rc2)"
[ "$(grep -c '^.*start race1' "$S/q/queue.log")" = 1 ] && ok || bad "claim race: start lines for race1: $(grep -c 'start race1' "$S/q/queue.log" || true)"
[ "$(ls "$S/q/done" | grep -c race1 || true)" = 1 ] && ok || bad "claim race: done jobs: $(ls "$S/q/done")"
grep -q "another runner is alive" "$S/race-main.out" "$S/race-b.out" && bad "a runner was refused as a second runner" || ok
echo "test-lanes: $pass passed, $fail failed ($SRC)"
[ $fail -eq 0 ]
