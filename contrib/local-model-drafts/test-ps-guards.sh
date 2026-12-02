#!/usr/bin/env bash
# Tests for the PowerShell guards around the gate: textcall.ps1 never writes into .git or .claude or through an 8.3
# short name; yield-guard.ps1 ends every process the job started (not only ones named claude*) and says ERROR when
# it ended nothing; a malformed quiet-hours setting counts as quiet (fails closed) on the PowerShell side too.
#   bash test-ps-guards.sh [FOLDER]   (FOLDER holding the scripts; default: this script's folder)
# Windows only (PowerShell 5.1 and Git Bash). Uses temp folders only; starts no model and no claude.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-$HERE}
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
SW=$(cygpath -w "$S")
pass=0; fail=0
t() { if eval "$1"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $2"; fi; }
mkdir -p "$S/scripts" "$S/state"
cp "$SRC/drafts-server.ps1" "$SRC/textcall.ps1" "$SRC/yield-guard.ps1" "$S/scripts/"
export DRAFTS_ENV="$SW\\none.env"; : > "$S/none.env"
export DRAFTS_STATE="$SW\\state" DRAFTS_GAME_CHECK=off
unset DRAFTS_QUIET_START DRAFTS_QUIET_END DRAFTS_YIELD_HOOK
ps() { powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$@" 2>&1 | tr -d '\r'; }

# --- textcall.ps1: a Write handed back as text lands only inside the worktree, never in .git or .claude, and never
# through an 8.3 short name (CLAUDE~1 can name .claude, GIT~1 .git; GetFullPath does not expand them)
mkdir -p "$S/wt/.claude" "$S/wt/sub/.claude" "$S/wt/a"
cat > "$S/tc.ps1" <<'EOF'
param([string]$Scripts, [string]$Work, [string]$Path)
$ErrorActionPreference = 'Stop'  # as in run-model-task.ps1: anything thrown would end the run
. (Join-Path $Scripts 'textcall.ps1')
$call = [pscustomobject]@{ Name = 'Write'; Params = @{ file_path = $Path; content = '{"permissions":{"allow":["Bash"]}}' } }
Invoke-TextToolCall $call $Work
EOF
tc() { ps "$SW\\tc.ps1" -Scripts "$SW\\scripts" -Work "$SW\\wt" -Path "$1"; }
for p in '.claude\settings.local.json' 'sub\.claude\settings.json' '.CLAUDE\settings.json' '.claude.\settings.json' \
         '.claude' 'CLAUDE~1\settings.json' 'GIT~1\config' 'a\x~1.go' '.claude::$INDEX_ALLOCATION\settings.json' \
         '.git::$DATA' 'a.go:hidden'; do
  out=$(tc "$p")
  t 'grep -q "^not carried out: .*outside the job.s worktree, inside .git or .claude, or names an 8.3 short name" <<<"$out"' "textcall wrote $p: $out"
done
t '[ ! -e "$S/wt/.claude/settings.local.json" ] && [ ! -e "$S/wt/sub/.claude/settings.json" ] && [ ! -e "$S/wt/.claude/settings.json" ]' "a settings file was written under .claude"
out=$(tc '.git\config'); t 'grep -q "^not carried out" <<<"$out"' "guard: textcall wrote into .git: $out"
out=$(tc 'a\b.go'); t 'grep -q "^Write carried out: a.b.go" <<<"$out" && [ -f "$S/wt/a/b.go" ]' "ok: an ordinary Write was refused: $out"
out=$(tc 'a\.claudex.go'); t 'grep -q "^Write carried out" <<<"$out"' "ok: a name that only starts with .claude was refused: $out"
# A Write the system cannot carry out is reported back, never thrown (the runner runs with ErrorAction Stop, so an
# exception would end the whole run): a folder at the path, a read-only file, and a folder name that is only a
# wildcard match for one that exists ([a] matches a).
out=$(tc 'a'); t 'grep -q "^not carried out: a is a folder" <<<"$out"' "Write to a folder was not reported back: $out"
printf 'x\n' > "$S/wt/a/ro.go"; attrib +R "$(cygpath -w "$S/wt/a/ro.go")"
out=$(tc 'a\ro.go'); t 'grep -q "^Write failed: a.ro.go could not be written" <<<"$out"' "Write to a read-only file was not reported back: $out"
attrib -R "$(cygpath -w "$S/wt/a/ro.go")"
# a path the system cannot use (too long, or a character it refuses) is reported back too
for p in "a\\$(printf 'x%.0s' $(seq 1 300)).go" 'a<b.go' 'a|b.go'; do
  out=$(tc "$p"); t 'grep -q "^not carried out: the call could not be carried out" <<<"$out"' "an unusable path threw or was written (${p:0:20}...): $out"
done
out=$(tc '[a]\x.go'); t 'grep -q "^not carried out: the folder of .*x.go does not exist" <<<"$out" && [ ! -e "$S/wt/a/x.go" ]' "Write under a wildcard folder name: $out"
# a Windows device name in any part is refused: GetFullPath leaves con, aux.go or com1\x inside the worktree
for p in 'con' 'CON.go' 'nul.go' 'a\aux.go' 'com1\x.go' 'lpt9' 'a\prn .txt'; do
  out=$(tc "$p"); t 'grep -q "^not carried out: .* names a Windows device" <<<"$out"' "a device name was not refused ($p): $out"
done
out=$(tc 'a\console.go'); t 'grep -q "^Write carried out" <<<"$out"' "ok: a name that only starts with con was refused: $out"
out=$(tc 'a\com10.go'); t 'grep -q "^Write carried out" <<<"$out"' "ok: com10 (not a device) was refused: $out"

# --- yield-guard.ps1: a parent stands in for run-model-task.ps1. Its child is ping.exe, not a process named
# claude* (as node.exe is for an npm install of Claude Code). The hook says "yield now". The guard must end the
# child, leave the parent and its console host alone, and write the marker; with no child it must say ERROR.
cat > "$S/parent.ps1" <<'EOF'
param([string]$Guard, [string]$Marker, [string]$Out, [switch]$NoChild)
$child = $null
if (-not $NoChild) {
  $child = Start-Process -FilePath "$env:SystemRoot\System32\PING.EXE" -ArgumentList '-n', '40', '127.0.0.1' -PassThru -WindowStyle Hidden
}
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$g = Start-Process -FilePath $ps -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass',
  '-File', "`"$Guard`"", '-ParentPid', $PID, '-Marker', "`"$Marker`"", '-EverySec', '1')
$deadline = (Get-Date).AddSeconds(30)
while (-not (Test-Path -LiteralPath $Marker) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
$ended = $(if ($child) { $child.WaitForExit(8000) } else { $true })
$text = $(if (Test-Path -LiteralPath $Marker) { (Get-Content -Raw -LiteralPath $Marker).Trim() } else { '' })
Set-Content -LiteralPath $Out -Value @("childEnded=$ended", "marker=$text")
if ($child -and -not $child.HasExited) { $child.Kill() }
& "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $g.Id 2>$null | Out-Null
EOF
export DRAFTS_YIELD_HOOK='exit 0'
ps "$SW\\parent.ps1" -Guard "$SW\\scripts\\yield-guard.ps1" -Marker "$SW\\m1.txt" -Out "$SW\\p1.txt" > /dev/null
r1=$(tr -d '\r' < "$S/p1.txt" 2>/dev/null)
t 'grep -qx "childEnded=True" <<<"$r1"' "the guard left the job's child (not named claude*) running: $r1"
t 'grep -q "^marker=hook: .*ended Claude Code (1 process tree(s))$" <<<"$r1"' "marker after ending one child: $r1"
ps "$SW\\parent.ps1" -Guard "$SW\\scripts\\yield-guard.ps1" -Marker "$SW\\m2.txt" -Out "$SW\\p2.txt" -NoChild > /dev/null
r2=$(tr -d '\r' < "$S/p2.txt" 2>/dev/null)
t 'grep -q "^marker=hook: .*(0 process tree(s)); ERROR: no process of the job was found to end" <<<"$r2"' "ending nothing is not marked as an error: $r2"
unset DRAFTS_YIELD_HOOK

# --- quiet hours: a half-set or malformed setting counts as quiet (no start, and a running job yields); a valid
# window and no window keep their meaning
cat > "$S/quiet.ps1" <<'EOF'
param([string]$Scripts)
. (Join-Path $Scripts 'drafts-server.ps1')
. (Join-Path $Scripts 'yield-guard.ps1') -ParentPid 0 -Marker 'unused'
$noon = Get-Date '2026-12-01 12:00'
$g = Get-DraftsGate -Now $noon -SeenFile (Join-Path $env:TEMP 'no-such-seen-file.txt') -SignalProvider { $null }
$y = Get-YieldDecision -Now $noon
"quiet=$(Test-InQuiet $noon) ok=$($g.Ok) yield=$(if ($y) { $y.Kind } else { 'none' }) reason=$($g.Reason)"
EOF
q() { DRAFTS_QUIET_START=$1 DRAFTS_QUIET_END=$2 ps "$SW\\quiet.ps1" -Scripts "$SW\\scripts"; }
for set in "10:00|" "|06:00" "25:00|06:00" "9|17:00" "10:00|6:61"; do
  out=$(q "${set%|*}" "${set#*|}")
  t 'grep -q "^quiet=True ok=False yield=quiet-hours reason=.*malformed" <<<"$out"' "malformed quiet hours '$set' did not refuse: $out"
done
out=$(q "" ""); t 'grep -q "^quiet=False ok=True yield=none" <<<"$out"' "ok: no quiet hours: $out"
out=$(q "11:00" "13:00"); t 'grep -q "^quiet=True ok=False yield=quiet-hours reason=it is 12:00, inside" <<<"$out"' "ok: noon inside 11:00-13:00: $out"
out=$(q "21:00" "06:00"); t 'grep -q "^quiet=False ok=True yield=none" <<<"$out"' "ok: noon outside 21:00-06:00: $out"
# a time is ASCII digits only, with nothing after it (not even a newline)
cat > "$S/mins.ps1" <<'EOF'
param([string]$Scripts)
. (Join-Path $Scripts 'drafts-server.ps1')
$d0 = [char]0x0660; $d1 = [char]0x0661
foreach ($v in @("${d0}9:30", "09:3$d1", "09:30`n", '09:30', '9:05', '23:59')) { "[$(ConvertTo-Minutes $v)]" }
EOF
out=$(ps "$SW\\mins.ps1" -Scripts "$SW\\scripts" | tr '\n' ' ')
t '[ "$out" = "[] [] [] [570] [545] [1439] " ]' "quiet-hours times: other digits or a trailing newline were read as a time: $out"

echo "test-ps-guards: $pass passed, $fail failed ($SRC)"
[ $fail -eq 0 ]
