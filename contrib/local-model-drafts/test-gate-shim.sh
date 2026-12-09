#!/usr/bin/env bash
# Tests the gate's shim mode: the worktree is taken from the working folder, never from git, and its .git is
# checked before anything, so a .git naming a planted repository (core.worktree = another, clean worktree) cannot
# make the gate judge the wrong folder. Runs temp copies of the gate and the shims (the real go and gofmt are
# replaced by stubs that print a marker line), with the worktree root pointed at a scratch repository.
#   bash test-gate-shim.sh
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
T=$(cd "$(dirname "$0")" && pwd)
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
t() { if eval "$1"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $2"; fi; }
SR=$S/repo; mkdir -p "$SR/a"
g() { git -C "$SR" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$SR/go.mod"; printf 'package a\n\nfunc A() int { return 1 }\n' > "$SR/a/a.go"
printf '/.claude/\n' > "$SR/.gitignore"; g add -A; g commit -q -m base
WT=$SR/.claude/worktrees
g worktree add -q -b w/t1 "$WT/cc-fq-t1" HEAD; g worktree add -q -b w/t2 "$WT/cc-fq-t2" HEAD
W1=$WT/cc-fq-t1; W2=$WT/cc-fq-t2
# the copies: <S>/drafts_gate.py, <S>/drafts-env.sh, <S>/shim/go, <S>/shim/gofmt (the shims find the gate beside them)
mkdir -p "$S/shim"; cp "$T/drafts_gate.py" "$T/drafts-env.sh" "$S/"; cp "$T/shim/go" "$T/shim/gofmt" "$S/shim/"
printf '#!/usr/bin/env bash\necho RAN-go\n' > "$S/real-go"; printf '#!/usr/bin/env bash\necho RAN-gofmt\n' > "$S/real-gofmt"
chmod +x "$S/real-go" "$S/real-gofmt"
# The shims and the gate in shim mode read only <S>/drafts.env, literally, never the environment. Paths there are
# absolute, in C:/... form on Windows (cygpath -m) so the Python gate reads them too.
wp() { cygpath -m "$1" 2>/dev/null || printf '%s' "$1"; }
PYABS=$(command -v "${DRAFTS_PYTHON:-python3}") || { echo "test-gate-shim: no Python (set DRAFTS_PYTHON)"; exit 2; }
GITABS=$(command -v git) || { echo "test-gate-shim: no git"; exit 2; }
[ -f "$GITABS.exe" ] && GITABS=$GITABS.exe
# conf [KEY=VALUE ...] [-KEY ...]: writes <S>/drafts.env. KEY=VALUE lines go first (the first line for a key wins);
# -KEY leaves that key's default line out.
conf() {
  local a skip=" "
  for a in "$@"; do case $a in -*) skip="$skip${a#-} " ;; esac; done
  {
    for a in "$@"; do case $a in -*) ;; *) printf '%s\n' "$a" ;; esac; done
    for a in "DRAFTS_PYTHON=$(wp "$PYABS")" "DRAFTS_WORKTREES=$(wp "$WT")" "DRAFTS_GO=$(wp "$S/real-go")" \
      "DRAFTS_GOFMT=$(wp "$S/real-gofmt")" "DRAFTS_GATE_LOG=$(wp "$S/gate.log")" "DRAFTS_GIT=$(wp "$GITABS")" \
      "DRAFTS_LIST_REFUSED_NAMES=$(wp "$T/lists/refused-names.txt")" \
      "DRAFTS_LIST_REFUSED_LITERALS=$(wp "$T/lists/refused-literals.txt")" \
      "DRAFTS_LIST_ALLOWED_LITERALS=$(wp "$T/lists/allowed-literals.txt")"; do
      case $skip in *" ${a%%=*} "*) ;; *) printf '%s\n' "$a" ;; esac
    done
  } > "$S/drafts.env"
}
conf
t 'grep -q "DRAFTS_GO" "$S/shim/go" && grep -q "DRAFTS_GOFMT" "$S/shim/gofmt"' "the shim copies do not name the stubs' variables"
conf "DRAFTS_GO="
t '! (cd "$W1" && bash "$S/shim/go" version 2>&1) | grep -q RAN-' "the go shim ran with no real go configured"
conf "DRAFTS_GOFMT="
t '! (cd "$W1" && bash "$S/shim/gofmt" -l a 2>&1) | grep -q RAN-' "the gofmt shim ran with no real gofmt configured"
sh_go() { (cd "$1" && bash "$S/shim/go" "${@:2}" 2>&1); }

