#!/usr/bin/env bash
# Tests for CG-14 (relay marks keyed on the whole result line, all result kinds), CG-16 (hunt verdict lines in any
# formatting, last one wins) and CG-17 (JavaScript syntax check). Builds a scratch repository in a temp folder;
# touches nothing else.
#   bash test-signals.sh [FOLDER]   (FOLDER holding the scripts; default: this script's folder)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-$HERE}
LIB=${LIB:-$SRC/drafts-lib.sh}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
LOGFILE=$S/unit.log; : > "$LOGFILE"
fq_log() { echo "$*" >> "$LOGFILE"; }
# Functions under test, taken from the lib as written.
eval "$(sed -n '/^fq_git() {/p; /^fq_got() {/,/^}/p; /^fq_hunt_verdict() {/,/^}/p; /^fq_js_parse() {/,/^}/p; /^fq_js_check() {/,/^}/p' "$LIB")"
type fq_got fq_hunt_verdict fq_js_check > /dev/null 2>&1 || { echo "FAIL: a function under test was not found"; exit 1; }

# CG-14: relay-due.sh marks keyed on the whole result line; every result kind is due.
Q14=$S/q14; mkdir -p "$Q14"
relay14() { DRAFTS_ROOT=$1 bash "$SRC/relay-due.sh" "${@:2}"; }
cat > "$Q14/queue.log" <<'EOF'
12-01 09:00 result job1 logtriage report at x
12-01 09:05 result job2 hunt internal/a collected: ok FOUND: bug
12-01 09:10 result job3 cover internal/a ACCEPT
12-01 09:15 result job4 draft-commit abc123
12-01 09:20 result job5 tests internal/a ok
EOF
out=$(relay14 "$Q14")
grep -q "DUE 12-01 09:00 job1" <<<"$out" && ok || bad "CG-14 logtriage not due: $out"
grep -q "DUE 12-01 09:05 job2" <<<"$out" && ok || bad "CG-14 hunt not due: $out"
grep -q "DUE 12-01 09:10 job3" <<<"$out" && ok || bad "CG-14 cover not due: $out"
grep -q "DUE 12-01 09:15 job4" <<<"$out" && ok || bad "CG-14 draft-commit not due: $out"
grep -q "DUE 12-01 09:20 job5" <<<"$out" && ok || bad "CG-14 tests not due: $out"
# A rerun of the same id is due again, and mark ID records only the newest unmarked line.
cat >> "$Q14/queue.log" <<'EOF'
12-02 10:00 result job1 logtriage report at y
EOF
out=$(relay14 "$Q14")
[ "$(grep -c 'DUE .* job1' <<<"$out")" = 2 ] && ok || bad "CG-14 rerun not due twice: $out"
relay14 "$Q14" mark job1
grep -q '^12-02 10:00 job1$' "$Q14/relayed.list" && ok || bad "CG-14 mark did not record the newest line: $(cat "$Q14/relayed.list")"
out=$(relay14 "$Q14")
[ "$(grep -c 'DUE .* job1' <<<"$out")" = 1 ] && grep -q "DUE 12-01 09:00 job1" <<<"$out" && ok || bad "CG-14 mark did not leave the older line due: $out"
# A continuation keeps the id out of the due list.
cat >> "$Q14/queue.log" <<'EOF'
12-03 11:00 continuation: job1 ran out of turns; queued job1-k1 (base abc, branch drafts/draft-job1, prio 1, 60 turns)
EOF
out=$(relay14 "$Q14")
grep -q "DUE .* job1" <<<"$out" && bad "CG-14 continued job still due: $out" || ok
# Old bare-id marks still count for the newest line they were written for.
Q14b=$S/q14b; mkdir -p "$Q14b"
cat > "$Q14b/queue.log" <<'EOF'
12-01 09:05 result job2 hunt internal/a collected: ok FOUND: bug
12-02 10:05 result job2 hunt internal/a collected: ok FOUND: bug2
EOF
echo "job2" > "$Q14b/relayed.list"
out=$(relay14 "$Q14b")
[ "$(grep -c 'DUE .* job2' <<<"$out")" = 1 ] && grep -q "DUE 12-01 09:05 job2" <<<"$out" && ok || bad "CG-14 bare mark did not suppress the newest line: $out"

