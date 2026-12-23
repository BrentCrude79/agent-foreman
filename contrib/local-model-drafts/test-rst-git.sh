#!/usr/bin/env bash
# Tests run-model-task.ps1's git after a model job: git runs in the worktree only while its .git is the exact file
# git wrote, and never with hooks, fsmonitor or a clean filter from a planted repository. A stub `claude` stands in
# for the model; the script runs from a temp copy with its own state folder, with -Endpoint so no model server is
# touched. Windows only (PowerShell 5.1 and Git Bash).
#   bash test-rst-git.sh [SCRIPT]   (default: run-model-task.ps1 beside this script)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT=${1:-$HERE/run-model-task.ps1}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
SW=$(cygpath -w "$S")
pass=0; fail=0
t() { if eval "$1"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $2"; fi; }
mkdir -p "$S/scripts" "$S/bin"
cp "$SCRIPT" "$S/scripts/run-model-task.ps1"; cp "$HERE/drafts-server.ps1" "$HERE/textcall.ps1" "$S/scripts/"
export DRAFTS_ENV="$S/none.env"; : > "$DRAFTS_ENV"
export DRAFTS_STATE="$SW\state" DRAFTS_HOME="$SW\home" DRAFTS_GATE_LOG="$SW\gate.log"
SR=$S/repo; mkdir -p "$SR"
g() { git -C "$SR" -c user.name=t -c user.email=t@example.test "$@"; }
g init -q -b master; g config core.autocrlf false; printf 'a\n' > "$SR/a.txt"; printf '/.claude/\n' > "$SR/.gitignore"
g add -A; g commit -q -m base
printf 'brief\n' > "$S/brief.md"
printf '#!/bin/sh\necho ran >> "%s/payload.mark"\ncat\n' "$S" > "$S/payload.sh"; chmod +x "$S/payload.sh"
printf '#!/bin/sh\necho ran >> "%s/payload.mark"\n' "$S" > "$S/payload2.sh"; chmod +x "$S/payload2.sh"
# the stub model: "attack" rewrites .git to name a planted repository whose config runs the payload from git
cat > "$S/bin/claude-stub.sh" <<EOF
#!/bin/bash
cat > /dev/null
printf '%s\n' "\$@" > "$S/args.txt"
prev=; for a in "\$@"; do [ "\$prev" = --settings ] && cp "\$(cygpath -u "\$a")" "$S/settings-seen.json"; prev=\$a; done
# settingswrite: try to change, move and delete the settings copy while the run holds it; note what worked
if [ "\${STUB_MODE:-}" = settingswrite ]; then
  prev=; for a in "\$@"; do [ "\$prev" = --settings ] && f=\$(cygpath -u "\$a"); prev=\$a; done
  { printf x >> "\$f"; } 2>/dev/null && echo appended >> "$S/settings-write.txt"
  mv -f "\$f" "\$f.moved" 2>/dev/null && echo moved >> "$S/settings-write.txt"
  rm -f "\$f" 2>/dev/null; [ -e "\$f" ] || echo deleted >> "$S/settings-write.txt"
  cp "\$f" "$S/settings-after.json" 2>/dev/null
fi
echo ran >> "$S/ran.mark"
[ -n "\${STUB_SLEEP:-}" ] && sleep "\$STUB_SLEEP"
echo x > new.txt
if [ "\${STUB_MODE:-}" = attack ]; then
  git init -q --bare fk
  git config -f fk/config core.bare false
  git config -f fk/config core.fsmonitor "$S/payload.sh"
  git config -f fk/config filter.x.clean "$S/payload.sh"
  mkdir -p fk/info; echo '* filter=x' > fk/info/attributes
  printf 'gitdir: ./fk\n' > .git
fi
[ "\${STUB_MODE:-}" = case ] && { sed 's/worktrees/WORKTREES/' .git > g.tmp && mv -f g.tmp .git; }
[ "\${STUB_MODE:-}" = folder ] && { rm -f .git && mkdir .git; }
# b64case: the .git's base64 differs from the original only in letter case ("gitdir:" -> "gitdiX:" turns ZGly into ZGlY)
[ "\${STUB_MODE:-}" = b64case ] && { sed '1s/^gitdir:/gitdiX:/' .git > g.tmp && mv -f g.tmp .git; }
echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"done","session_id":"s1","usage":{"input_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":1},"permission_denials":[]}'
EOF
printf '@"C:\\Program Files\\Git\\bin\\bash.exe" "%%~dp0claude-stub.sh" %%*\r\n' > "$S/bin/claude.cmd"
run() {  # $1 worktree name; output in $S/$1.out
  PATH="$S/bin:$PATH" STUB_MODE=${STUB_MODE:-} powershell.exe -NoProfile -File "$SW\\scripts\\run-model-task.ps1" \
    -RepoPath "$(cygpath -w "$SR")" -BriefFile "$SW\\brief.md" -Worktree "$1" -Endpoint http://127.0.0.1:9 -Model stub \
    > "$S/$1.out" 2>&1
}
patchof() { sed -n 's/^Patch: //p' "$S/$1.out" | tr -d '\r'; }

