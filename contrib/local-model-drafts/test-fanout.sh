#!/usr/bin/env bash
# Tests for fan-out (drafts_enqueue.py --targets): one job per target, the three DRAFTS_FANOUT shapes (also per lane),
# every refusal with its line number, taken ids, all-or-nothing writes, a plain request unchanged; and the runner's
# fan-in call after a target job finishes or is held (drafts_fanin.py itself is tested by test_drafts_fanin.py).
#   bash test-fanout.sh [RUNNER]   (RUNNER defaults to drafts-queue.sh beside this script)
# Temp folders only; the model is a stub (DRAFTS_RUN); no network. Set DRAFTS_PYTHON when python3 is not a working Python 3.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
RUNNER=${1:-$HERE/drafts-queue.sh}
PY=${DRAFTS_PYTHON:-python3}
REALPY=$(command -v "$PY" 2>/dev/null || true)
[ -n "$REALPY" ] || { echo "test-fanout: no Python 3 (set DRAFTS_PYTHON)"; exit 2; }
S=$(mktemp -d); S=$(cd "$S" && pwd -P); trap 'chmod -R u+rwx "$S" 2>/dev/null; rm -rf "$S"' EXIT
BASH_BIN=bash; [ -x /bin/bash ] && BASH_BIN=/bin/bash
pass=0; fail=0; skipped=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
skipcase() { skipped=$((skipped + 1)); echo "SKIP: $*"; }   # a case this machine cannot run: never counted as a pass
# the file must exist, and must not hold the pattern (a missing file is a failure, not a pass)
nolines() {  # file pattern message
  if [ ! -f "$1" ]; then bad "$3 (the file $1 does not exist)"; elif grep -q -- "$2" "$1"; then bad "$3"; else ok; fi
}
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_PYTHON=$REALPY
unset DRAFTS_AGENTS DRAFTS_FANOUT DRAFTS_FANOUT_B DRAFTS_FANOUT_CLOUD_A DRAFTS_FIRST DRAFTS_AGENT DRAFTS_TOPUP DRAFTS_QUIET_START DRAFTS_QUIET_END \
  DRAFTS_REPORT_POINT DRAFTS_REPORT_TURNS DRAFTS_PROGRESS DRAFTS_GATE_REPO DRAFTS_CHAIN_MAX DRAFTS_CONT_MAX DRAFTS_GATE DRAFTS_RUN DRAFTS_GRADE INJ INJ_AT INJ_RM
export DRAFTS_HOME="$S/h" DRAFTS_ROOT="$S/q" DRAFTS_BRIEFS="$S/b" DRAFTS_REPOS="main=$S/repo other=$S/repo2"
mkdir -p "$S/b" "$S/repo" "$S/repo2" "$S/q" "$S/cwd"
TAB=$(printf '\t')
printf '# Brief\nGrade: S2\nHunt for bugs.\n' > "$S/b/b.md"; cp "$S/b/b.md" "$S/b.orig"

