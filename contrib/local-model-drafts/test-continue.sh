#!/usr/bin/env bash
# Tests for drafts-queue.sh fq_continue: the gate judges a draft's files before the continuation commit, the
# worktree's .git must point into the repository and the commit runs with no hooks, no changes = no link, and the
# capped-file and root-brief globs are tight.
#   bash test-continue.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
# Builds a scratch repository in a temp folder; touches nothing else.
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=${1:-$HERE/drafts-queue.sh}
PY=${DRAFTS_PYTHON:-python3}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }

# The function under test, taken from the runner as written.
eval "$(sed -n '/^fq_continue() {/,/^}/p; /^fq_commit_draft() {/,/^}/p; /^fq_save_cutoff() {/,/^}/p' "$RUNNER")"
type fq_continue fq_commit_draft > /dev/null 2>&1 || { echo "FAIL: fq_continue or fq_commit_draft not found in $RUNNER"; exit 1; }
# ... and the lib's git wrapper and .git check it calls
LIB=${LIB:-$HERE/drafts-lib.sh}
eval "$(sed -n -e '/^fq_git() {/p' -e '/^fq_wt_git_ok() {/,/^}/p' "$LIB")"
type fq_git fq_wt_git_ok > /dev/null 2>&1 || { echo "FAIL: fq_git or fq_wt_git_ok not found in $LIB"; exit 1; }

REPO=$S/repo; ST=$S/st; QROOT=$S/q; BDIR=$S/b; T=$S/tools; LOGFILE=$S/enq.log; CONT_MAX=2
mkdir -p "$REPO" "$ST" "$QROOT/done" "$BDIR" "$T"
cp "$HERE/drafts_gate.py" "$T/"
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_WORKTREES="$REPO/.claude/worktrees" DRAFTS_GATE_LOG="$S/gate.log"
export DRAFTS_LIST_REFUSED_NAMES="$HERE/lists/refused-names.txt" DRAFTS_LIST_REFUSED_LITERALS="$HERE/lists/refused-literals.txt"
export DRAFTS_LIST_ALLOWED_LITERALS="$HERE/lists/allowed-literals.txt"
cat > "$T/drafts_enqueue.py" <<'EOF'
import sys
open(sys.argv[0] + ".calls", "a", encoding="utf-8").write(" ".join(sys.argv[1:]) + "\n")
EOF
CALLS=$T/drafts_enqueue.py.calls
fq_log() { echo "$*" >> "$S/log"; }
fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-$1"; }
lastlog() { tail -1 "$S/log" 2>/dev/null; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@example.test "$@"; }

g init -q -b master; g config user.name t; g config user.email t@example.test; g config core.autocrlf false; printf 'module example.test/m\n\ngo 1.22\n' > "$REPO/go.mod"
mkdir -p "$REPO/internal/a"; printf 'package a\n\nfunc A() int { return 1 }\n' > "$REPO/internal/a/a.go"
printf '/.claude/\n' > "$REPO/.gitignore"
g add -A; g commit -q -m base
mkdir -p "$REPO/.git/hooks"; printf '#!/bin/sh\ntouch "%s/hookran"\n' "$S" > "$REPO/.git/hooks/post-commit"
printf '#!/bin/sh\ntouch "%s/hookran"\n' "$S" > "$REPO/.git/hooks/pre-commit"
# reference-transaction runs on every ref update, so the runner's `branch -f` must run it with no hooks too
printf '#!/bin/sh\ncat > /dev/null\ntouch "%s/hookran"\n' "$S" > "$REPO/.git/hooks/reference-transaction"
chmod +x "$REPO/.git/hooks/post-commit" "$REPO/.git/hooks/pre-commit" "$REPO/.git/hooks/reference-transaction"
echo "brief" > "$BDIR/b.md"; echo "report" > "$S/report.md"
# (the test's own worktree add runs with no hooks, so a hook mark can only come from the runner)
mkwt() { g -c core.hooksPath=/dev/null worktree add -q -b "worker/cc-fq-$1" "$(fq_wt_path "$1")" HEAD 2>/dev/null; touch "$ST/run-cc-fq-$1-20261201-120000-capped.json"; }
cont() { fq_continue "$1" b.md 60 internal/a "$S/report.md" main; }

# 1: a clean change continues: one commit (no hook runs), the branch, one enqueue for -k1 at the new commit
mkwt dr-t1; W=$(fq_wt_path dr-t1)
printf 'package a\n\nfunc B() int { return 2 }\n' > "$W/internal/a/b.go"
cont dr-t1
grep -q -- "--id dr-t1-k1 " "$CALLS" 2>/dev/null && ok || bad "1 not enqueued: $(lastlog)"
g rev-parse -q --verify drafts/draft-dr-t1 > /dev/null && ok || bad "1 no branch"
[ "$(git -C "$W" show --name-only --format= HEAD)" = "internal/a/b.go" ] && ok || bad "1 commit content"
[ ! -e "$S/hookran" ] && ok || bad "1 a hook ran on the runner's commit"
sha=$(git -C "$W" rev-parse --short HEAD); grep -q -- "--base $sha " "$CALLS" && ok || bad "1 base not the new commit"
[ -f "$BDIR/draft-dr-t1-k1.md" ] && ok || bad "1 no continuation brief"