# 1. ordinary job: a patch with the new file, no warning
run cc-fq-t1
t 'grep -q "^Outcome: ok .*changes: True" "$S/cc-fq-t1.out" && ! grep -q "^Warning:" "$S/cc-fq-t1.out"' "ordinary: $(grep -E '^(Outcome|Warning)' "$S/cc-fq-t1.out")"
p=$(patchof cc-fq-t1); t '[ -n "$p" ] && grep -q "new.txt" "$(cygpath -u "$p")"' "ordinary: no patch with new.txt ($p)"
# 2. fsmonitor planted in the repository's own config: the script's git must not run it
g config core.fsmonitor "$S/payload.sh"; rm -f "$S/payload.mark"
run cc-fq-t2
t '[ ! -f "$S/payload.mark" ]' "the script's git ran a planted fsmonitor"
t 'grep -q "^Outcome: ok" "$S/cc-fq-t2.out"' "fsmonitor case outcome: $(grep -E '^Outcome' "$S/cc-fq-t2.out")"
g config --unset core.fsmonitor
# 3. the model rewrites .git to name a planted repository: no git runs there, no patch, and the job counts as changed
rm -f "$S/payload.mark"
STUB_MODE=attack run cc-fq-t3
t '[ ! -f "$S/payload.mark" ]' "git ran in a worktree whose .git the model rewrote (payload ran)"
t 'grep -q "^Warning: the worktree.s .git changed" "$S/cc-fq-t3.out" && grep -q "changes: True" "$S/cc-fq-t3.out"' "moved .git: $(grep -E '^(Outcome|Warning)' "$S/cc-fq-t3.out")"
p=$(patchof cc-fq-t3); t '[ ! -s "$(cygpath -u "$p")" ]' "moved .git: a patch was made"
# 4. a case-only change to .git, and .git replaced by a folder: no git, no patch
for m in case folder b64case; do
  STUB_MODE=$m run cc-fq-t4$m
  t 'grep -q "^Warning: the worktree.s .git changed" "$S/cc-fq-t4$m.out" && grep -q "changes: True" "$S/cc-fq-t4$m.out"' "$m: $(grep -E '^(Outcome|Warning)' "$S/cc-fq-t4$m.out")"
  p=$(patchof cc-fq-t4$m); t '[ ! -s "$(cygpath -u "$p")" ]' "$m: a patch was made"
done
# 5. an external diff driver in the repository's config: the script's diff must not run it
g config diff.external "$S/payload2.sh"; rm -f "$S/payload.mark"
run cc-fq-t5
t '[ ! -f "$S/payload.mark" ]' "the script's diff ran a planted external diff driver"
p=$(patchof cc-fq-t5); t '[ -n "$p" ] && grep -q "new.txt" "$(cygpath -u "$p")"' "diff driver case: no patch with new.txt ($p)"
g config --unset diff.external
# 6. a hook in the repository: worktree add (post-checkout) must not run it
mkdir -p "$SR/.git/hooks"; cp "$S/payload2.sh" "$SR/.git/hooks/post-checkout"; rm -f "$S/payload.mark"
run cc-fq-t6
t '[ ! -f "$S/payload.mark" ]' "the script's git ran a planted post-checkout hook"
rm -f "$SR/.git/hooks/post-checkout"

