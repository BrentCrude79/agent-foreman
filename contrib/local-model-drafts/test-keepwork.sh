#!/usr/bin/env bash
# Tests for CG-6 to CG-12: chain limit and pin, cut-off save, low-memory requeue, read-only review,
# game signal deferral, worktree cleanup retry, and committing a finished draft.
#   bash test-keepwork.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
# Builds a scratch repository in a temp folder; touches nothing else.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=${1:-$HERE/drafts-queue.sh}
LIB=${LIB:-$HERE/drafts-lib.sh}
PY=${DRAFTS_PYTHON:-python3}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
# Functions under test, taken from the runner and lib as written.
eval "$(sed -n '/^fq_continue() {/,/^}/p; /^fq_commit_draft() {/,/^}/p; /^fq_save_cutoff() {/,/^}/p; /^gate_check() {/,/^}/p; /^topup() {/,/^}/p; /^topup_start() {/,/^}/p; /^is_heavy_pkg()/p; /^fq_game_on()/p; /^now_epoch()/p' "$RUNNER")"
eval "$(sed -n '/^fq_git() {/p; /^fq_wt_git_ok() {/,/^}/p; /^fq_cleanup_wt() {/,/^}/p; /^fq_has_changes() {/,/^}/p; /^fq_review_ok() {/,/^}/p; /^fq_hunt_checks() {/,/^}/p' "$LIB")"
type fq_continue fq_commit_draft fq_save_cutoff gate_check topup fq_review_ok fq_hunt_checks fq_cleanup_wt > /dev/null 2>&1 || { echo "FAIL: a function under test was not found"; exit 1; }
REPO=$S/repo; ST=$S/st; QROOT=$S/q; BDIR=$S/b; T=$S/tools; LOGFILE=$S/unit.log; RUNS=$S/runs
mkdir -p "$REPO" "$ST" "$QROOT/done" "$BDIR" "$T" "$RUNS"
cp "$HERE/drafts_gate.py" "$T/"
export DRAFTS_WORKTREES="$REPO/.claude/worktrees" DRAFTS_GATE_LOG="$S/gate.log"
export DRAFTS_LIST_REFUSED_NAMES="$HERE/lists/refused-names.txt" DRAFTS_LIST_REFUSED_LITERALS="$HERE/lists/refused-literals.txt"
export DRAFTS_LIST_ALLOWED_LITERALS="$HERE/lists/allowed-literals.txt"
cat > "$T/drafts_enqueue.py" <<'EOF'
import sys
open(sys.argv[0] + ".calls", "a", encoding="utf-8").write(" ".join(sys.argv[1:]) + "\n")
EOF
CALLS=$T/drafts_enqueue.py.calls
fq_log() { echo "$*" >> "$LOGFILE"; }
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-$1"; }
lastlog() { tail -1 "$LOGFILE" 2>/dev/null; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config user.name t; g config user.email t@example.test; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$REPO/go.mod"
mkdir -p "$REPO/internal/a"; printf 'package a\n\nfunc A() int { return 1 }\n' > "$REPO/internal/a/a.go"
printf '/.claude/\n' > "$REPO/.gitignore"
g add -A; g commit -q -m base
echo "brief" > "$BDIR/b.md"; echo "report" > "$S/report.md"
mkwt() { g -c core.hooksPath=/dev/null worktree add -q -b "worker/cc-fq-$1" "$(fq_wt_path "$1")" HEAD 2>/dev/null; touch "$ST/run-cc-fq-$1-20261201-120000-capped.json"; }
cont() { fq_continue "$1" b.md 60 internal/a "$S/report.md" main; }
: > "$LOGFILE"
# CG-6: chain limit (default 3 in the runner; set here to pin the boundary) and pin preservation.
CONT_MAX=3
# n=3 is past the limit: not continued, with a clear log line saying the job is done (run_one has moved it to done/ before
# fq_continue runs), nothing enqueued.
mkwt dr-k3; cont dr-k3
lastlog | grep -q "chain limit" && lastlog | grep -q "done: not continued" && ! lastlog | grep -q "held" && ok || bad "CG-6 chain limit line should say the job is done, not held: $(lastlog)"
grep -q -- "--id dr-k3-k4" "$CALLS" 2>/dev/null && bad "CG-6 past-limit job enqueued" || ok
# a root job continues, and a pinned root keeps its pin in the continuation id.
mkwt dr-pin-b-1; W=$(fq_wt_path dr-pin-b-1); printf 'package a\n\nfunc P() int { return 9 }\n' > "$W/internal/a/p.go"
cont dr-pin-b-1
grep -q -- "--id dr-pin-b-1-k1 " "$CALLS" 2>/dev/null && ok || bad "CG-6 pinned continuation not enqueued as dr-pin-b-1-k1: $(lastlog)"
g rev-parse -q --verify drafts/draft-dr-pin-b-1 > /dev/null && ok || bad "CG-6 continuation branch missing"
[ -f "$BDIR/draft-dr-pin-b-1-k1.md" ] && ok || bad "CG-6 continuation brief missing"
# CG-7: a cut-off hunt job saves partial work on drafts-cut/<id>-<stamp>; a refused file fails the save.
mkwt cut1; W=$(fq_wt_path cut1); printf 'package a\n\nfunc C() int { return 3 }\n' > "$W/internal/a/cut.go"
fq_save_cutoff cut1 20261201-120000 && ok || bad "CG-7 cut-off save failed: $(lastlog)"
g rev-parse -q --verify drafts-cut/cut1-20261201-120000 > /dev/null && ok || bad "CG-7 drafts-cut branch missing"
[ "$(g show --name-only --format= drafts-cut/cut1-20261201-120000)" = "internal/a/cut.go" ] && ok || bad "CG-7 cut-off commit content"
[ -n "$(git -C "$W" status --porcelain -- internal/a/cut.go)" ] && ok || bad "CG-7 work not put back as uncommitted changes for grading"
mkwt cut2; W=$(fq_wt_path cut2); printf 'package a\n\nimport "os"\n\nfunc D() { _ = os.Unsetenv("X") }\n' > "$W/internal/a/bad.go"
if fq_save_cutoff cut2 20261201-120001; then bad "CG-7 refused cut-off save reported success"; else ok; fi
g rev-parse -q --verify drafts-cut/cut2-20261201-120001 > /dev/null 2>&1 && bad "CG-7 refused cut-off made a branch" || ok
# CG-8: exit 8 goes back to pending, with the low-memory log, and counts as no attempt.
printf '#!/bin/sh\necho "{\\"ok\\":true,\\"night\\":true,\\"away\\":true}"\nexit 0\n' > "$S/wgate.sh"
printf '#!/bin/sh\necho "Outcome: ok"\nexit 8\n' > "$S/run8.sh"; chmod +x "$S/wgate.sh" "$S/run8.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/grade.sh"; chmod +x "$S/grade.sh"
rm -rf "$S/q8" "$S/runs8"; mkdir -p "$S/q8/pending"
echo "low8 logtriage b.md abcdef1 40 internal/a - - - -" > "$S/q8/pending/1-0-20261201120000-low8.job"
DRAFTS_HOME="$S/h8" DRAFTS_ROOT="$S/q8" DRAFTS_RUNS="$S/runs8" DRAFTS_BRIEFS="$BDIR" DRAFTS_REPOS="main=$REPO" \
  DRAFTS_GATE="$S/wgate.sh" DRAFTS_RUN="$S/run8.sh" DRAFTS_GRADE="$S/grade.sh" DRAFTS_GATE_LOG="$S/gate.log" \
  DRAFTS_MAXLOOPS=1 DRAFTS_POLL=0 DRAFTS_RETRY=0 bash "$RUNNER" run --dry-run > "$S/low8.out" 2>&1
[ -f "$S/q8/pending/1-0-20261201120000-low8.job" ] && ok || bad "CG-8 exit 8 job not back in pending: $(ls "$S/q8/pending" "$S/q8/held" 2>/dev/null)"
grep -q "low memory / yield (exit 8): low8 goes back to pending" "$S/q8/queue.log" && ok || bad "CG-8 low-memory log missing: $(grep low8 "$S/q8/queue.log" 2>/dev/null)"
grep -q "no attempt counted" "$S/q8/queue.log" && ok || bad "CG-8 no-attempt log missing"
# CG-9: read-only review collection, all conditions and each refusal.
DRY=1
printf 'Outcome: ok\nVerdict: ACCEPT\n' > "$S/rev.log"
fq_review_ok rev1 0 "$S/rev.log" "$S/rev.log" && ok || bad "CG-9 clean review not collected"
printf 'Outcome: no_changes\nVerdict: HOLD\n' > "$S/rev.log"
fq_review_ok rev1 3 "$S/rev.log" "$S/rev.log" && ok || bad "CG-9 rc 3 no_changes review not collected"
printf 'Outcome: ok\nVerdict: ACCEPT\n' > "$S/rev.log"
fq_review_ok rev1 1 "$S/rev.log" "$S/rev.log" && bad "CG-9 rc 1 review collected" || ok
printf 'Outcome: error\nVerdict: ACCEPT\n' > "$S/rev.log"
fq_review_ok rev1 0 "$S/rev.log" "$S/rev.log" && bad "CG-9 bad Outcome review collected" || ok
printf 'Outcome: ok\nAPI error: boom\nVerdict: ACCEPT\n' > "$S/rev.log"
fq_review_ok rev1 0 "$S/rev.log" "$S/rev.log" && bad "CG-9 API error review collected" || ok
printf 'Outcome: ok\n' > "$S/rev.log"
fq_review_ok rev1 0 "$S/rev.log" "$S/rev.log" && bad "CG-9 verdict-less review collected" || ok
printf 'CHANGES\nOutcome: ok\nVerdict: ACCEPT\n' > "$S/rev.log"
fq_review_ok rev1 0 "$S/rev.log" "$S/rev.log" && bad "CG-9 changed review collected" || ok
DRY=0
# CG-10: game signal parsing, top-up deferral, hunt replay deferral.
printf '#!/bin/sh\necho "{\\"ok\\":false,\\"night\\":true,\\"away\\":true,\\"game\\":\\"Steam game\\"}"\nexit 8\n' > "$S/gamegate.sh"; chmod +x "$S/gamegate.sh"
DRAFTS_GATE="$S/gamegate.sh" gate_check; [ "$GATE_GAME" = 1 ] && [ "$GATE_OPEN" = 0 ] && ok || bad "CG-10 game gate not read: GAME=$GATE_GAME OPEN=$GATE_OPEN"
printf '#!/bin/sh\necho "{\\"ok\\":true,\\"night\\":true,\\"away\\":true,\\"game\\":\\"\\"}"\nexit 0\n' > "$S/cleargate.sh"; chmod +x "$S/cleargate.sh"
DRAFTS_GATE="$S/cleargate.sh" gate_check; [ "$GATE_GAME" = 0 ] && [ "$GATE_OPEN" = 1 ] && ok || bad "CG-10 clear gate read as game: GAME=$GATE_GAME OPEN=$GATE_OPEN"
unset DRAFTS_GATE
GATE_GAME=1; GATE_NIGHT=1; GATE_AWAY=1; topup && bad "CG-10 top-up ran on game signal" || ok
grep -q "top-up: game signal on" "$LOGFILE" && ok || bad "CG-10 top-up game log missing"
GATE_GAME=0
mkdir -p "$RUNS/hunt1"; GATE_GAME=1 fq_hunt_checks hunt1 abcdef1 internal/a - - "$RUNS/hunt1" "FOUND: x"
grep -q "deferred: game signal on" "$RUNS/hunt1/hunt1.checks" && ok || bad "CG-10 hunt replay not deferred: $(cat "$RUNS/hunt1/hunt1.checks" 2>/dev/null)"
GATE_GAME=0
# CG-11: a failed worktree remove is retried once; a dead folder is deleted only under the prefix.
DRY=0
removes=0
fq_git() { if [ "$1" = -C ] && [ "$3" = worktree ] && [ "$4" = remove ]; then removes=$((removes + 1)); [ "$removes" -ge 2 ] && return 0 || return 1; fi; return 0; }
fq_cleanup_wt retry1; [ "$removes" = 2 ] && ok || bad "CG-11 worktree remove not retried once: removes=$removes"
fq_git() { return 1; }
mkdir -p "$REPO/.claude/worktrees/cc-fq-dead1"
fq_cleanup_wt dead1; [ ! -d "$REPO/.claude/worktrees/cc-fq-dead1" ] && ok || bad "CG-11 dead checkout under prefix not deleted"
mkdir -p "$S/outside"; fq_wt_path() { echo "$S/outside"; }
fq_cleanup_wt outside1; [ -d "$S/outside" ] && ok || bad "CG-11 dead checkout outside prefix was deleted"
grep -q "outside the worktree prefix" "$LOGFILE" && ok || bad "CG-11 outside-prefix log missing"
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-$1"; }
# CG-12: commit leaves coverage outputs and the progress file out; staged-set change refuses.
eval "$(sed -n '/^fq_git() {/p; /^fq_wt_git_ok() {/,/^}/p' "$LIB")"
mkwt c12; W=$(fq_wt_path c12); head0=$(git -C "$W" rev-parse HEAD)
printf 'package a\n\nfunc K() int { return 1 }\n' > "$W/internal/a/k.go"
printf 'cover\n' > "$W/internal/a/x.out"; printf 'prog\n' > "$W/fq-progress.md"
fq_commit_draft c12 "commit c12" && ok || bad "CG-12 clean commit failed: $(lastlog)"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/k.go" ] && ok || bad "CG-12 commit content: $(git -C "$W" show --name-only --format= HEAD)"
[ -f "$W/internal/a/x.out" ] && [ -f "$W/fq-progress.md" ] && ok || bad "CG-12 coverage or progress file was committed or removed"
DRY=1   # the FQ_COMMIT_HOOK test seam is honoured in dry/test mode only (K3)
mkwt c12b; W=$(fq_wt_path c12b); head0=$(git -C "$W" rev-parse HEAD)
printf 'package a\n\nfunc L() int { return 2 }\n' > "$W/internal/a/l.go"
FQ_COMMIT_HOOK='printf "package a\n\nfunc M() int { return 3 }\n" > "$(fq_wt_path c12b)/internal/a/m.go"' fq_commit_draft c12b "commit c12b" && bad "CG-12 staged change after gate was committed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "CG-12 refused commit still committed"
grep -q "staged file set changed after the gate judged it" "$LOGFILE" && ok || bad "CG-12 staged-change log missing: $(lastlog)"
DRY=0
mkwt c12c; W=$(fq_wt_path c12c); head0=$(git -C "$W" rev-parse HEAD)
printf 'package a\n\nimport "os"\n\nfunc N() { _ = os.Unsetenv("X") }\n' > "$W/internal/a/n.go"
fq_commit_draft c12c "commit c12c" && bad "CG-12 gate-refused file was committed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "CG-12 gate-refused commit landed"
echo "test-keepwork: $pass passed, $fail failed ($RUNNER)"
[ $fail -eq 0 ]
