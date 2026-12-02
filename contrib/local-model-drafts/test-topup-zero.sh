#!/usr/bin/env bash
# Tests for the top-up sweep's zero-yield mark: a sweep that skipped heavy packages (the user present) writes no
# mark, so the night sweep at the same commit still runs.
#   bash test-topup-zero.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=${1:-$HERE/drafts-queue.sh}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
eval "$(sed -n '/^topup() {/,/^}/p; /^is_heavy_pkg()/p' "$RUNNER")"
type topup > /dev/null 2>&1 || { echo "FAIL: topup not found in $RUNNER"; exit 1; }
QROOT=$S/q; RUNS=$S/runs; LOGFILE=$S/log; T=$S/tools; PY=true
mkdir -p "$QROOT/pending" "$QROOT/running" "$RUNS" "$T"
LAST_TOPUP_FILE=$QROOT/topup.last; ZERO_TOPUP_FILE=$QROOT/topup.zero; TOPUP_MAX=12; TOPUP_LOW=4
HEAVY_PKGS="internal/heavy/a internal/heavy/b"; DRAFTS_TOPUP_BASE=abc1234
fq_log() { echo "$*" >> "$LOGFILE"; }
now_epoch() { echo 1000; }
topup_due() { return 0; }
topup_master() { echo abc1234; }
# the enqueue stand-in: PY=true accepts every job
export DRAFTS_TOPUP=$S/sweep.sh
run() { printf '#!/bin/bash\nprintf "%%s\\n" %s\n' "$1" > "$DRAFTS_TOPUP"; chmod +x "$DRAFTS_TOPUP"; rm -f "$ZERO_TOPUP_FILE"; topup > /dev/null; }
HEAVY="'c1 cover b1.md internal/heavy/a f.go x'"
LIGHT="'c2 cover b2.md internal/light/c f.go x'"

# 1: daytime, only heavy work found: skipped, and no zero mark
GATE_NIGHT=0; GATE_AWAY=0; run "$HEAVY"
[ ! -f "$ZERO_TOPUP_FILE" ] && ok || bad "1 zero mark written after a heavy-only daytime sweep"
grep -q "c1 skipped (heavy package" "$LOGFILE" && ok || bad "1 heavy job not skipped"
# 2: nothing found at all: the mark is written
GATE_NIGHT=0; run "''"
[ -f "$ZERO_TOPUP_FILE" ] && ok || bad "2 no zero mark after an empty sweep"
grep -q "^abc1234 1000$" "$ZERO_TOPUP_FILE" 2>/dev/null && ok || bad "2 mark content: $(cat "$ZERO_TOPUP_FILE" 2>/dev/null)"
# 3: night, heavy work: enqueued, no mark
GATE_NIGHT=1; run "$HEAVY"
[ ! -f "$ZERO_TOPUP_FILE" ] && ok || bad "3 zero mark after a night sweep that enqueued"
# 4: light work found in the daytime: enqueued, no mark
GATE_NIGHT=0; run "$LIGHT"
[ ! -f "$ZERO_TOPUP_FILE" ] && ok || bad "4 zero mark after a sweep that enqueued"
echo "test-topup-zero: $pass passed, $fail failed ($RUNNER)"
[ $fail -eq 0 ]