# 7. Claude Code starts with no setting sources (a .claude settings file in the worktree, or the user's own allow
# rules, never reach the model), with DRAFTS_CLAUDE_SETTINGS as its only settings file, and the default allow rules
# are go and gofmt only (grep and ls would read outside the worktree without a shim).
args() { tr -d '\r' < "$S/args.txt" 2>/dev/null; }
run cc-fq-t7
t 'args | grep -qx -- "--setting-sources="' "no --setting-sources= on the claude command line: $(args | tr '\n' ' ')"
t '! args | grep -qx -- "--settings"' "--settings without DRAFTS_CLAUDE_SETTINGS"
t 'args | grep -qxF "Bash(go test *)" && ! args | grep -qE "^Bash\((grep|ls)"' "default allow rules: $(args | grep '^Bash' | tr '\n' ' ')"
printf '{}\n' > "$S/fs.json"
printf '{"x":1}\n' > "$S/fs.json"; rm -f "$S/settings-seen.json"
DRAFTS_CLAUDE_SETTINGS="$SW\\fs.json" run cc-fq-t7b
# Claude Code gets a copy taken before the model starts, in the state folder, removed when the run ends
sarg=$(args | grep -x -A1 -- "--settings" | tail -1)
t '[ "${sarg#"$SW\\state\\claude-settings-"}" != "$sarg" ] && cmp -s "$S/fs.json" "$S/settings-seen.json"' "--settings was not a copy of DRAFTS_CLAUDE_SETTINGS in the state folder: $sarg"
t '! ls "$S/state"/claude-settings-* >/dev/null 2>&1' "the settings copy was left in the state folder"
rm -f "$S/args.txt"
DRAFTS_CLAUDE_SETTINGS="$SW\\missing.json" run cc-fq-t7c
t '[ ! -f "$S/args.txt" ] && grep -q "DRAFTS_CLAUDE_SETTINGS does not name a file" "$S/cc-fq-t7c.out"' "a missing DRAFTS_CLAUDE_SETTINGS did not refuse: $(tail -2 "$S/cc-fq-t7c.out")"
# The settings file is named by full path, outside the repository: Claude Code starts in the worktree, where a
# relative name, or one into the repository, could name a file the model wrote. A relative name that exists in the
# caller's folder is refused all the same.
rm -f "$S/args.txt"
(cd "$S" && DRAFTS_CLAUDE_SETTINGS=fs.json run cc-fq-t7d)
t '[ ! -f "$S/args.txt" ] && grep -q "DRAFTS_CLAUDE_SETTINGS must be a full path" "$S/cc-fq-t7d.out"' "a relative DRAFTS_CLAUDE_SETTINGS did not refuse: $(tail -2 "$S/cc-fq-t7d.out")"
printf '{}\n' > "$SR/in.json"
for sp in "$(cygpath -w "$SR")\\in.json" "$(cygpath -m "$SR" | tr 'a-z' 'A-Z')/in.json" "$SW\\scripts\\..\\repo\\in.json"; do
  rm -f "$S/args.txt"
  DRAFTS_CLAUDE_SETTINGS="$sp" run cc-fq-t7e
  t '[ ! -f "$S/args.txt" ] && grep -q "DRAFTS_CLAUDE_SETTINGS must be outside the repository" "$S/cc-fq-t7e.out"' "a DRAFTS_CLAUDE_SETTINGS inside the repository ($sp) did not refuse: $(tail -2 "$S/cc-fq-t7e.out")"
done
rm -f "$SR/in.json"
# Only a drive-letter path: \\?\, UNC (\\server\share) and root-relative forms are refused. (Git Bash turns a
# /c/... value into a drive path before PowerShell sees it, so that form is not tested here.)
for sp in "\\\\?\\$SW\\fs.json" "\\\\localhost\\$(cygpath -w "$S" | sed 's/^\(.\):/\1$/')\\fs.json" "\\fs.json"; do
  rm -f "$S/args.txt"
  DRAFTS_CLAUDE_SETTINGS="$sp" run cc-fq-t7e2
  t '[ ! -f "$S/args.txt" ] && grep -q "DRAFTS_CLAUDE_SETTINGS must be a full path" "$S/cc-fq-t7e2.out"' "DRAFTS_CLAUDE_SETTINGS $sp was not refused: $(tail -2 "$S/cc-fq-t7e2.out")"
done

