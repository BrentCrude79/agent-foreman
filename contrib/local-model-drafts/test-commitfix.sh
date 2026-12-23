#!/usr/bin/env bash
# Tests for the F2 fix items K1-K11 (draft commit, cut-off save, read-only review, game deferral, cleanup) and the
# finishing items G1 (excluded-only tree) and G5 (behaviour, not source text).
#   bash test-commitfix.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
# Builds a scratch repository in a temp folder; touches nothing else.
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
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
# Functions under test, taken from the runner and the lib as written.
eval "$(sed -n '/^fq_commit_draft() {/,/^}/p; /^fq_save_cutoff() {/,/^}/p; /^fq_continue() {/,/^}/p; /^defer_for_game() {/,/^}/p; /^run_one() {/,/^}/p; /^gate_check() {/,/^}/p; /^cont_max_value() {/,/^}/p' "$RUNNER")"
eval "$(sed -n '/^fq_git() {/p; /^fq_wt_git_ok() {/,/^}/p; /^fq_cleanup_wt() {/,/^}/p; /^fq_has_changes() {/,/^}/p; /^fq_review_ok() {/,/^}/p; /^fq_hunt_checks() {/,/^}/p; /^fq_grade_fixtest() {/,/^}/p; /^fq_verdict() {/,/^}/p; /^fq_grade_wait() {/,/^}/p' "$LIB")"
type fq_commit_draft fq_save_cutoff fq_continue defer_for_game run_one gate_check cont_max_value fq_cleanup_wt fq_review_ok fq_has_changes fq_hunt_checks fq_grade_fixtest fq_verdict fq_grade_wait > /dev/null 2>&1 || { echo "FAIL: a function under test was not found"; exit 1; }
REPO=$S/repo; ST=$S/st; QROOT=$S/q; BDIR=$S/b; T=$S/tools; LOGFILE=$S/unit.log; RUNS=$S/runs
# Variables the functions above read (the runner sets them at its top; this file runs under set -u).
DEFAULT_REPO=main; AGENT=main; RETRY=0; EMPTY=0; STOPNOW=0; CONT_MAX=3; DRY=0; GATE_GAME=0
mkdir -p "$REPO" "$ST" "$QROOT/pending" "$QROOT/running" "$QROOT/done" "$QROOT/held" "$BDIR" "$T" "$RUNS"
cp "$HERE/drafts_gate.py" "$T/"
cat > "$T/drafts_enqueue.py" <<'EOF'
import sys
open(sys.argv[0] + ".calls", "a", encoding="utf-8").write(" ".join(sys.argv[1:]) + "\n")
EOF
CALLS=$T/drafts_enqueue.py.calls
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
mkwtc() { mkwt "$1"; touch "$ST/run-cc-fq-$1-20261201-120000-capped.json"; }   # with the capped mark fq_continue looks for
gof() { printf 'package a\n\nfunc %s() int { return %s }\n' "$2" "$3" > "$1"; }   # file, func name, value
idxclean() { git -C "$1" diff --cached --quiet; }
cont() { fq_continue "$1" b.md 60 internal/a "$S/report.md" main; }
real_fq_git() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
: > "$LOGFILE"

# ---------- K1: the commit is what the gate judged ----------
# a file rewritten after the gate (the hook runs in dry/test mode only) is refused, and nothing stays staged
DRY=1; mkwt k1a; W=$(fq_wt_path k1a); head0=$(git -C "$W" rev-parse HEAD)
gof "$W/internal/a/k1.go" K1 1
FQ_COMMIT_HOOK='printf "package a\n\nfunc K1() int { return 2 }\n" > "$(fq_wt_path k1a)/internal/a/k1.go"' fq_commit_draft k1a "commit k1a" && bad "K1 rewritten-after-gate commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K1 rewritten-after-gate still committed"
idxclean "$W" && ok || bad "K1 rewritten-after-gate left files staged"
grep -q "staged file set changed after the gate judged it" "$LOGFILE" && ok || bad "K1 rewrite log missing: $(lastlog)"
# an untracked file added after the gate is refused
mkwt k1b; W=$(fq_wt_path k1b); head0=$(git -C "$W" rev-parse HEAD)
gof "$W/internal/a/k1b.go" K1b 1
FQ_COMMIT_HOOK='printf "package a\n\nfunc K1new() int { return 3 }\n" > "$(fq_wt_path k1b)/internal/a/new.go"' fq_commit_draft k1b "commit k1b" && bad "K1 untracked-after-gate commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K1 untracked-after-gate still committed"
idxclean "$W" && ok || bad "K1 untracked-after-gate left files staged"
# excluded files stay out and are never staged-then-unstaged: a modified tracked .out, an untracked .out and the progress file
DRY=0; mkwt k1c; W=$(fq_wt_path k1c)
gof "$W/internal/a/k1c.go" K1c 1
printf 'cover\n' > "$W/internal/a/x.out"; printf 'changed\n' > "$W/tracked.out"; printf 'prog\n' > "$W/fq-progress.md"
fq_commit_draft k1c "commit k1c" && ok || bad "K1 clean commit with .out files failed: $(lastlog)"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/k1c.go" ] && ok || bad "K1 commit content: $(git -C "$W" show --name-only --format= HEAD)"
[ -f "$W/internal/a/x.out" ] && [ -f "$W/fq-progress.md" ] && [ "$(cat "$W/tracked.out")" = changed ] && ok || bad "K1 .out files removed or reverted"
# a tracked CLEAN .out file does not turn into a staged deletion (P2-2)
mkwt k1d; W=$(fq_wt_path k1d)
gof "$W/internal/a/k1d.go" K1d 1
fq_commit_draft k1d "commit k1d" && ok || bad "K1 commit with a tracked clean .out failed: $(lastlog)"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/k1d.go" ] && ok || bad "K1 tracked clean .out changed the commit: $(git -C "$W" show --name-status --format= HEAD | tr '\n' ' ')"
git -C "$W" cat-file -e HEAD:tracked.out 2>/dev/null && ok || bad "K1 tracked .out was deleted in the commit"
# nothing but excluded files: nothing to commit (return 3), no commit
mkwt k1e; W=$(fq_wt_path k1e); head0=$(git -C "$W" rev-parse HEAD)
printf 'cover\n' > "$W/x.out"
fq_commit_draft k1e "commit k1e"; [ $? -eq 3 ] && ok || bad "K1 excluded-only tree did not return 3"
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K1 excluded-only tree was committed"