# --- nothing in the shim context comes from the environment (a model command line could set it)
printf '#!/usr/bin/env bash\necho RAN-evil\n' > "$S/evil-go"; chmod +x "$S/evil-go"
printf '#!/usr/bin/env bash\nexit 0\n' > "$S/fakepy"; chmod +x "$S/fakepy"
: > "$S/empty-list.txt"; printf 'zz-refused-*\n' > "$S/names.txt"
printf 'DRAFTS_PYTHON=%s\nDRAFTS_GO=%s\nDRAFTS_GOFMT=%s\nDRAFTS_LIST_REFUSED_NAMES=%s\n' "$(wp "$S/fakepy")" \
  "$(wp "$S/evil-go")" "$(wp "$S/evil-go")" "$(wp "$S/empty-list.txt")" > "$S/evil.env"
conf
t 'sh_go "$W1" version | grep -q RAN-go' "the shim refused with a full drafts.env: $(sh_go "$W1" version)"
# (c) DRAFTS_GO from the environment: the drafts.env one runs instead
out=$(cd "$W1" && DRAFTS_GO="$S/evil-go" bash "$S/shim/go" version 2>&1)
t 'grep -q RAN-go <<<"$out" && ! grep -q RAN-evil <<<"$out"' "an environment DRAFTS_GO was used: $out"
# (c) a key drafts.env leaves out is not taken from the environment either
conf -DRAFTS_GOFMT
out=$(cd "$W1" && DRAFTS_GOFMT="$S/evil-go" bash "$S/shim/gofmt" -l a 2>&1)
t '! grep -q RAN- <<<"$out"' "the gofmt shim ran an environment DRAFTS_GOFMT: $out"
# (b) DRAFTS_PYTHON (a stub that always passes) from the environment or from a DRAFTS_ENV file: still refused
conf -DRAFTS_PYTHON
t '! sh_go "$W1" run . | grep -q RAN-' "go run ran with no Python in drafts.env"
out=$(cd "$W1" && DRAFTS_PYTHON="$S/fakepy" bash "$S/shim/go" run . 2>&1)
t '! grep -q RAN- <<<"$out"' "an environment DRAFTS_PYTHON stood in for the gate: $out"
out=$(cd "$W1" && DRAFTS_ENV="$S/evil.env" bash "$S/shim/go" run . 2>&1)
t '! grep -q RAN- <<<"$out"' "a DRAFTS_ENV file stood in for drafts.env: $out"
conf "DRAFTS_PYTHON=$(wp "$S/fakepy")"
t 'sh_go "$W1" run . | grep -q RAN-go' "the always-passing stub did not stand in when drafts.env named it (the test cannot see it)"
# a value typed with $ or ~ is not expanded in the shim (a model could set HOME)
conf 'DRAFTS_GO=$HOME/real-go'
t '! sh_go "$W1" version | grep -q RAN-' "a \$HOME value was expanded"
conf "DRAFTS_GO=~/real-go"
t '! sh_go "$W1" version | grep -q RAN-' "a ~ value was expanded"
# (a) the gate in shim mode: its lists come from drafts.env beside it, never from the environment or DRAFTS_ENV
conf "DRAFTS_LIST_REFUSED_NAMES=$(wp "$S/names.txt")"
printf 'x\n' > "$W1/zz-refused-1.txt"
gate_shim() { (cd "$W1" && "$@" "$PYABS" -I "$S/drafts_gate.py" shim go - test ./... > /dev/null 2>&1); }
gate_shim env; rc=$?
t '[ $rc = 3 ]' "a name on the drafts.env list passed the gate (rc $rc)"
gate_shim env DRAFTS_LIST_REFUSED_NAMES="$S/empty-list.txt"; rc=$?
t '[ $rc = 3 ]' "an environment list replaced the drafts.env list in shim mode (rc $rc)"
# a complete settings file that differs only in its (empty) names list
{ printf 'DRAFTS_LIST_REFUSED_NAMES=%s\n' "$(wp "$S/empty-list.txt")"; cat "$S/drafts.env"; } > "$S/evil-gate.env"
gate_shim env DRAFTS_ENV="$S/evil-gate.env"; rc=$?
t '[ $rc = 3 ]' "a DRAFTS_ENV file replaced drafts.env in shim mode (rc $rc)"
conf "DRAFTS_LIST_REFUSED_NAMES=$(wp "$S/empty-list.txt")"
gate_shim env; rc=$?
t '[ $rc = 0 ]' "with an empty list in drafts.env the file was still refused (the test cannot see the list): rc $rc"
# a relative list path in drafts.env counts as unset in shim mode: refused
conf "DRAFTS_LIST_REFUSED_NAMES=lists/refused-names.txt"
gate_shim env; rc=$?
t '[ $rc = 3 ]' "a relative list path was used in shim mode (rc $rc)"
# refused names match the base name too: secrets.* refuses a/b/secrets.txt
rm -f "$W1/zz-refused-1.txt"; printf 'secrets.*\n' > "$S/names.txt"
conf "DRAFTS_LIST_REFUSED_NAMES=$(wp "$S/names.txt")"
mkdir -p "$W1/a/b"; printf 'x\n' > "$W1/a/b/secrets.txt"
gate_shim env; rc=$?
t '[ $rc = 3 ]' "secrets.* did not refuse a/b/secrets.txt (rc $rc)"
rm -rf "$W1/a/b"
conf
# ordinary use passes
t 'sh_go "$W1" test ./... | grep -q RAN-go' "ordinary go test in the worktree refused: $(sh_go "$W1" test ./...)"
t 'sh_go "$W1/a" test . | grep -q RAN-go' "go test in a subfolder refused: $(sh_go "$W1/a" test .)"
t 'sh_go "$W1" version | grep -q RAN-go' "go version refused"
t 'sh_go "$W1" -C a test . | grep -q RAN-go' "go -C into a subfolder refused: $(sh_go "$W1" -C a test .)"
t 'sh_go "$W1" vet ./a/... | grep -q RAN-go' "go vet ./a/... refused"
# Windows trims trailing dots and spaces, so such parts are refused
for bad in "a. " "a/.. " "./a." "a /b" "...."; do
  t '! sh_go "$W1" test "$bad" | grep -q RAN-go' "a path part Windows trims passed: '$bad'"