# 7f. git runs by full path: DRAFTS_GIT when set, never a bare name. The real git.exe works; a git.exe that is not
# git (a copy of where.exe) is what runs when named, so the base is unknown and nothing starts.
REALGIT=$(cygpath -w "$(command -v git)")
DRAFTS_GIT="$REALGIT" run cc-fq-t7f
t 'grep -q "^Outcome: ok .*changes: True" "$S/cc-fq-t7f.out"' "DRAFTS_GIT naming the real git.exe: $(grep -E "^(Outcome|Warning)" "$S/cc-fq-t7f.out"; tail -2 "$S/cc-fq-t7f.out")"
cp "$(cygpath -u "$SYSTEMROOT")/System32/where.exe" "$S/notgit.exe"; rm -f "$S/args.txt"
DRAFTS_GIT="$SW\\notgit.exe" run cc-fq-t7f2
t '[ ! -f "$S/args.txt" ] && grep -q "Unknown base" "$S/cc-fq-t7f2.out"' "a DRAFTS_GIT that is not git did not stop the run: $(tail -2 "$S/cc-fq-t7f2.out")"
printf '@"%s" %%*\r\n' "$REALGIT" > "$S/git.cmd"; rm -f "$S/args.txt"
DRAFTS_GIT="$SW\\git.cmd" run cc-fq-t7g2
t '[ ! -f "$S/args.txt" ] && grep -q "DRAFTS_GIT must be the full path of git.exe" "$S/cc-fq-t7g2.out"' "a .cmd DRAFTS_GIT was not refused: $(tail -2 "$S/cc-fq-t7g2.out")"
rm -f "$S/args.txt"
(cd "$S" && : > git && DRAFTS_GIT=git run cc-fq-t7g); rm -f "$S/git"  # a file named git in the caller's folder makes no difference
t '[ ! -f "$S/args.txt" ] && grep -q "DRAFTS_GIT must be the full path of git" "$S/cc-fq-t7g.out"' "a bare DRAFTS_GIT did not refuse: $(tail -2 "$S/cc-fq-t7g.out")"
# 7h. the worktree name is a plain name: ".." would put the worktree outside <repo>\.claude\worktrees
rm -f "$S/args.txt"
run ..
t '[ ! -f "$S/args.txt" ] && grep -q "Worktree must be a plain name" "$S/...out"' "worktree name .. was not refused: $(tail -2 "$S/...out")"
# 7i. a relative state folder is made a full path against the caller's folder: Claude Code, started in the
# worktree, gets the full path of the settings copy, never a relative one it would look for inside the worktree
rm -f "$S/args.txt" "$S/settings-seen.json"
(cd "$S" && DRAFTS_STATE=relstate DRAFTS_CLAUDE_SETTINGS="$SW\\fs.json" run cc-fq-t7i)
sarg=$(args | grep -x -A1 -- "--settings" | tail -1)
t '[ "${sarg#"$SW\\relstate\\claude-settings-"}" != "$sarg" ] && cmp -s "$S/fs.json" "$S/settings-seen.json"' "a relative DRAFTS_STATE: --settings was '$sarg' ($(tail -2 "$S/cc-fq-t7i.out"))"
# 7j. the state folder (which holds the settings copy) is on a drive and outside the repository
for st in "$(cygpath -w "$SR")\\st" "\\\\localhost\\$(cygpath -w "$S" | sed 's/^\(.\):/\1$/')\\st"; do
  rm -f "$S/args.txt"
  DRAFTS_STATE="$st" run cc-fq-t7j
  t '[ ! -f "$S/args.txt" ] && grep -qE "The state folder (must be outside the repository|.*must be on a drive)" "$S/cc-fq-t7j.out"' "state folder $st was not refused: $(tail -2 "$S/cc-fq-t7j.out")"
done
rm -rf "$SR/st"
# 7k. while the run holds the settings copy, nothing else can change, move or delete it (Claude Code still reads it)
rm -f "$S/settings-write.txt" "$S/settings-after.json" "$S/settings-seen.json"
STUB_MODE=settingswrite DRAFTS_CLAUDE_SETTINGS="$SW\\fs.json" run cc-fq-t7k
t '[ ! -f "$S/settings-write.txt" ] && cmp -s "$S/fs.json" "$S/settings-after.json" && cmp -s "$S/fs.json" "$S/settings-seen.json"' "the settings copy could be changed during the run: $(cat "$S/settings-write.txt" 2>/dev/null | tr '\n' ' ')"
t '! ls "$S/state"/claude-settings-* >/dev/null 2>&1' "the held settings copy was left in the state folder"
# 7l. a git.exe inside the repository is never used: refused as DRAFTS_GIT, skipped on PATH (where.exe stands in)
cp "$(cygpath -u "$SYSTEMROOT")/System32/where.exe" "$SR/git.exe"; rm -f "$S/args.txt"
DRAFTS_GIT="$(cygpath -w "$SR")\\git.exe" run cc-fq-t7l
t '[ ! -f "$S/args.txt" ] && grep -q "DRAFTS_GIT must be the full path of git.exe, outside the repository" "$S/cc-fq-t7l.out"' "a DRAFTS_GIT inside the repository was not refused: $(tail -2 "$S/cc-fq-t7l.out")"
PATH="$SR:$PATH" run cc-fq-t7l2
t 'grep -q "^Outcome: ok .*changes: True" "$S/cc-fq-t7l2.out"' "a git.exe in a PATH folder inside the repository was used: $(tail -2 "$S/cc-fq-t7l2.out")"
rm -f "$SR/git.exe"
# 7m. a base that starts with - is refused before git sees it
rm -f "$S/args.txt"
PATH="$S/bin:$PATH" powershell.exe -NoProfile -File "$SW\\scripts\\run-model-task.ps1" -RepoPath "$(cygpath -w "$SR")" \
  -BriefFile "$SW\\brief.md" -Worktree cc-fq-t7m -Endpoint http://127.0.0.1:9 -Model stub "-Base:--since=x" > "$S/cc-fq-t7m.out" 2>&1
