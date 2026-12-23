#!/usr/bin/env bash
# Tests drafts-lib.sh's fq_grade_fixtest remote path: the fix-pass checks run on the remote test host.
#   bash test-fixtest-remote.sh [LIB] [--live]
# LIB defaults to drafts-lib.sh beside this script.
# Stub mode: python is a stub (drafts_gate.py passes; remote_grade.py records its arguments and exits $STUB_ARC) and
# gatedgo is a recorder, so each branch runs without a remote host or go. --live: the real python, go and remote test
# host (DRAFTS_REMOTE_HOST) on a tiny module; the remote and local runs must give the same verdict. --live skips
# with a message when no remote host is configured.
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
TD=$(cd "$(dirname "$0")" && pwd)
LIB=$TD/drafts-lib.sh
LIVE=0
for a in "$@"; do case $a in --live) LIVE=1 ;; *) LIB=$a ;; esac; done
REALPY=$(command -v "${DRAFTS_PYTHON:-python3}")
export DRAFTS_ENV; DRAFTS_ENV=$(mktemp); : > "$DRAFTS_ENV"
T0=$(mktemp -d)
trap 'rm -rf "$T0" "$DRAFTS_ENV"' EXIT
fails=0; n=0
ck() { n=$((n + 1)); if ! eval "$1"; then echo "FAIL $2"; fails=$((fails + 1)); fi; }

cat > "$T0/py" <<'EOF'
#!/usr/bin/env bash
case "$2" in
  */drafts_gate.py) exit 0 ;;
  */remote_grade.py) shift 2; echo "$*" >> "$STUB_CALLS"; echo "${STUB_OUT:-remote fixtest j1: pass}"; exit "${STUB_ARC:-0}" ;;
esac
exit 99
EOF
chmod +x "$T0/py"

# The job folder is a real worktree of a scratch repository, as the runner's are, since
# the runner runs no git in a worktree whose .git does not point at its own folder in the repository.
R0=$T0/repo; W=$R0/.claude/worktrees/cc-fq-j1; RD=$T0/rd; mkdir -p "$R0/p" "$RD"
git -C "$R0" init -q; git -C "$R0" config user.email t@example.invalid; git -C "$R0" config user.name t
git -C "$R0" config core.autocrlf false
printf 'module y\n\ngo 1.27\n' > "$R0/go.mod"
printf 'package p\n\nfunc Two() int { return 2 }\n' > "$R0/p/p.go"
printf 'package p\n\nimport "testing"\n\nfunc TestA(t *testing.T) {\n\tif Two() != 2 {\n\t\tt.Fatal("two")\n\t}\n}\n' > "$R0/p/p_test.go"
printf '/.claude/\n' > "$R0/.gitignore"
git -C "$R0" add -A; git -C "$R0" commit -qm base
git -C "$R0" worktree add -q --detach "$W" HEAD
fix() { printf 'package p\n\n// Two returns two.\nfunc Two() int { return %s }\n' "$1" > "$W/p/p.go"; }
fix 2  # the "fix": a non-test change, gofmt-clean

export DRAFTS_REMOTE_HOST=${DRAFTS_REMOTE_HOST:-stub-host}
LOGFILE=$T0/log; DRY=0; REPO=$R0; T=$TD; GATE_LOG=$T0/gate
# shellcheck disable=SC1090
. "$LIB"
export STUB_CALLS=$T0/calls