# ---------- K2: no symlink, gitlink, .gitmodules or .gitattributes ----------
mkwt k2a; W=$(fq_wt_path k2a); head0=$(git -C "$W" rev-parse HEAD)
if ln -s a.go "$W/internal/a/link.go" 2>/dev/null && [ -L "$W/internal/a/link.go" ]; then
  gof "$W/internal/a/k2.go" K2 1
  fq_commit_draft k2a "commit k2a" && bad "K2 symlink commit landed" || ok
  [ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K2 symlink still committed"
  idxclean "$W" && ok || bad "K2 symlink left files staged"
  grep -q "symlink or gitlink" "$LOGFILE" && ok || bad "K2 symlink log missing: $(lastlog)"
else
  echo "note: this machine makes no symlinks; the K2 symlink case is not exercised"
fi
mkwt k2c; W=$(fq_wt_path k2c); head0=$(git -C "$W" rev-parse HEAD)
mkdir -p "$W/internal/sub"; git -C "$W/internal/sub" init -q 2>/dev/null
git -C "$W/internal/sub" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m inner 2>/dev/null
gof "$W/internal/a/k2c.go" K2c 1
: > "$LOGFILE"
fq_commit_draft k2c "commit k2c" && bad "K2 gitlink commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K2 gitlink still committed"
idxclean "$W" && ok || bad "K2 gitlink left files staged"
grep -q "symlink or gitlink" "$LOGFILE" && ok || bad "K2 gitlink log missing: $(lastlog)"
mkwt k2b; W=$(fq_wt_path k2b); head0=$(git -C "$W" rev-parse HEAD)
printf '[submodule "x"]\n' > "$W/.gitmodules"
gof "$W/internal/a/k2b.go" K2b 1
fq_commit_draft k2b "commit k2b" && bad "K2 .gitmodules commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K2 .gitmodules still committed"
idxclean "$W" && ok || bad "K2 .gitmodules left files staged"
mkwt k2d; W=$(fq_wt_path k2d); head0=$(git -C "$W" rev-parse HEAD)
printf '*.go text eol=lf\n' > "$W/internal/a/.gitattributes"
gof "$W/internal/a/k2d.go" K2d 1
fq_commit_draft k2d "commit k2d" && bad "K2 .gitattributes commit landed" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "K2 .gitattributes still committed"

# ---------- K3: the hook is honoured in dry/test mode only ----------
DRY=0; mkwt k3; W=$(fq_wt_path k3)
gof "$W/internal/a/k3.go" K3 1
FQ_COMMIT_HOOK='printf "package a\n\nfunc K3hook() int { return 9 }\n" > "$(fq_wt_path k3)/internal/a/hook.go"' fq_commit_draft k3 "commit k3" && ok || bad "K3 DRY=0 commit failed (hook ran?): $(lastlog)"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/k3.go" ] && ok || bad "K3 hook file was committed: $(git -C "$W" show --name-only --format= HEAD)"
[ ! -f "$W/internal/a/hook.go" ] && ok || bad "K3 the hook ran with DRY=0"

# ---------- G1: only excluded files = nothing to save, like a clean tree ----------
DRY=0; mkwt g1a; W=$(fq_wt_path g1a); head0=$(git -C "$W" rev-parse HEAD)
printf 'cover\n' > "$W/internal/a/x.out"; printf 'prog\n' > "$W/fq-progress.md"; printf 'changed\n' > "$W/tracked.out"
: > "$LOGFILE"
fq_save_cutoff g1a 20261201-130000 && ok || bad "G1 excluded-only tree reported not saved: $(lastlog)"
grep -q "nothing to save" "$LOGFILE" && ok || bad "G1 excluded-only tree did not say nothing to save: $(lastlog)"
grep -q "not saved" "$LOGFILE" && bad "G1 excluded-only tree logged not saved" || ok
g rev-parse -q --verify "refs/heads/drafts-cut/g1a-20261201-130000" > /dev/null && bad "G1 excluded-only tree made a cut branch" || ok
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "G1 excluded-only tree changed HEAD"
mkwt g1b; W=$(fq_wt_path g1b); : > "$LOGFILE"
fq_save_cutoff g1b 20261201-130001 && ok || bad "G1 clean tree failed: $(lastlog)"
grep -q "nothing to save" "$LOGFILE" && ok || bad "G1 clean tree did not say nothing to save: $(lastlog)"
mkwt g1c; W=$(fq_wt_path g1c)
gof "$W/internal/a/g1c.go" G1c 1; printf 'cover\n' > "$W/internal/a/y.out"
fq_save_cutoff g1c 20261201-130002 && ok || bad "G1 real work with an .out file was not saved: $(lastlog)"
[ "$(g show --name-only --format= drafts-cut/g1c-20261201-130002)" = "internal/a/g1c.go" ] && ok || bad "G1 saved commit content: $(g show --name-only --format= drafts-cut/g1c-20261201-130002 2>&1)"

# ---------- K6: the worktree and its .git are checked before any git runs in it ----------
: > "$LOGFILE"; fq_save_cutoff nosuchwt 20261201-120000 && bad "K6 missing worktree reported success" || ok
grep -q "not saved" "$LOGFILE" && ok || bad "K6 missing worktree log: $(lastlog)"
mkwt k6; W=$(fq_wt_path k6); gd=$(cat "$W/.git"); printf 'gitdir: %s\n' "$S/evil" > "$W/.git"
printf 'package a\n\nfunc K6() int { return 1 }\n' > "$W/internal/a/k6.go"
: > "$S/gitcalls"
fq_git() { echo "$*" >> "$S/gitcalls"; real_fq_git "$@"; }
fq_save_cutoff k6 20261201-120000 && bad "K6 bad .git reported success" || ok
grep -q "not saved" "$LOGFILE" && ok || bad "K6 bad .git log: $(lastlog)"
grep -qF -- "-C $W " "$S/gitcalls" && bad "K6 git ran in a worktree with a bad .git: $(grep -F -- "-C $W " "$S/gitcalls" | head -2 | tr '\n' ' ')" || ok
printf '%s\n' "$gd" > "$W/.git"
# a failing git status is "not saved", never "saved" or "no changes"
fq_wt_git_ok() { return 0; }
fq_git() { case "$*" in *' status '*) return 1 ;; esac; real_fq_git "$@"; }
: > "$LOGFILE"; fq_save_cutoff k6 20261201-120001 && bad "K6 failing git status reported success" || ok
grep -q "git status failed; not saved" "$LOGFILE" && ok || bad "K6 failing status log: $(lastlog)"
eval "$(sed -n '/^fq_git() {/p; /^fq_wt_git_ok() {/,/^}/p' "$LIB")"

