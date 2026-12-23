#!/usr/bin/env bash
# Tests for the runner's post-run gate on draft jobs and for remote-gotest.sh's argument checks.
#  - A draft (dr-*, a logtriage job that writes code) that left changes gets the same post-run checks as the
#    test-writing kinds: no gate line means held (the queue goes on; a test-writing job with no gate line stops
#    it), a refused file means held. One that changed nothing, and a plain
#    logtriage job, go to done as before. (drafts-queue.sh --dry-run with stubs: no model, git, worktree or gate.)
#  - remote-gotest.sh refuses a --dir or --rev that is not a plain relative folder or ref, before anything is
#    sent (scp and ssh are stubs that record their calls).
#   bash test-runner-guards.sh [FOLDER]   (FOLDER holding the scripts; default: this script's folder)
# Uses temp folders only. Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-$HERE}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
t() { if eval "$1"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $2"; fi; }
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_PYTHON=${DRAFTS_PYTHON:-python3}

# ---- draft jobs: the post-run gate
mkdir -p "$S/b" "$S/repo"; echo "brief" > "$S/b/b.md"
printf '#!/bin/sh\necho "{\\"ok\\":true,\\"night\\":true,\\"away\\":true}"\nexit 0\n' > "$S/wgate.sh"
cat > "$S/run.sh" <<'EOF'
#!/bin/bash
for i in 1 2 3 4 5; do echo "Report line $i: the draft changed internal/a/a.go and left its open choices for review."; done
[ "${STUB_CHANGES:-0}" = 1 ] && echo "CHANGES"
[ "${STUB_GATE:-0}" = 1 ] && echo "12-01 12:00:00 ok w go test ./internal/a/" >> "$DRAFTS_GATE_LOG"
echo "Verdict: ACCEPT"
echo "Outcome: ok"
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' > "$S/grade.sh"
chmod +x "$S/wgate.sh" "$S/run.sh" "$S/grade.sh"
export DRAFTS_HOME="$S/h" DRAFTS_ROOT="$S/q" DRAFTS_RUNS="$S/runs" DRAFTS_BRIEFS="$S/b" DRAFTS_STATE="$S/st"
export DRAFTS_REPOS="main=$S/repo" DRAFTS_GATE="$S/wgate.sh" DRAFTS_RUN="$S/run.sh" DRAFTS_GRADE="$S/grade.sh"
export DRAFTS_GATE_LOG="$S/gate.log" DRAFTS_MAXLOOPS=1 DRAFTS_POLL=0 DRAFTS_RETRY=0
unset DRAFTS_TOPUP DRAFTS_QUIET_START DRAFTS_QUIET_END
# drun ID CHANGES(0/1) GATE_LINE(0/1) FILE_GATE_REFUSES(0/1) [KIND]: one dry-run loop with that one job pending
drun() {
  rm -rf "$S/q" "$S/runs"; mkdir -p "$S/q/pending"
  echo "$1 ${5:-logtriage} b.md abcdef1 40 internal/a - - - -" > "$S/q/pending/1-0-20261201120000-$1.job"
  local refuse=""; [ "$4" = 1 ] && refuse=1
  STUB_CHANGES=$2 STUB_GATE=$3 DRAFTS_FGATE_FAIL=$refuse bash "$SRC/drafts-queue.sh" run --dry-run > "$S/$1.out" 2>&1
}
where() { ls "$S/q/done" "$S/q/held" 2>/dev/null | grep -q -- "-$1\.job$" || { echo none; return; }
  ls "$S/q/held" 2>/dev/null | grep -q -- "-$1\.job$" && echo held || echo done; }
drun dr-t1 1 1 1
t '[ "$(where dr-t1)" = held ] && grep -q "safety gate refused the files" "$S/runs/dr-t1/reason.txt"' "a draft whose files the gate refuses was not held: $(where dr-t1)"
drun dr-t2 1 1 0
t '[ "$(where dr-t2)" = done ]' "ok: a clean draft was not passed on: $(where dr-t2) ($(tail -3 "$S/dr-t2.out" | tr '\n' ' '))"
drun dr-t3 0 0 1
t '[ "$(where dr-t3)" = done ]' "ok: a draft that changed nothing was held: $(where dr-t3)"
# Two loops: a queue that goes on reaches the loop limit; one that stops ends before it.
DRAFTS_MAXLOOPS=2 drun dr-t4 1 0 0
t '[ "$(where dr-t4)" = held ] && grep -q "no command went through the safety gate" "$S/runs/dr-t4/reason.txt" && grep -q "held: dr-t4 (a draft) changed files but ran no command" "$S/dr-t4.out" && ! grep -q "stop: dr-t4" "$S/dr-t4.out" && grep -q "loop limit reached" "$S/dr-t4.out"' "a draft with changes and no gate line was not held (or stopped the queue): $(where dr-t4)"
DRAFTS_MAXLOOPS=2 drun fx-t6 1 0 0 fixtest
t '[ "$(where fx-t6)" = held ] && grep -q "stop: fx-t6 ran no command through the safety gate" "$S/fx-t6.out" && ! grep -q "loop limit reached" "$S/fx-t6.out"' "a test-writing job with no gate line did not stop the queue: $(where fx-t6) ($(tail -3 "$S/fx-t6.out" | tr '\n' ' '))"
drun lt-t5 0 0 1
t '[ "$(where lt-t5)" = done ]' "ok: a plain logtriage job was held: $(where lt-t5)"

# ---- remote-gotest.sh: --dir and --rev are checked before anything is sent
R2=$S/src; mkdir -p "$R2/internal/a"
git -C "$R2" init -q; git -C "$R2" config core.autocrlf false
printf 'package a\n' > "$R2/internal/a/a.go"
git -C "$R2" -c user.name=t -c user.email=t@example.test add -A
git -C "$R2" -c user.name=t -c user.email=t@example.test commit -q -m base
mkdir -p "$S/rbin"
for c in scp ssh; do printf '#!/bin/sh\necho "%s $*" >> "%s/sent.log"\nexit 0\n' "$c" "$S" > "$S/rbin/$c"; chmod +x "$S/rbin/$c"; done
rg() {
  rm -f "$S/sent.log"
  PATH="$S/rbin:$PATH" DRAFTS_REMOTE_HOST=stubhost DRAFTS_LIST_REMOTE_SKIP="$SRC/lists/remote-skip.txt" \
    bash "$SRC/remote-gotest/remote-gotest.sh" "$R2" lbl "$@" > "$S/rg.out" 2>&1
}
for d in "a'; Remove-Item x; '" "../x" "a/../../x" "/abs" "a b" "C:/x" ".."; do
  rg --dir "$d" -- test ./...; rc=$?
  t '[ $rc = 2 ] && [ ! -f "$S/sent.log" ] && grep -q "bad --dir" "$S/rg.out"' "--dir '$d' was not refused before sending (rc $rc: $(tail -1 "$S/rg.out"))"
done
rg --rev "--output=$S/evil.tar" -- test ./...; rc=$?
t '[ $rc = 2 ] && [ ! -f "$S/sent.log" ] && [ ! -e "$S/evil.tar" ] && grep -q "bad --rev" "$S/rg.out"' "--rev '--output=...' was not refused (rc $rc: $(tail -1 "$S/rg.out"))"
rg --dir internal/a -- test ./...; rc=$?
t '[ $rc = 0 ] && grep -q "^ssh .*stubhost" "$S/sent.log"' "ok: --dir internal/a was not sent (rc $rc: $(tail -2 "$S/rg.out" | tr '\n' ' '))"
# (--rev's snapshot itself needs a git whose archive takes --pathspec-from-file; only the check is tested here)
rg --rev HEAD -- test ./...
t '! grep -q "bad --rev" "$S/rg.out"' "ok: --rev HEAD was refused: $(tail -1 "$S/rg.out")"

# run-go.ps1 (the remote side) checks -Dir itself too, before it looks for the snapshot. Run here with a temp
# USERPROFILE, so nothing outside the temp folder is touched.
if command -v powershell.exe > /dev/null 2>&1; then
  mkdir -p "$S/up/agent-foreman-build"; UPW=$(cygpath -w "$S/up")
  rgo() { USERPROFILE="$UPW" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$SRC/remote-gotest/run-go.ps1")" \
    -Label lbl -ArgsB64 W10= -Dir "$1" 2>&1 | tr -d '\r'; }
  for d in '..\x' 'a\..\..\x' '\abs' 'C:\x' "a'b" 'a b' '..'; do
    out=$(rgo "$d"); t '[ "$out" = "bad Dir" ]' "run-go.ps1 took -Dir '$d': $out"
  done
  out=$(rgo 'internal\a'); t 'grep -q "^missing " <<<"$out"' "ok: run-go.ps1 refused -Dir internal\\a: $out"
fi

# ---- quiet hours out of range: the queue runner refuses to start, as the PowerShell side counts them as malformed
for set in "25:00|06:00" "10:00|6:61" "9:60|10:00" "24:00|06:00" "12:5|13:00"; do
  out=$(DRAFTS_QUIET_START=${set%|*} DRAFTS_QUIET_END=${set#*|} bash "$SRC/drafts-queue.sh" list 2>&1); rc=$?
  t '[ $rc = 2 ] && grep -q "must both be HH:MM" <<<"$out"' "quiet hours '$set' were accepted (rc $rc): $out"
done
for set in "9:30|23:59" "00:00|23:59"; do
  out=$(DRAFTS_QUIET_START=${set%|*} DRAFTS_QUIET_END=${set#*|} bash "$SRC/drafts-queue.sh" list 2>&1); rc=$?
  t '! grep -q "must both be HH:MM" <<<"$out"' "ok: quiet hours '$set' were refused: $out"
done

echo "test-runner-guards: $pass passed, $fail failed ($SRC)"
[ $fail -eq 0 ]
