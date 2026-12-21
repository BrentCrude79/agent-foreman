# Tests the shared job.lock protocol in run-go.ps1 (Block v2): one lock per remote test machine. Loads the
# lock functions from run-go.ps1 by dot-sourcing it, as test-ps-guards.sh loads its PowerShell functions, points
# the lock at a temporary folder, and fakes holders with a short-lived ping.exe child. No ssh, no go.
#   powershell -NoProfile -ExecutionPolicy Bypass -File test-remote-lock.ps1 [run-go.ps1]
# Windows only (PowerShell 5.1). Each case is one rule of the protocol.
param([string]$Runner = (Join-Path $PSScriptRoot 'run-go.ps1'))
$ErrorActionPreference = 'Continue'
$pass = 0; $fail = 0
function Check([bool]$Ok, [string]$What) {
  if ($Ok) { $script:pass++ } else { $script:fail++; Write-Output "FAIL: $What" }
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('remote-lock-' + $PID + '-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try { . $Runner -Label 'locktest' -ArgsB64 'e30=' } catch {
  Write-Output "FAIL: load run-go.ps1: $($_.Exception.Message)"; exit 1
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
# 1. A free lock is taken and freed.
$lock = Join-Path $tmp 'job.lock'
Acquire-Lock $tmp 'gotest' 't1' 0 | Out-Null
Check ($script:lockMade -and (Test-Path $lock) -and
  ((Get-Content -Raw (Join-Path $lock 'owner.txt')) -match 'lane=gotest')) 'free lock taken'
Release-Lock $lock $script:lockMade | Out-Null
Check (-not (Test-Path $lock)) 'free lock freed'
# 2. Held by a live holder, wait 0: not taken.
$h = HolderStart
$lock = MakeLock $tmp "lane=gotest label=x pid=$($h.Id) start=$(Get-Date -Format s)"
Acquire-Lock $tmp 'gotest' 't2' 0 | Out-Null
Check (-not $script:lockMade -and (Test-Path $lock)) 'held by a live holder, wait 0'
HolderStop $h.Id; ClearLock $tmp
# 3. Held, then freed within the wait: taken.
$h = HolderStart
$lock = MakeLock $tmp "lane=gotest label=x pid=$($h.Id) start=$(Get-Date -Format s)"
$freeScript = Join-Path $tmp 'free.ps1'
@("Start-Sleep 2", "Remove-Item -Recurse -Force -LiteralPath '$lock' -ErrorAction SilentlyContinue") | Set-Content $freeScript
Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $freeScript -PassThru -WindowStyle Hidden | Out-Null
Acquire-Lock $tmp 'gotest' 't3' 10 | Out-Null
Check ($script:lockMade -and (Test-Path $lock)) 'held then freed within the wait is taken'
Release-Lock $lock $script:lockMade | Out-Null
HolderStop $h.Id; ClearLock $tmp
# 4. A dead holder's lock is removed and taken.
$h = HolderStart; $deadId = $h.Id; HolderStop $deadId
$lock = MakeLock $tmp "lane=gotest label=x pid=$deadId start=$((Get-Date).AddMinutes(-1).ToString('s'))"
Acquire-Lock $tmp 'gotest' 't4' 0 | Out-Null
Check ($script:lockMade -and (Test-Path $lock)) 'a dead holder lock is removed and taken'
Release-Lock $lock $script:lockMade | Out-Null; ClearLock $tmp
# 5. A reused PID (a live process started after the lock) is stale.
$h = HolderStart
$lock = MakeLock $tmp "lane=gotest label=x pid=$($h.Id) start=$((Get-Date).AddMinutes(-10).ToString('s'))"
Acquire-Lock $tmp 'gotest' 't5' 0 | Out-Null
Check ($script:lockMade -and (Test-Path $lock)) 'a reused PID is stale'
Release-Lock $lock $script:lockMade | Out-Null; HolderStop $h.Id; ClearLock $tmp
# 6. An owner line with no PID is never stale.
$lock = MakeLock $tmp 'lane=gotest label=x'
Acquire-Lock $tmp 'gotest' 't6' 0 | Out-Null
Check (-not $script:lockMade -and (Test-Path $lock)) 'an owner line with no PID is never stale'
ClearLock $tmp
# 7. A lock this run did not make is never removed at the end.
Acquire-Lock $tmp 'gotest' 't7' 0 | Out-Null
$made = $script:lockMade
Remove-Item -Recurse -Force -LiteralPath $lock
$lock = MakeLock $tmp 'lane=other label=x pid=1 start=2000-01-01T00:00:00'
Start-Sleep -Seconds 1
Release-Lock $lock $made | Out-Null
Check (Test-Path $lock) 'a lock not made is never removed'
ClearLock $tmp
Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
Write-Output "test-remote-lock: $pass passed, $fail failed"
if ($fail) { exit 1 } else { exit 0 }