done
t '! sh_go "$W1" -C "a. " test . | grep -q RAN-go' "a -C folder Windows trims passed"
# every -coverpkg pattern and every package path is judged like -coverprofile (fix set v0.1.2, F8/F9)
t '! sh_go "$W1" test -coverpkg=../x ./... | grep -q RAN-go' "-coverpkg outside the worktree passed"
t '! sh_go "$W1" test -coverpkg=./...,.git/x ./... | grep -q RAN-go' "a second -coverpkg pattern naming .git passed"
t '! sh_go "$W1" test ./.claude/x | grep -q RAN-go' "a package path in .claude passed"
t 'sh_go "$W1" test -coverpkg=./... ./... | grep -q RAN-go' "-coverpkg=./... refused: $(sh_go "$W1" test -coverpkg=./... ./...)"
# outside the worktrees, and the worktrees folder itself
t '! sh_go "$S" test ./... | grep -q RAN-go' "go ran outside the worktrees"
t '! sh_go "$WT" version | grep -q RAN-go' "go ran in the worktrees folder itself"
# the model's file tools rewrite .git to name a planted repository whose core.worktree is the clean W2,
# and add a file the gate refuses
printf 'package a\n\nimport _ "os/exec"\n' > "$W1/a/x_test.go"
t '! sh_go "$W1" test ./... | grep -q RAN-go' "the gate passed an os/exec test file (the test cannot see the gate)"
git init -q --bare "$W1/fk"; git config -f "$W1/fk/config" core.bare false; git config -f "$W1/fk/config" core.worktree "$(cygpath -m "$W2")"
cp "$W1/.git" "$S/t1.git"; printf 'gitdir: ./fk\n' > "$W1/.git"
out=$(sh_go "$W1" test ./...)
t '! grep -q RAN-go <<<"$out"' "go ran on a planted .git: $out"
t 'grep -q "points somewhere else\|GATE REFUSED" <<<"$out"' "no refusal message: $out"
out=$(cd "$W1" && bash "$S/shim/gofmt" -l a 2>&1)
t '! grep -q RAN-gofmt <<<"$out"' "gofmt ran on a planted .git: $out"
out=$(sh_go "$W1" version)
t '! grep -q RAN-go <<<"$out"' "go version ran on a planted .git: $out"
for sub in "env GOFLAGS" "doc fmt"; do
  out=$(sh_go "$W1" $sub)
  t '! grep -q RAN-go <<<"$out"' "go $sub ran on a planted .git: $out"