enq() { "$REALPY" -I "$HERE/drafts_enqueue.py" "$@"; }
# the request lines: tl LINE... writes the targets file, one argument per line
tl() { printf '%s\n' "$@" > "$S/targets.txt"; }
fo() {  # id [extra args]: a hunt fan-out of $S/targets.txt
  local id=$1; shift
  enq --prio 2 --kind hunt --id "$id" --brief b.md --base abcdef1 --turns 40 --targets "$S/targets.txt" "$@" > "$S/enq.out" 2>&1
}
njobs() { ls "$S/q/pending" 2>/dev/null | grep -c '\.job$'; }
nothing() {  # no job (hidden files in pending/ included), no fan-out brief (hidden tmp files included), no group file or reservation
  [ "$(njobs)" = 0 ] && [ -z "$(ls -A "$S/q/pending" 2>/dev/null)" ] && ! ls "$S"/b/*-t[0-9][0-9].md > /dev/null 2>&1 \
    && [ -z "$(ls -A "$S/b" 2>/dev/null | grep -v '^b\.md$' | grep -v '^empty\.md$')" ] && [ -z "$(ls -A "$S/h/groups" 2>/dev/null)" ]
}
cleanall() { rm -rf "$S/q" "$S/h"; mkdir -p "$S/q"; rm -f "$S"/b/*-t[0-9][0-9].md; }
jobfile() { ls "$S/q/pending"/*-"$1".job 2>/dev/null | head -1; }
gj() {  # python expression over the group file: gj ID 'expr using d'
  "$REALPY" -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$S/h/groups/$1.json" "$2"
}

# ---------- a plain request works as before ----------
cleanall
enq --prio 2 --kind hunt --id plain1 --brief b.md --base abcdef1 --turns 40 --pkg internal/a > "$S/enq.out" 2>&1; rc=$?
[ $rc = 0 ] && [ "$(cat "$(jobfile plain1)")" = "plain1 hunt b.md abcdef1 40 internal/a - - - -" ] && [ ! -e "$S/h/groups" ] && ok || bad "plain request (rc $rc): $(cat "$S/enq.out")"
enq --prio 2 --kind hunt --id plain2 --brief b.md --base abcdef1 --turns 40 > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && grep -q '^refused: --pkg is required' "$S/enq.out" && ok || bad "a request with neither --pkg nor --targets was not refused (rc $rc): $(cat "$S/enq.out")"
enq --prio 2 --kind hunt --id plain1 --brief b.md --base abcdef1 --turns 40 --pkg internal/a > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && grep -q 'already in pending' "$S/enq.out" && ok || bad "a plain duplicate id was accepted (rc $rc)"

# ---------- R9, R10: on (the default): one job per target ----------
cleanall
tl "# a comment" "" "internal/a${TAB}check the parser" "cmd/tool${TAB}check the flags" "internal/b/c${TAB}check retries"
fo g1; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 3 ] && ok || bad "R10 on: rc $rc, $(njobs) jobs: $(cat "$S/enq.out")"
[ "$(cat "$(jobfile g1-t01)")" = "g1-t01 hunt g1-t01.md abcdef1 40 internal/a - - - -" ] && ok || bad "R10 job 1: $(cat "$(jobfile g1-t01)")"
[ "$(cat "$(jobfile g1-t02)")" = "g1-t02 hunt g1-t02.md abcdef1 40 cmd/tool - - - -" ] && [ "$(cat "$(jobfile g1-t03)")" = "g1-t03 hunt g1-t03.md abcdef1 40 internal/b/c - - - -" ] && ok || bad "R10 jobs 2, 3"
case $(basename "$(jobfile g1-t01)") in 2-1-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-g1-t01.job) ok ;; *) bad "R10 job file name: $(basename "$(jobfile g1-t01)")" ;; esac
cmp -s "$S/b/b.md" "$S/b.orig" && ok || bad "R10 the original brief was changed"
b1=$S/b/g1-t01.md
head -c "$(wc -c < "$S/b.orig" | tr -d ' ')" "$b1" | cmp -s - "$S/b.orig" && ok || bad "R10 the brief does not start with the original"
want=$(printf '## Your one target (added by the enqueuer)\n\nPackage: cmd/tool\nTarget: check the flags\n\nCover only this target. Other jobs cover the others.')
[ "$(tail -n 6 "$S/b/g1-t02.md")" = "$want" ] && ok || bad "R10 the target section of job 2: $(tail -n 6 "$S/b/g1-t02.md")"
grep -q 'check the parser' "$b1" && ! grep -q 'check the flags' "$b1" && ok || bad "R10 a brief holds another job's target"
[ "$(gj g1 'd["version"]')" = 1 ] && [ "$(gj g1 'd["id"]')" = g1 ] && [ "$(gj g1 'd["kind"]')" = hunt ] && [ "$(gj g1 'd["base"]')" = abcdef1 ] && ok || bad "R10 group file header: $(cat "$S/h/groups/g1.json" | head -8 | tr '\n' ' ')"
[ "$(gj g1 '[t["job"] for t in d["targets"]]')" = "['g1-t01', 'g1-t02', 'g1-t03']" ] && [ "$(gj g1 '[t["line"] for t in d["targets"]]')" = "[3, 4, 5]" ] && ok || bad "R10 group targets: $(gj g1 'd["targets"]')"
[ "$(gj g1 'd["targets"][1]["package"] + "|" + d["targets"][1]["target"]')" = "cmd/tool|check the flags" ] && ok || bad "R10 group target 2"
# CRLF line ends and a BOM are read; a 300-character target is the longest allowed
cleanall
long300=$(printf '%0300d' 0 | tr 0 x)
"$REALPY" -c 'import sys; sys.stdout.buffer.write(bytes([239, 187, 191]) + b"internal/a" + bytes([9]) + b"one" + bytes([13, 10]) + b"internal/a" + bytes([9]) + b"two" + bytes([13, 10]))' > "$S/targets.txt"
fo g2; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 2 ] && grep -q '^Target: one$' "$S/b/g2-t01.md" && ok || bad "R9 CRLF/BOM targets: rc $rc $(cat "$S/enq.out")"
cleanall; tl "internal/a${TAB}$long300"; fo g3; rc=$?
[ $rc = 0 ] && ok || bad "R9 a 300-character target was refused: $(cat "$S/enq.out")"

# ---------- R11: areas and off, the setting, the lane ----------
tl "internal/a/x${TAB}t one" "internal/a/y${TAB}t two" "internal/b/z${TAB}t three" "cmd/tool${TAB}t four"
cleanall; DRAFTS_FANOUT=areas fo g4; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 3 ] && ok || bad "R11 areas: rc $rc, $(njobs) jobs: $(cat "$S/enq.out")"
[ "$(cat "$(jobfile g4-t01)")" = "g4-t01 hunt g4-t01.md abcdef1 40 internal/a - - - -" ] && [ "$(cat "$(jobfile g4-t02)")" = "g4-t02 hunt g4-t02.md abcdef1 40 internal/b/z - - - -" ] && [ "$(cat "$(jobfile g4-t03)")" = "g4-t03 hunt g4-t03.md abcdef1 40 cmd/tool - - - -" ] && ok || bad "R11 areas job lines: $(cat "$S"/q/pending/*)"
grep -q '^## Your targets (added by the enqueuer)$' "$S/b/g4-t01.md" && grep -q 'Package: internal/a/x, target: t one' "$S/b/g4-t01.md" && grep -q 'Package: internal/a/y, target: t two' "$S/b/g4-t01.md" && grep -q 'Cover only these targets. Other jobs cover the others.' "$S/b/g4-t01.md" && ok || bad "R11 areas: the shared brief: $(tail -8 "$S/b/g4-t01.md")"
nolines "$S/b/g4-t01.md" 't three' "R11 areas: an unrelated area is in the shared job"
grep -q '^## Your one target' "$S/b/g4-t02.md" && ok || bad "R11 areas: a single-target job has no one-target section"
[ "$(gj g4 '[t["job"] for t in d["targets"]]')" = "['g4-t01', 'g4-t01', 'g4-t02', 'g4-t03']" ] && [ "$(gj g4 'd["fanout"]')" = areas ] && ok || bad "R11 areas group file: $(gj g4 '[t["job"] for t in d["targets"]]')"
cleanall; DRAFTS_FANOUT=off fo g5; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 1 ] && [ "$(cat "$(jobfile g5-t01)")" = "g5-t01 hunt g5-t01.md abcdef1 40 internal/a/x - - - -" ] && ok || bad "R11 off: rc $rc, $(njobs) jobs: $(cat "$S/enq.out")"
[ "$(grep -c '^- Package: ' "$S/b/g5-t01.md")" = 4 ] && grep -q 'Cover all of these targets. No other job covers them.' "$S/b/g5-t01.md" && ok || bad "R11 off: the brief lists $(grep -c '^- Package: ' "$S/b/g5-t01.md") targets"
[ "$(gj g5 'sorted(set(t["job"] for t in d["targets"]))')" = "['g5-t01']" ] && ok || bad "R11 off group file"
cleanall; fo g6; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 4 ] && ok || bad "R11 the default is not one job per target ($(njobs) jobs)"
cleanall; DRAFTS_FANOUT=off fo g7 --fanout on; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 4 ] && ok || bad "R11 --fanout did not override DRAFTS_FANOUT ($(njobs) jobs)"
cleanall; DRAFTS_FANOUT=maybe fo g8; rc=$?
[ $rc = 2 ] && grep -q 'DRAFTS_FANOUT must be one of on, areas, off' "$S/enq.out" && nothing && ok || bad "R11 a bad DRAFTS_FANOUT was accepted (rc $rc): $(cat "$S/enq.out")"
cleanall; fo g8 --fanout nope; rc=$?
[ $rc = 2 ] && nothing && ok || bad "R11 a bad --fanout was accepted (rc $rc)"
# a lane: a job id pinned to agent b uses DRAFTS_FANOUT_B, any other id the general setting
cleanall; DRAFTS_AGENTS="b c" DRAFTS_FANOUT=on DRAFTS_FANOUT_B=off fo x-b-1; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 1 ] && ok || bad "R11 lane b: rc $rc, $(njobs) jobs (want 1: its own setting is off)"
cleanall; DRAFTS_AGENTS="b c" DRAFTS_FANOUT=on DRAFTS_FANOUT_B=off fo x-c-1; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 4 ] && ok || bad "R11 lane c: $(njobs) jobs (want 4: the general setting)"
cleanall; DRAFTS_AGENTS="cloud-a" DRAFTS_FANOUT_CLOUD_A=areas fo y-cloud-a-1; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 3 ] && ok || bad "R11 lane cloud-a (dash becomes underscore): $(njobs) jobs (want 3)"

# ---------- R9: every refusal names its line and writes nothing ----------
refuse() {  # id 'text that must be in the message' [extra args]
  local id=$1 want=$2; shift 2
  cleanall; fo "$id" "$@"; rc=$?
  if [ $rc = 2 ] && grep -q "^refused: " "$S/enq.out" && grep -q -- "$want" "$S/enq.out" && nothing; then ok
  else bad "refusal '$want' (rc $rc, nothing written: $(njobs) jobs): $(head -c 300 "$S/enq.out")"; fi
}
tl "internal/a${TAB}fine" "internal/a no tab here"; refuse r1 'line 2: expected <package path><TAB><target>'
"$REALPY" -c 'import sys; sys.stdout.buffer.write(b"internal/a" + bytes([9]) + b"fine" + bytes([10]) + b"internal/a" + bytes([9]) + b"bad" + bytes([1]) + b"char" + bytes([10]))' > "$S/targets.txt"
refuse r2 'line 2: a control character (U+0001)'
tl "internal/a${TAB}two${TAB}tabs"; refuse r3 'line 1: a control character (U+0009)'
tl "internal/a${TAB}same" "internal/b${TAB}other" "internal/a${TAB}same"; refuse r4 'line 3: the same package and target as line 1'
tl "# c" "internal/a${TAB}${long300}x"; refuse r5 'line 2: the target is 301 characters'
tl "vendor/x${TAB}t"; refuse r6 'line 1: the package must be a path under one of internal, cmd'
tl "internal/../x${TAB}t"; refuse r7 'line 1: the package'
tl "internal/a/${TAB}t"; refuse r8 'line 1: the package'
tl "-${TAB}t"; refuse r9 'line 1: the package'
tl "internal/a${TAB}   "; refuse r10 'line 1: the target is empty'
tl "# only a comment" ""; refuse r11 'holds no target'
"$REALPY" -c 'import sys; sys.stdout.buffer.write(b"internal/a" + bytes([9]) + bytes([255]) + bytes([10]))' > "$S/targets.txt"
refuse r12 'not UTF-8'
{ i=1; while [ $i -le 51 ]; do printf 'internal/a\ttarget %d\n' "$i"; i=$((i + 1)); done; } > "$S/targets.txt"
refuse r13 'line 51: more than 50 targets'
tl "internal/a${TAB}fine"
cleanall; fo r14 --pkg internal/a; rc=$?
[ $rc = 2 ] && grep -q -- '--pkg and --targets are not given together' "$S/enq.out" && nothing && ok || bad "R9 --pkg with --targets was accepted (rc $rc): $(cat "$S/enq.out")"
cleanall; enq --prio 2 --kind cover --id fa0101 --brief b.md --base abcdef1 --turns 40 --targets "$S/targets.txt" > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && nothing && ok || bad "R9 --targets with kind cover was accepted (rc $rc)"
cleanall; enq --prio 2 --kind hunt --id r15 --brief b.md --base abcdef1 --turns 40 --pkg internal/a --fanout on > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && grep -q -- '--fanout needs --targets' "$S/enq.out" && ok || bad "R9 --fanout without --targets was accepted (rc $rc)"
tl "internal/a${TAB}fine"
long57=$(printf '%057d' 0 | tr 0 a); cleanall; fo "$long57"; rc=$?
[ $rc = 2 ] && grep -q 'at most 56 characters' "$S/enq.out" && nothing && ok || bad "R10 a 57-character id was accepted (rc $rc)"
long56=$(printf '%056d' 0 | tr 0 a); cleanall; fo "$long56"; rc=$?
[ $rc = 0 ] && ok || bad "R10 a 56-character id was refused: $(cat "$S/enq.out")"
# 50 targets are fine: ids -t01 .. -t50
{ i=1; while [ $i -le 50 ]; do printf 'internal/a\ttarget %d\n' "$i"; i=$((i + 1)); done; } > "$S/targets.txt"
cleanall; fo big; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 50 ] && [ -f "$S/b/big-t50.md" ] && ok || bad "R9 50 targets: rc $rc, $(njobs) jobs"
# another repository takes "-" as the package (logtriage only), and the 11th field names it
tl "-${TAB}read the log of the sync run"
cleanall; enq --prio 2 --kind logtriage --id lt1 --brief b.md --base abcdef1 --turns 40 --repo other --targets "$S/targets.txt" > "$S/enq.out" 2>&1; rc=$?
[ $rc = 0 ] && [ "$(cat "$(jobfile lt1-t01)")" = "lt1-t01 logtriage lt1-t01.md abcdef1 40 - - - - - other" ] && ok || bad "R9 logtriage in another repository: rc $rc: $(cat "$S/enq.out"; cat "$S/q/pending"/* 2>/dev/null)"
tl "internal/a${TAB}read the log"
cleanall; enq --prio 2 --kind logtriage --id lt2 --brief b.md --base abcdef1 --turns 40 --targets "$S/targets.txt" > "$S/enq.out" 2>&1; rc=$?
[ $rc = 0 ] && [ "$(cat "$(jobfile lt2-t01)")" = "lt2-t01 logtriage lt2-t01.md abcdef1 40 internal/a - - - -" ] && cmp -s "$S/b/b.md" "$S/b.orig" && ok || bad "R9 logtriage fan-out: rc $rc: $(cat "$S/enq.out")"

# ---------- R10: ids taken, all or nothing ----------
tl "internal/a${TAB}one" "internal/b${TAB}two" "internal/c${TAB}three"
for d in pending running done held; do
  cleanall; mkdir -p "$S/q/$d"; : > "$S/q/$d/2-1-20261201120000-g20-t02.job"
  fo g20; rc=$?
  if [ $rc = 2 ] && grep -q "a job with id g20-t02 is already in $d" "$S/enq.out" && ! ls "$S"/b/g20-t*.md > /dev/null 2>&1 && ! ls "$S"/h/groups/*.json > /dev/null 2>&1 \
     && [ "$(ls "$S/q/pending" 2>/dev/null | grep -c 'g20-t0[13]')" = 0 ]; then ok
  else bad "R10 id taken in $d/ (rc $rc): $(cat "$S/enq.out")"; fi
done
cleanall; fo g21; rc=$?; fo g21; rc2=$?
[ $rc = 0 ] && [ $rc2 = 2 ] && grep -q 'a group with id g21 already exists' "$S/enq.out" && [ "$(njobs)" = 3 ] && ok || bad "R10 a second fan-out with the same id (rc $rc $rc2): $(cat "$S/enq.out")"
cleanall; : > "$S/b/g22-t03.md"; fo g22; rc=$?
[ $rc = 2 ] && grep -q 'brief g22-t03.md already exists' "$S/enq.out" && [ ! -e "$S/b/g22-t01.md" ] && [ ! -e "$S/b/g22-t02.md" ] && [ "$(njobs)" = 0 ] && [ ! -s "$S/b/g22-t03.md" ] && ! ls "$S"/h/groups/*.json > /dev/null 2>&1 && ok || bad "R10 an existing brief file was overwritten or not refused (rc $rc)"
rm -f "$S/b/g22-t03.md"
# a job-file write fails (the pending folder is read-only); skipped (and counted as skipped) where the permission does not
# stop us (root, Windows); the injected failures below cover the same rollback everywhere
cleanall; mkdir -p "$S/q/pending" "$S/h"; chmod 555 "$S/q/pending"
if ( : > "$S/q/pending/.probe" ) 2> /dev/null; then
  rm -f "$S/q/pending/.probe"; chmod 755 "$S/q/pending"; skipcase "a read-only folder does not stop writes here; the read-only job-write failure case did not run"
else
  fo g24; rc=$?
  chmod 755 "$S/q/pending"
  [ $rc = 2 ] && grep -q 'nothing was queued' "$S/enq.out" && nothing && ok || bad "R10 a failed job write left briefs, a group file, a reservation or jobs (rc $rc): $(cat "$S/enq.out")"
fi

# ---------- G1: the order, the reservation, the rollback (failures are injected into a copy of the enqueuer's os calls) ----------
cat > "$S/inj.py" <<'EOF'
# python -I inj.py PATH-TO-drafts_enqueue.py ARGS...  runs the enqueuer with one injected failure:
#   INJ=fail      the INJ_AT-th rename into pending/ raises OSError
#   INJ=interrupt the INJ_AT-th rename into pending/ raises KeyboardInterrupt
#   INJ=claim     as fail, and the first job placed is moved to running/ at once (a runner claimed it)
#   INJ=rmfail    as fail, and removing the file named INJ_RM fails (permission denied)
import os, runpy, sys
mode = os.environ["INJ"]
at = int(os.environ.get("INJ_AT", "3"))
pend = os.path.join(os.environ["DRAFTS_ROOT"], "pending")
real_replace, real_remove = os.replace, os.remove
count = [0]
def rep(src, dst, *a, **k):
    if os.path.dirname(dst) == pend:
        count[0] += 1
        if count[0] == at:
            if mode == "interrupt":
                raise KeyboardInterrupt()
            raise OSError(5, "injected failure")
        real_replace(src, dst)
        if mode == "claim" and count[0] == 1:
            real_replace(dst, os.path.join(os.environ["DRAFTS_ROOT"], "running", os.path.basename(dst)))
        return
    real_replace(src, dst, *a, **k)
def rem(p, *a, **k):
    if mode == "rmfail" and os.path.basename(p) == os.environ.get("INJ_RM"):
        raise PermissionError(13, "injected denial")
    real_remove(p, *a, **k)
os.replace, os.remove = rep, rem
sys.argv = ["drafts_enqueue.py"] + sys.argv[1:]
runpy.run_path(os.environ["ENQ_PATH"], run_name="__main__")
EOF
inj() {  # mode at id: a hunt fan-out of $S/targets.txt with the failure injected
  local mode=$1 at=$2 id=$3
  INJ=$mode INJ_AT=$at ENQ_PATH="$HERE/drafts_enqueue.py" "$REALPY" -I "$S/inj.py" --prio 2 --kind hunt --id "$id" --brief b.md --base abcdef1 --turns 40 \
    --targets "$S/targets.txt" > "$S/enq.out" 2>&1
}
tl "internal/a${TAB}one" "internal/a${TAB}two" "internal/b${TAB}three" "cmd/tool${TAB}four"
cleanall; mkdir -p "$S/q/running"; inj fail 3 g40; rc=$?
[ $rc = 2 ] && grep -q 'nothing was queued' "$S/enq.out" && nothing && ok || bad "G1 a rename failing after two jobs were placed: rc $rc, left: $(ls -A "$S/q/pending") $(ls -A "$S/h/groups" 2>&1) / $(cat "$S/enq.out")"
cleanall; mkdir -p "$S/q/running"; inj interrupt 2 g41; rc=$?
[ $rc = 2 ] && grep -q 'interrupted' "$S/enq.out" && nothing && ok || bad "G1 Ctrl-C after one job was placed: rc $rc, left: $(ls -A "$S/q/pending") $(ls -A "$S/h/groups" 2>&1) / $(cat "$S/enq.out")"
# a runner claimed the first job before the failure: that job, its brief and the group file stay, and the message says so
cleanall; mkdir -p "$S/q/running"; inj claim 3 g42; rc=$?
[ $rc = 4 ] && grep -q 'g42-t01' "$S/enq.out" && grep -q 'jobs are queued' "$S/enq.out" && ! grep -q 'nothing was queued' "$S/enq.out" && ok || bad "G1 a claimed job: rc $rc: $(cat "$S/enq.out")"
ls "$S/q/running"/*-g42-t01.job > /dev/null 2>&1 && ok || bad "G1 the claimed job is not in running/"
[ -f "$S/b/g42-t01.md" ] && [ -f "$S/h/groups/g42.json" ] && ok || bad "G1 the claimed job's brief or the group file was removed under it"
[ ! -e "$S/b/g42-t02.md" ] && [ ! -e "$S/b/g42-t03.md" ] && [ ! -e "$S/b/g42-t04.md" ] && [ -z "$(ls -A "$S/q/pending")" ] && ok || bad "G1 the other briefs or jobs were left: $(ls -A "$S/b" "$S/q/pending")"
# a file that cannot be removed is listed, and the exit code says something is left behind
cleanall; mkdir -p "$S/q/running"; INJ_RM=g43-t02.md inj rmfail 3 g43; rc=$?
[ $rc = 4 ] && grep -q 'g43-t02.md' "$S/enq.out" && grep -q 'could not be removed' "$S/enq.out" && ok || bad "G1 an undeletable brief: rc $rc: $(cat "$S/enq.out")"
[ -z "$(ls -A "$S/q/pending")" ] && ok || bad "G1 an undeletable brief left a job in pending/: $(ls -A "$S/q/pending")"
# the reservation: a fresh groups/<id>.json.new refuses a second enqueue of the same id and is not touched
cleanall; mkdir -p "$S/h/groups"; : > "$S/h/groups/g44.json.new"
fo g44; rc=$?
[ $rc = 2 ] && grep -q 'already being written' "$S/enq.out" && [ -f "$S/h/groups/g44.json.new" ] && [ "$(njobs)" = 0 ] && ! ls "$S"/b/g44-t*.md > /dev/null 2>&1 && ok || bad "G1 a fresh reservation was not respected (rc $rc): $(cat "$S/enq.out")"
# a stale reservation (older than 10 minutes, no job of that id anywhere) is taken over with its briefs
cleanall; mkdir -p "$S/h/groups"; : > "$S/h/groups/g45.json.new"; echo "left by a dead enqueue" > "$S/b/g45-t01.md"
old() { "$REALPY" -c 'import os, sys, time; t = time.time() - 700; os.utime(sys.argv[1], (t, t))' "$1"; }
old "$S/h/groups/g45.json.new"
fo g45; rc=$?
[ $rc = 0 ] && [ "$(njobs)" = 4 ] && [ -f "$S/h/groups/g45.json" ] && [ ! -e "$S/h/groups/g45.json.new" ] && ok || bad "G1 a stale reservation was not taken over (rc $rc): $(cat "$S/enq.out")"
grep -q 'left by a dead enqueue' "$S/b/g45-t01.md" && bad "G1 the stale brief was kept" || ok
# ... but not when a job of that id exists anywhere
cleanall; mkdir -p "$S/h/groups" "$S/q/running"; : > "$S/h/groups/g46.json.new"; echo "keep me" > "$S/b/g46-t01.md"; : > "$S/q/running/2-1-20261201120000-g46-t02.job"
old "$S/h/groups/g46.json.new"
fo g46; rc=$?
[ $rc = 2 ] && [ -f "$S/h/groups/g46.json.new" ] && grep -q 'keep me' "$S/b/g46-t01.md" && ok || bad "G1 a stale reservation with a job of that id was taken over (rc $rc): $(cat "$S/enq.out")"
rm -f "$S/b/g46-t01.md"
# a queue folder that cannot be listed refuses (skipped where chmod 000 does not stop ls: root, Windows)
cleanall; mkdir -p "$S/q/held"; chmod 000 "$S/q/held"
if ls "$S/q/held" > /dev/null 2>&1; then
  chmod 755 "$S/q/held"; skipcase "chmod 000 does not stop listing a folder here; the unlistable queue folder case did not run"
else
  fo g47; rc=$?
  chmod 755 "$S/q/held"
  [ $rc = 2 ] && grep -q 'cannot list the queue folder held' "$S/enq.out" && nothing && ok || bad "G1 an unlistable queue folder did not refuse (rc $rc): $(cat "$S/enq.out")"
fi

# ---------- G5, G7, G8: -rpt ids, empty briefs, ids with a trailing newline ----------
tl "internal/a${TAB}fine"
cleanall; enq --prio 2 --kind hunt --id x-rpt --brief b.md --base abcdef1 --turns 40 --pkg internal/a > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && grep -q -- '--continuation' "$S/enq.out" && [ "$(njobs)" = 0 ] && ok || bad "G5 a user id ending in -rpt was accepted (rc $rc): $(cat "$S/enq.out")"
enq --prio 1 --kind hunt --id x-rpt --brief b.md --base abcdef1 --turns 12 --pkg internal/a --continuation > "$S/enq.out" 2>&1; rc=$?
[ $rc = 0 ] && [ "$(cat "$(jobfile x-rpt)")" = "x-rpt hunt b.md abcdef1 12 internal/a - - - -" ] && ok || bad "G5 --continuation did not queue a -rpt job (rc $rc): $(cat "$S/enq.out")"
enq --prio 1 --kind hunt --id notrpt --brief b.md --base abcdef1 --turns 12 --pkg internal/a --continuation > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && ok || bad "G5 --continuation with an id that does not end in -rpt was accepted (rc $rc)"
cleanall; enq --prio 1 --kind hunt --id y-rpt --brief b.md --base abcdef1 --turns 12 --targets "$S/targets.txt" --continuation > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && nothing && ok || bad "G5 --continuation with --targets was accepted (rc $rc)"
: > "$S/b/empty.md"
cleanall; enq --prio 2 --kind hunt --id em1 --brief empty.md --base abcdef1 --turns 40 --pkg internal/a > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && grep -q 'is empty' "$S/enq.out" && [ "$(njobs)" = 0 ] && ok || bad "G7 an empty brief was queued as a single job (rc $rc): $(cat "$S/enq.out")"
cleanall; enq --prio 2 --kind hunt --id em2 --brief empty.md --base abcdef1 --turns 40 --targets "$S/targets.txt" > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && grep -q 'is empty' "$S/enq.out" && nothing && ok || bad "G7 an empty brief was fanned out (rc $rc): $(cat "$S/enq.out")"
printf '  \n\n' > "$S/b/empty.md"
cleanall; enq --prio 2 --kind hunt --id em3 --brief empty.md --base abcdef1 --turns 40 --targets "$S/targets.txt" > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && nothing && ok || bad "G7 a blank brief was fanned out (rc $rc)"
NL=$(printf '\n_'); NL=${NL%_}   # one newline (a command substitution would strip a trailing one)
cleanall; enq --prio 2 --kind hunt --id "nl1$NL" --brief b.md --base abcdef1 --turns 40 --pkg internal/a > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && [ "$(njobs)" = 0 ] && ok || bad "G8 an id with a trailing newline was accepted (rc $rc)"
enq --prio 2 --kind hunt --id nl2 --brief "b.md$NL" --base abcdef1 --turns 40 --pkg internal/a > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && [ "$(njobs)" = 0 ] && ok || bad "G8 a brief name with a trailing newline was accepted (rc $rc)"
enq --prio 2 --kind hunt --id nl3 --brief b.md --base "abcdef1$NL" --turns 40 --pkg internal/a > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && [ "$(njobs)" = 0 ] && ok || bad "G8 a base with a trailing newline was accepted (rc $rc)"
enq --prio 2 --kind hunt --id nl4 --brief b.md --base abcdef1 --turns 40 --pkg "internal/a$NL" > "$S/enq.out" 2>&1; rc=$?
[ $rc = 2 ] && [ "$(njobs)" = 0 ] && ok || bad "G8 a package with a trailing newline was accepted (rc $rc)"
tl "internal/a${TAB}fine"
cleanall
longpk=$(printf '%0192d' 0 | tr 0 a)
tl "internal/${longpk}x${TAB}t"; fo pk1; rc=$?
[ $rc = 2 ] && grep -q 'the package is 202 characters' "$S/enq.out" && nothing && ok || bad "G8 a 202-character package was accepted (rc $rc): $(cat "$S/enq.out")"
tl "internal/a${TAB}fine"

# ---------- the runner: fan-in after a target job finishes or is held ----------
cat > "$S/run.sh" <<'EOF'
#!/bin/bash
# DRAFTS_RUN stub: id brief worktree base turns kind repo
case $1 in
  *-t01) printf 'Outcome: ok (turns: 5)\n---\nFOUND: bug in the parser\nevidence line\n' ;;
  *-t02) printf 'Outcome: ok (turns: 5)\n---\nNOTHING: the flags are fine\n' ;;
  *) printf 'Outcome: ok (turns: 5)\nno verdict at all\n' ;;
esac
echo "12-01 12:00:00 ok w go test ./internal/a/" >> "$DRAFTS_GATE_LOG"
exit 0
EOF
printf '#!/bin/sh\necho "{\\"ok\\":true,\\"night\\":true,\\"away\\":true}"\nexit 0\n' > "$S/gate.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/grade.sh"; chmod +x "$S/run.sh" "$S/gate.sh" "$S/grade.sh"
runner() {  # loops
  ( cd "$S/cwd" && DRAFTS_MAXLOOPS=$1 DRAFTS_RUNS="$S/runs" DRAFTS_STATE="$S/st" DRAFTS_GATE="$S/gate.sh" DRAFTS_RUN="$S/run.sh" \
      DRAFTS_GRADE="$S/grade.sh" DRAFTS_GATE_LOG="$S/gate.log" DRAFTS_POLL=0 DRAFTS_RETRY=0 "$BASH_BIN" "$RUNNER" run --dry-run > "$S/out.txt" 2>&1 )
}
where() { local d; for d in pending running done held; do if ls "$S/q/$d" 2>/dev/null | grep -q -- "-$1\.job$"; then echo $d; return; fi; done; echo none; }
cleanall; rm -rf "$S/runs"
tl "internal/a${TAB}check the parser" "cmd/tool${TAB}check the flags" "internal/b${TAB}check retries"
fo g30; rc=$?
runner 4
R=$S/h/groups/g30.report.md
[ "$(where g30-t01)" = done ] && [ "$(where g30-t02)" = done ] && [ "$(where g30-t03)" = held ] && ok || bad "R12 jobs: $(where g30-t01) $(where g30-t02) $(where g30-t03): $(tail -4 "$S/q/queue.log" | tr '\n' '|')"
[ -f "$R" ] && ok || bad "R12 the runner wrote no group report: $(ls "$S/h/groups" 2>&1)"
grep -q '^| 1 | internal/a: check the parser | g30-t01 | found |$' "$R" && grep -q '^| 2 | cmd/tool: check the flags | g30-t02 | nothing |$' "$R" && grep -q '^| 3 | internal/b: check retries | g30-t03 | held |$' "$R" && ok || bad "R12 the report table: $(grep '^|' "$R" 2>/dev/null)"
grep -q 'FOUND: bug in the parser' "$R" && grep -q 'empty result' "$R" && ok || bad "R12 the report's result blocks are missing"
[ -d "$S/h/groups" ] && [ -z "$(ls -A "$S/h/groups" | grep -v -E '^g30\.(json|report\.md)$')" ] && ok || bad "R12 a temporary or reservation file was left in groups/: $(ls -A "$S/h/groups" 2>&1)"
nolines "$S/q/queue.log" 'fan-in for group' "R12 a fan-in failure was logged: $(grep 'fan-in' "$S/q/queue.log" 2>/dev/null)"
nolines "$S/out.txt" 'unbound variable' "an unbound variable under $BASH_BIN: $(grep unbound "$S/out.txt" 2>/dev/null)"
# a fan-in that fails is logged and the job is not affected
cleanall; rm -rf "$S/runs"
tl "internal/a${TAB}check the parser"
fo g31; rc=$?
printf 'not json\n' > "$S/h/groups/g31.json"
runner 2
[ "$(where g31-t01)" = done ] && grep -q 'fan-in for group g31 failed; the job is not affected' "$S/q/queue.log" && ok || bad "R12 a failing fan-in: job $(where g31-t01); log: $(tail -3 "$S/q/queue.log" | tr '\n' '|')"
# a job whose id only looks like a target (no group file) is left alone
cleanall; rm -rf "$S/runs"; mkdir -p "$S/q/pending"
echo "solo-t01 hunt b.md abcdef1 40 internal/a - - - -" > "$S/q/pending/2-1-20261201120000-solo-t01.job"
runner 2
[ "$(where solo-t01)" = done ] && [ ! -e "$S/h/groups" ] && ok || bad "R12 a job without a group file: $(where solo-t01), groups: $(ls "$S/h" 2>&1)"

echo "test-fanout: $pass passed, $fail failed, $skipped skipped ($RUNNER; runner bash: $BASH_BIN, ${BASH_BIN##*/} $("$BASH_BIN" -c 'echo $BASH_VERSION'))"
[ $fail -eq 0 ]