# CG-16: hunt verdict lines in any formatting, last one wins.
hv() { fq_hunt_verdict "$1"; }
printf 'FOUND: bug\n' > "$S/h1.log"; [ "$(hv "$S/h1.log")" = "FOUND: bug" ] && ok || bad "CG-16 plain FOUND"
printf '**FOUND**: bug\n' > "$S/h2.log"; [ "$(hv "$S/h2.log")" = "FOUND: bug" ] && ok || bad "CG-16 bold FOUND"
printf '```FOUND: bug\n' > "$S/h3.log"; [ "$(hv "$S/h3.log")" = "FOUND: bug" ] && ok || bad "CG-16 code fence FOUND"
printf '> FOUND: bug\n' > "$S/h4.log"; [ "$(hv "$S/h4.log")" = "FOUND: bug" ] && ok || bad "CG-16 quoted FOUND"
printf '## Verdict: FOUND - details\n' > "$S/h5.log"; [ "$(hv "$S/h5.log")" = "FOUND: details" ] && ok || bad "CG-16 heading Verdict"
printf '**Verdict**: **FOUND** - details\n' > "$S/h6.log"; [ "$(hv "$S/h6.log")" = "FOUND: details" ] && ok || bad "CG-16 bold Verdict"
printf 'Report: `FOUND` - details\n' > "$S/h7.log"; [ "$(hv "$S/h7.log")" = "FOUND: details" ] && ok || bad "CG-16 backtick FOUND"
printf 'Result: NOTHING\n' > "$S/h8.log"; [ "$(hv "$S/h8.log")" = "NOTHING:" ] && ok || bad "CG-16 Result NOTHING"
printf 'FOUND: first\nNOTHING: second\n' > "$S/h9.log"; [ "$(hv "$S/h9.log")" = "NOTHING: second" ] && ok || bad "CG-16 last verdict did not win"
printf 'NOTHING in particular\n' > "$S/h10.log"; [ -z "$(hv "$S/h10.log")" ] && ok || bad "CG-16 'NOTHING in particular' counted"
printf 'Reported nothing\n' > "$S/h11.log"; [ -z "$(hv "$S/h11.log")" ] && ok || bad "CG-16 'Reported nothing' counted"
printf 'FOUND: early\n---\nNOTHING: late\n' > "$S/h12.log"; [ "$(hv "$S/h12.log")" = "NOTHING: late" ] && ok || bad "CG-16 final message after ---"
printf 'FOUND: only\n' > "$S/h13.log"; [ "$(hv "$S/h13.log")" = "FOUND: only" ] && ok || bad "CG-16 no --- whole log"
printf 'FOUND: bug\n' > "$S/h14.log"; [ "$(fq_got hunt 0 "$S/h14.log")" = "FOUND: bug" ] && ok || bad "CG-16 fq_got hunt does not read the verdict"
# CG-17: JavaScript syntax check (parse only; a module file passes through the stdin fallback).
W17=$S/jsrepo; mkdir -p "$W17" "$S/runs17"
g17() { git -C "$W17" -c user.name=t -c user.email=t@example.test "$@"; }
g17 init -q -b master; g17 config user.name t; g17 config user.email t@example.test; g17 config core.autocrlf false
printf 'package a\n' > "$W17/a.go"; g17 add -A; g17 commit -q -m base
printf 'const x = 1;\n' > "$W17/good.js"
fq_js_check js1 "$S/runs17" "$W17" && ok || bad "CG-17 good .js failed"
grep -q '^JS SYNTAX CHECK: ok (0 of 1 changed JS files do not parse)$' "$S/runs17/js1.jscheck" && ok || bad "CG-17 good .js first line: $(cat "$S/runs17/js1.jscheck" 2>/dev/null)"
grep -q '^ok good.js$' "$S/runs17/js1.jscheck" && ok || bad "CG-17 good .js per-file line"
grep -q 'JS SYNTAX CHECK: ok (0 of 1 changed JS files do not parse)' "$LOGFILE" && ok || bad "CG-17 first line not logged"
printf 'const x = ;\n' > "$W17/bad.js"
if fq_js_check js2 "$S/runs17" "$W17"; then bad "CG-17 bad .js passed"; else ok; fi
grep -q '^JS SYNTAX CHECK: FAIL (1 of 2 changed JS files do not parse)$' "$S/runs17/js2.jscheck" && ok || bad "CG-17 bad .js first line: $(cat "$S/runs17/js2.jscheck" 2>/dev/null)"
grep -q '^FAIL bad.js:' "$S/runs17/js2.jscheck" && ok || bad "CG-17 bad .js per-file line"
rm "$W17/bad.js"
printf 'export default 1;\n' > "$W17/mod.mjs"
printf 'import x from "y";\nconsole.log(x);\n' > "$W17/mod.js"
fq_js_check js3 "$S/runs17" "$W17" && ok || bad "CG-17 module files failed"
grep -q '^JS SYNTAX CHECK: ok (0 of 3 changed JS files do not parse)$' "$S/runs17/js3.jscheck" && ok || bad "CG-17 module first line: $(cat "$S/runs17/js3.jscheck" 2>/dev/null)"
grep -q '^ok mod.mjs$' "$S/runs17/js3.jscheck" && grep -q '^ok mod.js$' "$S/runs17/js3.jscheck" && ok || bad "CG-17 module per-file lines: $(cat "$S/runs17/js3.jscheck" 2>/dev/null)"
printf 'const x: number = ;\n' > "$W17/bad.ts"
printf 'const x = ;\n' > "$W17/bad.jsx"
fq_js_check js4 "$S/runs17" "$W17" && ok || bad "CG-17 .ts/.jsx counted"
grep -q '^JS SYNTAX CHECK: ok (0 of 3 changed JS files do not parse)$' "$S/runs17/js4.jscheck" && ok || bad "CG-17 .ts/.jsx changed the count: $(cat "$S/runs17/js4.jscheck" 2>/dev/null)"
NODE_OPTIONS='--require=/nonexistent-xyz.js' fq_js_check js5 "$S/runs17" "$W17" && ok || bad "CG-17 NODE_OPTIONS not cleared"
mkdir -p "$S/bin17"
( PATH="$S/bin17"; fq_js_check js6 "$S/runs17" "$W17" ) && ok || bad "CG-17 no-node check failed"
grep -q '^JS SYNTAX CHECK: skipped (no node)$' "$S/runs17/js6.jscheck" && ok || bad "CG-17 no-node not skipped: $(cat "$S/runs17/js6.jscheck" 2>/dev/null)"
echo "test-signals: $pass passed, $fail failed ($SRC)"
[ $fail -eq 0 ]