done
cp "$S/t1.git" "$W1/.git"; rm -rf "$W1/fk" "$W1/a/x_test.go"
t 'sh_go "$W1" test ./... | grep -q RAN-go' "the restored worktree was refused"

# --- git: the gate runs it by the absolute path DRAFTS_GIT from its own folder, never a git.exe in the worktree
conf -DRAFTS_GIT
out=$(sh_go "$W1" version)
t '! grep -q RAN- <<<"$out" && grep -q DRAFTS_GIT <<<"$out"' "the shim ran with no DRAFTS_GIT in drafts.env: $out"
conf "DRAFTS_GIT=git"
t '! sh_go "$W1" version | grep -q RAN-' "a relative DRAFTS_GIT was used"
conf 'DRAFTS_GIT=$HOME/git'
out=$(cd "$W1" && DRAFTS_GIT="$GITABS" bash "$S/shim/go" version 2>&1)
t '! grep -q RAN- <<<"$out"' "an unexpanded DRAFTS_GIT ran, or the environment's DRAFTS_GIT stood in: $out"
conf
# A git.exe the model built in its worktree (go build writes <name>.exe there) does not stand in for git, also with
# Windows' current-folder lookup on. The stand-in is Git for Windows' true.exe renamed: like the review's empty
# go program it prints nothing and exits 0, so a gate that ran it would see no changed file at all.
HN=/usr/bin/true.exe
if [ -f "$HN" ]; then
  cp "$HN" "$W1/git.exe"; printf 'package a\n\nimport _ "os/exec"\n' > "$W1/a/x_test.go"
  out=$(cd "$W1" && env -u NoDefaultCurrentDirectoryInExePath bash "$S/shim/go" test ./... 2>&1)
  t '! grep -q RAN-go <<<"$out"' "a git.exe in the worktree stood in for git: $out"
  rm -f "$W1/git.exe" "$W1/a/x_test.go"
else
  echo "note: no /usr/bin/true.exe here; the planted git.exe case runs on Windows (Git Bash) only"
fi
t 'sh_go "$W1" test ./... | grep -q RAN-go' "the worktree was refused after the git cases"

# --- the gate log: with no DRAFTS_GATE_LOG the shim writes gate.log beside the scripts, the file the runner counts
# (DRAFTS_HOME typed with $HOME is not a path in the shim, so it cannot decide where the log goes)
conf -DRAFTS_GATE_LOG 'DRAFTS_HOME=$HOME/.agent-foreman/drafts'
rm -f "$S/gate.log"; sh_go "$W1" version > /dev/null
RUNNER_FILE=$T/drafts-queue.sh
rl=$(unset DRAFTS_GATE_LOG; T=$S; HOME_DIR=$S/home; eval "$(grep -m1 '^GATE_LOG=' "$RUNNER_FILE")"; printf '%s' "$GATE_LOG")
t '[ -s "$S/gate.log" ] && [ "$rl" = "$S/gate.log" ]' "the shim's default log is not the runner's: shim $(ls "$S"/gate.log 2>&1), runner $rl"
# a DRAFTS_GATE_LOG that is set but not an absolute path refuses (it would split the log from the runner's)
conf "DRAFTS_GATE_LOG=gate.log"
t '! sh_go "$W1" version | grep -q RAN-' "a relative DRAFTS_GATE_LOG was accepted"

# --- go variables Claude Code lets through on a command line (its safe list) never reach go: the target ones are
# unset, the module and cgo ones forced
printf '#!/usr/bin/env bash\necho "M=$GO111MODULE O=$GOOS C=$CGO_ENABLED A=$GOARM64"\n' > "$S/env-go"; chmod +x "$S/env-go"
conf "DRAFTS_GO=$(wp "$S/env-go")"
out=$(cd "$W1" && GO111MODULE=off GOOS=plan9 CGO_ENABLED=1 GOARM64=v9.0 bash "$S/shim/go" version 2>&1)
t 'grep -qx "M=on O= C=0 A=" <<<"$out"' "a command-line go variable reached go: $out"
conf
echo "test-gate-shim: $pass passed, $fail failed "
[ $fail -eq 0 ]