# 2: a file the gate refuses ends the chain: nothing committed, no branch, no enqueue, the change stays as it was
mkwt dr-t2; W=$(fq_wt_path dr-t2); head0=$(git -C "$W" rev-parse HEAD)
printf 'package a\n\nimport "os"\n\nfunc C() { _ = os.Unsetenv("X") }\n' > "$W/internal/a/c.go"
cont dr-t2
lastlog | grep -q "dr-t2: the safety gate refuses a file it changed" && ok || bad "2 log: $(lastlog)"
[ "$(git -C "$W" rev-parse HEAD)" = "$head0" ] && ok || bad "2 committed"
g rev-parse -q --verify drafts/draft-dr-t2 > /dev/null && bad "2 branch made" || ok
grep -q -- "--id dr-t2-k1" "$CALLS" && bad "2 enqueued" || ok
git -C "$W" status --porcelain | grep -q "c.go" && ok || bad "2 change lost"
lastlog | grep -q "Unsetenv" && bad "2 reason logged" || ok

# 2b: a refused file among clean ones still ends the chain
mkwt dr-t2b; W=$(fq_wt_path dr-t2b)
printf 'package a\n\nfunc D() int { return 4 }\n' > "$W/internal/a/d.go"
mkdir -p "$W/internal/b"; printf 'package b\n\nimport _ "os/exec"\n' > "$W/internal/b/b.go"
cont dr-t2b
lastlog | grep -q "dr-t2b: the safety gate refuses a file it changed" && ok || bad "2b log: $(lastlog)"

# 3: a .git file that points anywhere but this worktree's folder: no git runs there, nothing committed
mkwt dr-t3; W=$(fq_wt_path dr-t3)
printf 'package a\n\nfunc E() int { return 5 }\n' > "$W/internal/a/e.go"
gd=$(cat "$W/.git"); mkdir -p "$S/evil"; printf 'gitdir: %s\n' "$S/evil" > "$W/.git"
cont dr-t3
lastlog | grep -q "dr-t3: its worktree's .git does not point" && ok || bad "3 log: $(lastlog)"
grep -q -- "--id dr-t3-k1" "$CALLS" && bad "3 enqueued" || ok
# 3b: pointing at ANOTHER worktree's folder of the same repository is refused too
printf '%s\n' "$(sed 's/cc-fq-dr-t3$/cc-fq-dr-t1/' <<<"$gd")" > "$W/.git"
cont dr-t3
lastlog | grep -q "dr-t3: its worktree's .git does not point" && ok || bad "3b log: $(lastlog)"
# 3c: a second line after the right gitdir, or a CR inside the line, is refused (fq_wt_git_ok)
printf '%s\nworktree = x\n' "$gd" > "$W/.git"
cont dr-t3
lastlog | grep -q "dr-t3: its worktree's .git does not point" && ok || bad "3c two-line log: $(lastlog)"
printf 'gitdir: \r%s\n' "${gd#gitdir: }" > "$W/.git"
cont dr-t3
lastlog | grep -q "dr-t3: its worktree's .git does not point" && ok || bad "3c CR log: $(lastlog)"
grep -q -- "--id dr-t3-k1" "$CALLS" && bad "3c enqueued" || ok
printf '%s\n' "$gd" > "$W/.git"

# 4: no changes, no link
mkwt dr-t4; cont dr-t4
lastlog | grep -q "dr-t4 left no changes" && ok || bad "4 log: $(lastlog)"
grep -q -- "--id dr-t4-k1" "$CALLS" && bad "4 enqueued" || ok

# 5: only dr-t5-k1's capped file exists: dr-t5 is not continued (and logs nothing)
mkwt dr-t5; rm -f "$ST"/run-cc-fq-dr-t5-2*; touch "$ST/run-cc-fq-dr-t5-k1-20261201-120000-capped.json"
W=$(fq_wt_path dr-t5); printf 'package a\n\nfunc F() int { return 6 }\n' > "$W/internal/a/f.go"
n0=$(wc -l < "$S/log"); cont dr-t5
[ "$(wc -l < "$S/log")" = "$n0" ] && ok || bad "5 logged: $(lastlog)"
grep -q -- "--id dr-t5-k1" "$CALLS" && bad "5 enqueued" || ok

# 6: chain limit
mkwt dr-t1-k2; cont dr-t1-k2
lastlog | grep -q "chain limit" && ok || bad "6 log: $(lastlog)"

# 7: a -kN link takes its root's brief from done/, not a look-alike id's job
echo "root brief" > "$BDIR/b7.md"; echo "decoy" > "$BDIR/decoy.md"
echo "1 2 decoy.md" > "$QROOT/done/1-1-20261201110000-x-dr-t7.job"
echo "1 2 b7.md" > "$QROOT/done/1-1-20261201120000-dr-t7.job"
mkwt dr-t7-k1; W=$(fq_wt_path dr-t7-k1); printf 'package a\n\nfunc G() int { return 7 }\n' > "$W/internal/a/g.go"
fq_continue dr-t7-k1 draft-dr-t7-k1.md 60 internal/a "$S/report.md" main
grep -q "root brief" "$BDIR/draft-dr-t7-k2.md" 2>/dev/null && ok || bad "7 wrong root brief: $(lastlog)"
grep -q "decoy" "$BDIR/draft-dr-t7-k2.md" 2>/dev/null && bad "7 decoy brief used" || ok

[ ! -e "$S/hookran" ] && ok || bad "end: a hook ran"
echo "test-continue: $pass passed, $fail failed ($RUNNER)"
[ $fail -eq 0 ]
