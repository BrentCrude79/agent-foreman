#!/usr/bin/env bash
# Tests for the F2 fix items K1-K11 (draft commit, cut-off save, read-only review, game deferral, cleanup).
#   bash test-commitfix.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
# Builds a scratch repository in a temp folder; touches nothing else.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=${1:-$HERE/drafts-queue.sh}
LIB=${LIB:-$HERE/drafts-lib.sh}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
eval "$(sed -n '/^fq_commit_draft() {/,/^}/p; /^fq_save_cutoff() {/,/^}/p; /^fq_continue() {/,/^}/p; /^run_one() {/,/^}/p; /^gate_check() {/,/^}/p' "$RUNNER")"
eval "$(sed -n '/^fq_git() {/p; /^fq_wt_git_ok() {/,/^}/p; /^fq_cleanup_wt() {/,/^}/p; /^fq_has_changes() {/,/^}/p; /^fq_review_ok() {/,/^}/p; /^fq_hunt_checks() {/,/^}/p' "$LIB")"
type fq_commit_draft fq_save_cutoff fq_continue run_one fq_cleanup_wt fq_review_ok fq_has_changes > /dev/null 2>&1 || { echo "FAIL: a function under test was not found"; exit 1; }
REPO=$S/repo; ST=$S/st; QROOT=$S/q; BDIR=$S/b; T=$S/tools; LOGFILE=$S/unit.log; RUNS=$S/runs
mkdir -p "$REPO" "$ST" "$QROOT/pending" "$QROOT/running" "$QROOT/done" "$QROOT/held" "$BDIR" "$T" "$RUNS"
cp "$HERE/drafts_gate.py" "$T/"
export DRAFTS_WORKTREES="$REPO/.claude/worktrees" DRAFTS_GATE_LOG="$S/gate.log"
export DRAFTS_LIST_REFUSED_NAMES="$HERE/lists/refused-names.txt" DRAFTS_LIST_REFUSED_LITERALS="$HERE/lists/refused-literals.txt"
export DRAFTS_LIST_ALLOWED_LITERALS="$HERE/lists/allowed-literals.txt"
fq_log() { echo "$*" >> "$LOGFILE"; }
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-$1"; }
lastlog() { tail -1 "$LOGFILE" 2>/dev/null; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config user.name t; g config user.email t@example.test; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$REPO/go.mod"
mkdir -p "$REPO/internal/a"; printf 'package a\n\nfunc A() int { return 1 }\n' > "$REPO/internal/a/a.go"
printf 'tracked\n' > "$REPO/tracked.out"
printf '/.claude/\n' > "$REPO/.gitignore"
g add -A; g commit -q -m base
echo "brief" > "$BDIR/b.md"; echo "report" > "$S/report.md"
mkwt() { g -c core.hooksPath=/dev/null worktree add -q -b "worker/cc-fq-$1" "$(fq_wt_path "$1")" HEAD 2>/dev/null; }
: > "$LOGFILE"
# K1: a file rewritten after the gate (hook, dry mode) is refused and unstaged.
DRY=1; mkwt k1a; W=$(fq_wt_path k1a); head0=$(git -C "$W" rev-parse HEAD)
printf 'package a\n\nfunc K1() int { return 1 }\n' > "$W/internal/a/k1.go"
FQ_COMMIT_HOOK='printf "package a\n\nfunc K1() int { return 2 }\n" > "$(fq_wt_path k1a)/internal/a/k1.go"' fq_commit_draft k1a "commit k1a" && bad "K1 rewritten-after-gate commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K1 rewritten-after-gate still committed"
grep -q "staged file set changed after the gate judged it" "$LOGFILE" && ok || bad "K1 rewrite log missing: $(lastlog)"
# K1: an untracked file added after the gate is refused.
mkwt k1b; W=$(fq_wt_path k1b); head0=$(git -C "$W" rev-parse HEAD)
printf 'package a\n\nfunc K1b() int { return 1 }\n' > "$W/internal/a/k1b.go"
FQ_COMMIT_HOOK='printf "package a\n\nfunc K1new() int { return 3 }\n" > "$(fq_wt_path k1b)/internal/a/new.go"' fq_commit_draft k1b "commit k1b" && bad "K1 untracked-after-gate commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K1 untracked-after-gate still committed"
# K1: a tracked clean .out file and an untracked .out stay out; the clean change commits.
DRY=0; mkwt k1c; W=$(fq_wt_path k1c)
printf 'package a\n\nfunc K1c() int { return 1 }\n' > "$W/internal/a/k1c.go"
printf 'cover\n' > "$W/internal/a/x.out"
fq_commit_draft k1c "commit k1c" && ok || bad "K1 clean commit with .out files failed: $(lastlog)"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/k1c.go" ] && ok || bad "K1 commit content: $(git -C "$W" show --name-only --format= HEAD)"
[ -f "$W/tracked.out" ] && [ -f "$W/internal/a/x.out" ] && ok || bad "K1 .out files removed"
# K2: a staged symlink is refused.
mkwt k2a; W=$(fq_wt_path k2a); head0=$(git -C "$W" rev-parse HEAD)
ln -s a.go "$W/internal/a/link.go"
printf 'package a\n\nfunc K2() int { return 1 }\n' > "$W/internal/a/k2.go"
fq_commit_draft k2a "commit k2a" && bad "K2 symlink commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K2 symlink still committed"
grep -q "symlink or gitlink" "$LOGFILE" && ok || bad "K2 symlink log missing: $(lastlog)"
# K2: a staged .gitmodules is refused.
mkwt k2b; W=$(fq_wt_path k2b); head0=$(git -C "$W" rev-parse HEAD)
printf '[submodule "x"]\n' > "$W/.gitmodules"
printf 'package a\n\nfunc K2b() int { return 1 }\n' > "$W/internal/a/k2b.go"
fq_commit_draft k2b "commit k2b" && bad "K2 .gitmodules commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K2 .gitmodules still committed"
# K3: with DRY=0 the hook is ignored, so the commit lands without the hook file.
DRY=0; mkwt k3; W=$(fq_wt_path k3)
printf 'package a\n\nfunc K3() int { return 1 }\n' > "$W/internal/a/k3.go"
FQ_COMMIT_HOOK='printf "package a\n\nfunc K3hook() int { return 9 }\n" > "$(fq_wt_path k3)/internal/a/hook.go"' fq_commit_draft k3 "commit k3" && ok || bad "K3 DRY=0 commit failed: $(lastlog)"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/k3.go" ] && ok || bad "K3 hook file was committed: $(git -C "$W" show --name-only --format= HEAD)"
DRY=1
# K4/K8/K9 harness: stub the run_one helpers, record calls in $S/order.
: > "$S/order"
fq_run_job() { printf 'CHANGES\nOutcome: ok\nVerdict: ACCEPT\n' > "$6"; return 0; }
fq_has_changes() { return 0; }
fq_cleanup_wt() { echo "cleanup $1" >> "$S/order"; return 0; }
hold_file() { echo "hold $*"; echo "hold $*" >> "$S/order"; return 0; }
fq_got() { echo ok; }
gatelines() { echo 1; }
fq_file_gate() { return 0; }
fq_sleep() { return 0; }
requeue_job() { echo "requeue $1" >> "$S/order"; return 0; }
repo_path() { echo "$REPO"; }
repo_win() { echo "$REPO"; }
finalize_grader() { return 0; }
fq_grade_cmd() { echo "grade $*" >> "$S/order"; return 0; }
fq_lowprio() { return 0; }
fq_hunt_checks() { echo "huntchecks $*" >> "$S/order"; return 0; }
cover_json_for() { echo "$RUNS/$1/cover.json"; }
fq_continue() { return 0; }
runjob1() { J_id=$1; J_kind=$2; J_brief=b.md; J_base=abcdef1; J_turns=40; J_pkg=internal/a; J_other=-; J_tags=-; J_files=-; J_re=-; J_repo=main; run_one "1-0-20261201120000-$1.job"; }
# K4: a changed non-draft logtriage job is held by fq_review_ok, not collected.
: > "$S/order"; : > "$LOGFILE"
runjob1 revchg logtriage
grep -q "hold .*read-only review held: changes in the worktree" "$S/order" && ok || bad "K4 changed review not held: $(cat "$S/order")"
# K5: last Outcome wins; verdict must be in the final message, with text after FOUND:.
eval "$(sed -n '/^fq_has_changes() {/,/^}/p' "$LIB")"
DRY=1
printf 'Outcome: ok\nOutcome: error\nVerdict: ACCEPT\n' > "$S/k5.log"
fq_review_ok k5 0 "$S/k5.log" "$S/k5.log" && bad "K5 last Outcome error was collected" || ok
printf 'Outcome: ok\nVerdict: ACCEPT\n---\nfinal text only\n' > "$S/k5.log"
fq_review_ok k5 0 "$S/k5.log" "$S/k5.log" && bad "K5 verdict before --- was collected" || ok
printf 'Outcome: ok\n---\nVerdict: ACCEPT\n' > "$S/k5.log"
fq_review_ok k5 0 "$S/k5.log" "$S/k5.log" && ok || bad "K5 verdict in final message not collected"
printf 'Outcome: ok\n---\nFOUND:\n' > "$S/k5.log"
fq_review_ok k5 0 "$S/k5.log" "$S/k5.log" && bad "K5 empty FOUND collected" || ok
printf 'Outcome: ok\n---\nFOUND: bug\n' > "$S/k5.log"
fq_review_ok k5 0 "$S/k5.log" "$S/k5.log" && ok || bad "K5 FOUND with text not collected"
printf 'Outcome: ok\n---\nthe API error was mentioned\nVerdict: ACCEPT\n' > "$S/k5.log"
fq_review_ok k5 0 "$S/k5.log" "$S/k5.log" && ok || bad "K5 API error in final message held the review"
# K6: missing worktree and bad .git return 1, never saved or no-changes.
DRY=0
: > "$LOGFILE"; fq_save_cutoff nosuchwt 20261201-120000 && bad "K6 missing worktree reported success" || ok
grep -q "not saved" "$LOGFILE" && ok || bad "K6 missing worktree log: $(lastlog)"
mkwt k6; W=$(fq_wt_path k6); gd=$(cat "$W/.git"); printf 'gitdir: %s\n' "$S/evil" > "$W/.git"
fq_save_cutoff k6 20261201-120000 && bad "K6 bad .git reported success" || ok
grep -q "not saved" "$LOGFILE" && ok || bad "K6 bad .git log: $(lastlog)"
printf '%s\n' "$gd" > "$W/.git"
# K7: a branch write failure logs the full sha and keeps the worker branch.
real_fq_git() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
fq_git() { case "$*" in *' branch '*|*' branch'*) return 1 ;; esac; real_fq_git "$@"; }
mkwt k7; W=$(fq_wt_path k7); printf 'package a\n\nfunc K7() int { return 1 }\n' > "$W/internal/a/k7.go"
fq_save_cutoff k7 20261201-120000 && bad "K7 branch failure reported success" || ok
grep -Eq 'branch write failed for commit [0-9a-f]{40}' "$LOGFILE" && ok || bad "K7 full sha log missing: $(lastlog)"
g rev-parse -q --verify "refs/heads/worker/cc-fq-k7" > /dev/null && ok || bad "K7 worker branch was deleted"
eval "$(sed -n '/^fq_git() {/p' "$LIB")"
# K7: a second save with the same stamp uses a -2 suffix, never overwriting.
mkwt k7b; W=$(fq_wt_path k7b); printf 'package a\n\nfunc K7b() int { return 1 }\n' > "$W/internal/a/k7b.go"
fq_save_cutoff k7b 20261201-120000 && ok || bad "K7 first save failed: $(lastlog)"
fq_save_cutoff k7b 20261201-120000 && ok || bad "K7 second save failed: $(lastlog)"
g rev-parse -q --verify "refs/heads/drafts-cut/k7b-20261201-120000" > /dev/null && ok || bad "K7 first cut branch missing"
g rev-parse -q --verify "refs/heads/drafts-cut/k7b-20261201-120000-2" > /dev/null && ok || bad "K7 -2 cut branch missing"
# K8: game on before the hunt replay requeues, keeping the worktree.
: > "$S/order"; N=0; gatelines() { N=$((N + 1)); echo $N; }
gate_check() { GATE_GAME=1; return 0; }
runjob1 hunt1 hunt
grep -q "^requeue" "$S/order" && ok || bad "K8 hunt game not requeued: $(cat "$S/order")"
grep -q "huntchecks" "$S/order" && bad "K8 hunt replay ran on game signal" || ok
grep -q "^cleanup" "$S/order" && bad "K8 hunt worktree cleaned on game signal" || ok
# K8: game on before the grader requeues, keeping the worktree.
: > "$S/order"; N=0
runjob1 cov1 cover
grep -q "^requeue" "$S/order" && ok || bad "K8 grader game not requeued: $(cat "$S/order")"
grep -q "^grade" "$S/order" && bad "K8 grader ran on game signal" || ok
# K8: cmd_run re-tests the game flag after its second gate_check.
sed -n '/^cmd_run() {/,/^}/p' "$RUNNER" | awk '/gate_check/ { n++ } n>=2 && /GATE_GAME/ { f=1 } /pick_job/ { exit } END { exit !f }' && ok || bad "K8 cmd_run second gate has no game re-test"
# K9: exit 8 saves before cleanup.
fq_run_job() { return 8; }
fq_save_cutoff() { echo "save $1" >> "$S/order"; return 0; }
: > "$S/order"
runjob1 low8 logtriage
[ "$(head -1 "$S/order")" = "save low8" ] && ok || bad "K9 exit 8 did not save first: $(cat "$S/order")"
grep -q "^cleanup" "$S/order" && ok || bad "K9 exit 8 cleanup missing"
grep -q "^requeue" "$S/order" && ok || bad "K9 exit 8 not requeued"
# K10: a dead folder is pruned after removal, and failures return non-zero; a nested folder is left alone.
DRY=0
eval "$(sed -n '/^fq_git() {/p; /^fq_wt_git_ok() {/,/^}/p; /^fq_cleanup_wt() {/,/^}/p' "$LIB")"
pruned=0
fq_git() { case "$*" in *' worktree remove '*|*' branch -D '* ) return 1 ;; *prune*) pruned=1; return 0 ;; *) return 0 ;; esac; }
mkdir -p "$REPO/.claude/worktrees/cc-fq-dead9"
if fq_cleanup_wt dead9; then bad "K10 cleanup reported success though branch failed" || true; else ok; fi
[ ! -d "$REPO/.claude/worktrees/cc-fq-dead9" ] && ok || bad "K10 dead folder not removed"
[ "$pruned" = 1 ] && ok || bad "K10 prune not run after dead-folder removal"
mkdir -p "$REPO/.claude/worktrees/cc-fq-sub/deep"
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-sub/deep"; }
fq_cleanup_wt deep; [ -d "$REPO/.claude/worktrees/cc-fq-sub/deep" ] && ok || bad "K10 nested folder was removed"
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-$1"; }
# K11: a failing git status counts as changes; CONT_MAX out of range warns and defaults.
eval "$(sed -n '/^fq_has_changes() {/,/^}/p' "$LIB")"
fq_wt_git_ok() { return 0; }
fq_git() { return 1; }
fq_has_changes k11 "$S/k5.log" && ok || bad "K11 failing status counted as no changes"
DRY=1
grep -q "DRAFTS_CHAIN_MAX must be a positive integer up to 99" "$RUNNER" && grep -q "CONT_MAX=3" "$RUNNER" && ok || bad "K11 CONT_MAX 1-99 check missing"
grep -q 'crc' "$RUNNER" && grep -Eq '^  local .*crc=' "$RUNNER" && ok || bad "K11 crc not local in fq_continue"
echo "test-commitfix: $pass passed, $fail failed ($RUNNER)"
[ $fail -eq 0 ]
