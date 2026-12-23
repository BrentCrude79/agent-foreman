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
S=$(mktemp -d); S=$(cd "$S" && pwd -P); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"

# The functions under test, taken from the runner and the lib as written.
eval "$(sed -n '/^fq_commit_draft() {/,/^}/p' "$RUNNER")"
eval "$(sed -n -e '/^fq_git() {/p' -e '/^fq_wt_path() {/p' -e '/^fq_wt_git_ok() {/,/^}/p' -e '/^fq_progress_section() {/,/^}/p' \
  -e '/^fq_progress_brief() {/,/^}/p' -e '/^fq_progress_unstage() {/,/^}/p' -e '/^fq_save_progress() {/,/^}/p' \
  -e '/^fq_has_changes() {/,/^}/p' -e '/^fq_run_job() {/,/^}/p' -e '/^fq_hunt_checks() {/,/^}/p' -e '/^fq_file_gate() {/,/^}/p' \
  -e '/^fq_grade_fixtest() {/,/^}/p' "$LIB")"
type fq_commit_draft fq_git fq_wt_path fq_wt_git_ok fq_progress_section fq_progress_brief fq_progress_unstage fq_save_progress \
  fq_has_changes fq_run_job fq_hunt_checks fq_file_gate fq_grade_fixtest > /dev/null 2>&1 || { echo "FAIL: a function under test was not found"; exit 1; }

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
runjob rj3-rpt b.md
[ "$(grep '^sent: ' "$S/stub.log")" = "sent: $BDIR/b.md" ] && ok || bad "R1 a report-only job got the progress section: $(cat "$S/stub.log")"
runjob rj4 own.md
[ "$(grep '^sent: ' "$S/stub.log")" = "sent: $BDIR/own.md" ] && [ ! -e "$RUNS/rj4/brief-sent.md" ] && ok || bad "R1 a brief that names the file got a second section: $(cat "$S/stub.log")"

# ---------- R2: the copy after a run ----------
# the size cap: 250000 bytes in, 200000 out; the original is gone, unstaged, and no .tmp is left
mkwt sp1; W=$(fq_wt_path sp1); RD=$RUNS/sp1; mkdir -p "$RD"
yes 0123456789abcdefghijklmnopqrstuvwxyz | head -c 250000 > "$W/fq-progress.md"; cp "$W/fq-progress.md" "$S/sp1.orig"
stage_all sp1
fq_save_progress sp1 "$RD" 0; rc=$?
[ $rc = 0 ] && ok || bad "R2 fq_save_progress rc $rc"
[ "$(wc -c < "$RD/progress.md" | tr -d ' ')" = 200000 ] && ok || bad "R2 the copy is $(wc -c < "$RD/progress.md" | tr -d ' ') bytes, not 200000"
head -c 200000 "$S/sp1.orig" | cmp -s - "$RD/progress.md" && ok || bad "R2 the copy is not the first 200000 bytes"
[ ! -e "$W/fq-progress.md" ] && [ ! -e "$RD/progress.md.tmp" ] && ok || bad "R2 the original or the .tmp file is still there"
git -C "$W" status --porcelain | grep -q progress && bad "R2 the removed progress file still shows in git status (staged by the model runner)" || ok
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
  echo OLD > "$RD/progress.md"
  fq_save_progress sp2 "$RD" $r
  [ "$(cat "$RD/progress.md" 2>/dev/null)" = OLD ] && ok || bad "R2 exit $r (never started) dropped the earlier copy"
done
rm -f "$RD/progress.md"

# a symlink is removed, never copied or followed
mkwt sp3; W=$(fq_wt_path sp3); RD=$RUNS/sp3; mkdir -p "$RD"
printf 'secret outside the worktree\n' > "$S/outside.txt"
ln -s "$S/outside.txt" "$W/fq-progress.md" 2>/dev/null
if [ -L "$W/fq-progress.md" ]; then
  stage_all sp3
  fq_save_progress sp3 "$RD" 0
  [ ! -e "$RD/progress.md" ] && ok || bad "R2 a symlinked progress file was copied: $(cat "$RD/progress.md")"
  [ ! -L "$W/fq-progress.md" ] && [ ! -e "$W/fq-progress.md" ] && [ "$(cat "$S/outside.txt")" = "secret outside the worktree" ] && ok || bad "R2 the symlink was not removed alone"
  git -C "$W" status --porcelain | grep -q progress && bad "R2 the removed symlink still shows in git status" || ok
  lastlog | grep -q "was a symlink" && ok || bad "R2 the symlink was not logged: $(lastlog)"
else
  echo "note: this system makes no symlinks here; the symlink case is not exercised"; ok; ok; ok; ok
fi
# a worktree folder that is itself a symlink is left alone
mkdir -p "$S/realwt" "$REPO/.claude/worktrees"; printf 'STEP 1: DONE x\n' > "$S/realwt/fq-progress.md"
ln -s "$S/realwt" "$(fq_wt_path sp4)" 2>/dev/null
if [ -L "$(fq_wt_path sp4)" ]; then
  fq_save_progress sp4 "$RUNS/sp4" 0
  [ -f "$S/realwt/fq-progress.md" ] && [ ! -e "$RUNS/sp4/progress.md" ] && ok || bad "R2 a symlinked worktree folder was read or its file removed"
  lastlog | grep -q "worktree folder is a symlink" && ok || bad "R2 the symlinked worktree was not logged: $(lastlog)"
else
  echo "note: this system makes no symlinks here; the symlinked-folder case is not exercised"; ok; ok
fi

# a failed copy: the original stays, a line is logged, nothing is half-written
mkwt sp5; W=$(fq_wt_path sp5); RD=$RUNS/sp5; mkdir -p "$RD/progress.md.tmp"
printf 'STEP 1: FOUND y\n' > "$W/fq-progress.md"
fq_save_progress sp5 "$RD" 0; rc=$?
[ $rc = 0 ] && [ -f "$W/fq-progress.md" ] && [ ! -e "$RD/progress.md" ] && ok || bad "R2 a failed copy removed the original or wrote a copy (rc $rc)"
lastlog | grep -q "could not copy fq-progress.md" && ok || bad "R2 a failed copy was not logged: $(lastlog)"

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
fq_commit_draft cm2 "commit cm2"; rc=$?
[ $rc = 3 ] && [ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "R3 a modified progress file was committed or not seen as left out (rc $rc)"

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
grep -q 'fq-progress' "$RDg/gf1.patch" "$RDg/gf1.status" 2>/dev/null && bad "R3 the progress file is in the grading patch or status" || ok

# the hunt checks' status section
mkwt hk1; W=$(fq_wt_path hk1); mkdir -p "$RUNS/hk1"
printf 'STEP 1: DONE\n' > "$W/fq-progress.md"; printf 'package a\n\nfunc N() {}\n' > "$W/internal/a/n.go"
fq_hunt_checks hk1 abcdef1 internal/a - - "$RUNS/hk1" "FOUND: x"
grep -q 'internal/a/n.go' "$RUNS/hk1/hk1.checks" && ok || bad "R3 the hunt checks lost the real change: $(cat "$RUNS/hk1/hk1.checks")"
grep -q 'fq-progress' "$RUNS/hk1/hk1.checks" && bad "R3 the hunt checks list the progress file" || ok

echo "test-progress: $pass passed, $fail failed ($RUNNER)"
[ $fail -eq 0 ]
