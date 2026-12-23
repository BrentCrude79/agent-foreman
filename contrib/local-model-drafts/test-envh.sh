#!/usr/bin/env bash
# Tests for the environment hardening: every go path the model's code reaches runs with GOWORK=off and GOENV=off,
# the runner's and grader's git runs no hooks and no fsmonitor, and runs nowhere in a model worktree whose .git does
# not point at that worktree's own folder in the repository.
#   bash test-envh.sh      (LIB, SHIM, SHIMFMT, GRADER and RGRADE default to the files in this folder)
# Builds a scratch repository in a temp folder; touches nothing else. Runs go only as `go env`.
# Needs a real go (DRAFTS_GO, else go on PATH) and a working Python 3 (DRAFTS_PYTHON, else python3).
set -u
T=$(cd "$(dirname "$0")" && pwd)
LIB=${LIB:-$T/drafts-lib.sh}
SHIM=${SHIM:-$T/shim/go}
SHIMFMT=${SHIMFMT:-$T/shim/gofmt}
GRADER=${GRADER:-$T/drafts_grade.py}
RGRADE=${RGRADE:-$T/remote_grade.py}
PSDIR=${PSDIR:-$T/remote-gotest}
PY=${DRAFTS_PYTHON:-python3}
GO=${DRAFTS_GO:-$(command -v go)}
[ -n "$GO" ] && [ -x "$GO" ] || { echo "test-envh: no real go (set DRAFTS_GO)"; exit 2; }
PATH="$(dirname "$GO"):$PATH"
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
t() { if eval "$1"; then ok; else bad "$2"; fi; }