# ---------- K7: a failed branch write keeps the worker branch and logs the full sha ----------
fq_git() { case "$*" in *' branch '*) return 1 ;; esac; real_fq_git "$@"; }
mkwt k7; W=$(fq_wt_path k7); gof "$W/internal/a/k7.go" K7 1
: > "$LOGFILE"; fq_save_cutoff k7 20261201-120000 && bad "K7 branch failure reported success" || ok
grep -Eq 'branch write failed for commit [0-9a-f]{40}' "$LOGFILE" && ok || bad "K7 full sha log missing: $(lastlog)"
full=$(git -C "$W" rev-parse HEAD); grep -q "$full" "$LOGFILE" && ok || bad "K7 logged sha is not the commit's"
g rev-parse -q --verify "refs/heads/worker/cc-fq-k7" > /dev/null && ok || bad "K7 worker branch was deleted"
# fq_continue: a failing branch -f is logged and ends the chain
fq_git() { case "$*" in *' branch -f '*) return 1 ;; esac; real_fq_git "$@"; }
mkwtc dr-k7c; W=$(fq_wt_path dr-k7c); gof "$W/internal/a/k7c.go" K7c 1
: > "$LOGFILE"; cont dr-k7c
grep -q "could not write branch drafts/draft-dr-k7c" "$LOGFILE" && grep -q "chain stopped" "$LOGFILE" && ok || bad "K7 continue branch failure not logged: $(lastlog)"
grep -q -- "--id dr-k7c-k1" "$CALLS" 2>/dev/null && bad "K7 continuation enqueued after a failed branch write" || ok
eval "$(sed -n '/^fq_git() {/p' "$LIB")"
# stamps carry seconds; a name that exists gets -2, then -3, and is never overwritten
mkwt k7b; W=$(fq_wt_path k7b); gof "$W/internal/a/k7b.go" K7b 1
fq_save_cutoff k7b 20261201-120000 && ok || bad "K7 first save failed: $(lastlog)"
fq_save_cutoff k7b 20261201-120000 && ok || bad "K7 second save failed: $(lastlog)"
fq_save_cutoff k7b 20261201-120000 && ok || bad "K7 third save failed: $(lastlog)"
g rev-parse -q --verify "refs/heads/drafts-cut/k7b-20261201-120000" > /dev/null && ok || bad "K7 first cut branch missing"
g rev-parse -q --verify "refs/heads/drafts-cut/k7b-20261201-120000-2" > /dev/null && ok || bad "K7 -2 cut branch missing"
g rev-parse -q --verify "refs/heads/drafts-cut/k7b-20261201-120000-3" > /dev/null && ok || bad "K7 -3 cut branch missing"
mkwt k7d; W=$(fq_wt_path k7d); gof "$W/internal/a/k7d.go" K7d 1
fq_save_cutoff k7d > /dev/null; [ -n "$(g for-each-ref --format='%(refname)' 'refs/heads/drafts-cut/k7d-????????-??????')" ] && ok || bad "K7 default stamp has no seconds: $(g for-each-ref --format='%(refname)' 'refs/heads/drafts-cut/k7d-*' | tr '\n' ' ')"

