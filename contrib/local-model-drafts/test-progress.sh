#!/usr/bin/env bash
# Tests for the progress file: the section every brief gets (R1), the copy after each run (R2: size cap, symlinks, stale
# copy, failed copy), and the rule that fq-progress.md never reaches a commit, a patch, the changed-file check or the
# gate (R3).
#   bash test-progress.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
# Builds a scratch repository in a temp folder and runs the model stub (DRAFTS_RUN) only; no network, no model.
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=${1:-$HERE/drafts-queue.sh}
LIB=${LIB:-$HERE/drafts-lib.sh}
PY=${DRAFTS_PYTHON:-python3}
PY=$(command -v "$PY" 2>/dev/null || true)
[ -n "$PY" ] || { echo "test-progress: no Python 3 (set DRAFTS_PYTHON)"; exit 2; }
S=$(mktemp -d); S=$(cd "$S" && pwd -P); trap 'rm -rf "$S"' EXIT
pass=0; fail=0; skipped=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
skipcase() { skipped=$((skipped + 1)); echo "SKIP: $*"; }   # a case this machine cannot run: never counted as a pass
# the file must exist, and must not hold the pattern (a missing file is a failure, not a pass)
nolines() {  # pattern message file...
  local pat=$1 msg=$2 f; shift 2
  for f in "$@"; do
    if [ ! -f "$f" ]; then bad "$msg (the file $f does not exist)"; elif grep -q -- "$pat" "$f"; then bad "$msg"; else ok; fi
  done
}
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
unset DRAFTS_PROGRESS DRAFTS_REPORT_POINT DRAFTS_REPORT_TURNS DRAFTS_RUN DRAFTS_FANOUT DRAFTS_CHAIN_MAX DRAFTS_CONT_MAX

# The functions under test, taken from the runner and the lib as written.
eval "$(sed -n '/^fq_commit_draft() {/,/^}/p' "$RUNNER")"
eval "$(sed -n -e '/^fq_git() {/p' -e '/^fq_wt_path() {/p' -e '/^fq_wt_git_ok() {/,/^}/p' -e '/^fq_progress_section() {/,/^}/p' \
  -e '/^fq_progress_brief() {/,/^}/p' -e '/^fq_progress_unstage() {/,/^}/p' -e '/^fq_save_progress() {/,/^}/p' \
  -e '/^fq_brief_ok() {/,/^}/p' -e '/^fq_is_continuation() {/,/^}/p' \
  -e '/^fq_has_changes() {/,/^}/p' -e '/^fq_run_job() {/,/^}/p' -e '/^fq_hunt_checks() {/,/^}/p' -e '/^fq_file_gate() {/,/^}/p' \
  -e '/^fq_grade_fixtest() {/,/^}/p' "$LIB")"
type fq_commit_draft fq_git fq_wt_path fq_wt_git_ok fq_progress_section fq_progress_brief fq_progress_unstage fq_save_progress \
  fq_brief_ok fq_is_continuation fq_has_changes fq_run_job fq_hunt_checks fq_file_gate fq_grade_fixtest > /dev/null 2>&1 || { echo "FAIL: a function under test was not found"; exit 1; }

