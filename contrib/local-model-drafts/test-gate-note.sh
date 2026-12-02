#!/usr/bin/env bash
# Tests for the draft-brief note: drafts_enqueue.py + gate_blocked_files.py. A draft (logtriage) job's brief gets a
# "Files you cannot edit" paragraph naming the files the gate already refuses, once; other kinds never get it.
#   bash test-gate-note.sh
# Uses a scratch repository, queue and brief folder in a temp directory; writes nothing else.
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine.
set -u
T=$(cd "$(dirname "$0")" && pwd)
PY=${DRAFTS_PYTHON:-python3}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_LIST_REFUSED_NAMES="$T/lists/refused-names.txt" DRAFTS_LIST_REFUSED_LITERALS="$T/lists/refused-literals.txt"
export DRAFTS_LIST_ALLOWED_LITERALS="$T/lists/allowed-literals.txt"
export DRAFTS_ROOT="$S/q" DRAFTS_BRIEFS="$S/b"; mkdir -p "$DRAFTS_ROOT" "$DRAFTS_BRIEFS"
R=$S/repo; mkdir -p "$R/internal/app/service" "$R/internal/app/store" "$R/internal/app/api" "$R/cmd/a" "$R/cmd/b"
g() { git -C "$R" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config core.autocrlf false
printf 'module example.test/m\n\ngo 1.22\n' > "$R/go.mod"
printf 'package service\n\nconst P = "x/.env"\n' > "$R/internal/app/service/audit.go"
printf 'package service\n\nconst Q = "y/.env"\n' > "$R/internal/app/service/service.go"
printf 'package store\n\nimport "net/http"\n\nfunc D() { _, _ = http.Get("") }\n' > "$R/internal/app/store/store.go"
printf 'package api\n\nfunc M() int { return 1 }\n' > "$R/internal/app/api/api.go"
printf 'package main\n\nconst P = "x/.env"\n\nfunc main() {}\n' > "$R/cmd/a/main.go"
printf 'package main\n\nfunc main() {}\n' > "$R/cmd/b/main.go"
g add -A; g commit -q -m base
BASE=$(g rev-parse HEAD)
export DRAFTS_REPOS="main=$R"
cp "$T/drafts_enqueue.py" "$T/gate_blocked_files.py" "$T/drafts_gate.py" "$S/"
ENQ=$S/drafts_enqueue.py
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
enq() { "$PY" -I "$ENQ" --prio 2 --kind "$1" --id "$2" --brief "$3" --base "$BASE" --turns 40 --pkg internal/app "${@:4}"; }
MARK='Files you cannot edit'

# 1: full paths, one blocked by the literal, one by HTTP use, one fine
printf 'DRAFT job.\nChange internal/app/service/audit.go and internal/app/store/store.go.\nAlso internal/app/api/api.go.\n' > "$DRAFTS_BRIEFS/b1.md"
out=$(enq logtriage dr-t1 b1.md)
grep -q "gate note: 2 named" <<<"$out" && ok || bad "1 count: $out"
grep -qF "$MARK" "$DRAFTS_BRIEFS/b1.md" && ok || bad "1 no mark"
grep -qx -- "- internal/app/service/audit.go" "$DRAFTS_BRIEFS/b1.md" && ok || bad "1 audit missing"
grep -qx -- "- internal/app/store/store.go" "$DRAFTS_BRIEFS/b1.md" && ok || bad "1 store.go missing"
grep -q -- "- internal/app/api/api.go" "$DRAFTS_BRIEFS/b1.md" && bad "1 api.go listed" || ok
ls "$DRAFTS_ROOT/pending" | grep -q 'dr-t1.job$' && ok || bad "1 job not written"
head -3 "$DRAFTS_BRIEFS/b1.md" | grep -q '^Also internal/app/api/api.go.$' && ok || bad "1 brief text changed"

# 2: a second job on the same brief adds nothing
cp "$DRAFTS_BRIEFS/b1.md" "$S/b1.before"
out=$(enq logtriage dr-t2 b1.md)
grep -q "gate note" <<<"$out" && bad "2 printed a note: $out" || ok
cmp -s "$S/b1.before" "$DRAFTS_BRIEFS/b1.md" && ok || bad "2 brief changed again"

# 3: a bare name resolves through a directory the brief names; a bare name in no named directory and
#    shared by several files is not guessed
printf 'In internal/app/service change service.go only. Do not touch main.go.\n' > "$DRAFTS_BRIEFS/b3.md"
out=$(enq logtriage dr-t3 b3.md)
grep -qx -- "- internal/app/service/service.go" "$DRAFTS_BRIEFS/b3.md" && ok || bad "3 service.go missing: $out"
[ "$(grep -c '^- ' "$DRAFTS_BRIEFS/b3.md")" = 1 ] && ok || bad "3 listed more than service.go"

# 4: a brief naming only files the gate allows is unchanged
printf 'Fix internal/app/api/api.go.\n' > "$DRAFTS_BRIEFS/b4.md"
cp "$DRAFTS_BRIEFS/b4.md" "$S/b4.before"
out=$(enq logtriage dr-t4 b4.md)
cmp -s "$S/b4.before" "$DRAFTS_BRIEFS/b4.md" && ok || bad "4 brief changed"

# 5: other kinds never get the note
printf 'Hunt in internal/app/service/audit.go.\n' > "$DRAFTS_BRIEFS/b5.md"
cp "$DRAFTS_BRIEFS/b5.md" "$S/b5.before"
enq hunt h-t5 b5.md > /dev/null
cmp -s "$S/b5.before" "$DRAFTS_BRIEFS/b5.md" && ok || bad "5 hunt brief changed"

# 6: a failure (bad repository) is reported and never blocks the job
printf 'Change internal/app/service/audit.go.\n' > "$DRAFTS_BRIEFS/b6.md"
out=$(DRAFTS_GATE_REPO="$S/norepo" enq logtriage dr-t6 b6.md)
grep -q "gate note skipped" <<<"$out" && ok || bad "6 no skip line: $out"
ls "$DRAFTS_ROOT/pending" | grep -q 'dr-t6.job$' && ok || bad "6 job not written"

# 7: a brief that already carries the note (a continuation embeds its root brief) is left alone
printf 'CONTINUATION\n%s: old list\n- internal/app/store/store.go\nChange internal/app/service/audit.go.\n' "$MARK" > "$DRAFTS_BRIEFS/b7.md"
cp "$DRAFTS_BRIEFS/b7.md" "$S/b7.before"
enq logtriage dr-t7 b7.md > /dev/null
cmp -s "$S/b7.before" "$DRAFTS_BRIEFS/b7.md" && ok || bad "7 brief changed"

# 8: the lister never prints a quoted literal
"$PY" -I "$T/gate_blocked_files.py" "$R" 2>/dev/null | cut -f2 | grep -q "'[^.]" && bad "8 lister printed a literal" || ok

# 9: DRAFTS_PKG_ROOTS becomes part of patterns, so anything but plain folder names is refused at start, everywhere
for roots in 'internal|.*' 'a/b' '(x)' 'internal|'; do
  out=$(DRAFTS_PKG_ROOTS=$roots "$PY" -I "$ENQ" --prio 2 --kind cover --id fa-roots01 --brief b9.md --base "$BASE" --turns 40 --pkg internal/x 2>&1); rc=$?
  [ $rc -ne 0 ] && grep -q "DRAFTS_PKG_ROOTS must be" <<<"$out" && ok || bad "9 enqueue took DRAFTS_PKG_ROOTS='$roots' (rc $rc: $out)"
  out=$(DRAFTS_PKG_ROOTS=$roots "$PY" -I "$T/gate_blocked_files.py" "$R" 2>&1); rc=$?
  [ $rc -ne 0 ] && grep -q "DRAFTS_PKG_ROOTS must be" <<<"$out" && ok || bad "9 lister took DRAFTS_PKG_ROOTS='$roots' (rc $rc)"
  out=$(DRAFTS_HOME="$S/h9" DRAFTS_ROOT="$S/h9/q" DRAFTS_PKG_ROOTS=$roots bash "$T/drafts-queue.sh" status 2>&1); rc=$?
  [ $rc = 2 ] && grep -q "DRAFTS_PKG_ROOTS must be" <<<"$out" && [ ! -d "$S/h9/q" ] && ok || bad "9 runner took DRAFTS_PKG_ROOTS='$roots' (rc $rc: $out)"
done
out=$(DRAFTS_HOME="$S/h9" DRAFTS_ROOT="$S/h9/q" DRAFTS_PKG_ROOTS='internal|cmd-x' bash "$T/drafts-queue.sh" status 2>&1); rc=$?
grep -q "DRAFTS_PKG_ROOTS must be" <<<"$out" && bad "9 runner refused plain folder names: $out" || ok

# 10: the lister's git is the real one, not a git.exe in the caller's folder (Windows searches the current folder
#     first unless NoDefaultCurrentDirectoryInExePath is set). The planted one is a harmless exe that prints
#     nothing and exits 0, so a lister that runs it finds no files.
if [ -f /usr/bin/true.exe ]; then
  mkdir -p "$S/plant"; cp /usr/bin/true.exe "$S/plant/git.exe"
  out=$(cd "$S/plant" && env -u NoDefaultCurrentDirectoryInExePath "$PY" -I "$S/gate_blocked_files.py" "$R" 2>&1)
  grep -q "^4 files$" <<<"$out" && grep -q "^internal/app/store/store.go" <<<"$out" && ok || bad "10 the lister ran a git.exe from the current folder: $out"
fi
# 11: a planted fsmonitor in the repository's config never runs from the lister's git
printf '#!/bin/sh\ntouch "%s/fsm.mark"\n' "$S" > "$S/fsm.sh"; chmod +x "$S/fsm.sh"
g config core.fsmonitor "$S/fsm.sh"
"$PY" -I "$S/gate_blocked_files.py" "$R" > /dev/null 2>&1
[ ! -e "$S/fsm.mark" ] && ok || bad "11 the lister's git ran a planted fsmonitor"
g config --unset core.fsmonitor
# 11b: a relative repository path is read from the caller's folder, although git runs from the gate's folder
out=$(cd "$R/internal" && "$PY" -I "$S/gate_blocked_files.py" .. 2>&1)
grep -q "^4 files$" <<<"$out" && ok || bad "11b a relative repository path: $out"
# 12: DRAFTS_GIT, when set, must be an absolute path (the gate's rule)
out=$(DRAFTS_GIT=git "$PY" -I "$S/gate_blocked_files.py" "$R" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q "DRAFTS_GIT must be an absolute path" <<<"$out" && ok || bad "12 the lister took a relative DRAFTS_GIT (rc $rc)"

echo "gate-note tests: $pass passed, $fail failed"
[ $fail -eq 0 ]