# ---------- K11: chain-limit line, crc, DRAFTS_CHAIN_MAX ----------
CONT_MAX=3
mkwtc dr-k3; : > "$LOGFILE"; cont dr-k3
lastlog | grep -q "chain limit" && lastlog | grep -q "done: not continued" && ok || bad "K11 chain-limit line should say done: $(lastlog)"
lastlog | grep -q "held" && bad "K11 chain-limit line still says held" || ok
mkwtc dr-crc; W=$(fq_wt_path dr-crc)
printf 'package a\n\nimport "os"\n\nfunc D() { _ = os.Unsetenv("X") }\n' > "$W/internal/a/bad.go"
crc=77; cont dr-crc; [ "$crc" = 77 ] && ok || bad "K11 crc leaked out of fq_continue (not local): crc=$crc"
mkwtc dr-exo; W=$(fq_wt_path dr-exo); printf 'cover\n' > "$W/x.out"; : > "$LOGFILE"; cont dr-exo
grep -q "left no changes to commit" "$LOGFILE" && ok || bad "K11 excluded-only draft was not reported as no changes: $(lastlog)"
grep -q -- "--id dr-exo-k1" "$CALLS" 2>/dev/null && bad "K11 excluded-only draft was continued" || ok
unset DRAFTS_CHAIN_MAX DRAFTS_CONT_MAX
cmv() { cont_max_value 2> "$S/cmv.err"; }
[ "$(cmv)" = 3 ] && [ ! -s "$S/cmv.err" ] && ok || bad "K11 default is not 3 without a warning"
for v in 0 100 abc -1 1.5 " 5" 5x 99999999999999999999; do
  [ "$(DRAFTS_CHAIN_MAX=$v cmv)" = 3 ] && grep -q "DRAFTS_CHAIN_MAX must be a positive integer up to 99; using default 3" "$S/cmv.err" && ok || bad "K11 DRAFTS_CHAIN_MAX='$v' was not refused with the default 3: $(cat "$S/cmv.err")"
done
for p in "1 1" "2 2" "99 99" "07 7" "010 10"; do
  v=${p% *}; want=${p#* }
  [ "$(DRAFTS_CHAIN_MAX=$v cmv)" = "$want" ] && [ ! -s "$S/cmv.err" ] && ok || bad "K11 DRAFTS_CHAIN_MAX='$v' gave '$(DRAFTS_CHAIN_MAX=$v cmv)', want $want"
done
[ "$(DRAFTS_CONT_MAX=5 cmv)" = 5 ] && ok || bad "K11 DRAFTS_CONT_MAX=5 not read as the second name"
[ "$(DRAFTS_CONT_MAX=200 cmv)" = 3 ] && grep -q "DRAFTS_CONT_MAX must be" "$S/cmv.err" && ok || bad "K11 DRAFTS_CONT_MAX=200 not refused by name"
[ "$(DRAFTS_CHAIN_MAX=4 DRAFTS_CONT_MAX=9 cmv)" = 4 ] && ok || bad "K11 DRAFTS_CHAIN_MAX does not win over DRAFTS_CONT_MAX"
# the whole runner: a bad value warns on stderr at start
printf '#!/bin/sh\necho "{\\"ok\\":true,\\"night\\":true,\\"away\\":true}"\nexit 0\n' > "$S/opengate.sh"; chmod +x "$S/opengate.sh"
out=$(DRAFTS_CHAIN_MAX=0 DRAFTS_HOME="$S/hs" DRAFTS_ROOT="$S/qs" DRAFTS_RUNS="$S/runss" DRAFTS_BRIEFS="$BDIR" DRAFTS_REPOS="main=$REPO" DRAFTS_GATE="$S/opengate.sh" bash "$RUNNER" status 2>&1 >/dev/null)
case $out in *"DRAFTS_CHAIN_MAX must be a positive integer up to 99; using default 3"*) ok ;; *) bad "K11 the runner did not warn about DRAFTS_CHAIN_MAX=0: $out" ;; esac