run() {
  rm -f "$T0/calls" "$T0/gocalls" "$RD"/j1.*
  fq_grade_fixtest j1 p '^(TestA|TestB)$' "$W" "$RD" > "$T0/out" 2>&1; RC=$?
}
field() { "$REALPY" -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$RD/j1.fixgrade.json" "$1"; }
calls() { [ -f "$1" ] && wc -l < "$1" | tr -d " " || echo 0; }

# ---- stub mode ----
PY=$T0/py
gatedgo() { echo "gatedgo $*" >> "$T0/gocalls"; return "${STUB_GO:-0}"; }

STUB_ARC=0 run
ck '[ $RC = 0 ] && [ "$(field verdict)" = ACCEPT ] && [ "$(field host)" = remote ]' "remote pass: rc $RC $(cat "$RD/j1.fixgrade.json")"
ck '[ "$(calls "$T0/gocalls")" = 0 ]' "remote pass ran go locally"
ck 'grep -q "^fixtest .* j1 p ^(TestA|TestB)\$ " "$T0/calls"' "remote args: $(cat "$T0/calls" 2>/dev/null)"
for c in "10:vet" "11:the named test does not pass over 3 runs" "12:the package's tests fail"; do
  STUB_ARC=${c%%:*} run
  ck '[ $RC != 0 ] && [ "$(field verdict)" = HOLD ] && [ "$(field reasons)" = "${c#*:}" ] && [ "$(field host)" = remote ]' \
    "remote ${c%%:*}: $(cat "$RD/j1.fixgrade.json")"
  ck '[ "$(calls "$T0/gocalls")" = 0 ]' "remote ${c%%:*} ran go locally"
done
for arc in 3 1 2 97; do
  STUB_ARC=$arc STUB_OUT='HOSTDOWN HostDown: ssh "x" \y' run
  ck '[ $RC = 0 ] && [ "$(field verdict)" = ACCEPT ] && [ "$(calls "$T0/gocalls")" = 3 ]' "fallback $arc: rc $RC go calls $(calls "$T0/gocalls")"
  ck '[ "$(field host)" = "local (remote exit $arc: HOSTDOWN HostDown: ssh x y)" ]' "fallback $arc host: $(field host 2>&1)"
done
ck 'sed -n 2p "$T0/gocalls" | grep -q -- "-count=3 -run ^(TestA|TestB)\$ ./p/"' "fallback named step: $(sed -n 2p "$T0/gocalls")"
STUB_ARC=3 STUB_GO=1 run
ck '[ "$(field verdict)" = HOLD ] && [ "$(field reasons)" = vet ] && [ "$(calls "$T0/gocalls")" = 1 ]' "fallback vet fail"
DRAFTS_GRADE_HOST=local STUB_ARC=0 run
ck '[ ! -f "$T0/calls" ] && [ "$(calls "$T0/gocalls")" = 3 ] && [ "$(field host)" = local ]' "forced local"
printf '\n// changed\n' >> "$W/p/p_test.go"
STUB_ARC=0 run
ck '[ ! -f "$T0/calls" ] && [ "$(calls "$T0/gocalls")" = 0 ] && [ "$(field verdict)" = HOLD ]' "a changed test file reached the remote host"
git -C "$W" checkout -q -- p/p_test.go
printf 'package p\nfunc  Two() int { return 2 }\n' > "$W/p/p.go"
STUB_ARC=0 run
ck '[ ! -f "$T0/calls" ] && [ "$(field reasons)" = gofmt ]' "gofmt failure reached the remote host: $(cat "$RD/j1.fixgrade.json")"
fix 2
# a worktree whose .git points elsewhere: held, and no git, go or remote run
cp "$W/.git" "$T0/gitfile"; mkdir -p "$W/fk"; printf 'gitdir: ./fk\n' > "$W/.git"
STUB_ARC=0 run
ck '[ ! -f "$T0/calls" ] && [ "$(calls "$T0/gocalls")" = 0 ] && [ "$(field verdict)" = HOLD ] && [ "$(field reasons)" = "its .git does not point into the repository" ]' \
  "a moved .git was graded: $(cat "$RD/j1.fixgrade.json")"
cp "$T0/gitfile" "$W/.git"; rmdir "$W/fk"

# ---- live: remote and local agree ----
if [ $LIVE = 1 ] && [ "$DRAFTS_REMOTE_HOST" = stub-host ]; then echo "live: skipped (no remote test host: set DRAFTS_REMOTE_HOST)"; elif [ $LIVE = 1 ]; then
  PY=$REALPY
  unset -f gatedgo
  # shellcheck disable=SC1090
  . "$LIB"
  for v in 2:ACCEPT 3:HOLD; do
    fix "${v%%:*}"
    run; a="$(field verdict) $(field reasons)"; ah=$(field host)
    ck '[ -s "$RD/j1.vet" ] || [ -f "$RD/j1.vet" ]' "live: no vet file"
    DRAFTS_GRADE_HOST=local run; o="$(field verdict) $(field reasons)"; oh=$(field host)
    ck '[ "$ah" = remote ] && [ "$oh" = local ]' "live hosts: $ah / $oh ($(tail -1 "$RD/j1.remotehost" 2>/dev/null))"
    ck '[ "$a" = "$o" ] && [ "${a%% *}" = "${v#*:}" ]' "live verdicts differ: remote '$a' local '$o' (want ${v#*:})"
  done
fi

echo "test-fixtest-remote ($(basename "$LIB")$([ $LIVE = 1 ] && echo ', live')): $n checks, $fails failed"
[ $fails = 0 ]
