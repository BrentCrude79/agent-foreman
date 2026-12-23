# Remote-host side of the drafts grader's remote mode.
# remote_grade.py sends this text on stdin behind a fixed -EncodedCommand launcher, with its comment lines
# removed; it is never run as a .ps1 file, and the execution policy is never bypassed.
# Modes:
#   prep   extract incoming\src-grade-<Label>.tar into runs\grade-<Label>\src (replacing an old one)
#   go     run one go command in that src at BelowNormal with no network (the copied module cache only, dead
#          HTTP proxies) and without any test switch that run-go.ps1 may set. {RUN} in an argument
#          becomes the run folder. -FlipB64 = JSON {path, off, old, new}: the bytes of src\path at byte offset
#          off must be old; they become new for this one run, and the file is put back after.
#   clean  remove runs\grade-<Label> and any incoming tar of that label
# The last stdout line is always "remote-grade-exit=<code> <Nonce>". ssh exit codes from a scriptblock are not
# reliable, and the nonce is new for every call, so test output cannot fake the line. 97 = the runner itself
# refused or failed (the grader then grades locally); any other code is go's.
# The flip record holds a path relative to src and is checked again before every restore; a restore that fails
# ends the call with 97 and keeps the record.
param(
  [Parameter(Mandatory)][ValidateSet('prep', 'go', 'clean')][string]$Mode,
  [Parameter(Mandatory)][string]$Label,
  [Parameter(Mandatory)][string]$Nonce,
  [string]$ArgsB64 = '',
  [string]$FlipB64 = '',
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
$ProgressPreference = 'SilentlyContinue'
# Children (the go tool, compilers, test binaries) inherit BelowNormal.
try { (Get-Process -Id $PID).PriorityClass = 'BelowNormal' } catch {}
if ($Nonce -cnotmatch '^[0-9a-f]{16,64}$') { Write-Output 'remote-grade: bad nonce'; exit 97 }
function Done([int]$c) {
  if ($script:lockMade -and $root) { Release-Lock (Join-Path $root 'job.lock') $script:lockMade $script:lockToken; $script:lockMade = $null }
  Write-Output "remote-grade-exit=$c $Nonce"; exit $c
}
function Fail([string]$why) { Write-Output "remote-grade: $why"; Done 97 }
if ($Label -cnotmatch '^[A-Za-z0-9._-]{1,80}$') { Fail 'bad label' }
$root = Join-Path $env:USERPROFILE 'agent-foreman-build'
$run = Join-Path $root "runs\grade-$Label"
$src = Join-Path $run 'src'
$tar = Join-Path $root "incoming\src-grade-$Label.tar"
$fpPath = Join-Path $run 'flip.path'
$fpOrig = Join-Path $run 'flip.orig'

# A flip path: relative to src, .go, no empty or dot-only segment, an existing file inside src once resolved.
function Resolve-FlipPath([string]$rel) {
  if ($rel -cnotmatch '^[A-Za-z0-9._/-]+\.go$') { return $null }
  foreach ($seg in $rel.Split('/')) { if ($seg -eq '' -or $seg -match '^\.+$') { return $null } }
  $full = [IO.Path]::GetFullPath((Join-Path $src ($rel -replace '/', '\')))
  $base = [IO.Path]::GetFullPath($src).TrimEnd('\') + '\'
  if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { return $null }
  if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
  return $full
}

# Put back the flip this call made, or one a killed session left. A bad record or a failed write ends the call
# with 97; the record is removed only after the file is back.
function Restore-Flip {
  $ErrorActionPreference = 'Stop'
  if (-not (Test-Path -LiteralPath $fpPath)) { return }
  $full = $null
  try { $full = Resolve-FlipPath ([IO.File]::ReadAllText($fpPath)) } catch { $full = $null }
  if (-not $full) { Fail 'restore: bad flip record' }
  try {
    [IO.File]::WriteAllBytes($full, [IO.File]::ReadAllBytes($fpOrig))
    Remove-Item -Force -LiteralPath $fpOrig, $fpPath
  } catch { Fail "restore: $($_.Exception.Message)" }
}

$lockWait = Get-LockWait $LockWait
if ($Mode -eq 'go') {
  # The lock is taken for Mode go only: prep and clean run no go command.
  Acquire-Lock $root 'grade' $Label $lockWait
  if ($script:lockError) { Done 97 }
  if (-not $script:lockMade) { Done 4 }
}
try {
  if ($Mode -eq 'clean') {
    try {
      if (Test-Path -LiteralPath $run) { [IO.Directory]::Delete($run, $true) }
      if (Test-Path -LiteralPath $tar) { Remove-Item -Force -LiteralPath $tar }
    } catch { Fail "clean: $($_.Exception.Message)" }
    Done 0
  }

  if ($Mode -eq 'prep') {
    if (-not (Test-Path -LiteralPath $tar)) { Fail 'missing snapshot' }
    try {
      if (Test-Path -LiteralPath $run) { [IO.Directory]::Delete($run, $true) }
      New-Item -ItemType Directory -Force $src | Out-Null
    } catch { Fail "prep: $($_.Exception.Message)" }
    & "$env:SystemRoot\System32\tar.exe" -xf $tar -C $src
    $x = $LASTEXITCODE
    Remove-Item -Force -LiteralPath $tar
    if ($x -ne 0) { Fail 'extract failed' }
    Done 0
  }

# Mode go
if (-not (Test-Path -LiteralPath $src)) { Fail 'no prepared snapshot' }
Restore-Flip
try {
  $parsed = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ArgsB64)) | ConvertFrom-Json
} catch { Fail 'bad args' }
$goArgs = @()
foreach ($a in $parsed) {
  if ($a -isnot [string]) { Fail 'bad args' }
  $goArgs += $a.Replace('{RUN}', $run)
}
if ($goArgs.Count -lt 1) { Fail 'bad args' }

if (-not (Test-Path -LiteralPath "$root\go\bin\go.exe")) { Fail 'no go toolchain' }
$env:PATH = "$root\go\bin;" + $env:PATH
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
$env:HTTP_PROXY = 'http://127.0.0.1:9'
$env:HTTPS_PROXY = 'http://127.0.0.1:9'
$env:ALL_PROXY = 'http://127.0.0.1:9'
$env:NO_PROXY = ''

try { New-Item -ItemType Directory -Force $env:GOTMPDIR | Out-Null } catch { Fail "tmp: $($_.Exception.Message)" }

# The flip goes in last, after everything that can fail before go runs.
$flip = $null
if ($FlipB64) {
  try {
    $flip = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($FlipB64)) | ConvertFrom-Json
  } catch { Fail 'bad flip' }
  $ops = @('<', '<=', '>', '>=', '==', '!=', '&&', '||')
  if ($ops -cnotcontains [string]$flip.old -or $ops -cnotcontains [string]$flip.new) { Fail 'bad flip op' }
  $rel = [string]$flip.path
  $fpath = Resolve-FlipPath $rel
  if (-not $fpath) { Fail 'bad flip path' }
  $orig = [IO.File]::ReadAllBytes($fpath)
  $off = [int64]$flip.off
  $old = [Text.Encoding]::ASCII.GetBytes([string]$flip.old)
  $new = [Text.Encoding]::ASCII.GetBytes([string]$flip.new)
  if ($off -lt 0 -or $off + $old.Length -gt $orig.Length) { Fail 'flip offset out of range' }
  for ($i = 0; $i -lt $old.Length; $i++) { if ($orig[$off + $i] -ne $old[$i]) { Fail 'flip text mismatch' } }
  $mut = New-Object byte[] ($orig.Length - $old.Length + $new.Length)
  [Array]::Copy($orig, 0, $mut, 0, $off)
  [Array]::Copy($new, 0, $mut, $off, $new.Length)
  [Array]::Copy($orig, $off + $old.Length, $mut, $off + $new.Length, $orig.Length - $off - $old.Length)
  try {
    [IO.File]::WriteAllBytes($fpOrig, $orig)
    [IO.File]::WriteAllText($fpPath, $rel)
    [IO.File]::WriteAllBytes($fpath, $mut)
  } catch { Restore-Flip; Fail "flip: $($_.Exception.Message)" }
}

Set-Location -LiteralPath $src
# PS 5.1 turns native stderr into error records; under 'Stop' the first one would end the run.
$ErrorActionPreference = 'Continue'
$code = 97
$global:LASTEXITCODE = 97  # a go that never starts must not read as a pass
try {
  & go @goArgs 2>&1 | ForEach-Object { "$_" }
  $code = $LASTEXITCODE
  if ($null -eq $code) { $code = 97 }
} finally {
  if ($flip) { Restore-Flip }
}
if ($code -eq 4) { Write-Output "remote-grade: go exit 4 (reported as 1)"; $code = 1 }
Done $code
} catch {
  Write-Output "remote-grade: runner failure: $($_.Exception.Message)"
  Done 97
} finally {
  if ($script:lockMade) { Release-Lock (Join-Path $root 'job.lock') $script:lockMade $script:lockToken }
}
