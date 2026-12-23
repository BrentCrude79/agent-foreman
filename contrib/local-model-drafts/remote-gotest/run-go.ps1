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
# The shared job.lock under $root: one per remote test machine, so runs from any queue take turns. The run that
# creates the folder and then creates owner.txt inside it (create-new, so only one run can) holds the lock.
# owner.txt is "lane=<lane> label=<label> pid=<PID> start=<round-trip UTC> token=<GUID>".
# A lock is stale when its holder is gone (or its PID was reused by a process started after the lock) and nothing
# the holder started still runs: no direct child, and no program under $root (go, compilers, test binaries) that
# started after the lock. When in doubt the lock counts as held: an owner line without a PID or a readable start,
# an owner.txt that cannot be read, a process list that cannot be read. A lock with no owner line is stale after
# 120 s. A remover holds job.lock.guard open exclusively while it judges and deletes; Windows closes and deletes
# that file when the remover ends or dies, so it never needs clearing.
# All times are compared in UTC. Acquire-Lock returns nothing: it sets $script:lockMade and $script:lockToken when
# the lock is taken, $script:lockError on a runner failure, and none of them when the lock is held by another run.
# Dot-sourcing (tests) defines the lock functions only; the first statement after param records that, and the
# guard after the functions returns before any side effect (error preference, priority, label checks).
$dotSourced = ($MyInvocation.InvocationName -eq '.')
function Read-Owner {
  # The owner.txt text ('' when empty), $false when it is missing, $null when it cannot be read (held, never stale).
  param([string]$Path)
  $fs = $null
  try {
    # Shared for delete too, so a reader never makes the holder's release fail.
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    return (New-Object IO.StreamReader($fs)).ReadToEnd().Trim()
  } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $false }
  catch { return $null }
  finally { if ($fs) { $fs.Dispose() } }
}
function New-Owner {
  # Creates owner.txt. $true: it is ours. $false: another run made it, or the folder is gone. $null: a write error.
  param([string]$Path, [string]$Line)
  $fs = $null
  try {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
  } catch {
    if ((Test-Path -LiteralPath $Path) -or -not (Test-Path -LiteralPath (Split-Path -Parent $Path))) { return $false }
    return $null
  }
  try {
    $bytes = [Text.Encoding]::ASCII.GetBytes($Line)
    $fs.Write($bytes, 0, $bytes.Length)
    return $true
  } catch { return $null }
  finally { try { $fs.Dispose() } catch {} }
}
function Get-LockMade {
  # The folder's creation time in UTC, or $null when it is gone.
  param([string]$LockPath)
  try { return (Get-Item -LiteralPath $LockPath -ErrorAction Stop).CreationTimeUtc } catch { return $null }
}
function Parse-Start {
  # The start= field in UTC, parsed with the invariant culture; $null when absent or unparseable (held, never stale).
  param([string]$Owner)
  if ($Owner -match 'start=(\S+)') {
    try { return [datetime]::ParseExact($Matches[1], 'o', [Globalization.CultureInfo]::InvariantCulture,
      [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() } catch { return $null }
  }
  return $null
}
function Test-LockStale {
  param($Owner, $Made, [string]$Root)
  if ($null -eq $Owner) { return $false }  # unreadable: held
  if (-not $Owner) {
    # missing or empty: the holder may be about to write it
    if ($Made) { return ([datetime]::UtcNow - $Made).TotalSeconds -gt 120 }
    return $false
  }
  $hp = 0
  if ($Owner -match 'pid=(\d+)') { if (-not [int]::TryParse($Matches[1], [ref]$hp)) { return $false } }
  if ($hp -le 0) { return $false }
  $since = Parse-Start $Owner
  if ($null -eq $since) { return $false }
  $reused = $null
  $hproc = Get-Process -Id $hp -ErrorAction SilentlyContinue
  if ($hproc) {
    # A live process with the holder's PID is another program only when it started after the lock.
    try { $reused = $hproc.StartTime.ToUniversalTime() } catch { return $false }
    if ($reused -le $since.AddSeconds(5)) { return $false }
  }
  # Windows forgets the parent of an orphan's parent, so a test binary left behind by a dead go command is found by
  # where its program file is, not by its ancestry.
  $under = $Root.TrimEnd('\') + '\'
  try {
    $procs = @(Get-CimInstance Win32_Process -ErrorAction Stop |
      Select-Object ProcessId, ParentProcessId, CreationDate, ExecutablePath)
  } catch { return $false }
  if (-not $procs.Count) { return $false }
  foreach ($p in $procs) {
    if ($p.ProcessId -eq $PID) { continue }
    # A child as young as the program that reused the PID is that program's own, not the dead holder's.
    $child = ($p.ParentProcessId -eq $hp) -and
      -not ($reused -and $p.CreationDate -and $p.CreationDate.ToUniversalTime() -ge $reused)
    $theirs = $child -or
      ($p.ExecutablePath -and $p.ExecutablePath.StartsWith($under, [StringComparison]::OrdinalIgnoreCase))
    if (-not $theirs) { continue }
    if ($null -eq $p.CreationDate -or $p.CreationDate.ToUniversalTime() -ge $since.AddSeconds(-5)) { return $false }
  }
  return $true
}
function Remove-StaleLock {
  # Removes the lock this run judged stale, if it is still that lock. $true when it is gone.
  param([string]$LockPath, $Owner, $Made)
  $guard = $null
  try {
    $guard = New-Object IO.FileStream(($LockPath + '.guard'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
      [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
  } catch { return $false }  # another remover is on it
  try {
    $file = Join-Path $LockPath 'owner.txt'
    $o2 = Read-Owner $file
    $m2 = Get-LockMade $LockPath
    if ($m2 -and $Made -and $m2 -eq $Made -and "$o2" -ceq "$Owner" -and
      (Test-LockStale $o2 $m2 (Split-Path -Parent $LockPath))) {
      if ($o2) { [IO.Directory]::Delete($LockPath, $true) }
      else {
        # No owner line: a slow holder may write one right now. Its open file, or its new file, fails the delete.
        if ($o2 -is [string]) { [IO.File]::Delete($file) }
        [IO.Directory]::Delete($LockPath, $false)
      }
    }
  } catch {} finally { $guard.Dispose() }
  return (-not (Test-Path -LiteralPath $LockPath))
}
function Test-RootWritable {
  # $true when a folder can be made and removed in $Root, so only the lock's own name is busy.
  param([string]$Root)
  if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $false }  # New-Item would make it
  $probe = Join-Path $Root ('lock-probe-' + [guid]::NewGuid().ToString('N'))
  try { New-Item -ItemType Directory -Path $probe -ErrorAction Stop | Out-Null } catch { return $false }
  try { [IO.Directory]::Delete($probe, $false) } catch {}
  return $true
}
function Acquire-Lock {
  param([string]$Root, [string]$Lane, [string]$Label, [int]$WaitSeconds)
  $lock = Join-Path $Root 'job.lock'
  $file = Join-Path $lock 'owner.txt'
  $script:lockMade = $null
  $script:lockToken = $null
  $script:lockError = $false
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $staleFree = $true  # one stale removal is allowed however short the wait; more only while time is left
  $quick = 5          # quick retries for a folder that is just being deleted
  $nextNote = 0
  while ($true) {
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
      Write-Output "job-lock: runner failure: $Root is missing"; $script:lockError = $true; return
    }
    $why = ''
    try { New-Item -ItemType Directory -Path $lock -ErrorAction Stop | Out-Null }
    catch {
      $why = 'held'
      if ($_.CategoryInfo.Category -ne 'ResourceExists') { $why = $_.Exception.Message }
    }
    if (-not $why) {
      $token = [guid]::NewGuid().ToString('N')
      $ours = New-Owner $file "lane=$Lane label=$Label pid=$PID start=$([datetime]::UtcNow.ToString('o')) token=$token"
      if ($ours) {
        for ($i = 0; $i -lt 5; $i++) {
          $script:lockMade = Get-LockMade $lock
          if ($script:lockMade) { break }
          Start-Sleep -Milliseconds 200
        }
        $script:lockToken = $token
        if (-not $script:lockMade) {
          # The lock is ours but its time cannot be read, so Release-Lock would refuse it: clear it here by its token.
          Write-Output 'job-lock: runner failure: the new lock folder cannot be read'
          if ("$(Read-Owner $file)" -match ('token=' + $token)) { try { [IO.Directory]::Delete($lock, $true) } catch {} }
          $script:lockError = $true
        }
        return
      }
      if ($null -eq $ours) {
        Write-Output 'job-lock: runner failure: owner.txt could not be written'
        try { [IO.Directory]::Delete($lock, $true) } catch {}
        $script:lockError = $true; return
      }
    } elseif ($why -ne 'held') {
      # Not "already exists": access denied while the old folder is being deleted, or a real failure.
      if ($quick -gt 0) { $quick--; Start-Sleep -Milliseconds 200; continue }
      # Still so after the quick retries: a failure only when no other folder can be made here either.
      if (-not (Test-RootWritable $Root)) { Write-Output "job-lock: runner failure: $why"; $script:lockError = $true; return }
    }
    $o = Read-Owner $file
    $made = Get-LockMade $lock
    if (-not $made -and $quick -gt 0) { $quick--; Start-Sleep -Milliseconds 200; continue }  # just released
    $left = $WaitSeconds - $sw.Elapsed.TotalSeconds
    $who = if ($o) { $o } elseif ($null -eq $o) { 'a run whose owner.txt cannot be read' } else { 'a run with no owner line' }
    if ($made -and ($staleFree -or $left -gt 0) -and (Test-LockStale $o $made $Root)) {
      $staleFree = $false
      if (Remove-StaleLock $lock $o $made) { Write-Output "job-lock: stale lock ($who) removed"; continue }
    }
    if ($left -le 0) { Write-Output "job-lock: held by $who; retry later"; return }
    if ($sw.Elapsed.TotalSeconds -ge $nextNote) {
      Write-Output "job-lock: waiting for $who"; $nextNote = $sw.Elapsed.TotalSeconds + 600
    }
    Start-Sleep -Milliseconds ([int][Math]::Max(100, [Math]::Min(5000, $left * 1000)))
    $quick = 5  # a new wait round: the next release gets its own quick retries
  }
}
function Release-Lock {
  # Removes the lock only when it is the one this run made. Prints only when that fails.
  param([string]$LockPath, $Made, [string]$Token)
  for ($i = 0; $i -lt 5; $i++) {
    $m = Get-LockMade $LockPath
    $o = Read-Owner (Join-Path $LockPath 'owner.txt')
    # Gone, or another run's by now, after a failed pass: ours was cleared as an empty folder.
    if ($i -gt 0 -and $m -ne $Made) { return }
    if (-not $m -or -not $Made -or $m -ne $Made -or -not $Token) { break }
    # $null: unreadable for a moment, try again. $false after a failed pass: only the emptied folder is left.
    if ($o -is [string] -and $o -notmatch ('token=' + [regex]::Escape($Token))) { break }
    if ($o -is [string] -or ($o -eq $false -and $i -gt 0)) {
      try { [IO.Directory]::Delete($LockPath, ($o -is [string])); return } catch {}
    }
    Start-Sleep -Milliseconds 200
  }
  Write-Output "job-lock: release failed: $LockPath"
}
function Get-LockWait {
  param([string]$Raw)
  if ($Raw -match '^[0-9]+$') {
    $v = 0; $ok = [int]::TryParse($Raw, [ref]$v)
    if ($ok -and $v -ge 0 -and $v -le 14400) { return $v }
  }
  Write-Host "job-lock: bad wait '$Raw'; using 0"
  return 0
}
if ($dotSourced) { return }
$ErrorActionPreference = 'Stop'
# Children (the go tool, compilers, test binaries) inherit BelowNormal.
try { (Get-Process -Id $PID).PriorityClass = 'BelowNormal' } catch {}

if ($Label -notmatch '^[A-Za-z0-9._-]{1,80}$') { Write-Output "bad label"; exit 2 }
# a relative folder inside the snapshot (remote-gotest.sh checks it too, before sending)
if ($Dir -notmatch '^[A-Za-z0-9._\\/-]+$' -or $Dir -match '(^|[\\/])\.\.([\\/]|$)' -or $Dir -match '^[\\/]') { Write-Output "bad Dir"; exit 2 }
$root = Join-Path $env:USERPROFILE 'agent-foreman-build'
$lock = Join-Path $root 'job.lock'
$lockWait = Get-LockWait $LockWait
Acquire-Lock $root 'gotest' $Label $lockWait
if ($script:lockError) { exit 97 }
if (-not $script:lockMade) { exit 4 }
$code = 97
try {
  $tar = Join-Path $root "incoming\src-$Label.tar"
  if (-not (Test-Path $tar)) { Write-Output "missing $tar"; exit 2 }
  $run = Join-Path $root "runs\$Label"
  $src = Join-Path $run 'src'
  if (Test-Path $run) { Remove-Item -Recurse -Force $run }
  New-Item -ItemType Directory -Force $src | Out-Null
  & "$env:SystemRoot\System32\tar.exe" -xf $tar -C $src
  $x = $LASTEXITCODE
  # removed either way, so a later run whose copy failed never finds this snapshot
  Remove-Item -Force -LiteralPath $tar
  if ($x -ne 0) { Write-Output "extract failed"; exit 2 }

  $goArgs = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ArgsB64)) | ConvertFrom-Json
  foreach ($a in $goArgs) { if ($a -isnot [string]) { Write-Output "bad args"; exit 2 } }

  # A test switch the caller asked for (NAME=VALUE; the name is checked). It is set before the go settings below, so
  # those always win, and it may not name a go, cgo, compiler, PATH or proxy variable at all.
  if ($TestEnv) {
    if ($TestEnv -cnotmatch '^[A-Z][A-Z0-9_]{1,63}=[A-Za-z0-9._-]{0,64}$') { Write-Output "bad TestEnv"; exit 2 }
    $kv = $TestEnv.Split('=', 2)
    if ($kv[0] -match '^(GO|CGO_)' -or $kv[0] -in @('PATH', 'CC', 'CXX', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY')) {
      Write-Output "bad TestEnv: $($kv[0]) may not be set"; exit 2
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
  if ($null -eq $code) { $code = 97 }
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
} catch {
  Write-Output "runner failure: $($_.Exception.Message)"
  $code = 97
} finally {
  Release-Lock $lock $script:lockMade $script:lockToken
}
if ($code -eq 4) { Write-Output "remote-gotest: go exit 4 (reported as 1)"; $code = 1 }
exit $code
