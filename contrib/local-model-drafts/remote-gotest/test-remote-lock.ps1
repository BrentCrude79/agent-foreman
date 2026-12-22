# Tests the shared job.lock protocol in run-go.ps1 and grade-go.ps1: one lock per remote test machine.
# Dot-sources each runner (the guard defines the lock functions only), points the lock at a temporary folder,
# and fakes holders with processes it starts itself (ping.exe, powershell children). No ssh, no go.
#   powershell -NoProfile -ExecutionPolicy Bypass -File test-remote-lock.ps1
# Windows only (PowerShell 5.1). Each case is one rule of the protocol; the lock cases run against both runners,
# and the two copies of the lock functions must be identical.
param(
  [string]$RunGo = (Join-Path $PSScriptRoot 'run-go.ps1'),
  [string]$GradeGo = (Join-Path $PSScriptRoot 'grade-go.ps1')
)
$ErrorActionPreference = 'Continue'
$pass = 0; $fail = 0
function Check([bool]$Ok, [string]$What) {
  if ($Ok) { $script:pass++ } else { $script:fail++; Write-Output "FAIL: $What" }
}
function Load-Runner([string]$Kind) {
  # Dot-source one runner; the guard defines the lock functions only. Call it dot-sourced too (. Load-Runner),
  # or the functions are gone when it returns.
  if ($Kind -eq 'grade') { . $GradeGo -Mode 'go' -Label 'locktest' -Nonce '0123456789abcdef' }
  else { . $RunGo -Label 'locktest' -ArgsB64 'e30=' }
}
function LockBlock([string]$Path) {
  # The lock functions, from the first function to the dot-source guard.
  $lines = Get-Content -LiteralPath $Path
  $from = ($lines | Select-String '^function Read-Owner' | Select-Object -First 1).LineNumber
  $to = ($lines | Select-String '^if \(\$dotSourced\) \{ return \}' | Select-Object -First 1).LineNumber
  return ($lines[($from - 1)..($to - 2)] -join "`n")
}
# 0. The two copies of the lock functions are identical.
Check ((LockBlock $RunGo) -eq (LockBlock $GradeGo)) 'lock functions identical in both runners'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('remote-lock-' + $PID + '-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
function CaseDir([string]$Name) {
  $d = Join-Path $tmp $Name
  New-Item -ItemType Directory -Path $d | Out-Null
  return $d
}
function HolderStart {
  $p = Start-Process -FilePath "$env:SystemRoot\System32\PING.EXE" -ArgumentList '-n', '30', '127.0.0.1' -PassThru -WindowStyle Hidden
  Start-Sleep -Milliseconds 200
  return $p
}
function HolderStop([int]$Id) {
  try { Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue } catch {}
  try { Wait-Process -Id $Id -Timeout 5 -ErrorAction SilentlyContinue } catch {}
}
function MakeLock([string]$Root, [string]$Owner) {
  $lock = Join-Path $Root 'job.lock'
  New-Item -ItemType Directory -Path $lock | Out-Null
  $Owner | Set-Content (Join-Path $lock 'owner.txt')
  return $lock
}
function ClearLock([string]$Root) {
  $lock = Join-Path $Root 'job.lock'
  if (Test-Path -LiteralPath $lock) { Remove-Item -Recurse -Force -LiteralPath $lock }
}
function StartStamp { return (Get-Date).ToUniversalTime().ToString('o') }
function OldStamp([int]$Seconds) { return (Get-Date).ToUniversalTime().AddSeconds(-$Seconds).ToString('o') }
function Run-LockCases([string]$Kind) {
  # 1. A free lock is taken and freed.
  $d = CaseDir "$Kind-1"
  $lock = Join-Path $d 'job.lock'
  $out = @(Acquire-Lock $d 'gotest' 't1' 0)
  Check ($out.Count -eq 0) 'taking a free lock prints nothing'
  Check ((New-Owner (Join-Path $lock 'owner.txt') 'x') -eq $false) 'a second owner.txt is refused'
  Check ($script:lockMade -and (Test-Path $lock) -and
    ((Get-Content -Raw (Join-Path $lock 'owner.txt')) -match 'lane=gotest') -and
    ((Get-Content -Raw (Join-Path $lock 'owner.txt')) -match 'token=[0-9a-f]{32}')) 'free lock taken'
  $out = @(Release-Lock $lock $script:lockMade $script:lockToken)
  Check ($out.Count -eq 0) 'a release prints nothing'
  Check (-not (Test-Path $lock)) 'free lock freed'
  # 2. Held by a live holder, wait 0: not taken.
  $d = CaseDir "$Kind-2"
  $h = HolderStart
  $lock = MakeLock $d "lane=gotest label=x pid=$($h.Id) start=$(StartStamp)"
  Acquire-Lock $d 'gotest' 't2' 0 | Out-Null
  Check (-not $script:lockMade -and (Test-Path $lock)) 'held by a live holder, wait 0'
  HolderStop $h.Id; ClearLock $d
  # 3. Held, then freed within the wait: taken.
  $d = CaseDir "$Kind-3"
  $h = HolderStart
  $lock = MakeLock $d "lane=gotest label=x pid=$($h.Id) start=$(StartStamp)"
  $freeScript = Join-Path $d 'free.ps1'
  @("Start-Sleep 2", "Remove-Item -Recurse -Force -LiteralPath '$lock' -ErrorAction SilentlyContinue") | Set-Content $freeScript
  Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $freeScript -PassThru -WindowStyle Hidden | Out-Null
  Acquire-Lock $d 'gotest' 't3' 10 | Out-Null
  Check ($script:lockMade -and (Test-Path $lock)) 'held then freed within the wait is taken'
  Release-Lock $lock $script:lockMade $script:lockToken | Out-Null
  HolderStop $h.Id; ClearLock $d
  # 4. A dead holder's lock is removed and taken.
  $d = CaseDir "$Kind-4"
  $h = HolderStart; $deadId = $h.Id; HolderStop $deadId
  $lock = MakeLock $d "lane=gotest label=x pid=$deadId start=$(OldStamp 60)"
  Acquire-Lock $d 'gotest' 't4' 0 | Out-Null
  Check ($script:lockMade -and (Test-Path $lock)) 'a dead holder lock is removed and taken'
  Release-Lock $lock $script:lockMade $script:lockToken | Out-Null; ClearLock $d
  # 5. A reused PID (a live process started after the lock) is stale.
  $d = CaseDir "$Kind-5"
  $h = HolderStart
  $lock = MakeLock $d "lane=gotest label=x pid=$($h.Id) start=$(OldStamp 600)"
  Acquire-Lock $d 'gotest' 't5' 0 | Out-Null
  Check ($script:lockMade -and (Test-Path $lock)) 'a reused PID is stale'
  Release-Lock $lock $script:lockMade $script:lockToken | Out-Null; HolderStop $h.Id; ClearLock $d
  # 6. An owner line with no PID is never stale.
  $d = CaseDir "$Kind-6"
  $lock = MakeLock $d 'lane=gotest label=x'
  Acquire-Lock $d 'gotest' 't6' 0 | Out-Null
  Check (-not $script:lockMade -and (Test-Path $lock)) 'an owner line with no PID is never stale'
  ClearLock $d
  # 7. A lock this run did not make is never removed at the end.
  $d = CaseDir "$Kind-7"
  $lock = Join-Path $d 'job.lock'
  Acquire-Lock $d 'gotest' 't7' 0 | Out-Null
  $made = $script:lockMade; $tok = $script:lockToken
  Remove-Item -Recurse -Force -LiteralPath $lock
  $lock = MakeLock $d "lane=other label=x pid=1 start=$(OldStamp 600) token=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  Release-Lock $lock $made $tok | Out-Null
  Check (Test-Path $lock) 'a lock not made is never removed'
  ClearLock $d
  # 8. A lock taken with a different token is never removed at the end.
  $d = CaseDir "$Kind-8"
  $lock = Join-Path $d 'job.lock'
  Acquire-Lock $d 'gotest' 't8' 0 | Out-Null
  $made = $script:lockMade; $tok = $script:lockToken
  $owner = Get-Content -Raw (Join-Path $lock 'owner.txt')
  $owner = $owner -replace 'token=[0-9a-f]{32}', 'token=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
  $owner | Set-Content (Join-Path $lock 'owner.txt')
  Release-Lock $lock $made $tok | Out-Null
  Check (Test-Path $lock) 'a changed token is never removed at the end'
  ClearLock $d
  # 9. A surviving child keeps the lock; a dead one lets it go.
  $d = CaseDir "$Kind-9"
  $pidFile = Join-Path $d 'ping.pid'
  $childScript = Join-Path $d 'child.ps1'
  @(
    '$p = Start-Process -FilePath "$env:SystemRoot\System32\PING.EXE" -ArgumentList "-n","30","127.0.0.1" -PassThru -WindowStyle Hidden'
    '$p.Id | Set-Content -LiteralPath "' + $pidFile + '"'
  ) | Set-Content $childScript
  $holder = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childScript -PassThru -WindowStyle Hidden
  Wait-Process -Id $holder.Id -Timeout 10
  $pingId = [int](Get-Content -Raw $pidFile).Trim()
  $lock = MakeLock $d "lane=gotest label=x pid=$($holder.Id) start=$(OldStamp 5)"
  Acquire-Lock $d 'gotest' 't9' 0 | Out-Null
  Check (-not $script:lockMade -and (Test-Path $lock)) 'a surviving child keeps the lock'
  HolderStop $pingId
  Acquire-Lock $d 'gotest' 't9b' 0 | Out-Null
  Check ($script:lockMade -and (Test-Path $lock)) 'a dead child lets the lock go'
  Release-Lock $lock $script:lockMade $script:lockToken | Out-Null; ClearLock $d
  # 10. A surviving grandchild whose parent is gone too keeps the lock: its program is under the lock's root.
  $d = CaseDir "$Kind-10"
  $pidFile = Join-Path $d 'ping.pid'
  $exe = Join-Path $d 'PING.EXE'
  Copy-Item "$env:SystemRoot\System32\PING.EXE" $exe
  $mui = "$((Get-UICulture).Name)\ping.exe.mui"
  if (Test-Path "$env:SystemRoot\System32\$mui") {
    New-Item -ItemType Directory -Path (Split-Path -Parent (Join-Path $d $mui)) | Out-Null
    Copy-Item "$env:SystemRoot\System32\$mui" (Join-Path $d $mui)
  }
  $inner = Join-Path $d 'inner.ps1'
  @(
    '$p = Start-Process -FilePath "' + $exe + '" -ArgumentList "-n","30","127.0.0.1" -PassThru -WindowStyle Hidden'
    '$p.Id | Set-Content -LiteralPath "' + $pidFile + '"'
  ) | Set-Content $inner
  $outer = Join-Path $d 'outer.ps1'
  @(
    'Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList "-NoProfile","-ExecutionPolicy","Bypass","-File","' + $inner + '" -WindowStyle Hidden | Out-Null'
  ) | Set-Content $outer
  $holder = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $outer -PassThru -WindowStyle Hidden
  Wait-Process -Id $holder.Id -Timeout 10
  for ($i = 0; $i -lt 100 -and -not (Get-Content $pidFile -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 100 }
  Start-Sleep -Milliseconds 500
  $pingId = [int](Get-Content -Raw $pidFile).Trim()
  $lock = MakeLock $d "lane=gotest label=x pid=$($holder.Id) start=$(OldStamp 5)"
  Acquire-Lock $d 'gotest' 't10' 0 | Out-Null
  Check (-not $script:lockMade -and (Test-Path $lock)) 'a surviving grandchild keeps the lock'
  HolderStop $pingId
  Acquire-Lock $d 'gotest' 't10b' 0 | Out-Null
  Check ($script:lockMade -and (Test-Path $lock)) 'a dead grandchild lets the lock go'
  Release-Lock $lock $script:lockMade $script:lockToken | Out-Null; ClearLock $d
  # 11. A reused PID with a descendant older than the program that reused it (the dead holder's) is held.
  $d = CaseDir "$Kind-11"
  $pidFile = Join-Path $d 'ping.pid'
  $childScript = Join-Path $d 'child.ps1'
  @(
    '$p = Start-Process -FilePath "$env:SystemRoot\System32\PING.EXE" -ArgumentList "-n","30","127.0.0.1" -PassThru -WindowStyle Hidden'
    '$p.Id | Set-Content -LiteralPath "' + $pidFile + '"'
    'Start-Sleep 30'
  ) | Set-Content $childScript
  $holder = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childScript -PassThru -WindowStyle Hidden
  Start-Sleep -Milliseconds 500
  $pingId = [int](Get-Content -Raw $pidFile).Trim()
  $lock = MakeLock $d "lane=gotest label=x pid=$($holder.Id) start=$(OldStamp 600)"
  # The PID's program seems to start only now, after the descendant.
  function Get-Process { [CmdletBinding()] param([int]$Id) [pscustomobject]@{ Id = $Id; StartTime = (Get-Date) } }
  Acquire-Lock $d 'gotest' 't11' 0 | Out-Null
  Remove-Item function:Get-Process
  Check (-not $script:lockMade -and (Test-Path $lock)) 'a reused PID with an older live descendant is held'
  HolderStop $holder.Id; HolderStop $pingId; ClearLock $d
  # 12. An unreadable owner.txt is held.
  $d = CaseDir "$Kind-12"
  $lock = MakeLock $d "lane=gotest label=x pid=99999 start=$(OldStamp 600)"
  $stream = [IO.File]::Open((Join-Path $lock 'owner.txt'), 'Open', 'ReadWrite', 'None')
  Acquire-Lock $d 'gotest' 't12' 0 | Out-Null
  Check (-not $script:lockMade -and (Test-Path $lock)) 'an unreadable owner.txt is held'
  $stream.Close(); ClearLock $d
  # 13. A missing owner.txt is held when fresh, stale when old.
  $d = CaseDir "$Kind-13"
  $lock = Join-Path $d 'job.lock'
  New-Item -ItemType Directory -Path $lock | Out-Null
  Acquire-Lock $d 'gotest' 't13' 0 | Out-Null
  Check (-not $script:lockMade -and (Test-Path $lock)) 'a missing owner.txt is held when fresh'
  [IO.Directory]::SetCreationTimeUtc($lock, (Get-Date).ToUniversalTime().AddSeconds(-121))
  Acquire-Lock $d 'gotest' 't13b' 0 | Out-Null
  Check ($script:lockMade -and (Test-Path $lock)) 'a missing owner.txt is stale when old'
  Release-Lock $lock $script:lockMade $script:lockToken | Out-Null; ClearLock $d
  # 14. An empty owner.txt is held when fresh, stale when old.
  $d = CaseDir "$Kind-14"
  $lock = Join-Path $d 'job.lock'
  New-Item -ItemType Directory -Path $lock | Out-Null
  '' | Set-Content (Join-Path $lock 'owner.txt')
  Acquire-Lock $d 'gotest' 't14' 0 | Out-Null
  Check (-not $script:lockMade -and (Test-Path $lock)) 'an empty owner.txt is held when fresh'
  [IO.Directory]::SetCreationTimeUtc($lock, (Get-Date).ToUniversalTime().AddSeconds(-121))
  Acquire-Lock $d 'gotest' 't14b' 0 | Out-Null
  Check ($script:lockMade -and (Test-Path $lock)) 'an empty owner.txt is stale when old'
  Release-Lock $lock $script:lockMade $script:lockToken | Out-Null; ClearLock $d
  # 15. A token changed between judging and removing keeps the lock.
  $d = CaseDir "$Kind-15"
  $h = HolderStart; $deadId = $h.Id; HolderStop $deadId
  $owner = "lane=gotest label=x pid=$deadId start=$(OldStamp 60) token=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  $lock = MakeLock $d $owner
  $made = (Get-Item -LiteralPath $lock).CreationTimeUtc
  $other = $owner -replace 'token=.*', 'token=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
  Check ((Remove-StaleLock $lock $other $made) -eq $false -and (Test-Path $lock)) 'a changed token is never removed'
  Check ((Remove-StaleLock $lock $owner $made) -eq $true -and (-not (Test-Path $lock))) 'the judged token is removed'
  # 16. A wait that runs out: held, with the held line printed.
  $d = CaseDir "$Kind-16"
  $h = HolderStart
  $lock = MakeLock $d "lane=gotest label=x pid=$($h.Id) start=$(StartStamp)"
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $out = @(Acquire-Lock $d 'gotest' 't16' 2)
  $sw.Stop()
  Check (-not $script:lockMade -and $sw.Elapsed.TotalSeconds -ge 2 -and
    ($out -join "`n") -match 'held by') 'a wait that runs out is held'
  HolderStop $h.Id; ClearLock $d
  # 17. While another remover holds the guard file the lock stays; a remover that is gone leaves nothing to clear.
  $d = CaseDir "$Kind-17"
  $h = HolderStart; $deadId = $h.Id; HolderStop $deadId
  $owner = "lane=gotest label=x pid=$deadId start=$(OldStamp 60)"
  $lock = MakeLock $d $owner
  $made = (Get-Item -LiteralPath $lock).CreationTimeUtc
  $guard = [IO.File]::Open(($lock + '.guard'), 'OpenOrCreate', 'ReadWrite', 'None')
  Check ((Remove-StaleLock $lock $owner $made) -eq $false -and (Test-Path $lock)) 'a remover at work keeps others out'
  $guard.Close()
  Check ((Remove-StaleLock $lock $owner $made) -eq $true -and (-not (Test-Path $lock)) -and
    (-not (Test-Path ($lock + '.guard')))) 'a left-over guard file does not block, and is cleared'
  # 17a. A lock name that stays refused though the folder is writable is held (4), not a runner failure (97).
  $d = CaseDir "$Kind-17a"
  Check (Test-RootWritable $d) 'a writable root is seen as writable'
  Check (@(Get-ChildItem -LiteralPath $d).Count -eq 0) 'the probe leaves nothing behind'
  Check (-not (Test-RootWritable (Join-Path $d 'missing'))) 'a missing root is not writable'
  function New-Item { [CmdletBinding()] param([string]$ItemType, [string]$Path)
    if ($Path -like '*job.lock') { throw 'Access to the path is denied.' }
    Microsoft.PowerShell.Management\New-Item -ItemType $ItemType -Path $Path }
  $out = @(Acquire-Lock $d 'gotest' 't17a' 0)
  Remove-Item -LiteralPath function:New-Item
  Check (-not $script:lockMade -and -not $script:lockError -and ($out -join "`n") -match 'held by') 'a busy lock name is held, not a failure'
  # 18. Two processes racing for one lock: exactly one wins.
  $d = CaseDir "$Kind-18"
  $race = Join-Path $d 'race.ps1'
  @(
    '$kind = "' + $Kind + '"'
    'if ($kind -eq "grade") { . "' + $GradeGo + '" -Mode "go" -Label "race" -Nonce "0123456789abcdef" } else { . "' + $RunGo + '" -Label "race" -ArgsB64 "e30=" }'
    '"ready" | Set-Content -LiteralPath "' + $d + '\ready-$PID.txt"'
    'while (-not (Test-Path -LiteralPath "' + $d + '\go.txt")) { Start-Sleep -Milliseconds 5 }'
    'Acquire-Lock "' + $d + '" "gotest" "race" 0 | Out-Null'
    'if ($script:lockMade) { "won" | Set-Content -LiteralPath "' + $d + '\winner-$PID.txt"; Start-Sleep 5 }'
  ) | Set-Content $race
  $p1 = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $race -PassThru -WindowStyle Hidden
  $p2 = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $race -PassThru -WindowStyle Hidden
  for ($i = 0; $i -lt 200 -and @(Get-ChildItem -LiteralPath $d -Filter 'ready-*.txt').Count -lt 2; $i++) { Start-Sleep -Milliseconds 100 }
  'go' | Set-Content (Join-Path $d 'go.txt')
  foreach ($p in $p1, $p2) { Wait-Process -Id $p.Id -Timeout 30 -ErrorAction SilentlyContinue }  # it may be gone already
  Check (@(Get-ChildItem -LiteralPath $d -Filter 'winner-*.txt').Count -eq 1) 'two racers: exactly one wins'
  ClearLock $d
}
. Load-Runner 'run'
Run-LockCases 'run'
. Load-Runner 'grade'
Run-LockCases 'grade'
# 19. A go that exits 4 is reported as 1, not held.
function Run-Child([string]$Label, [string]$ArgsB64, [string]$Root) {
  $out = Join-Path $tmp ("child-$Label.out")
  $old = $env:USERPROFILE
  $env:USERPROFILE = $Root
  try {
    $proc = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $RunGo, '-Label', $Label, '-ArgsB64', $ArgsB64 -RedirectStandardOutput $out -PassThru -WindowStyle Hidden
    $null = $proc.Handle  # without it ExitCode is empty once the process is gone
    Wait-Process -Id $proc.Id -Timeout 60
    return $proc.ExitCode, (Get-Content -Raw $out)
  } finally { $env:USERPROFILE = $old }
}
function Make-FakeRoot([string]$Label) {
  $root = Join-Path $tmp ("fake-" + $Label)
  $incoming = Join-Path $root 'agent-foreman-build\incoming'
  $srcDir = Join-Path $root 'agent-foreman-build\go\bin'
  New-Item -ItemType Directory -Path $incoming, $srcDir -Force | Out-Null
  @('@echo off', 'exit /b 4') | Set-Content (Join-Path $srcDir 'go.cmd')
  $tar = Join-Path $incoming ("src-$Label.tar")
  $work = Join-Path $root 'work'
  New-Item -ItemType Directory -Path $work | Out-Null
  'package x' | Set-Content (Join-Path $work 'x.go')
  & "$env:SystemRoot\System32\tar.exe" -cf $tar -C $work x.go
  return $root
}
$fakeRoot = Make-FakeRoot 'child4'
$argsB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('["version"]'))
$code, $text = Run-Child 'child4' $argsB64 $fakeRoot
Check ($code -eq 1 -and $text -match 'go exit 4 \(reported as 1\)' -and
  (-not (Test-Path (Join-Path $fakeRoot 'agent-foreman-build\job.lock')))) 'go exit 4 is reported as 1'
# 20. An exception after acquire frees the lock and exits 97.
$fakeRoot = Make-FakeRoot 'childx'
$code, $text = Run-Child 'childx' '!!!' $fakeRoot
Check ($code -eq 97 -and (-not (Test-Path (Join-Path $fakeRoot 'agent-foreman-build\job.lock')))) 'an exception after acquire frees the lock'
# 21. A missing $root is a runner failure (97), not held.
$code, $text = Run-Child 'childr' $argsB64 (Join-Path $tmp 'no-such-root')
Check ($code -eq 97) 'a missing $root is a runner failure'
# 22. A held lock ends the runner with exit 4 and names the holder.
$fakeRoot = Make-FakeRoot 'childh'
$h = HolderStart
$lock = MakeLock (Join-Path $fakeRoot 'agent-foreman-build') "lane=grade label=y pid=$($h.Id) start=$(StartStamp)"
$code, $text = Run-Child 'childh' $argsB64 $fakeRoot
Check ($code -eq 4 -and $text -match 'held by lane=grade' -and $text -notmatch '(?m)^(True|False)\s*$' -and
  (Test-Path $lock)) 'a held lock exits 4'
HolderStop $h.Id
Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
Write-Output "test-remote-lock: $pass passed, $fail failed"
if ($fail) { exit 1 } else { exit 0 }