# ---------- K11: git output is read NUL-delimited (names with spaces, renames) ----------
DRY=0; GATE_GAME=0
mkdir -p "$RUNS/odd"; mkwt odd; W=$(fq_wt_path odd)
printf 'package a\n\nfunc TestHuntOdd() {}\n' > "$W/internal/a/odd name_test.go"
gatedgo() { echo "go $*"; }
fq_hunt_checks odd abcdef1 internal/a - - "$RUNS/odd" "FOUND: x"
grep -qF "== on its own base (abcdef1): internal/a/odd name_test.go" "$RUNS/odd/odd.checks" && [ -f "$RUNS/odd/odd name_test.go" ] && ok || bad "K11 a test file with a space in its name was not replayed and kept: $(cat "$RUNS/odd/odd.checks" 2>/dev/null | head -8 | tr '\n' '|')"
# a staged rename of a Go file to a *_test.go name is a test change (the new name is what counts)
mkdir -p "$RUNS/rn"; mkwt rn; W=$(fq_wt_path rn)
git -C "$W" mv internal/a/a.go internal/a/b_test.go
out=$(fq_grade_fixtest rn internal/a TestX "$W" "$RUNS/rn" 2>&1)
case $out in *"a test file changed"*) ok ;; *) bad "K11 a rename to a *_test.go name was not seen as a test change: $out" ;; esac
# a failing git status counts as changes; a clean status does not
fq_wt_git_ok() { return 0; }
fq_git() { return 1; }
fq_has_changes k11 "$S/none.log" && ok || bad "K11 failing status counted as no changes"
fq_git() { return 0; }
fq_has_changes k11 "$S/none.log" && bad "K11 a clean status counted as changes" || ok
fq_git() { printf ' M x.go'; return 0; }
fq_has_changes k11 "$S/none.log" && ok || bad "K11 a modified file did not count as changes"
eval "$(sed -n '/^fq_git() {/p; /^fq_wt_git_ok() {/,/^}/p' "$LIB")"

