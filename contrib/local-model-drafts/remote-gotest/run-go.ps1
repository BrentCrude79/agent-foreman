<#
  Remote-host side of the remote Go runner.
  Extracts a source snapshot sent from the local machine into runs\<Label>\src and runs one
  go command there at BelowNormal priority, with no network: modules come only
  from the copied download cache, and the toolchain is pinned to the local copy.
  Output goes to stdout (streamed back over SSH) and runs\<Label>\go.log.
#>
param(
  [Parameter(Mandatory)][string]$Label,
  [Parameter(Mandatory)][string]$ArgsB64,
  [string]$Dir = '.',
  # -Cgo turns cgo on with llvm-mingw's clang, for -race.
  [switch]$Cgo,
  # Optional NAME=VALUE environment setting for the test run (for example a switch the tests read).
  [string]$TestEnv = '',
  # Seconds to wait for the shared job.lock (whole number 0-14400, default 0); anything else falls back to 0.
  [string]$LockWait = '0'
)
$ErrorActionPreference = 'Stop'
# Children (the go tool, compilers, test binaries) inherit BelowNormal.
(Get-Process -Id $PID).PriorityClass = 'BelowNormal'
# The shared job.lock under $root: one per remote test machine, so runs from any queue take turns. Folder
# creation is the atomic take; owner.txt is "lane=<lane> label=<label> pid=<PID> start=<date>". A lock is stale
# when its holder PID is gone and no child it started after the lock is still running, or when the PID was
# reused by a process started after the lock; an owner line without a PID is never stale. Removers use the
# .break folder so only one of them removes a stale lock at a time. Acquire-Lock sets $script:lockMade and
# returns $true, or returns $false (held) after waiting up to the given seconds, checked every 5 s.
function Test-LockStale {
  param([string]$Owner, $Made)
  $hp = 0
  if ($Owner -match 'pid=(\d+)') { $hp = [int]$Matches[1] }
  if ($hp -le 0) {
    if ($Owner) { return $false }
    if ($Made) { return ((Get-Date) - $Made).TotalSeconds -gt 120 }
    return $false
  }
  $since = $Made
  if ($Owner -match 'start=(\S+)') { try { $since = [datetime]::Parse($Matches[1]) } catch {} }
  $hproc = Get-Process -Id $hp -ErrorAction SilentlyContinue
  if ($hproc) {
    try { if ($since -and $hproc.StartTime -gt $since.AddSeconds(5)) { return $true } } catch {}
    return $false
  }
  try { $kids = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$hp" -ErrorAction Stop | Select-Object ProcessId, CreationDate) } catch { return $false }
  foreach ($k in $kids) { if (-not $since -or $k.CreationDate -ge $since.AddSeconds(-5)) { return $false } }
  return $true
}
function Remove-StaleLock {
  param([string]$LockPath, [string]$Owner, $Made)
  $brk = $LockPath + '.break'
  try { New-Item -ItemType Directory -Path $brk -ErrorAction Stop | Out-Null } catch {
    try { if (((Get-Date) - (Get-Item -LiteralPath $brk).CreationTime).TotalSeconds -gt 60) {
      Remove-Item -Recurse -Force -LiteralPath $brk -ErrorAction SilentlyContinue } } catch {}
    return $false
  }
  try {
    $o2 = "$(Get-Content -Raw (Join-Path $LockPath 'owner.txt') -ErrorAction SilentlyContinue)".Trim()
    $m2 = $null; try { $m2 = (Get-Item -LiteralPath $LockPath).CreationTime } catch {}
    if ($m2 -and $m2 -eq $Made -and $o2 -eq $Owner -and (Test-LockStale $o2 $m2)) {
      Remove-Item -Recurse -Force -LiteralPath $LockPath -ErrorAction SilentlyContinue
    }
  } finally { Remove-Item -Recurse -Force -LiteralPath $brk -ErrorAction SilentlyContinue }
  return (-not (Test-Path -LiteralPath $LockPath))
}
function Acquire-Lock {
  param([string]$Root, [string]$Lane, [string]$Label, [int]$WaitSeconds)
  $lock = Join-Path $Root 'job.lock'
  $script:lockMade = $null
  $waited = 0; $quick = 0
  while ($true) {
    try { New-Item -ItemType Directory -Path $lock -ErrorAction Stop | Out-Null; break } catch {}
    $o = "$(Get-Content -Raw (Join-Path $lock 'owner.txt') -ErrorAction SilentlyContinue)".Trim()
    $made = $null; try { $made = (Get-Item -LiteralPath $lock).CreationTime } catch {}
    if (-not $made -and $quick -lt 5) { $quick++; continue }
    if ($made -and (Test-LockStale $o $made) -and (Remove-StaleLock $lock $o $made)) {
      Write-Output "job-lock: stale lock ($o) removed"; continue
    }
    if ($waited -ge $WaitSeconds) { Write-Output "job-lock: held by $o; retry later"; return $false }
    if ($waited % 600 -eq 0) { Write-Output "job-lock: waiting for $o" }
    $step = [Math]::Min(5, $WaitSeconds - $waited); if ($step -le 0) { $step = 5 }
    Start-Sleep -Seconds $step; $waited += $step
  }
  $script:lockMade = (Get-Item -LiteralPath $lock).CreationTime
  "lane=$Lane label=$Label pid=$PID start=$(Get-Date -Format s)" | Set-Content (Join-Path $lock 'owner.txt')
  return $true
}
function Release-Lock {
  param([string]$LockPath, $Made)
  $m = $null; try { $m = (Get-Item -LiteralPath $LockPath).CreationTime } catch {}
  if ($m -and $Made -and $m -eq $Made) {
    Remove-Item -Recurse -Force -LiteralPath $LockPath -ErrorAction SilentlyContinue; return $true
  }
  return $false
}
function Get-LockWait {
  param([string]$Raw)
  if ($Raw -match '^[0-9]+$' -and $Raw.Length -le 5) {
    $v = [int]$Raw
    if ($v -ge 0 -and $v -le 14400) { return $v }
  }
  Write-Output "job-lock: bad wait '$Raw'; using 0"
  return 0
}
# Dot-sourced (tests): define the lock functions only.
if ($MyInvocation.InvocationName -eq '.') { return }

if ($Label -notmatch '^[A-Za-z0-9._-]{1,80}$') { Write-Output "bad label"; exit 2 }
# a relative folder inside the snapshot (remote-gotest.sh checks it too, before sending)
if ($Dir -notmatch '^[A-Za-z0-9._\\/-]+$' -or $Dir -match '(^|[\\/])\.\.([\\/]|$)' -or $Dir -match '^[\\/]') { Write-Output "bad Dir"; exit 2 }
$root = Join-Path $env:USERPROFILE 'agent-foreman-build'
$lock = Join-Path $root 'job.lock'
$lockWait = (Get-LockWait $LockWait | Select-Object -Last 1)
Acquire-Lock $root 'gotest' $Label $lockWait | Out-Null
if (-not $script:lockMade) { exit 4 }
$tar = Join-Path $root "incoming\src-$Label.tar"
if (-not (Test-Path $tar)) { Release-Lock $lock $script:lockMade | Out-Null; Write-Output "missing $tar"; exit 2 }
$run = Join-Path $root "runs\$Label"
$src = Join-Path $run 'src'
if (Test-Path $run) { Remove-Item -Recurse -Force $run }
New-Item -ItemType Directory -Force $src | Out-Null
& "$env:SystemRoot\System32\tar.exe" -xf $tar -C $src
$x = $LASTEXITCODE
# removed either way, so a later run whose copy failed never finds this snapshot
Remove-Item -Force -LiteralPath $tar
if ($x -ne 0) { Release-Lock $lock $script:lockMade | Out-Null; Write-Output "extract failed"; exit 2 }

$goArgs = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ArgsB64)) | ConvertFrom-Json
foreach ($a in $goArgs) { if ($a -isnot [string]) { Release-Lock $lock $script:lockMade | Out-Null; Write-Output "bad args"; exit 2 } }