REPO=$S/repo; QROOT=$S/q; BDIR=$S/b; B=$S/b; RUNS=$S/runs; T=$S/tools; LOGFILE=$S/unit.log; DRY=0
mkdir -p "$REPO" "$QROOT" "$BDIR" "$RUNS" "$T"
cp "$HERE/drafts_gate.py" "$T/"
export DRAFTS_WORKTREES="$REPO/.claude/worktrees" DRAFTS_GATE_LOG="$S/gate.log"
export DRAFTS_LIST_REFUSED_NAMES="$HERE/lists/refused-names.txt" DRAFTS_LIST_REFUSED_LITERALS="$HERE/lists/refused-literals.txt"
export DRAFTS_LIST_ALLOWED_LITERALS="$HERE/lists/allowed-literals.txt"
fq_log() { echo "$*" >> "$LOGFILE"; }
lastlog() { tail -1 "$LOGFILE" 2>/dev/null; }
: > "$LOGFILE"
g() { git -C "$REPO" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config user.name t; g config user.email t@example.test; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$REPO/go.mod"
mkdir -p "$REPO/internal/a"; printf 'package a\n\nfunc A() int { return 1 }\n' > "$REPO/internal/a/a.go"
printf '/.claude/\n' > "$REPO/.gitignore"
g add -A; g commit -q -m base
mkwt() { g -c core.hooksPath=/dev/null worktree add -q -b "worker/cc-fq-$1" "$(fq_wt_path "$1")" HEAD 2>/dev/null; }
# what the model runner does after a run: stage every file the worktree holds
stage_all() { git -C "$(fq_wt_path "$1")" add -A > /dev/null 2>&1; }
wgit() { local w; w=$(fq_wt_path "$1"); shift; git -C "$w" -c user.name=t -c user.email=t@example.test "$@"; }

# ---------- R1: the section ----------
cat > "$S/want-section.md" <<'EOF'
## Progress file (added by the runner)
After each item, case or step, append a block to fq-progress.md in the root of your worktree, and repeat it in your reply: `STEP <n>: FOUND <one line>` or `STEP <n>: NOTHING <one line>` or `STEP <n>: DONE <one line>`, then a few lines of evidence (files, commands, results). Write it as you go: the run may be stopped at any time and this file is what survives. Never commit the file.
EOF
fq_progress_section > "$S/got-section.md"
cmp -s "$S/want-section.md" "$S/got-section.md" && ok || bad "R1 the section text is not the exact text"
[ -z "$(LC_ALL=C tr -d ' -~\n' < "$S/got-section.md")" ] && ok || bad "R1 the section holds a byte that is not printable ASCII"

printf '# Brief\nGrade: S2\nDo the thing.\n' > "$BDIR/b.md"; cp "$BDIR/b.md" "$S/b.orig"
fq_progress_brief "$BDIR/b.md" "$S/sent1.md"; rc=$?
[ $rc = 0 ] && ok || bad "R1 fq_progress_brief rc $rc"
cmp -s "$BDIR/b.md" "$S/b.orig" && ok || bad "R1 the original brief was changed"
head -c "$(wc -c < "$S/b.orig" | tr -d ' ')" "$S/sent1.md" | cmp -s - "$S/b.orig" && ok || bad "R1 the combined brief does not start with the original"
[ "$(tail -n 2 "$S/sent1.md")" = "$(fq_progress_section | tail -n 2)" ] && ok || bad "R1 the combined brief does not end with the section"
[ "$(grep -c '^## Progress file (added by the runner)$' "$S/sent1.md")" = 1 ] && ok || bad "R1 the section is not there exactly once"
[ ! -e "$S/sent1.md.tmp" ] && ok || bad "R1 the .tmp file was left behind"

# no second section: a brief that already holds the section (or only names the file) is not extended
fq_progress_brief "$S/sent1.md" "$S/sent2.md"; rc=$?
[ $rc = 2 ] && [ ! -e "$S/sent2.md" ] && ok || bad "R1 a brief that already has the section got another (rc $rc)"
printf 'Keep your notes in fq-progress.md yourself.\n' > "$BDIR/own.md"
fq_progress_brief "$BDIR/own.md" "$S/sent3.md"; rc=$?
[ $rc = 2 ] && [ ! -e "$S/sent3.md" ] && ok || bad "R1 a brief that names fq-progress.md got a section (rc $rc)"
fq_progress_brief "$BDIR/missing.md" "$S/sent4.md"; rc=$?
[ $rc = 1 ] && [ ! -e "$S/sent4.md" ] && ok || bad "R1 a missing brief gave rc $rc"

# fq_run_job gives the stub the combined brief (DRAFTS_BRIEF_SENT) and leaves the original alone
cat > "$S/model.sh" <<'EOF'
#!/bin/bash
echo "args: $*" > "$STUBLOG"
echo "sent: $DRAFTS_BRIEF_SENT" >> "$STUBLOG"
cp "$DRAFTS_BRIEF_SENT" "$STUBBRIEF"
exit 0
EOF
chmod +x "$S/model.sh"
runjob() {  # id brief
  rm -f "$S/stub.log" "$S/stub.brief"
  DRAFTS_RUN="$S/model.sh" STUBLOG="$S/stub.log" STUBBRIEF="$S/stub.brief" fq_run_job "$1" "$2" abcdef1 34 hunt "$S/$1.log"
}
runjob rj1 b.md
grep -q '^args: rj1 b.md cc-fq-rj1 abcdef1 34 hunt ' "$S/stub.log" && ok || bad "R1 the stub got other arguments: $(head -1 "$S/stub.log")"
[ "$(grep '^sent: ' "$S/stub.log")" = "sent: $RUNS/rj1/brief-sent.md" ] && ok || bad "R1 the stub was not given the combined brief: $(cat "$S/stub.log")"
cmp -s "$S/stub.brief" "$S/sent1.md" && ok || bad "R1 the model's brief is not the original plus the section"
cmp -s "$BDIR/b.md" "$S/b.orig" && ok || bad "R1 fq_run_job changed the original brief"
DRAFTS_PROGRESS=0 runjob rj2 b.md
[ "$(grep '^sent: ' "$S/stub.log")" = "sent: $BDIR/b.md" ] && [ ! -e "$RUNS/rj2/brief-sent.md" ] && ok || bad "R1 DRAFTS_PROGRESS=0 still added the section: $(cat "$S/stub.log")"
mkdir -p "$RUNS/rj3"; printf 'continuation: rj3-rpt\nbranch: none\nbase: abcdef1\nstate: intended\n' > "$RUNS/rj3/report-cut.txt"
runjob rj3-rpt b.md
[ "$(grep '^sent: ' "$S/stub.log")" = "sent: $BDIR/b.md" ] && ok || bad "R1 a report-only job got the progress section: $(cat "$S/stub.log")"
# G5: an id that only ends in -rpt (no report-cut.txt names it) is an ordinary job and gets the section
runjob rj5-rpt b.md
[ "$(grep '^sent: ' "$S/stub.log")" = "sent: $RUNS/rj5-rpt/brief-sent.md" ] && ok || bad "G5 an unnamed -rpt job was treated as a continuation: $(cat "$S/stub.log")"
# G5: a report-cut.txt that names another id does not make it a continuation either
mkdir -p "$RUNS/rj6"; printf 'continuation: rj6-rpt2\n' > "$RUNS/rj6/report-cut.txt"
fq_is_continuation rj6-rpt && bad "G5 a note naming another id made a continuation" || ok
fq_is_continuation rj3-rpt && ok || bad "G5 a named continuation was not recognised"
fq_is_continuation rj3 && bad "G5 an id without -rpt was a continuation" || ok

# G7: an empty, blank or unreadable original brief is never sent (the job fails, the model is not called)
: > "$BDIR/empty.md"; printf ' \n\t\n' > "$BDIR/blank.md"
for eb in empty.md blank.md missing.md; do
  runjob rj7 "$eb"; rc=$?
  if [ $rc != 0 ] && [ ! -e "$S/stub.log" ] && [ ! -e "$RUNS/rj7/brief-sent.md" ]; then ok; else bad "G7 $eb: the job ran or made a brief (rc $rc): $(cat "$S/stub.log" 2>/dev/null)"; fi
done
fq_progress_brief "$BDIR/empty.md" "$S/sent5.md"; rc=$?
[ $rc = 1 ] && [ ! -e "$S/sent5.md" ] && ok || bad "G7 fq_progress_brief made a brief from an empty original (rc $rc)"
fq_progress_brief "$BDIR/blank.md" "$S/sent6.md"; rc=$?
[ $rc = 1 ] && [ ! -e "$S/sent6.md" ] && ok || bad "G7 fq_progress_brief made a brief from a blank original (rc $rc)"
printf 'a task\n' > "$BDIR/locked.md"; chmod 000 "$BDIR/locked.md"
if [ -r "$BDIR/locked.md" ]; then
  chmod 644 "$BDIR/locked.md"; skipcase "chmod 000 does not make a file unreadable here; the unreadable original brief case did not run"
else
  fq_progress_brief "$BDIR/locked.md" "$S/sent7.md"; rc=$?
  [ $rc = 1 ] && [ ! -e "$S/sent7.md" ] && ok || bad "G7 fq_progress_brief made a brief from an unreadable original (rc $rc)"
  chmod 644 "$BDIR/locked.md"
fi
mkdir -p "$S/outdir.md"
fq_progress_brief "$BDIR/b.md" "$S/outdir.md"; rc=$?
[ $rc = 1 ] && [ ! -e "$S/outdir.md/outdir.md.tmp" ] && ok || bad "G7 a directory at the brief's destination was accepted (rc $rc)"
runjob rj4 own.md
[ "$(grep '^sent: ' "$S/stub.log")" = "sent: $BDIR/own.md" ] && [ ! -e "$RUNS/rj4/brief-sent.md" ] && ok || bad "R1 a brief that names the file got a second section: $(cat "$S/stub.log")"

# ---------- R2: the copy after a run ----------
# the size cap: 250000 bytes in: the first 60000 and the last 139000 bytes with a "[cut: N bytes left out]" line between
# (51000 bytes left out), logged; the original is gone, unstaged, and no .tmp is left
mkwt sp1; W=$(fq_wt_path sp1); RD=$RUNS/sp1; mkdir -p "$RD"
yes 0123456789abcdefghijklmnopqrstuvwxyz | head -c 250000 > "$W/fq-progress.md"; cp "$W/fq-progress.md" "$S/sp1.orig"
stage_all sp1
fq_save_progress sp1 "$RD" 0; rc=$?
[ $rc = 0 ] && ok || bad "R2 fq_save_progress rc $rc"
want=$(( 60000 + 139000 + $(printf '\n[cut: 51000 bytes left out]\n' | wc -c | tr -d ' ') ))
[ "$(wc -c < "$RD/progress.md" | tr -d ' ')" = "$want" ] && ok || bad "R2 the copy is $(wc -c < "$RD/progress.md" | tr -d ' ') bytes, not $want"
head -c 60000 "$S/sp1.orig" > "$S/sp1.first"; head -c 60000 "$RD/progress.md" | cmp -s - "$S/sp1.first" && ok || bad "R2 the copy does not start with the first 60000 bytes"
tail -c 139000 "$S/sp1.orig" > "$S/sp1.last"; tail -c 139000 "$RD/progress.md" | cmp -s - "$S/sp1.last" && ok || bad "R2 the copy does not end with the last 139000 bytes"
grep -q '^\[cut: 51000 bytes left out\]$' "$RD/progress.md" && ok || bad "R2 the cut line is missing or wrong: $(grep -a 'cut:' "$RD/progress.md")"
lastlog | grep -q 'fq-progress.md is 250000 bytes; kept its first 60000 and last 139000, 51000 bytes left out' && ok || bad "R2 the cut was not logged: $(lastlog)"
[ ! -e "$W/fq-progress.md" ] && [ ! -e "$RD/progress.md.tmp" ] && ok || bad "R2 the original or the .tmp file is still there"
git -C "$W" status --porcelain > "$S/st1.out" 2>&1 && nolines progress "R2 the removed progress file still shows in git status (staged by the model runner)" "$S/st1.out" || bad "R2 git status failed"
# a file of exactly 200000 bytes is copied whole (no cut line)
mkwt sp1c; W=$(fq_wt_path sp1c); RD=$RUNS/sp1c; mkdir -p "$RD"
yes 0123456789abcdefghijklmnopqrstuvwxyz | head -c 200000 > "$W/fq-progress.md"; cp "$W/fq-progress.md" "$S/sp1c.orig"
fq_save_progress sp1c "$RD" 0; rc=$?
[ $rc = 0 ] && cmp -s "$S/sp1c.orig" "$RD/progress.md" && ok || bad "R2 a file of exactly 200000 bytes was cut (rc $rc)"
# a small file is copied whole
mkwt sp1b; W=$(fq_wt_path sp1b); RD=$RUNS/sp1b; mkdir -p "$RD"
printf 'STEP 1: FOUND a\r\nevidence\r\n' > "$W/fq-progress.md"; cp "$W/fq-progress.md" "$S/sp1b.orig"
fq_save_progress sp1b "$RD" 0
cmp -s "$S/sp1b.orig" "$RD/progress.md" && [ ! -e "$W/fq-progress.md" ] && ok || bad "R2 a small file was not copied whole"

# a stale copy: replaced by a new one; dropped when this attempt wrote none; kept when the attempt never started (6, 7)
mkwt sp2; W=$(fq_wt_path sp2); RD=$RUNS/sp2; mkdir -p "$RD"
echo OLD > "$RD/progress.md"; printf 'STEP 1: DONE new\n' > "$W/fq-progress.md"
fq_save_progress sp2 "$RD" 0
[ "$(cat "$RD/progress.md")" = "STEP 1: DONE new" ] && ok || bad "R2 a new file did not replace the stale copy: $(cat "$RD/progress.md")"
echo OLD > "$RD/progress.md"
fq_save_progress sp2 "$RD" 3
[ ! -e "$RD/progress.md" ] && ok || bad "R2 an attempt with no progress file left the stale copy"
for r in 6 7; do
  echo OLD > "$RD/progress.md"; printf 'STEP 1: DONE stale\n' > "$W/fq-progress.md"
  fq_save_progress sp2 "$RD" $r; rc=$?
  [ $rc = 0 ] && [ "$(cat "$RD/progress.md" 2>/dev/null)" = OLD ] && ok || bad "R2 exit $r (never started) dropped or replaced the earlier copy (rc $rc)"
  [ "$(cat "$W/fq-progress.md" 2>/dev/null)" = "STEP 1: DONE stale" ] && ok || bad "R2 exit $r (never started) touched the worktree's file"
done
rm -f "$RD/progress.md" "$W/fq-progress.md"

# a symlink is removed, never copied or followed
mkwt sp3; W=$(fq_wt_path sp3); RD=$RUNS/sp3; mkdir -p "$RD"
printf 'secret outside the worktree\n' > "$S/outside.txt"
ln -s "$S/outside.txt" "$W/fq-progress.md" 2>/dev/null
if [ -L "$W/fq-progress.md" ]; then
  stage_all sp3
  fq_save_progress sp3 "$RD" 0
  [ ! -e "$RD/progress.md" ] && ok || bad "R2 a symlinked progress file was copied: $(cat "$RD/progress.md")"
  [ ! -L "$W/fq-progress.md" ] && [ ! -e "$W/fq-progress.md" ] && [ "$(cat "$S/outside.txt")" = "secret outside the worktree" ] && ok || bad "R2 the symlink was not removed alone"
  git -C "$W" status --porcelain > "$S/st3.out" 2>&1 && nolines progress "R2 the removed symlink still shows in git status" "$S/st3.out" || bad "R2 git status failed"
  lastlog | grep -q "was a symlink" && ok || bad "R2 the symlink was not logged: $(lastlog)"
else
  skipcase "this system makes no symlinks here; the symlinked progress file case did not run (README: the file is removed, never copied or followed)"
fi
# a worktree folder that is itself a symlink is left alone
mkdir -p "$S/realwt" "$REPO/.claude/worktrees"; printf 'STEP 1: DONE x\n' > "$S/realwt/fq-progress.md"
ln -s "$S/realwt" "$(fq_wt_path sp4)" 2>/dev/null
if [ -L "$(fq_wt_path sp4)" ]; then
  fq_save_progress sp4 "$RUNS/sp4" 0
  [ -f "$S/realwt/fq-progress.md" ] && [ ! -e "$RUNS/sp4/progress.md" ] && ok || bad "R2 a symlinked worktree folder was read or its file removed"
  lastlog | grep -q "worktree folder is a symlink" && ok || bad "R2 the symlinked worktree was not logged: $(lastlog)"
else
  skipcase "this system makes no symlinks here; the symlinked worktree folder case did not run"
fi

# a failed copy: the original stays, a line is logged, nothing is half-written, and the return code says so (1)
mkwt sp5; W=$(fq_wt_path sp5); RD=$RUNS/sp5; mkdir -p "$RD/progress.md.tmp"
printf 'STEP 1: FOUND y\n' > "$W/fq-progress.md"; echo STALE > "$RD/progress.md"
fq_save_progress sp5 "$RD" 0; rc=$?
[ $rc = 1 ] && [ -f "$W/fq-progress.md" ] && [ ! -e "$RD/progress.md" ] && ok || bad "R2/G4 a failed copy: want rc 1, the original kept and no (stale) copy; rc $rc"
lastlog | grep -q "could not copy fq-progress.md" && ok || bad "R2 a failed copy was not logged: $(lastlog)"
# G4: a directory at the destination is a failure (the mv would have moved the copy inside it and still "succeeded")
mkwt sp6; W=$(fq_wt_path sp6); RD=$RUNS/sp6; mkdir -p "$RD/progress.md"
printf 'STEP 1: FOUND z\n' > "$W/fq-progress.md"
fq_save_progress sp6 "$RD" 0; rc=$?
[ $rc = 1 ] && [ -f "$W/fq-progress.md" ] && [ -d "$RD/progress.md" ] && [ ! -e "$RD/progress.md/progress.md.tmp" ] && ok || bad "G4 a directory at progress.md: rc $rc, original kept: $([ -f "$W/fq-progress.md" ] && echo yes || echo no)"
lastlog | grep -q "is a directory or a link" && ok || bad "G4 a directory at the destination was not logged: $(lastlog)"
# G4: no current file: 0 (nothing to save), also with a stale copy that is then dropped
mkwt sp7; W=$(fq_wt_path sp7); RD=$RUNS/sp7; mkdir -p "$RD"; echo STALE > "$RD/progress.md"
fq_save_progress sp7 "$RD" 0; rc=$?
[ $rc = 0 ] && [ ! -e "$RD/progress.md" ] && ok || bad "G4 no current file: rc $rc, stale copy kept: $(cat "$RD/progress.md" 2>/dev/null)"
# G4: success returns 0
mkwt sp8; W=$(fq_wt_path sp8); RD=$RUNS/sp8; mkdir -p "$RD"; printf 'STEP 1: DONE q\n' > "$W/fq-progress.md"
fq_save_progress sp8 "$RD" 0; rc=$?
[ $rc = 0 ] && [ -f "$RD/progress.md" ] && ok || bad "G4 a plain save returned $rc"

# ---------- R3: never in a commit, a patch, the changed-file check or the gate ----------
# the model runner stages everything: the commit must still hold the Go file only, and the file stays on disk
mkwt cm1; W=$(fq_wt_path cm1)
printf 'package a\n\nfunc K() int { return 1 }\n' > "$W/internal/a/k.go"; printf 'STEP 1: FOUND k\n' > "$W/fq-progress.md"
stage_all cm1
fq_commit_draft cm1 "commit cm1"; rc=$?
[ $rc = 0 ] && ok || bad "R3 the commit failed (rc $rc): $(lastlog)"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/k.go" ] && ok || bad "R3 the commit holds: $(git -C "$W" show --name-only --format= HEAD | tr '\n' ' ')"
[ -f "$W/fq-progress.md" ] && ok || bad "R3 the commit removed the progress file"
# a progress file the base commit tracks, modified: nothing to commit (rc 3), never committed
mkwt cm2; W=$(fq_wt_path cm2)
printf 'seed\n' > "$W/fq-progress.md"; wgit cm2 add -f fq-progress.md; wgit cm2 commit -q -m seed; head0=$(git -C "$W" rev-parse HEAD)
printf 'changed\n' > "$W/fq-progress.md"; stage_all cm2
# G6: the worktree's HEAD holds fq-progress.md and the job's base (CUT_BASE) does not: refused with a reason, nothing committed
CUT_BASE=$(git -C "$REPO" rev-parse master)
fq_commit_draft cm2 "commit cm2"; rc=$?
[ $rc = 1 ] && [ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "G6 a HEAD that already holds fq-progress.md was not refused (rc $rc)"
case $COMMIT_WHY in *"already in the worktree's commits"*) ok ;; *) bad "G6 no clear reason for the HEAD case: '$COMMIT_WHY'" ;; esac
lastlog | grep -q "fq-progress.md is already in the worktree's commits and not in the base; not committed" && ok || bad "G6 the HEAD case was not logged: $(lastlog)"
# ... and when the base itself tracks the file (CUT_BASE = the seed commit), a modified one is left out: rc 3, never committed
CUT_BASE=$head0
fq_commit_draft cm2 "commit cm2"; rc=$?
[ $rc = 3 ] && [ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "R3 a modified progress file was committed or not seen as left out (rc $rc)"
CUT_BASE=
# G6: a reset of the progress file that fails refuses the commit (git is made to fail on that one command)
mkwt cm3; W=$(fq_wt_path cm3); head3=$(git -C "$W" rev-parse HEAD)
printf 'package a\n\nfunc K3() int { return 3 }\n' > "$W/internal/a/k3.go"; printf 'STEP 1: FOUND k3\n' > "$W/fq-progress.md"; stage_all cm3
fq_git_real=$(declare -f fq_git)
fq_git() { case " $* " in *" reset -q HEAD -- fq-progress.md "*) return 1 ;; esac; git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
fq_commit_draft cm3 "commit cm3"; rc=$?
[ $rc = 1 ] && [ "$(git -C "$W" rev-parse HEAD)" = "$head3" ] && ok || bad "G6 a failing reset of fq-progress.md did not refuse the commit (rc $rc)"
lastlog | grep -q "fq-progress.md could not be taken out of the index; not committed" && ok || bad "G6 the failed reset was not logged: $(lastlog)"
# ... and a reset that "succeeds" without taking the file out (it stays staged): refused as well
fq_git() { case " $* " in *" reset -q HEAD -- fq-progress.md "*) return 0 ;; esac; git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
printf 'package a\n\nfunc K3() int { return 3 }\n' > "$W/internal/a/k3.go"; stage_all cm3
fq_commit_draft cm3 "commit cm3"; rc=$?
[ $rc = 1 ] && [ "$(git -C "$W" rev-parse HEAD)" = "$head3" ] && ok || bad "G6 a progress file still staged did not refuse the commit (rc $rc)"
lastlog | grep -q "fq-progress.md is still in the index; not committed" && ok || bad "G6 the staged file was not logged: $(lastlog)"
eval "$fq_git_real"
fq_git -C "$W" diff --cached --quiet && ok || bad "G6 a refused commit left files staged"

# the changed-file check: the progress file alone is no change (also staged and then removed)
mkwt hc1; W=$(fq_wt_path hc1)
printf 'x\n' > "$W/fq-progress.md"
fq_has_changes hc1 "$S/none.log" && bad "R3 fq_has_changes counted the progress file" || ok
stage_all hc1; rm -f "$W/fq-progress.md"
fq_has_changes hc1 "$S/none.log" && bad "R3 fq_has_changes counted a staged-then-removed progress file" || ok
printf 'package a\n\nfunc M() {}\n' > "$W/internal/a/m.go"
fq_has_changes hc1 "$S/none.log" && ok || bad "R3 fq_has_changes missed a real change"

# the gate: a worktree that holds only the progress file passes
mkwt fg1; W=$(fq_wt_path fg1); printf 'STEP 1: DONE\n' > "$W/fq-progress.md"
fq_file_gate fg1 "$S/fg1.out" && ok || bad "R3 the file gate refused a worktree holding only the progress file: $(head -c 300 "$S/fg1.out")"

# the fix-test grader: the progress file is no change and not in the patch or the status file
mkwt gf1; W=$(fq_wt_path gf1); RDg=$RUNS/gf1; mkdir -p "$RDg"
printf 'seed\n' > "$W/fq-progress.md"; wgit gf1 add -f fq-progress.md; wgit gf1 commit -q -m seed
printf 'changed\n' > "$W/fq-progress.md"
out=$(fq_grade_fixtest gf1 internal/a TestX "$W" "$RDg" 2>&1)
case $out in *"no changes"*) ok ;; *) bad "R3 fq_grade_fixtest counted the progress file as a change: $out" ;; esac
nolines 'fq-progress' "R3 the progress file is in the grading patch or status" "$RDg/gf1.patch" "$RDg/gf1.status"

# the hunt checks' status section
mkwt hk1; W=$(fq_wt_path hk1); mkdir -p "$RUNS/hk1"
printf 'STEP 1: DONE\n' > "$W/fq-progress.md"; printf 'package a\n\nfunc N() {}\n' > "$W/internal/a/n.go"
fq_hunt_checks hk1 abcdef1 internal/a - - "$RUNS/hk1" "FOUND: x"
grep -q 'internal/a/n.go' "$RUNS/hk1/hk1.checks" && ok || bad "R3 the hunt checks lost the real change: $(cat "$RUNS/hk1/hk1.checks")"
nolines 'fq-progress' "R3 the hunt checks list the progress file" "$RUNS/hk1/hk1.checks"

echo "test-progress: $pass passed, $fail failed, $skipped skipped ($RUNNER; bash $BASH_VERSION)"
[ $fail -eq 0 ]
