#!/usr/bin/env bash
# Tests for drafts_gate.py's ignored-Go-file check: a .go file .gitignore hides from git status is refused;
# ignored non-Go files and normal changes are judged as before.
#   bash test-gate-ignored.sh [GATE]   (GATE defaults to drafts_gate.py beside this script)
# Builds a scratch repository in a temp folder; touches nothing else.
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
T=$(cd "$(dirname "$0")" && pwd)
GATE=${1:-$T/drafts_gate.py}
PY=${DRAFTS_PYTHON:-python3}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
R=$S/repo; mkdir -p "$R/internal/k"
g() { git -C "$R" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$R/go.mod"
printf 'package k\n\nvar Key = ""\n' > "$R/internal/k/k.go"
printf 'internal/k/key_private.go\n*.log\n/.claude/\n' > "$R/.gitignore"
g add -A; g commit -q -m base
W=$R/.claude/worktrees/cc-fq-t; g worktree add -q -b worker/t "$W" HEAD 2>/dev/null
cp "$GATE" "$S/drafts_gate.py"
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_WORKTREES="$R/.claude/worktrees" DRAFTS_GATE_LOG="$S/gate.log"
export DRAFTS_LIST_REFUSED_NAMES="$T/lists/refused-names.txt" DRAFTS_LIST_REFUSED_LITERALS="$T/lists/refused-literals.txt"
export DRAFTS_LIST_ALLOWED_LITERALS="$T/lists/allowed-literals.txt"
chk() { "$PY" -I "$S/drafts_gate.py" check "$W" 2>&1; }

out=$(chk); [ $? -eq 0 ] && ok || bad "1 clean worktree refused: $out"
echo "x" > "$W/run.log"
out=$(chk); [ $? -eq 0 ] && ok || bad "2 ignored non-Go file refused: $out"
printf 'package k\n\nfunc init() { Key = "x" }\n' > "$W/internal/k/key_private.go"
out=$(chk); rc=$?
[ $rc -eq 3 ] && ok || bad "3 ignored Go file passed (rc=$rc)"
grep -q "ignored file internal/k/key_private.go" <<<"$out" && ok || bad "3 message: $out"
rm -f "$W/internal/k/key_private.go"
mkdir -p "$W/internal/k/sub"; printf 'package sub\n' > "$W/internal/k/sub/a.go"
out=$(chk); [ $? -eq 0 ] && ok || bad "4 normal new file refused: $out"
printf 'package sub\n\nimport _ "os/exec"\n' > "$W/internal/k/sub/a.go"
out=$(chk); [ $? -eq 3 ] && ok || bad "5 refused import passed: $out"
echo "test-gate-ignored: $pass passed, $fail failed ($GATE)"
[ $fail -eq 0 ]