# ---------- K4, K8, K9 harness: run_one with its helpers stubbed; calls are recorded in $S/order ----------
DRY=1
: > "$S/order"; rm -f "$S/gl"
# (run_one declares its own local REPO, so the stubs read TESTREPO, which it does not shadow)
TESTREPO=$REPO; RUN_RC=0; SAVE_RC=0
# run_one calls fq_cleanup_wt once before the model runs; fq_run_job logs "run", so after_run shows what came after it
after_run() { sed -n '/^run /,$p' "$S/order"; }
fq_run_job() { echo "run $1" >> "$S/order"; printf 'CHANGES\nOutcome: ok\nVerdict: ACCEPT\n' > "$6"; return "$RUN_RC"; }
fq_has_changes() { return 0; }
fq_cleanup_wt() { echo "cleanup $1" >> "$S/order"; return 0; }
hold_file() { echo "hold $*" >> "$S/order"; return 0; }
fq_got() { echo ok; }
gatelines() { local n; n=$(cat "$S/gl" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "$S/gl"; echo $n; }
fq_file_gate() { return 0; }
fq_sleep() { return 0; }
requeue_job() { echo "requeue $1" >> "$S/order"; return 0; }
repo_path() { echo "$TESTREPO"; }
repo_win() { echo "$TESTREPO"; }
finalize_grader() { return 0; }
fq_grade_cmd() { echo "grade $*" >> "$S/order"; return 0; }
fq_lowprio() { return 0; }
fq_hunt_checks() { echo "huntchecks $*" >> "$S/order"; : > "$6/$1.checks"; return 0; }
fq_save_cutoff() { echo "save $1" >> "$S/order"; return ${SAVE_RC:-0}; }
cover_json_for() { echo "$RUNS/$1/cover.json"; }
fq_continue() { return 0; }
runjob1() { J_id=$1; J_kind=$2; J_brief=b.md; J_base=abcdef1; J_turns=40; J_pkg=internal/a; J_other=-; J_tags=-; J_files=-; J_re=-; J_repo=main
  : > "$QROOT/running/1-0-20261201120000-$1.job"; rm -f "$QROOT/done/1-0-20261201120000-$1.job"; run_one "1-0-20261201120000-$1.job"; }
# K4: a changed non-draft logtriage job is held by fq_review_ok, not collected
runjob1 revchg logtriage
grep -q "hold .*read-only review held: changes in the worktree" "$S/order" && ok || bad "K4 changed review not held: $(cat "$S/order")"
[ -f "$QROOT/done/1-0-20261201120000-revchg.job" ] && bad "K4 changed review moved to done" || ok
# K4: an unchanged review with Outcome ok and a verdict is collected
fq_has_changes() { return 1; }
: > "$S/order"; rm -f "$S/gl"
runjob1 revok logtriage
grep -q "^hold" "$S/order" && bad "K4 a clean review was held: $(cat "$S/order")" || ok
[ -f "$QROOT/done/1-0-20261201120000-revok.job" ] && ok || bad "K4 a clean review was not moved to done"
# K4: a draft (dr-*) is not a read-only review: it goes through the gate checks, not fq_review_ok
fq_has_changes() { return 0; }
# K8: game on before the hunt replay: saved, requeued, worktree kept, not in done
gate_check() { GATE_GAME=1; return 0; }
: > "$S/order"; rm -f "$S/gl"; SAVE_RC=0
runjob1 hunt1 hunt
grep -q "^requeue" "$S/order" && ok || bad "K8 hunt game not requeued: $(cat "$S/order")"
grep -q "^huntchecks" "$S/order" && bad "K8 hunt replay ran on game signal" || ok
after_run | grep -q "^cleanup" && bad "K8 hunt worktree cleaned on game signal" || ok
[ -f "$QROOT/done/1-0-20261201120000-hunt1.job" ] && bad "K8 hunt moved to done on game signal" || ok
grep -q "^save hunt1" "$S/order" && ok || bad "K8 hunt work not saved before the requeue"
# K8: a work that cannot be saved holds the job (worktree kept) instead of losing it on the rerun
: > "$S/order"; rm -f "$S/gl"; SAVE_RC=1
runjob1 hunt2 hunt
grep -q "^hold .*game signal" "$S/order" && ok || bad "K8 unsaved hunt not held: $(cat "$S/order")"
grep -q "^requeue" "$S/order" && bad "K8 unsaved hunt requeued" || ok
after_run | grep -q "^cleanup" && bad "K8 unsaved hunt worktree cleaned" || ok
SAVE_RC=0
# K8: game on before the grader: requeued, no grade
: > "$S/order"; rm -f "$S/gl"
runjob1 cov1 cover
grep -q "^requeue" "$S/order" && ok || bad "K8 grader game not requeued: $(cat "$S/order")"
grep -q "^grade" "$S/order" && bad "K8 grader ran on game signal" || ok
after_run | grep -q "^cleanup" && bad "K8 grader worktree cleaned on game signal" || ok
# K8: no game: the replay and the grader go ahead (so the tests above can fail)
gate_check() { GATE_GAME=0; return 0; }
: > "$S/order"; rm -f "$S/gl"
runjob1 hunt3 hunt
grep -q "^huntchecks" "$S/order" && ok || bad "K8 hunt replay did not run without a game: $(cat "$S/order")"
[ -f "$QROOT/done/1-0-20261201120000-hunt3.job" ] && ok || bad "K8 hunt not moved to done without a game"
: > "$S/order"; rm -f "$S/gl"; GPID=""
runjob1 cov2 cover
[ -n "$GPID" ] && wait "$GPID" 2>/dev/null
grep -q "^grade" "$S/order" && ok || bad "K8 grader did not run without a game: $(cat "$S/order")"
GPID=""
# K8: cmd_run re-tests the game flag after its second gate_check (the real runner, a gate that shows a game from its 2nd call)
cat > "$S/countgate.sh" <<'EOF'
#!/bin/sh
n=$(cat "$GCOUNT" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$GCOUNT"
if [ "$n" -ge "$GAME_AT" ]; then echo '{"ok":true,"night":true,"away":true,"game":"Steam game"}'; exit 0; fi
echo '{"ok":true,"night":true,"away":true}'
exit 0
EOF
printf '#!/bin/sh\necho "Outcome: ok"\nexit 0\n' > "$S/run0.sh"; printf '#!/bin/sh\nexit 0\n' > "$S/grade0.sh"
chmod +x "$S/countgate.sh" "$S/run0.sh" "$S/grade0.sh"
gamerun() {  # $1 = id, $2 = the gate call number from which a game shows
  rm -rf "$S/qg" "$S/runsg" "$S/gcount"; mkdir -p "$S/qg/pending"
  echo "$1 logtriage b.md abcdef1 40 internal/a - - - -" > "$S/qg/pending/1-0-20261201120000-$1.job"
  ( unset DRAFTS_TOPUP DRAFTS_CHAIN_MAX DRAFTS_CONT_MAX DRAFTS_QUIET_START DRAFTS_QUIET_END
    GCOUNT="$S/gcount" GAME_AT=$2 DRAFTS_HOME="$S/hg" DRAFTS_ROOT="$S/qg" DRAFTS_RUNS="$S/runsg" DRAFTS_BRIEFS="$BDIR" \
      DRAFTS_REPOS="main=$REPO" DRAFTS_GATE="$S/countgate.sh" DRAFTS_RUN="$S/run0.sh" DRAFTS_GRADE="$S/grade0.sh" \
      DRAFTS_STATE="$S/st" DRAFTS_MAXLOOPS=1 DRAFTS_POLL=0 DRAFTS_RETRY=0 bash "$RUNNER" run --dry-run > "$S/gamerun.out" 2>&1 )
}
gamerun gm1 2
[ -f "$S/qg/pending/1-0-20261201120000-gm1.job" ] && ok || bad "K8 a job was claimed while the second gate check showed a game: $(ls "$S/qg/pending" "$S/qg/running" "$S/qg/held" "$S/qg/done" 2>&1 | tr '\n' ' ')"
grep -q "start gm1" "$S/qg/queue.log" && bad "K8 a job was started while the second gate check showed a game" || ok
grep -q "game signal on" "$S/qg/queue.log" && ok || bad "K8 the game wait was not logged: $(cat "$S/qg/queue.log" 2>/dev/null)"
gamerun gm2 99
grep -q "start gm2" "$S/qg/queue.log" && ok || bad "K8 control: with no game the job did not start: $(cat "$S/qg/queue.log" 2>/dev/null)"

# ---------- K9: exit 8 saves the partial work BEFORE the cleanup removes the worktree ----------
RUN_RC=8
: > "$S/order"
runjob1 low8 logtriage
[ "$(after_run | sed -n 2p)" = "save low8" ] && ok || bad "K9 exit 8 did not save first: $(cat "$S/order" | tr '\n' '|')"
[ "$(after_run | sed -n 3p)" = "cleanup low8" ] && ok || bad "K9 exit 8 cleanup missing or not after the save: $(cat "$S/order" | tr '\n' '|')"
after_run | grep -q "^requeue" && ok || bad "K9 exit 8 not requeued"
# a save that fails while a worktree is there holds the job and never cleans over the unsaved work
: > "$S/order"; SAVE_RC=1; mkdir -p "$(fq_wt_path low8b)"
runjob1 low8b logtriage
after_run | grep -q "^hold .*low-memory" && ok || bad "K9 unsaved exit 8 not held: $(cat "$S/order" | tr '\n' '|')"
after_run | grep -q "^cleanup" && bad "K9 exit 8 cleaned the worktree over unsaved work" || ok
after_run | grep -q "^requeue" && bad "K9 unsaved exit 8 requeued" || ok
# no worktree at all (refused before it started): nothing to save, the job goes back to pending
: > "$S/order"; SAVE_RC=1
runjob1 low8c logtriage
after_run | grep -q "^requeue" && ok || bad "K9 exit 8 without a worktree not requeued: $(cat "$S/order" | tr '\n' '|')"
SAVE_RC=0; RUN_RC=0

# ---------- K5: only the final lines count ----------
eval "$(sed -n '/^fq_has_changes() {/,/^}/p' "$LIB")"
DRY=1
rv() { fq_review_ok k5 "${2:-0}" "$1" "$1" > "$S/k5.reason"; }
printf 'Outcome: ok\nOutcome: error\nVerdict: ACCEPT\n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 last Outcome error was collected" || ok
printf 'Outcome: error\nOutcome: ok\nVerdict: ACCEPT\n' > "$S/k5.log"
rv "$S/k5.log" && ok || bad "K5 last Outcome ok (after an error) was not collected: $(cat "$S/k5.reason")"
printf 'Outcome: error\n---\nOutcome: ok\nVerdict: ACCEPT\n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 the model's own Outcome line overrode the runner's error" || ok
printf 'Outcome: ok (turns: 3, wall: 9s, changes: False, denied tool calls: 0)\n---\nVerdict: ACCEPT\n' > "$S/k5.log"
rv "$S/k5.log" && ok || bad "K5 the runner's Outcome line with details was not accepted: $(cat "$S/k5.reason")"
printf 'Outcome: ok\nVerdict: ACCEPT\n---\nfinal text only\n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 verdict before --- was collected" || ok
printf 'Outcome: ok\n---\nVerdict: ACCEPT\n' > "$S/k5.log"
rv "$S/k5.log" && ok || bad "K5 verdict in final message not collected: $(cat "$S/k5.reason")"
printf 'Outcome: ok\n---\nFOUND:\n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 empty FOUND collected" || ok
printf 'Outcome: ok\n---\nNOTHING:   \n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 empty NOTHING collected" || ok
printf 'Outcome: ok\n---\n**FOUND:**\n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 an empty bold FOUND collected" || ok
printf 'Outcome: ok\n---\nFOUND: bug\n' > "$S/k5.log"
rv "$S/k5.log" && ok || bad "K5 FOUND with text not collected"
printf 'Outcome: ok\n---\n**NOTHING:** all clear\n' > "$S/k5.log"
rv "$S/k5.log" && ok || bad "K5 bold NOTHING with text not collected: $(cat "$S/k5.reason")"
printf 'Outcome: ok\n---\nthe API error was mentioned\nVerdict: ACCEPT\n' > "$S/k5.log"
rv "$S/k5.log" && ok || bad "K5 API error in the final message held the review"
printf 'Outcome: ok\nAPI error: boom\n---\nVerdict: ACCEPT\n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 a runner-written API error line was collected" || ok
# CRLF logs (the runner's output on Windows): the --- line and the verdict are still found
printf 'Outcome: ok\r\n---\r\nthe API error was mentioned\r\nVerdict: ACCEPT\r\n' > "$S/k5.log"
rv "$S/k5.log" && ok || bad "K5 a CRLF log was not read like an LF one: $(cat "$S/k5.reason")"
printf 'Outcome: ok\r\nVerdict: ACCEPT\r\n---\r\nfinal text only\r\n' > "$S/k5.log"
rv "$S/k5.log" && bad "K5 a CRLF log: verdict before --- was collected" || ok

# ---------- K10: cleanup ----------
eval "$(sed -n '/^fq_cleanup_wt() {/,/^}/p' "$LIB")"   # the real one again (the harness above stubbed it)
DRY=0
pruned=0
fq_git() { case "$*" in *' worktree remove '*|*' branch -D '*) return 1 ;; *' prune'*) pruned=1; return 0 ;; *) return 0 ;; esac; }
mkdir -p "$REPO/.claude/worktrees/cc-fq-dead9"
fq_cleanup_wt dead9 && bad "K10 cleanup reported success though the branch could not be removed" || ok
[ ! -d "$REPO/.claude/worktrees/cc-fq-dead9" ] && ok || bad "K10 dead folder not removed"
[ "$pruned" = 1 ] && ok || bad "K10 prune not run after dead-folder removal"
grep -q "could not remove branch worker/cc-fq-dead9" "$LOGFILE" && ok || bad "K10 branch failure not logged"
# a dead folder whose branch is already gone: removed, pruned, success
pruned=0
fq_git() { case "$*" in *' worktree remove '*|*' show-ref '*) return 1 ;; *' prune'*) pruned=1; return 0 ;; *) return 0 ;; esac; }
mkdir -p "$REPO/.claude/worktrees/cc-fq-dead8"
fq_cleanup_wt dead8 && ok || bad "K10 a dead folder with no branch reported failure"
[ ! -d "$REPO/.claude/worktrees/cc-fq-dead8" ] && [ "$pruned" = 1 ] && ok || bad "K10 dead folder with no branch: removed=$([ -d "$REPO/.claude/worktrees/cc-fq-dead8" ] && echo no || echo yes) pruned=$pruned"
# a prune that fails is reported
fq_git() { case "$*" in *' worktree remove '*|*' prune'*) return 1 ;; *' show-ref '*) return 1 ;; *) return 0 ;; esac; }
mkdir -p "$REPO/.claude/worktrees/cc-fq-dead7"
fq_cleanup_wt dead7 && bad "K10 a failed prune reported success" || ok
# a nested folder and a folder with a .. part are left alone, and the return is non-zero
fq_git() { return 1; }
mkdir -p "$REPO/.claude/worktrees/cc-fq-sub/deep"
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-sub/deep"; }
fq_cleanup_wt deep && bad "K10 nested folder: cleanup reported success" || ok
[ -d "$REPO/.claude/worktrees/cc-fq-sub/deep" ] && ok || bad "K10 nested folder was removed"
mkdir -p "$REPO/.claude/worktrees/cc-fq-px" "$REPO/.claude/worktrees/cc-fq-py"
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-px/../cc-fq-py"; }
fq_cleanup_wt dots && bad "K10 .. folder: cleanup reported success" || ok
[ -d "$REPO/.claude/worktrees/cc-fq-py" ] && ok || bad "K10 a folder reached through .. was removed"
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-$1"; }
# a plain successful cleanup returns 0
fq_git() { return 0; }
fq_cleanup_wt fine && ok || bad "K10 a clean cleanup reported failure"
eval "$(sed -n '/^fq_git() {/p' "$LIB")"
echo "test-commitfix: $pass passed, $fail failed ($RUNNER)"
[ $fail -eq 0 ]