# A test switch the caller asked for (NAME=VALUE; the name is checked). It is set before the go settings below, so
# those always win, and it may not name a go, cgo, compiler, PATH or proxy variable at all.
if ($TestEnv) {
  if ($TestEnv -cnotmatch '^[A-Z][A-Z0-9_]{1,63}=[A-Za-z0-9._-]{0,64}$') { Release-Lock $lock $script:lockMade | Out-Null; Write-Output "bad TestEnv"; exit 2 }
  $kv = $TestEnv.Split('=', 2)
  if ($kv[0] -match '^(GO|CGO_)' -or $kv[0] -in @('PATH', 'CC', 'CXX', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY')) {
    Release-Lock $lock $script:lockMade | Out-Null; Write-Output "bad TestEnv: $($kv[0]) may not be set"; exit 2
  }
  Set-Item -Path ("Env:" + $kv[0]) -Value $kv[1]
}

$env:PATH = "$root\go\bin;$root\llvm-mingw\bin;" + $env:PATH
$env:GOTOOLCHAIN = 'local'
$env:GOPROXY = 'file:///' + ($root -replace '\\', '/') + '/download'
$env:GOSUMDB = 'off'
$env:GOWORK = 'off'
$env:GOENV = 'off'
$env:GOFLAGS = '-mod=readonly -buildvcs=false'
$env:GOPATH = "$root\gopath"
$env:GOMODCACHE = "$root\gomodcache"
$env:GOCACHE = "$root\gocache"
$env:GOTMPDIR = "$root\tmp"
$env:GOTELEMETRY = 'off'
$env:CGO_ENABLED = '0'
if ($Cgo) {
  $env:CGO_ENABLED = '1'
  $env:CC = 'clang'
}
New-Item -ItemType Directory -Force $env:GOTMPDIR | Out-Null

$work = Join-Path $src $Dir
Set-Location $work
$log = Join-Path $run 'go.log'
$sw = [Diagnostics.Stopwatch]::StartNew()
# PS 5.1 turns native stderr into error records; with 'Stop' the first one
# would end the run, so the go command runs under 'Continue'.
$ErrorActionPreference = 'Continue'
& go @goArgs 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath $log
$code = $LASTEXITCODE
$sw.Stop()
"remote-gotest: exit=$code seconds=$([int]$sw.Elapsed.TotalSeconds)" | Tee-Object -FilePath $log -Append
# The snapshot isn't needed after the run (its commit is on the local machine); go.log stays.
# A run that writes an output file (profile, binary, trace) keeps its snapshot;
# a periodic clean-up of the runs folder should remove it after it has sat idle.
$keep = @($goArgs | Where-Object { $_ -match '^--?(coverprofile|cpuprofile|memprofile|blockprofile|mutexprofile|trace|o|outputdir)(=|$)' }).Count -gt 0
if (-not $keep) {
  Set-Location $run
  try { [IO.Directory]::Delete($src, $true) } catch { "remote-gotest: snapshot left in place: $($_.Exception.Message)" | Tee-Object -FilePath $log -Append }
}
Release-Lock $lock $script:lockMade | Out-Null
exit $code