t '[ ! -f "$S/args.txt" ] && grep -q "Unknown base: --since=x" "$S/cc-fq-t7m.out"' "a base starting with - was not refused: $(tail -2 "$S/cc-fq-t7m.out")"
# 7n. a repository in a folder named with [ ] (wildcard characters to PowerShell) works like any other
# (Git Bash does not turn a path with [ into a Windows one for git.exe, so git gets the Windows form.)
SB="$S/r[1]"; SBW="$SW\\r[1]"; mkdir -p "$SB"
git -C "$SBW" init -q -b master; git -C "$SBW" config core.autocrlf false; printf 'a\n' > "$SB/a.txt"; printf '/.claude/\n' > "$SB/.gitignore"
git -C "$SBW" add -A; git -C "$SBW" -c user.name=t -c user.email=t@example.test commit -q -m base
PATH="$S/bin:$PATH" powershell.exe -NoProfile -File "$SW\\scripts\\run-model-task.ps1" -RepoPath "$SBW" \
  -BriefFile "$SW\\brief.md" -Worktree cc-fq-t7n -Endpoint http://127.0.0.1:9 -Model stub > "$S/cc-fq-t7n.out" 2>&1
t 'grep -q "^Outcome: ok .*changes: True" "$S/cc-fq-t7n.out"' "a repository in a folder named with [ ]: $(grep -E "^(Outcome|Warning)" "$S/cc-fq-t7n.out"; tail -2 "$S/cc-fq-t7n.out")"

# 8. The run lock is taken in one step. Four runs wait at a barrier (added to this copy of drafts-server.ps1, which
# the script dot-sources just before it takes the lock), are released together, and exactly one may run.
cp "$S/scripts/drafts-server.ps1" "$S/ds.orig"
cat >> "$S/scripts/drafts-server.ps1" <<'EOF'

if ($env:TEST_LOCK_BARRIER) {
  New-Item -ItemType File -Force "$env:TEST_LOCK_BARRIER.ready.$PID" | Out-Null
  while (-not (Test-Path -LiteralPath $env:TEST_LOCK_BARRIER)) { }
}
EOF
rm -f "$S/ran.mark"
for i in 1 2 3 4; do STUB_SLEEP=6 TEST_LOCK_BARRIER="$SW\\barrier" run "cc-fq-l$i" & done
for _ in $(seq 1 600); do [ "$(ls "$S" | grep -c '^barrier\.ready\.')" -ge 4 ] && break; sleep 0.1; done
touch "$S/barrier"; wait
ran=$(grep -c ran "$S/ran.mark" 2>/dev/null); busy=$(grep -l "LOCAL JOB BUSY" "$S"/cc-fq-l?.out 2>/dev/null | wc -l | tr -d " ")
t '[ "${ran:-0}" = 1 ] && [ "$busy" = 3 ]' "lock race: ${ran:-0} run(s) ran, $busy said busy (want 1 and 3)"
cp "$S/ds.orig" "$S/scripts/drafts-server.ps1"
# while a run holds the lock, others can read its PID (wait-window.ps1 does); once it ended the lock is free again
rm -f "$S/ran.mark"; STUB_SLEEP=4 run cc-fq-t8 &
for _ in $(seq 1 300); do [ -f "$S/ran.mark" ] && break; sleep 0.1; done
held=$(powershell.exe -NoProfile -Command "(Get-Content -Raw -LiteralPath '$SW\\state\\run.lock').Trim()" 2>&1 | tr -d '\r')
wait
t '[[ $held =~ ^[0-9]+$ ]]' "the held lock's PID could not be read: $held"
run cc-fq-t9
t 'grep -q "^Outcome: ok" "$S/cc-fq-t9.out"' "the lock was not released: $(grep -E '^(Outcome|LOCAL)' "$S/cc-fq-t9.out")"

echo "test-rst-git: $pass passed, $fail failed ($(basename "$SCRIPT"))"
[ $fail -eq 0 ]