SR=$S/repo; mkdir -p "$SR/a"
g() { command git -C "$SR" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$SR/go.mod"
printf 'package a\n\nfunc A() int { return 1 }\n' > "$SR/a/a.go"
printf '/.claude/\n' > "$SR/.gitignore"
g add -A; g commit -q -m base
newwt() { command git -C "$SR" worktree add -q -b "w/$1" "$SR/.claude/worktrees/cc-fq-$1" HEAD 2>/dev/null; }

export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_PYTHON=$PY
LOGFILE=$S/log; DRY=0; REPO=$SR; GATE_LOG=$S/gate; RUNS=$S/runs; QROOT=$S/q
# shellcheck disable=SC1090
. "$LIB"
# every git the library runs is recorded (fq_git calls `git`, which finds this function first)
git() { echo "git $*" >> "$S/gitcalls"; echo "git $*" >> "$S/allcalls"; command git "$@"; }
gitin() { [ -f "$S/gitcalls" ] && grep -qF -- "-C $1 " "$S/gitcalls"; }

# --- fq_wt_git_ok: the worktree's .git must be the one-line file git wrote, pointing at its own admin folder
newwt k1; W=$SR/.claude/worktrees/cc-fq-k1
t 'fq_wt_git_ok "$W"' "a fresh worktree is refused: $(cat "$W/.git")"
cp "$W/.git" "$S/k1.git"
printf '%s\r\n' "$(cat "$S/k1.git")" > "$W/.git"; t 'fq_wt_git_ok "$W"' "a CRLF .git is refused"
mkdir -p "$W/fk"; printf 'gitdir: ./fk\n' > "$W/.git"; t '! fq_wt_git_ok "$W"' "a relative gitdir passes"
newwt k2; sed 's/cc-fq-k1$/cc-fq-k2/' "$S/k1.git" > "$W/.git"; t '! fq_wt_git_ok "$W"' "another worktree's gitdir passes"
printf '%s\nworktree = x\n' "$(cat "$S/k1.git")" > "$W/.git"; t '! fq_wt_git_ok "$W"' "a two-line .git passes"
printf 'gitdir: \r%s\n' "$(sed 's/^gitdir: //' "$S/k1.git")" > "$W/.git"; t '! fq_wt_git_ok "$W"' "a .git with a CR inside its line passes"
printf ' %s\n' "$(cat "$S/k1.git")" > "$W/.git"; t '! fq_wt_git_ok "$W"' "a .git with a leading space passes"
rm "$W/.git"; mkdir "$W/.git"; t '! fq_wt_git_ok "$W"' "a .git folder passes"
rmdir "$W/.git"; t '! fq_wt_git_ok "$W"' "a missing .git passes"
cp "$S/k1.git" "$W/.git"; rmdir "$W/fk"

# --- fq_git: no hooks (a post-checkout hook runs on worktree add) and no fsmonitor
mkdir -p "$SR/.git/hooks"
printf '#!/bin/sh\necho hook > "%s/hook.mark"\n' "$S" > "$SR/.git/hooks/post-checkout"; chmod +x "$SR/.git/hooks/post-checkout"
command git -C "$SR" worktree add -q --detach "$S/h1" HEAD 2>/dev/null
t '[ -f "$S/hook.mark" ]' "the planted hook did not run for plain git (the test cannot see hooks)"
rm -f "$S/hook.mark"; fq_git -C "$SR" worktree add -q --detach "$S/h2" HEAD 2>/dev/null
t '[ ! -f "$S/hook.mark" ] && [ -d "$S/h2/a" ]' "fq_git ran the hook (or made no worktree)"
rm -f "$SR/.git/hooks/post-checkout"
printf '#!/bin/sh\necho fsm > "%s/fsm.mark"\nexit 1\n' "$S" > "$S/fsm.sh"; chmod +x "$S/fsm.sh"
command git -C "$SR" config core.fsmonitor "$S/fsm.sh"
command git -C "$W" status --porcelain > /dev/null 2>&1
if [ -f "$S/fsm.mark" ]; then
  rm -f "$S/fsm.mark"; fq_git -C "$W" status --porcelain > /dev/null 2>&1
  t '[ ! -f "$S/fsm.mark" ]' "fq_git ran the fsmonitor"
else
  echo "note: this git ran no fsmonitor hook for plain status; the fsmonitor case is not exercised"
fi
command git -C "$SR" config --unset core.fsmonitor

# --- fq_has_changes: a moved .git counts as changes (the gate then holds it) and runs no git there
newwt k3; W3=$SR/.claude/worktrees/cc-fq-k3
rm -f "$S/gitcalls"; t '! fq_has_changes k3 "$S/x.log" > /dev/null' "a clean worktree has changes"
printf 'package a\n' > "$W3/a/b.go"; t 'fq_has_changes k3 "$S/x.log" > /dev/null' "a changed worktree has none"
t 'gitin "$W3"' "fq_has_changes ran no git in a good worktree"
cp "$W3/.git" "$S/k3.git"; mkdir -p "$W3/fk"; printf 'gitdir: ./fk\n' > "$W3/.git"; rm -f "$S/gitcalls" "$W3/a/b.go"
t 'fq_has_changes k3 "$S/x.log" > /dev/null' "a moved .git does not count as changes"
t '! gitin "$W3" && grep -q "k3: its worktree.s .git does not point" "$LOGFILE"' "a moved .git: git ran there, or nothing was logged"

# --- fq_hunt_checks: a moved .git gets no replay, no git there, and the caller goes on
rm -f "$S/gitcalls"; mkdir -p "$S/rd"
fq_hunt_checks k3 HEAD a - - "$S/rd" "FOUND: x"; rc=$?
t '[ $rc = 0 ] && grep -q "no replay" "$S/rd/k3.checks" && grep -q "FOUND: x" "$S/rd/k3.checks"' "hunt checks on a moved .git: rc $rc"
t '! gitin "$W3"' "hunt checks ran git in a worktree with a moved .git"
cp "$S/k3.git" "$W3/.git"; rmdir "$W3/fk"

# --- go: GOWORK=off and GOENV=off in the runner's go and in the shim
# (a planted go settings file sets GOPRIVATE, which no environment here sets, so it shows when the file is read)
mkdir -p "$S/above"; printf 'go 1.22\n\nuse ./x\n' > "$SR/.claude/go.work"; printf 'GOPRIVATE=planted.example\n' > "$S/above/env"
t '[ "$($GO -C "$W3" env GOWORK)" != off ]' "plain go does not see a planted go.work (the test cannot see it)"
t '[ "$(GOENV="$S/above/env" $GO -C "$W3" env GOPRIVATE | tr -d "\r")" = planted.example ]' "plain go does not read a planted settings file (the test cannot see it)"
got=$(GOENV="$S/above/env" gatedgo -C "$W3" env GOWORK GOPRIVATE | tr -d '\r' | tr '\n' ' ')
t '[ "$got" = "off  " ]' "gatedgo: GOWORK, GOPRIVATE = '$got'"
rm -f "$SR/.claude/go.work"
t '[ "$(gatedgo -C "$W3" env GOFLAGS | tr -d "\r")" = "-mod=readonly -buildvcs=false" ]' "gatedgo: GOFLAGS lacks -buildvcs=false"
# GOENV=off must not move the caches or the toolchain (they come from the environment)
for v in GOMODCACHE GOCACHE GOPATH GOROOT GOTMPDIR; do
  t '[ "$(gatedgo -C "$W3" env $v)" = "$($GO -C "$W3" env $v)" ]' "gatedgo: $v differs from plain go"
done
# The shim's gate accepts only worktrees of the configured root, so a stub gate stands in; the layout is
# <S>/drafts_gate.py, <S>/drafts-env.sh and <S>/shim/go, <S>/shim/gofmt (the shims find the gate beside them).
mkdir -p "$S/sh/shim"; cp "$T/drafts-env.sh" "$S/sh/"; cp "$SHIM" "$S/sh/shim/go"; cp "$SHIMFMT" "$S/sh/shim/gofmt"
printf 'import sys\nsys.exit(0)\n' > "$S/sh/drafts_gate.py"
# The shims read only <S>/sh/drafts.env, literally (never the environment): shconf GO GOFMT writes it.
wp() { cygpath -m "$1" 2>/dev/null || printf '%s' "$1"; }
PYABS=$(command -v "$PY") || { echo "test-envh: no Python (set DRAFTS_PYTHON)"; exit 2; }
shconf() { printf 'DRAFTS_PYTHON=%s\nDRAFTS_GO=%s\nDRAFTS_GOFMT=%s\n' "$(wp "$PYABS")" "$(wp "$1")" "$(wp "$2")" > "$S/sh/drafts.env"; }
t '! grep -q "^import sys" "$SHIM"' "the real shim was replaced"
t 'grep -q "drafts_gate.py" "$SHIM"' "the shim no longer calls the gate"
t 'grep -q "DRAFTS_GOFMT" "$SHIMFMT"' "the gofmt shim no longer runs the configured gofmt"
shconf "$GO" "$S/real-env"
got=$(cd "$W3" && GOWORK="$S/above/go.work" GOENV="$S/above/env" bash "$S/sh/shim/go" env GOWORK GOPRIVATE 2>&1 | tr -d '\r' | tr '\n' ' ')
t '[ "$got" = "off  " ]' "shim: the model's GOWORK/GOENV survive: '$got'"
t '[ "$(cd "$W3" && bash "$S/sh/shim/go" env GOFLAGS 2>&1 | tr -d "\r")" = "-mod=readonly -buildvcs=false" ]' "shim: GOFLAGS lacks -buildvcs=false"
# variables the model's command line could carry that make go run another program or toolchain, or steer git, are dropped
printf '#!/bin/sh\nexec env\n' > "$S/real-env"; chmod +x "$S/real-env"
shconf "$S/real-env" "$S/real-env"
# every name on the drop list, one at a time
for v in GOCACHEPROG GOROOT GOTOOLDIR GOAUTH GOEXPERIMENT GODEBUG GOOS GOARCH GOARM GOAMD64 GOFIPS140 CC CXX GIT_DIR GIT_CONFIG_PARAMETERS GIT_WORK_TREE; do
  got=$(cd "$W3" && env "$v=planted" bash "$S/sh/shim/go" 2>&1 | grep "^$v=")
  t '[ -z "$got" ]' "shim passes on: $got"
done
t '(cd "$W3" && GOCACHE=keepme bash "$S/sh/shim/go" 2>&1 | grep -q "^GOCACHE=")' "shim dropped GOCACHE (the cache setting)"
# neither shim runs git (git reads the .git the model can write)
mkdir -p "$S/fakebin"; printf '#!/bin/sh\ntouch "%s/git.mark"\n' "$S" > "$S/fakebin/git"; chmod +x "$S/fakebin/git"
shconf "$GO" "$S/real-env"
(cd "$W3" && PATH="$S/fakebin:$PATH" bash "$S/sh/shim/go" version > /dev/null 2>&1; PATH="$S/fakebin:$PATH" bash "$S/sh/shim/gofmt" -l a > /dev/null 2>&1)
t '[ ! -f "$S/git.mark" ]' "a shim ran git"
# the gofmt shim drops every GIT_* too
got=$(cd "$W3" && GIT_DIR=z GIT_CONFIG_PARAMETERS=z GIT_EXTERNAL_DIFF=z bash "$S/sh/shim/gofmt" 2>&1 | grep "^GIT_" | tr '\n' ' ')
t '[ -z "$got" ]' "gofmt shim passes on: $got"

# --- the remote scripts: both set GOWORK and GOENV off
for f in grade-go.ps1 run-go.ps1; do
  p=$PSDIR/$f
  t 'grep -q "^ *\$env:GOWORK = .off.\s*$" "$p" && grep -q "^ *\$env:GOENV = .off.\s*$" "$p"' "$f: GOWORK/GOENV not off"
  t 'grep -q "^ *\$env:GOFLAGS = .-mod=readonly -buildvcs=false.\s*$" "$p"' "$f: GOFLAGS lacks -buildvcs=false"
done

# --- every git the library ran carried the no-hooks, no-fsmonitor flags
t '[ -s "$S/allcalls" ] && ! grep -qv "^git -c core.hooksPath=/dev/null -c core.fsmonitor=false " "$S/allcalls"' \
  "a library git ran without the flags: $(grep -v '^git -c core.hooksPath' "$S/allcalls" 2>/dev/null | head -2)"

# --- the graders (Python): GATE_ENV, the git flags, the gate before any git in grade_job, the snapshot's git flags
"$PY" -I "$T/test_envh.py" "$GRADER" "$RGRADE" "$W3" > "$S/py.out" 2>&1; prc=$?
while read -r line; do case $line in PASS*) ok ;; FAIL*) bad "${line#FAIL }" ;; esac; done < "$S/py.out"
t '[ $prc = 0 ]' "test_envh.py exit $prc: $(tail -2 "$S/py.out")"

echo "test-envh: $pass passed, $fail failed ($(basename "$LIB") $(basename "$SHIM") $(basename "$GRADER") $(basename "$RGRADE"))"
[ $fail -eq 0 ]
