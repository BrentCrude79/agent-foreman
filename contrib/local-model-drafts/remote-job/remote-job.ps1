<#
  Remote side of remote-job.sh and deploy-kit.sh: one local-model job run wholly on this machine, next to the model.
  Never run as a .ps1 file by them: they send a short -EncodedCommand that reads this file from <root>\kit (or a new
  kit folder), checks its SHA-256 against the copy on the queue's machine and runs it as a script block. Only the
  job itself (run-model-task.ps1 and its yield guard) runs as files, in their own detached process, with
  -ExecutionPolicy Bypass for that process only.
  Dot-sourced with no -Verb (". .\remote-job.ps1"), it only defines its helper functions, for a check on Windows.
  Every answer is a line that starts with RJ-. Verbs:
    prep     check the root's ownership mark and folders; take <root>\jobs\active.lock (job name and the caller's
             token, CreateNew); refuse while a job runs; move an old job folder and worktree of this name to
             <root>\kept (never deleted); make <root>\repo (git init), <root>\state, <root>\jobs\<name>
    has      RJ-HAS commit when the base commit and everything it reaches is in <root>\repo
    fetch    fetch jobs\<name>\sync.bundle; write refs/remote-job/done/<sha> only after git fsck --connectivity-only
    start    check the lock and the whole kit (one SHA-256 over its file sums), start the job DETACHED
             (Win32_Process Create), outside the ssh session; OK only once the launcher's pid file is there
    run      the detached launcher: checks the kit again, pid file (process id and start time), the job, then its
             exit code (done, written last, by rename)
    poll     RJ-STATE DONE <code> | RUNNING | STARTING | DEAD | NONE (done counts only once the launcher is gone)
    stop     stop this job's own process tree, launcher last; RJ-STOP OK <n> or RJ-STOP FAIL <n> alive
    collect  only for an ended job: copies the patch (-Salvage: made from the worktree), the console, stderr, the
             gate's new log lines and this run's capped-run marks into a fresh transfer folder jobs\<name>\out-<hex>,
             each with its size and SHA-256 (RJ-FILE); RJ-PATCH NONE | LOST <why> | <bytes>; RJ-NOTE for problems
    clean    remove this job's worktree, branch, job folder and, last, the lock
    release  remove the lock when it is this run's and the job does not run
    kitsum   the kit's file sums and its one SHA-256 (deploy-kit.sh)
    swap     put a checked new kit folder in place of kit (deploy-kit.sh)
  Layout under <root>: agent-foreman-remote.txt (the ownership mark), kit, repo, jobs, state (DRAFTS_STATE of the
  job), kept, drafts.env (yours). Every verb first checks that these are real folders, not links or junctions.
  The checks here run as the same Windows account as the job: a program the job starts can defeat them. They are
  right against ordinary faults and simple planted files, and they are not a sandbox.
#>
param(
  [string]$Verb = '',
  [string]$Root = '',
  [string]$Name = '',
  [string]$Sha = '',
  [int]$Turns = 0,
  [string]$Flags = '',
  [string]$Token = '',
  [string]$KitSum = '',
  [string]$ScriptHash = '',
  [string]$KitDir = '',
  [switch]$Salvage
)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# ---------- helpers (pure ones take every input as a parameter) ----------

function Clean-Text([string]$s) {
  $t = ($s -replace '[^A-Za-z0-9 ._:/()=,-]', ' ').Trim()
  if ($t.Length -gt 200) { $t = $t.Substring(0, 200) }
  return $t
}

function Info([string]$s) { [Console]::Out.WriteLine('RJ-INFO ' + (Clean-Text $s)) }

function Test-Reparse($it) { return (([int]$it.Attributes -band 0x400) -ne 0) }

# 'ok' a real folder (no reparse point), 'missing', or 'bad' (a file, a link, a junction).
function Test-RealDir([string]$p) {
  $it = $null
  try { $it = Get-Item -LiteralPath $p -Force -ErrorAction Stop } catch { }
  if (-not $it) { if (Test-Path -LiteralPath $p) { return 'bad' }; return 'missing' }
  if (-not $it.PSIsContainer -or (Test-Reparse $it)) { return 'bad' }
  return 'ok'
}

function Get-ItemOrNull([string]$p) {
  try { return (Get-Item -LiteralPath $p -Force -ErrorAction Stop) } catch { return $null }
}

# A small file's text (ASCII), never through a reparse point: @{ State = 'none'|'bad'|'ok'; Text; Time }.
# 'bad': a folder, a link, over $max bytes, or unreadable. Time: its last write (UTC) when it exists.
function Read-SmallFile([string]$p, [int]$max) {
  $it = Get-ItemOrNull $p
  if (-not $it) {
    if (Test-Path -LiteralPath $p) { return @{ State = 'bad'; Text = ''; Time = $null } }
    return @{ State = 'none'; Text = ''; Time = $null }
  }
  $time = $it.LastWriteTimeUtc
  if ($it.PSIsContainer -or (Test-Reparse $it) -or $it.Length -gt $max) { return @{ State = 'bad'; Text = ''; Time = $time } }
  $n = 0
  $buf = New-Object 'byte[]' ($max + 1)
  try {
    $fs = New-Object IO.FileStream($it.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      while ($n -lt $buf.Length) { $k = $fs.Read($buf, $n, $buf.Length - $n); if ($k -le 0) { break }; $n += $k }
    } finally { $fs.Close() }
  } catch { return @{ State = 'bad'; Text = ''; Time = $time } }
  if ($n -gt $max) { return @{ State = 'bad'; Text = ''; Time = $time } }
  return @{ State = 'ok'; Text = [Text.Encoding]::ASCII.GetString($buf, 0, $n); Time = $time }
}

# Pure: "<id> <start time, UTC ticks>" -> @{ Id; Ticks } or $null (id 1..2147483647, ticks 1..DateTime.MaxValue).
function ConvertFrom-PidText([string]$t) {
  if ($null -eq $t) { return $null }
  $t = $t.Trim()
  if ($t -cnotmatch '^([0-9]{1,10}) ([0-9]{1,19})\z') { return $null }
  $id = 0
  $ticks = [long]0
  if (-not [int]::TryParse($Matches[1], [ref]$id) -or $id -lt 1) { return $null }
  if (-not [long]::TryParse($Matches[2], [ref]$ticks) -or $ticks -lt 1 -or $ticks -gt [DateTime]::MaxValue.Ticks) { return $null }
  return [pscustomobject]@{ Id = $id; Ticks = $ticks }
}

# Pure: a start-marker text -> its DateTime (UTC), or $null when malformed, out of range or over a day after $now.
function ConvertFrom-TicksText([string]$t, [DateTime]$now) {
  if ($null -eq $t) { return $null }
  $t = $t.Trim()
  if ($t -cnotmatch '^[0-9]{1,19}\z') { return $null }
  $v = [long]0
  if (-not [long]::TryParse($t, [ref]$v) -or $v -lt 1 -or $v -gt [DateTime]::MaxValue.Ticks) { return $null }
  $d = New-Object DateTime ($v, [DateTimeKind]::Utc)
  if ($d -gt $now.AddDays(1)) { return $null }
  return $d
}

# Pure: the done file's text -> the code as written (digits, at most 30, optional minus) or 'BAD'.
function ConvertFrom-DoneText([string]$t) {
  if ($null -eq $t) { return 'BAD' }
  $t = $t.Trim()
  if ($t -cmatch '^-?[0-9]{1,30}\z') { return $t }
  return 'BAD'
}

# Pure: a lock text -> @{ Name; Token } or $null.
function ConvertFrom-LockText([string]$t) {
  if ($null -eq $t) { return $null }
  if ($t.Trim() -cnotmatch '^([a-z0-9][a-z0-9-]{0,80}) ([0-9a-f]{32})\z') { return $null }
  return @{ Name = $Matches[1]; Token = $Matches[2] }
}

# 'same' (alive, start time within 50 ms), 'gone', 'other' (the id now belongs to another process), 'unknown'.
function Get-ProcessMatch([int]$id, [long]$ticks) {
  $p = Get-Process -Id $id -ErrorAction SilentlyContinue
  if (-not $p) { return 'gone' }
  try {
    if ([Math]::Abs($p.StartTime.ToUniversalTime().Ticks - $ticks) -le 500000) { return 'same' }
    return 'other'
  } catch { return 'unknown' }
}
function Test-Alive($rec) {
  if (-not $rec) { return $false }
  return ((Get-ProcessMatch $rec.Id $rec.Ticks) -eq 'same')
}

function New-Hex([int]$bytes) {
  $b = New-Object 'byte[]' $bytes
  (New-Object Security.Cryptography.RNGCryptoServiceProvider).GetBytes($b)
  return (-join ($b | ForEach-Object { $_.ToString('x2') }))
}

function Get-Sha256([string]$p) { return (Get-FileHash -Algorithm SHA256 -LiteralPath $p -ErrorAction Stop).Hash.ToLowerInvariant() }

# Link count of an open file, or -1 where it cannot be read.
function Get-LinkCount([IO.FileStream]$fs) {
  if (-not $script:LinkType) {
    try {
      Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class RjLinks {
  [StructLayout(LayoutKind.Sequential)]
  struct Info { public uint Attr, C1, C2, A1, A2, W1, W2, Vol, SizeHigh, SizeLow, Links, IdHigh, IdLow; }
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool GetFileInformationByHandle(SafeFileHandle h, out Info i);
  public static long Count(SafeFileHandle h) { Info i; if (!GetFileInformationByHandle(h, out i)) { return -1; } return i.Links; }
}
'@
      $script:LinkType = 'ok'
    } catch { $script:LinkType = 'none' }
  }
  if ($script:LinkType -ne 'ok') { return -1 }
  try { return [RjLinks]::Count($fs.SafeFileHandle) } catch { return -1 }
}

# Delete a file or folder tree without ever following a link or junction: a link is removed as a link. Throws.
function Remove-Tree([string]$p) {
  $it = Get-ItemOrNull $p
  if (-not $it) { return }
  if (Test-Reparse $it) {
    if ($it.PSIsContainer) { [IO.Directory]::Delete($it.FullName, $false) } else { [IO.File]::Delete($it.FullName) }
    return
  }
  if ($it.PSIsContainer) {
    foreach ($c in @(Get-ChildItem -LiteralPath $it.FullName -Force -ErrorAction Stop)) { Remove-Tree $c.FullName }
    [IO.Directory]::Delete($it.FullName, $false)
  } else {
    $it.Attributes = [IO.FileAttributes]::Normal
    [IO.File]::Delete($it.FullName)
  }
}

# Delete whatever is at $p and check that it is gone. Throws.
function Remove-Checked([string]$p) {
  Remove-Tree $p
  if ((Get-ItemOrNull $p) -or (Test-Path -LiteralPath $p)) { throw ('could not delete ' + (Split-Path -Leaf $p)) }
}

# A new file made with CreateNew (fails when anything is there). Throws.
function New-FileBytes([string]$p, [byte[]]$bytes) {
  $fs = New-Object IO.FileStream($p, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Close() }
}
# Write a file afresh: what is there is deleted first (a planted link is removed, never written through), the delete
# checked, then the file is made with CreateNew. Throws.
function Write-New([string]$p, [string]$text) {
  Remove-Checked $p
  New-FileBytes $p ([Text.Encoding]::ASCII.GetBytes($text))
}
function Move-New([string]$from, [string]$to) {
  Remove-Checked $to
  [IO.File]::Move($from, $to)
}

# Copy a plain file to $dst (made with CreateNew), at most $cap bytes. '' when copied, else why not. The source
# must be a regular file with no reparse point and, where that can be read, one link.
function Copy-Out([string]$src, [string]$dst, [long]$cap) {
  $it = Get-ItemOrNull $src
  if (-not $it) { return 'missing' }
  if ($it.PSIsContainer -or (Test-Reparse $it)) { return 'not a plain file (a folder, link or junction)' }
  if ($it.Length -gt $cap) { return "over the cap of $cap bytes ($($it.Length) bytes)" }
  $in = $null
  $out = $null
  try {
    $in = New-Object IO.FileStream($it.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    if ((Get-LinkCount $in) -gt 1) { return 'a file with more than one link' }
    $out = New-Object IO.FileStream($dst, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $buf = New-Object 'byte[]' 65536
    [long]$n = 0
    while ($true) {
      $k = $in.Read($buf, 0, $buf.Length)
      if ($k -le 0) { break }
      $n += $k
      if ($n -gt $cap) { break }
      $out.Write($buf, 0, $k)
    }
    $out.Close()
    $out = $null
    if ($n -gt $cap) { Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue; return "over the cap of $cap bytes" }
    return ''
  } catch {
    if ($out) { $out.Close(); $out = $null; Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue }
    return ('unreadable: ' + (Clean-Text $_.Exception.Message))
  } finally {
    if ($in) { $in.Close() }
    if ($out) { $out.Close() }
  }
}

# The kit's sums over a folder: every file below it (paths with /), less the top-level drafts.env and gate.log,
# as "<sha256> <path>" lines sorted by path (ordinal), and the SHA-256 of those lines (each ending in LF). Any
# reparse point, or a name outside A-Z a-z 0-9 . _ -, fails. @{ Sum = <hex> or ''; Lines; Reason }.
function Add-KitFiles([string]$d, [string]$rel, $acc) {
  foreach ($c in @(Get-ChildItem -LiteralPath $d -Force -ErrorAction Stop)) {
    if ($c.Name -cnotmatch '^[A-Za-z0-9._-]+\z') { throw 'a name with other characters in the kit' }
    $r2 = if ($rel) { $rel + '/' + $c.Name } else { $c.Name }
    if (Test-Reparse $c) { throw ('a link or junction in the kit: ' + $r2) }
    if ($c.PSIsContainer) { Add-KitFiles $c.FullName $r2 $acc; continue }
    if (-not $rel -and ($c.Name -ceq 'drafts.env' -or $c.Name -ceq 'gate.log')) { continue }
    $acc[$r2] = Get-Sha256 $c.FullName
  }
}
function Get-KitSum([string]$dir) {
  $acc = @{}
  try {
    if ((Test-RealDir $dir) -ne 'ok') { throw 'the kit folder is missing or not a real folder' }
    Add-KitFiles $dir '' $acc
  } catch { return @{ Sum = ''; Lines = @(); Reason = (Clean-Text $_.Exception.Message) } }
  $keys = [string[]]@($acc.Keys)
  [Array]::Sort($keys, [StringComparer]::Ordinal)
  $lines = @($keys | ForEach-Object { $acc[$_] + ' ' + $_ })
  $text = -join @($lines | ForEach-Object { $_ + "`n" })
  $h = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($text))
  return @{ Sum = (-join ($h | ForEach-Object { $_.ToString('x2') })); Lines = $lines; Reason = '' }
}

# The state of a job folder: @{ State; Code; Why }. State:
#   running   its recorded launcher is alive (also when done is there, after a grace of $grace seconds)
#   done      done is a plain file and the recorded launcher is not alive (Code: its text, or BAD)
#   dead      the launcher is gone with no done; or no pid file 120 s after the start marker
#   starting  no pid file yet, the start marker is under 120 s old
#   none      no pid, no done, no start marker
#   bad       the pid, done or start.marker file is unreadable, malformed or oversized (Why)
function Get-JobState([string]$d, [int]$grace) {
  $now = [DateTime]::UtcNow
  $pf = Read-SmallFile (Join-Path $d 'pid') 64
  if ($pf.State -eq 'bad') { return @{ State = 'bad'; Why = 'the pid file is not a small plain file' } }
  $rec = $null
  if ($pf.State -eq 'ok') {
    $rec = ConvertFrom-PidText $pf.Text
    if (-not $rec) { return @{ State = 'bad'; Why = 'the pid file is malformed' } }
  }
  $alive = [bool]($rec -and (Test-Alive $rec))
  $df = Read-SmallFile (Join-Path $d 'done') 64
  if ($df.State -eq 'bad') {
    if ($alive) { return @{ State = 'running'; Why = '' } }
    return @{ State = 'bad'; Why = 'the done file is not a small plain file' }
  }
  if ($df.State -eq 'ok') {
    for ($i = 0; $alive -and $i -lt $grace; $i++) { Start-Sleep -Seconds 1; $alive = Test-Alive $rec }
    if ($alive) { return @{ State = 'running'; Why = 'done is there but the launcher still runs' } }
    return @{ State = 'done'; Code = (ConvertFrom-DoneText $df.Text); Why = '' }
  }
  if ($alive) { return @{ State = 'running'; Why = '' } }
  if ($rec) { return @{ State = 'dead'; Why = '' } }
  $mf = Read-SmallFile (Join-Path $d 'start.marker') 64
  if ($mf.State -eq 'none') { return @{ State = 'none'; Why = '' } }
  $st = $null
  if ($mf.State -eq 'ok') { $st = ConvertFrom-TicksText $mf.Text $now }
  if (-not $st) { return @{ State = 'bad'; Why = 'the start marker is malformed' } }
  if (($now - $st).TotalSeconds -lt 120) { return @{ State = 'starting'; Why = '' } }
  return @{ State = 'dead'; Why = '' }
}

# Busy: running or starting. A bad value counts as busy only for the job's own folder ($own); elsewhere it is
# noted and ignored.
function Test-Busy([string]$d, [bool]$own) {
  $s = Get-JobState $d 10
  if ($s.State -eq 'running' -or $s.State -eq 'starting') { return $true }
  if ($s.State -eq 'bad') {
    if ($own) { return $true }
    Info ('ignored the job folder ' + (Split-Path -Leaf $d) + ': ' + $s.Why)
  }
  return $false
}
# The name of a busy job folder under $jobsDir, or ''. $own: the name whose folder is being reused.
function Get-Busy([string]$jobsDir, [string]$own) {
  if ((Test-RealDir $jobsDir) -ne 'ok') { return '' }
  foreach ($d in @(Get-ChildItem -LiteralPath $jobsDir -Directory -Force -ErrorAction SilentlyContinue)) {
    if (Test-Reparse $d) { Info ('ignored a link in the jobs folder: ' + $d.Name); continue }
    if (Test-Busy $d.FullName ($d.Name -ceq $own)) { return $d.Name }
  }
  return ''
}

# The lock: @{ State = 'none'|'bad'|'ok'; Name; Token; Age (seconds since its last write) }.
function Read-Lock([string]$f) {
  $s = Read-SmallFile $f 200
  if ($s.State -eq 'none') { return @{ State = 'none'; Name = ''; Token = ''; Age = 0 } }
  $age = 0
  if ($s.Time) { $age = ([DateTime]::UtcNow - $s.Time).TotalSeconds }
  $l = $null
  if ($s.State -eq 'ok') { $l = ConvertFrom-LockText $s.Text }
  if (-not $l) { return @{ State = 'bad'; Name = ''; Token = ''; Age = $age } }
  return @{ State = 'ok'; Name = $l.Name; Token = $l.Token; Age = $age }
}

function Test-Inside([string]$p, [string]$base) {
  try {
    $b = [IO.Path]::GetFullPath($base).TrimEnd('\') + '\'
    $f = [IO.Path]::GetFullPath($p)
    return ($f.StartsWith($b, [StringComparison]::OrdinalIgnoreCase) -and $f.Length -gt $b.Length)
  } catch { return $false }
}

# Ends a job's process tree. Each round walks the process table from the launcher and from every process found so
# far (children of a dead parent keep its id), kills what it finds (id and start time checked right before each
# kill), and the walks repeat until two in a row find nothing (at most 20 rounds). The launcher goes last.
# @{ Killed; Alive } (Alive: what still runs, at least 1 when a walk failed or never came back empty).
function Find-Tree($all, $rec, [DateTime]$cut, $known) {
  $queue = New-Object System.Collections.Queue
  $queue.Enqueue([pscustomobject]@{ Id = $rec.Id; Ticks = $rec.Ticks - 10000000; Root = $true })
  foreach ($k in @($known.Keys)) {
    if ((Get-ProcessMatch $k $known[$k]) -eq 'other') { continue }   # the id was given to another process
    $queue.Enqueue([pscustomobject]@{ Id = [int]$k; Ticks = [long]$known[$k]; Root = $false })
  }
  $seen = @{}
  $list = New-Object System.Collections.ArrayList
  while ($queue.Count -gt 0) {
    $cur = $queue.Dequeue()
    foreach ($p in $all) {
      $id = [int]$p.ProcessId
      if ([int]$p.ParentProcessId -ne $cur.Id -or $id -eq $rec.Id -or $seen.ContainsKey($id) -or -not $p.CreationDate) { continue }
      $ct = ([DateTime]$p.CreationDate).ToUniversalTime().Ticks
      if ($ct -lt $cur.Ticks) { continue }                    # older than its parent: the parent id was reused
      if ($cur.Root -and $ct -ge $cut.Ticks) { continue }     # the launcher id now names another process
      $seen[$id] = $true
      [void]$list.Add([pscustomobject]@{ Id = $id; Ticks = $ct })
      $queue.Enqueue([pscustomobject]@{ Id = $id; Ticks = $ct; Root = $false })
    }
  }
  return $list
}
function Stop-JobTree($rec) {
  $cut = [DateTime]::MaxValue
  $m = Get-ProcessMatch $rec.Id $rec.Ticks
  if ($m -eq 'other' -or $m -eq 'unknown') {
    $cut = New-Object DateTime ($rec.Ticks, [DateTimeKind]::Utc)
    $lp = Get-Process -Id $rec.Id -ErrorAction SilentlyContinue
    if ($lp) { try { $cut = $lp.StartTime.ToUniversalTime() } catch { } }
  }
  $known = @{}
  $tried = @{}
  $killed = 0
  $empty = 0
  $walkFailed = $false
  for ($round = 0; $round -lt 20 -and $empty -lt 2; $round++) {
    $all = $null
    try { $all = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop) } catch { $walkFailed = $true; break }
    $found = @(Find-Tree $all $rec $cut $known)
    if ($found.Count -eq 0) { $empty++; Start-Sleep -Milliseconds 300; continue }
    $empty = 0
    foreach ($x in $found) {
      $known[$x.Id] = $x.Ticks
      if ((Get-ProcessMatch $x.Id $x.Ticks) -eq 'same') {
        Stop-Process -Id $x.Id -Force -ErrorAction SilentlyContinue
        if (-not $tried.ContainsKey($x.Id)) { $tried[$x.Id] = $true; $killed++ }
      }
    }
    Start-Sleep -Milliseconds 500
  }
  if (Test-Alive $rec) { Stop-Process -Id $rec.Id -Force -ErrorAction SilentlyContinue; $killed++ }
  for ($i = 0; $i -lt 20 -and (Test-Alive $rec); $i++) { Start-Sleep -Milliseconds 250 }
  $alive = 0
  if (Test-Alive $rec) { $alive++ }
  foreach ($k in @($known.Keys)) {
    $pm = Get-ProcessMatch $k $known[$k]
    if ($pm -eq 'same' -or $pm -eq 'unknown') { $alive++ }
  }
  if (($walkFailed -or $empty -lt 2) -and $alive -eq 0) { $alive = 1 }
  return @{ Killed = $killed; Alive = $alive }
}

if ($Verb -eq '') { return }   # dot-sourced for a check of the helpers: only the functions above

# ---------- the values: the same checks as remote-job.sh, again here (they become paths and arguments) ----------
if ($Verb -cnotmatch '^(prep|has|fetch|start|run|poll|stop|collect|clean|release|kitsum|swap)\z') { 'RJ-ERROR bad verb'; exit 2 }
if ($Root -cnotmatch '^[A-Za-z]:(/[A-Za-z0-9._-]+)+\z' -or $Root -match '(^|/)\.+(/|\z)' -or $Root -match '\.(/|\z)' -or
    $Root -match '/(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.[^/]*)?(/|\z)' -or $Root.Length -gt 200) {
  'RJ-ERROR bad root'; exit 2
}
if ($Name -cnotmatch '^[a-z0-9][a-z0-9-]{0,80}\z' -or $Name -cmatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])\z') { 'RJ-ERROR bad name'; exit 2 }
if ($Sha -cnotmatch '^[0-9a-f]{40}\z') { 'RJ-ERROR bad base'; exit 2 }
if ($Turns -lt 1 -or $Turns -gt 999) { 'RJ-ERROR bad turns'; exit 2 }
$flagList = @($Flags -split ' ' | Where-Object { $_ })
foreach ($f in $flagList) {
  if (@('-ApplyTextCalls', '-WindowOverride', '-StopAfter') -cnotcontains $f) { 'RJ-ERROR bad flag'; exit 2 }
}
if ($Token -cnotmatch '^[0-9a-f]{32}\z') { 'RJ-ERROR bad token'; exit 2 }
if ($KitSum -cnotmatch '^[0-9a-f]{64}\z') { 'RJ-ERROR bad kit sum'; exit 2 }
if ($ScriptHash -cnotmatch '^[0-9a-f]{64}\z') { 'RJ-ERROR bad script hash'; exit 2 }
if ($KitDir -cnotmatch '^(kit-new-[0-9a-f]{16})?\z') { 'RJ-ERROR bad kit folder'; exit 2 }

# git reads no repository or config named by the environment.
foreach ($v in @('GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES',
                 'GIT_COMMON_DIR', 'GIT_CONFIG', 'GIT_CONFIG_PARAMETERS', 'GIT_CONFIG_COUNT', 'GIT_EXTERNAL_DIFF', 'GIT_ATTR_SOURCE')) {
  Remove-Item -LiteralPath ('Env:' + $v) -ErrorAction SilentlyContinue
}

$R = $Root.Replace('/', '\')
$kitHome = Join-Path $R 'kit'
$repo = Join-Path $R 'repo'
$jobs = Join-Path $R 'jobs'
$state = Join-Path $R 'state'
$kept = Join-Path $R 'kept'
$jd = Join-Path $jobs $Name
$wtRoot = Join-Path $repo '.claude\worktrees'
$wt = Join-Path $wtRoot $Name
$lockf = Join-Path $jobs 'active.lock'
$markf = Join-Path $R 'agent-foreman-remote.txt'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$refBase = 'refs/remote-job'
$script:JobFiles = @('console.txt', 'console.err', 'done', 'done.tmp', 'pid', 'pid.tmp', 'job.patch', 'gate.lines', 'gate.start', 'start.marker')
$script:Caps = @{ 'job.patch' = 20971520; 'console.txt' = 20971520; 'console.err' = 1048576; 'gate.lines' = 1048576; 'capped' = 65536 }
$script:Pfx = @{ prep = 'RJ-PREP'; has = 'RJ-HAS'; fetch = 'RJ-FETCH'; start = 'RJ-START'; run = 'RJ-RUN'; poll = 'RJ-STATE';
  stop = 'RJ-STOP'; collect = 'RJ-COLLECT'; clean = 'RJ-CLEAN'; release = 'RJ-RELEASE'; kitsum = 'RJ-KITSUM'; swap = 'RJ-DEPLOY' }[$Verb]
$script:LockTaken = $false

function Fail([string]$why) {
  if ($script:LockTaken) { try { Remove-Checked $lockf } catch { } }
  "$($script:Pfx) FAIL " + (Clean-Text $why)
  exit 0
}
function Rel([string]$p) {
  if ($p.StartsWith($R, [StringComparison]::OrdinalIgnoreCase)) { return $p.Substring($R.Length).TrimStart('\').Replace('\', '/') }
  return (Split-Path -Leaf $p)
}
# The root and every folder of the layout are real folders (or missing); those in $need must be there.
function Assert-Layout([string[]]$need) {
  if ((Test-RealDir $R) -ne 'ok') { Fail 'the root is missing or not a real folder' }
  foreach ($p in @($kitHome, $jobs, $state, $kept, $repo, (Join-Path $repo '.claude'), $wtRoot, $jd)) {
    if ((Test-RealDir $p) -eq 'bad') { Fail ('not a real folder (a file, link or junction): ' + (Rel $p)) }
  }
  foreach ($p in $need) { if ((Test-RealDir $p) -ne 'ok') { Fail ('missing or not a real folder: ' + (Rel $p)) } }
}
function Assert-Mark {
  if ((Read-SmallFile $markf 4096).State -ne 'ok') {
    Fail 'the root has no agent-foreman-remote.txt mark: not a root made by deploy-kit.sh'
  }
}
function Assert-Repo {
  $g = Join-Path $repo '.git'
  if ((Test-RealDir $g) -ne 'ok') { Fail 'repo/.git is not a real folder' }
  if ((Get-ItemOrNull (Join-Path $g 'commondir')) -or (Test-Path -LiteralPath (Join-Path $g 'commondir'))) { Fail 'repo/.git has a commondir file' }
}
function Assert-Lock {
  $l = Read-Lock $lockf
  if ($l.State -ne 'ok' -or $l.Name -cne $Name -or $l.Token -cne $Token) { Fail 'the remote lock is not this run''s' }
}

# git with no hooks and no fsmonitor; output (stdout and stderr) as text, exit code in $script:GitRc.
function G {
  $script:GitRc = 99
  $o = @()
  try {
    $o = & git -c core.hooksPath=/dev/null -c core.fsmonitor=false @args 2>&1 | ForEach-Object { "$_" }
    if ($null -ne $LASTEXITCODE) { $script:GitRc = $LASTEXITCODE }
  } catch { $o = @() }
  return $o
}
# The base and everything it reaches is in the repository.
function Test-Complete {
  $t = G -C $repo cat-file -t $Sha
  if ($script:GitRc -ne 0 -or "$t".Trim() -cne 'commit') { return $false }
  $null = G -C $repo fsck --connectivity-only --no-dangling --no-progress $Sha
  return ($script:GitRc -eq 0)
}

# The gate's log: DRAFTS_GATE_LOG in the kit's drafts.env (an absolute path), else gate.log in the kit, as the gate.
function Get-GateLog {
  $envf = Join-Path $kitHome 'drafts.env'
  $ei = Get-ItemOrNull $envf
  if ($ei -and -not $ei.PSIsContainer) {
    foreach ($line in @(Get-Content -LiteralPath $envf -TotalCount 2000 -ErrorAction SilentlyContinue)) {
      if ($line -match '^\s*(?:export\s+)?DRAFTS_GATE_LOG=(.*?)\s*$') {
        $v = $Matches[1]
        if ($v.Length -ge 2 -and ($v[0] -eq '"' -or $v[0] -eq "'") -and $v[$v.Length - 1] -eq $v[0]) { $v = $v.Substring(1, $v.Length - 2) }
        if ($v -match '^[A-Za-z]:[\\/]') { return $v }
        break
      }
    }
  }
  return (Join-Path $kitHome 'gate.log')
}
function Open-Reader([string]$f) {
  $fs = New-Object IO.FileStream($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
  return (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8, $true))
}
# Lines in the gate's log now: a number, 0 when there is none, -1 when it cannot be read.
function Get-LineCount([string]$f) {
  $it = Get-ItemOrNull $f
  if (-not $it) { return 0 }
  if ($it.PSIsContainer) { return -1 }
  try {
    $rd = Open-Reader $it.FullName
    try { $n = 0; while ($null -ne $rd.ReadLine()) { $n++ }; return $n } finally { $rd.Close() }
  } catch { return -1 }
}
# The gate's log lines written since the start: @{ Lines; Why } (Why: why there are none to give).
function Get-GateLines {
  $g0 = -1
  $s = Read-SmallFile (Join-Path $jd 'gate.start') 32
  if ($s.State -eq 'ok' -and $s.Text.Trim() -cmatch '^[0-9]{1,9}\z') { $g0 = [int]$s.Text.Trim() }
  if ($g0 -lt 0) { return @{ Lines = @(); Why = 'the gate line count at the start is unknown' } }
  $gl = Get-GateLog
  $it = Get-ItemOrNull $gl
  if (-not $it) {
    if ($g0 -eq 0) { return @{ Lines = @(); Why = '' } }
    return @{ Lines = @(); Why = 'the gate log is gone' }
  }
  if ($it.PSIsContainer -or (Test-Reparse $it)) { return @{ Lines = @(); Why = 'the gate log is not a plain file' } }
  $new = New-Object System.Collections.Generic.List[string]
  $bytes = 0
  try {
    $rd = Open-Reader $it.FullName
    try {
      $n = 0
      while ($true) {
        $l = $rd.ReadLine()
        if ($null -eq $l) { break }
        $n++
        if ($n -le $g0) { continue }
        $bytes += [Text.Encoding]::UTF8.GetByteCount($l) + 1
        if ($bytes -gt $script:Caps['gate.lines']) { return @{ Lines = @(); Why = 'the new gate lines are over 1 MB' } }
        $new.Add($l)
      }
    } finally { $rd.Close() }
  } catch { return @{ Lines = @(); Why = 'the gate log cannot be read' } }
  if ($n -lt $g0) { return @{ Lines = @(); Why = 'the gate log is shorter than at the start (rotated or cut)' } }
  return @{ Lines = $new.ToArray(); Why = '' }
}

# The worktree's .git must still be the one-line file git wrote, pointing at this worktree's folder in the repo.
function Test-GitFile {
  $g = Join-Path $wt '.git'
  $s = Read-SmallFile $g 4096
  if ($s.State -ne 'ok') { return $false }
  $lines = @($s.Text -split "`r?`n" | Where-Object { $_ -ne '' })
  if ($lines.Count -ne 1 -or $lines[0] -notmatch '^gitdir: (.+)\z') { return $false }
  try {
    $want = [IO.Path]::GetFullPath((Join-Path $repo ".git\worktrees\$Name"))
    return ([IO.Path]::GetFullPath($Matches[1].Trim()) -ieq $want)
  } catch { return $false }
}
# No filter program runs in a salvage add: $GIT_DIR/info/attributes (it wins over every .gitattributes) unsets
# the filter attribute for every path. Throws.
function Set-NoFilter {
  $info = Join-Path $repo '.git\info'
  $ri = Test-RealDir $info
  if ($ri -eq 'missing') { [void][IO.Directory]::CreateDirectory($info); $ri = Test-RealDir $info }
  if ($ri -ne 'ok') { throw 'repo/.git/info is not a real folder' }
  $af = Join-Path $info 'attributes'
  $cur = Read-SmallFile $af 4096
  if ($cur.State -eq 'ok' -and $cur.Text -ceq "* -filter`n") { return }
  Write-New $af "* -filter`n"
}

# The patch the run named in its log, before the first "---" line (the model's text comes after it): the last
# "Patch: " line there, or $null.
function Get-NamedPatch {
  $c = Join-Path $jd 'console.txt'
  $it = Get-ItemOrNull $c
  if (-not $it -or $it.PSIsContainer -or (Test-Reparse $it)) { return $null }
  $named = $null
  try {
    $rd = Open-Reader $it.FullName
    try {
      for ($i = 0; $i -lt 5000; $i++) {
        $l = $rd.ReadLine()
        if ($null -eq $l -or $l -ceq '---') { break }
        if ($l.Length -le 2000 -and $l -cmatch '^Patch: (.+)\z') { $named = $Matches[1].Trim() }
      }
    } finally { $rd.Close() }
  } catch { return $null }
  return $named
}
# Into the transfer folder as job.patch: 'ok', 'NONE' (an empty patch: no work) or 'LOST <why>'.
function Take-Patch([string]$src) {
  $it = Get-ItemOrNull $src
  if ($it -and -not $it.PSIsContainer -and -not (Test-Reparse $it) -and $it.Length -eq 0) { return 'NONE' }
  $why = Copy-Out $src (Join-Path $script:OutDir 'job.patch') $script:Caps['job.patch']
  if ($why) { return ('LOST the patch ' + $why) }
  return 'ok'
}
function Offer([string]$fn) {
  $p = Join-Path $script:OutDir $fn
  "RJ-FILE $fn $((Get-Item -LiteralPath $p -Force).Length) $(Get-Sha256 $p)"
}

# ---------- the verbs ----------
switch -CaseSensitive ($Verb) {
  'prep' {
    Assert-Mark
    Assert-Layout @()
    try {
      foreach ($d in @($jobs, $state, $kept)) { if ((Test-RealDir $d) -eq 'missing') { [void][IO.Directory]::CreateDirectory($d) } }
    } catch { Fail ('could not make the folders: ' + $_.Exception.Message) }
    foreach ($d in @($jobs, $state, $kept)) { if ((Test-RealDir $d) -ne 'ok') { Fail ('not a real folder: ' + (Rel $d)) } }
    $l = Read-Lock $lockf
    if ($l.State -ne 'none' -and -not ($l.State -eq 'ok' -and $l.Name -ceq $Name -and $l.Token -ceq $Token)) {
      $who = $l.Name
      $live = $false
      if ($who) { if ((Test-RealDir (Join-Path $jobs $who)) -eq 'ok') { $live = Test-Busy (Join-Path $jobs $who) $true } }
      else { $live = [bool](Get-Busy $jobs '') }
      if ($live -or $l.Age -lt 7200) { "RJ-PREP BUSY $(if ($who) { $who } else { 'unknown' }) (holds the lock)"; exit 0 }
      try { Remove-Checked $lockf } catch { Fail 'could not take over a stale lock' }
      Info ("took over a stale lock of job $(if ($who) { $who } else { 'unknown' }): no live process, $([int]($l.Age / 3600)) hours old")
      $l = Read-Lock $lockf
    }
    $b = Get-Busy $jobs $Name
    if ($b) { "RJ-PREP BUSY $b"; exit 0 }
    if ($l.State -eq 'none') {
      try { New-FileBytes $lockf ([Text.Encoding]::ASCII.GetBytes("$Name $Token")) } catch { 'RJ-PREP BUSY unknown (the lock was taken meanwhile)'; exit 0 }
      $script:LockTaken = $true
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $sfx = $Token.Substring(0, 8)
    try {
      if (Get-ItemOrNull $jd) { Move-Item -LiteralPath $jd -Destination (Join-Path $kept "$Name-$stamp-$sfx-job") -ErrorAction Stop }
      if (Get-ItemOrNull $wt) { Move-Item -LiteralPath $wt -Destination (Join-Path $kept "$Name-$stamp-$sfx-worktree") -ErrorAction Stop }
    } catch { Fail ('could not move the old job aside: ' + $_.Exception.Message) }
    if ((Test-RealDir (Join-Path $repo '.git')) -eq 'missing') {
      try { if ((Test-RealDir $repo) -eq 'missing') { [void][IO.Directory]::CreateDirectory($repo) } } catch { Fail 'could not make repo' }
      $null = G init -q $repo
      if ($script:GitRc -ne 0) { Fail 'git init failed' }
    }
    Assert-Repo
    $null = G -C $repo worktree prune
    $null = G -C $repo show-ref --verify --quiet "refs/heads/worker/$Name"
    if ($script:GitRc -eq 0) {
      $null = G -C $repo branch -D "worker/$Name"
      $null = G -C $repo show-ref --verify --quiet "refs/heads/worker/$Name"
      if ($script:GitRc -eq 0) { Fail 'could not delete the old branch' }
    }
    try { [void][IO.Directory]::CreateDirectory($jd) } catch { Fail 'could not make the job folder' }
    if ((Test-RealDir $jd) -ne 'ok' -or @(Get-ChildItem -LiteralPath $jd -Force -ErrorAction SilentlyContinue).Count -ne 0) { Fail 'the job folder is not a fresh real folder' }
    Assert-Lock
    'RJ-PREP OK'
    exit 0
  }
  'has' {
    Assert-Layout @()
    if ((Test-RealDir (Join-Path $repo '.git')) -ne 'ok') { 'RJ-HAS none'; exit 0 }
    Assert-Repo
    if (Test-Complete) { 'RJ-HAS commit' } else { 'RJ-HAS none' }
    exit 0
  }
  'fetch' {
    Assert-Layout @($jd)
    Assert-Repo
    Assert-Lock
    $bf = Join-Path $jd 'sync.bundle'
    $bi = Get-ItemOrNull $bf
    if (-not $bi -or $bi.PSIsContainer -or (Test-Reparse $bi)) { Fail 'no bundle' }
    $o = G -C $repo fetch -q --no-tags $bf "+$refBase/tip/$Name-${Token}:$refBase/incoming/$Name"
    $frc = $script:GitRc
    $ok = $false
    if ($frc -eq 0) {
      $v = G -C $repo rev-parse -q --verify "$refBase/incoming/$Name"
      $ok = ("$v".Trim() -ceq $Sha) -and (Test-Complete)
    }
    if ($ok) { $null = G -C $repo update-ref "$refBase/done/$Sha" $Sha; $ok = ($script:GitRc -eq 0) }
    $null = G -C $repo update-ref -d "$refBase/incoming/$Name"
    try { Remove-Tree $bf } catch { }
    if ($frc -ne 0) { Fail ("$o") }
    if (-not $ok) { Fail 'the base is not complete in the repository after the fetch' }
    $v = G -C $repo rev-parse -q --verify "$refBase/done/$Sha"
    if ("$v".Trim() -cne $Sha) { Fail 'the done ref is not there' }
    'RJ-FETCH OK'
    exit 0
  }
  'start' {
    Assert-Layout @($jd, $kitHome, $state)
    Assert-Repo
    Assert-Lock
    $ks = Get-KitSum $kitHome
    if ($ks.Sum -cne $KitSum) { Fail ('the kit differs from this one (run deploy-kit.sh) ' + $ks.Reason) }
    if (Test-Busy $jd $true) { "RJ-START BUSY $Name"; exit 0 }
    $b = Get-Busy $jobs $Name
    if ($b) { "RJ-START BUSY $b"; exit 0 }
    $bi = Get-ItemOrNull (Join-Path $jd 'brief.md')
    if (-not $bi -or $bi.PSIsContainer -or (Test-Reparse $bi)) { Fail 'no brief' }
    try {
      foreach ($f in $script:JobFiles) { Remove-Checked (Join-Path $jd $f) }
      foreach ($o in @(Get-ChildItem -LiteralPath $jd -Force -Filter 'out-*' -ErrorAction Stop)) { Remove-Checked $o.FullName }
      $gc = Get-LineCount (Get-GateLog)
      Write-New (Join-Path $jd 'gate.start') ("" + $gc)
      Write-New (Join-Path $jd 'start.marker') ("" + [DateTime]::UtcNow.Ticks)
    } catch { Fail ('could not clear the job folder: ' + $_.Exception.Message) }
    $t0 = [DateTime]::UtcNow.AddSeconds(-1)
    $kitFile = Join-Path $kitHome 'remote-job.ps1'
    # The launcher runs the text start checked: its hash is checked again there, before it runs.
    $boot = "`$ErrorActionPreference = 'Stop'; `$b = [IO.File]::ReadAllBytes('$kitFile'); " +
      "`$h = -join ([Security.Cryptography.SHA256]::Create().ComputeHash(`$b) | ForEach-Object { `$_.ToString('x2') }); " +
      "if (`$h -ne '$ScriptHash') { exit 5 }; `$t = [Text.Encoding]::UTF8.GetString(`$b).TrimStart([char]0xFEFF); " +
      "& ([scriptblock]::Create(`$t)) -Verb run -Root '$Root' -Name '$Name' -Sha '$Sha' -Turns $Turns -Flags '$Flags' " +
      "-Token '$Token' -KitSum '$KitSum' -ScriptHash '$ScriptHash'"
    $cl = "`"$psExe`" -NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand " + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($boot))
    $res = $null
    try {
      $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cl; CurrentDirectory = $R } -ErrorAction Stop
    } catch { Fail $_.Exception.Message }
    if ($res.ReturnValue -ne 0) { Fail "create returned $($res.ReturnValue)" }
    $lid = [int]$res.ProcessId
    for ($i = 0; $i -lt 120; $i++) {
      $pf = Read-SmallFile (Join-Path $jd 'pid') 64
      if ($pf.State -eq 'ok') {
        $rec = ConvertFrom-PidText $pf.Text
        if ($rec -and $rec.Id -eq $lid) { "RJ-START OK $lid"; exit 0 }
      }
      Start-Sleep -Milliseconds 500
    }
    $lp = Get-Process -Id $lid -ErrorAction SilentlyContinue
    if ($lp) { try { if ($lp.StartTime.ToUniversalTime() -ge $t0) { Stop-Process -Id $lid -Force -ErrorAction SilentlyContinue } } catch { } }
    Fail 'the launcher wrote no pid file within 60 seconds'
  }
  'run' {
    try { (Get-Process -Id $PID).PriorityClass = 'BelowNormal' } catch { }
    Assert-Layout @($jd, $kitHome, $state)
    try {
      $me = Get-Process -Id $PID
      $pt = Join-Path $jd 'pid.tmp'
      Write-New $pt ("$PID " + $me.StartTime.ToUniversalTime().Ticks)
      Move-New $pt (Join-Path $jd 'pid')
    } catch { exit 0 }
    $c = 99
    try {
      $ks = Get-KitSum $kitHome
      if ($ks.Sum -cne $KitSum) { throw 'the kit changed after the start' }
      # The job's state folder is fixed here (the environment wins over drafts.env), so its patch has a known place.
      $env:DRAFTS_STATE = [IO.Path]::GetFullPath($state)
      $a = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $kitHome 'run-model-task.ps1'),
        '-RepoPath', $repo, '-BriefFile', (Join-Path $jd 'brief.md'), '-Worktree', $Name, '-Base', $Sha,
        '-MaxTurns', "$Turns") + $flagList
      $p = Start-Process -FilePath $psExe -ArgumentList $a -RedirectStandardOutput (Join-Path $jd 'console.txt') `
        -RedirectStandardError (Join-Path $jd 'console.err') -NoNewWindow -PassThru -ErrorAction Stop
      $null = $p.Handle   # keeps the exit code readable after the process ends
      $p.WaitForExit()
      $c = $p.ExitCode
      if ($null -eq $c) { $c = 99 }
    } catch {
      $c = 98
      try { [IO.File]::AppendAllText((Join-Path $jd 'console.err'), 'launch error: ' + (Clean-Text "$_")) } catch { }
    }
    try {
      $dt = Join-Path $jd 'done.tmp'
      Write-New $dt "$c"
      Move-New $dt (Join-Path $jd 'done')
    } catch { }
    exit 0
  }
  'poll' {
    Assert-Layout @()
    if ((Test-RealDir $jd) -eq 'missing') { 'RJ-STATE NONE'; exit 0 }
    $s = Get-JobState $jd 10
    if ($s.State -eq 'done') { "RJ-STATE DONE $($s.Code)" }
    elseif ($s.State -eq 'running') { 'RJ-STATE RUNNING' }
    elseif ($s.State -eq 'starting') { 'RJ-STATE STARTING' }
    elseif ($s.State -eq 'dead') { 'RJ-STATE DEAD' }
    elseif ($s.State -eq 'bad') { Info $s.Why; 'RJ-STATE RUNNING' }   # unknown: never taken for an end
    else { 'RJ-STATE NONE' }
    exit 0
  }
  'stop' {
    Assert-Layout @()
    $pf = Read-SmallFile (Join-Path $jd 'pid') 64
    if ($pf.State -eq 'none') {
      if ((Get-JobState $jd 0).State -eq 'starting') { 'RJ-STOP FAIL 1 alive (the launcher has not written its pid file yet)'; exit 0 }
      'RJ-STOP OK 0'
      exit 0
    }
    $rec = $null
    if ($pf.State -eq 'ok') { $rec = ConvertFrom-PidText $pf.Text }
    if (-not $rec) { 'RJ-STOP FAIL 1 alive (the pid file is unreadable)'; exit 0 }
    $res = Stop-JobTree $rec
    if ($res.Alive -eq 0) { "RJ-STOP OK $($res.Killed)" } else { "RJ-STOP FAIL $($res.Alive) alive" }
    exit 0
  }
  'collect' {
    Assert-Layout @($jd)
    if ($Salvage) { Assert-Repo }
    Assert-Lock
    $s = Get-JobState $jd 10
    if ($s.State -eq 'running' -or $s.State -eq 'starting' -or $s.State -eq 'bad') { Fail ('the job is still running or its state is unknown ' + $s.Why) }
    # The old outputs go first, and must be gone.
    try {
      foreach ($f in @('job.patch', 'gate.lines')) { Remove-Checked (Join-Path $jd $f) }
      foreach ($o in @(Get-ChildItem -LiteralPath $jd -Force -Filter 'out-*' -ErrorAction Stop)) { Remove-Checked $o.FullName }
    } catch { Fail ('could not remove the old outputs: ' + $_.Exception.Message) }
    if (@(Get-ChildItem -LiteralPath $jd -Force -Filter 'out-*' -ErrorAction SilentlyContinue).Count -ne 0) { Fail 'the old outputs are still there' }
    $on = 'out-' + (New-Hex 8)
    $script:OutDir = Join-Path $jd $on
    try { [void][IO.Directory]::CreateDirectory($script:OutDir) } catch { Fail 'could not make the transfer folder' }
    if ((Test-RealDir $script:OutDir) -ne 'ok' -or @(Get-ChildItem -LiteralPath $script:OutDir -Force -ErrorAction SilentlyContinue).Count -ne 0) {
      Fail 'the transfer folder is not a fresh real folder'
    }
    "RJ-OUT $on"
    $since = $null
    $mk = Read-SmallFile (Join-Path $jd 'start.marker') 64
    if ($mk.State -eq 'ok') { $since = ConvertFrom-TicksText $mk.Text ([DateTime]::UtcNow) }
    $patch = 'NONE'
    if ($Salvage) {
      # Whatever the worktree holds now, staged and diffed against the base, as run-model-task.ps1 does at its end.
      if (Get-ItemOrNull $wt) {
        if ((Test-RealDir $wt) -ne 'ok') { $patch = 'LOST the worktree is not a real folder' }
        elseif (-not (Test-GitFile)) { $patch = 'LOST the worktree''s .git is not the file git wrote' }
        else {
          $sp = Join-Path $script:OutDir 'salvage.patch'
          $ready = $true
          try { Set-NoFilter } catch { $patch = 'LOST filters could not be turned off: ' + $_.Exception.Message; $ready = $false }
          if ($ready) {
            $null = G -C $wt add -A
            if ($script:GitRc -ne 0) { $patch = 'LOST git add failed in the worktree' }
            else {
              $null = G -C $wt diff --cached --binary --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ "--output=$sp" $Sha
              if ($script:GitRc -ne 0) { $patch = 'LOST the salvage diff failed' } else { $patch = Take-Patch $sp }
            }
          }
          try { Remove-Tree $sp } catch { }
        }
      }
    } else {
      $named = Get-NamedPatch
      if ($null -ne $named) {
        $full = $null
        try {
          $full = [IO.Path]::GetFullPath($named)
          if (-not (([IO.Path]::GetDirectoryName($full) -ieq [IO.Path]::GetFullPath($state).TrimEnd('\')) -and
              ((Split-Path -Leaf $full) -cmatch ('^' + $Name + '-[0-9]{8}-[0-9]{6}\.patch\z')))) { $full = $null }
        } catch { $full = $null }
        $ni = $null
        if ($full) { $ni = Get-ItemOrNull $full }
        if (-not $full) { $patch = 'LOST the Patch line does not name a patch file of this job in the state folder' }
        elseif (-not $ni) { $patch = 'LOST the named patch is missing' }
        elseif ($ni.PSIsContainer -or (Test-Reparse $ni)) { $patch = 'LOST the named patch is not a plain file' }
        elseif (-not $since) { $patch = 'LOST there is no start marker to date the named patch' }
        elseif ($ni.LastWriteTimeUtc -lt $since) { $patch = 'LOST the named patch is older than this job' }
        else { $patch = Take-Patch $full }
      }
    }
    if ($patch -ceq 'ok') {
      "RJ-PATCH $((Get-Item -LiteralPath (Join-Path $script:OutDir 'job.patch') -Force).Length)"
      Offer 'job.patch'
    } elseif ($patch -ceq 'NONE') { 'RJ-PATCH NONE' }
    else { 'RJ-PATCH LOST ' + (Clean-Text $patch.Substring(5)) }
    foreach ($fn in @('console.txt', 'console.err')) {
      $src = Join-Path $jd $fn
      if (-not (Get-ItemOrNull $src)) { continue }
      $why = Copy-Out $src (Join-Path $script:OutDir $fn) $script:Caps[$fn]
      if ($why) { 'RJ-NOTE ' + $fn + ' not offered: ' + (Clean-Text $why) } else { Offer $fn }
    }
    $g = Get-GateLines
    if ($g.Why) { 'RJ-NOTE the gate''s new lines are not offered: ' + (Clean-Text $g.Why) }
    else {
      try {
        $text = -join @($g.Lines | ForEach-Object { $_ + "`n" })
        New-FileBytes (Join-Path $script:OutDir 'gate.lines') ([Text.Encoding]::UTF8.GetBytes($text))
        Offer 'gate.lines'
        "RJ-GATE $(@($g.Lines).Count)"
      } catch { 'RJ-NOTE the gate''s new lines could not be written' }
    }
    # Capped-run marks of this run (the queue's continuation step looks for them): at most 5, 64 KB each.
    if ($since -and (Test-RealDir $state) -eq 'ok') {
      $cm = @(Get-ChildItem -LiteralPath $state -File -Force -Filter "run-$Name-*-capped.json" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -cmatch ('^run-' + $Name + '-[0-9]{8}-[0-9]{6}-capped\.json\z') -and $_.LastWriteTimeUtc -ge $since })
      if ($cm.Count -gt 5) { "RJ-NOTE $($cm.Count) capped-run marks; at most 5 are taken, so none were" }
      else {
        foreach ($f in $cm) {
          $why = Copy-Out $f.FullName (Join-Path $script:OutDir $f.Name) $script:Caps['capped']
          if ($why) { 'RJ-NOTE the capped-run mark ' + $f.Name + ' is not offered: ' + (Clean-Text $why) } else { Offer $f.Name }
        }
      }
    }
    'RJ-COLLECT OK'
    exit 0
  }
  'clean' {
    Assert-Mark
    Assert-Layout @()
    Assert-Repo
    Assert-Lock
    if ((Test-RealDir $jd) -eq 'ok' -and (Test-Busy $jd $true)) { 'RJ-CLEAN BUSY'; exit 0 }
    if (-not (Test-Inside $wt $wtRoot) -or -not (Test-Inside $jd $jobs)) { Fail 'a path is outside its folder' }
    try {
      if (Get-ItemOrNull $wt) {
        $null = G -C $repo worktree remove --force $wt
        Remove-Checked $wt
      }
      $null = G -C $repo worktree prune
      $null = G -C $repo show-ref --verify --quiet "refs/heads/worker/$Name"
      if ($script:GitRc -eq 0) {
        $null = G -C $repo branch -D "worker/$Name"
        $null = G -C $repo show-ref --verify --quiet "refs/heads/worker/$Name"
        if ($script:GitRc -eq 0) { throw 'the branch is still there' }
      }
      Remove-Checked $jd
      Remove-Checked $lockf
    } catch { Fail $_.Exception.Message }
    'RJ-CLEAN OK'
    exit 0
  }
  'release' {
    Assert-Layout @()
    $l = Read-Lock $lockf
    if ($l.State -eq 'none') { 'RJ-RELEASE OK none'; exit 0 }
    if ($l.State -ne 'ok' -or $l.Name -cne $Name -or $l.Token -cne $Token) { Fail 'the lock is not this run''s' }
    if ((Test-RealDir $jd) -eq 'ok' -and (Test-Busy $jd $true)) { 'RJ-RELEASE BUSY'; exit 0 }
    try { Remove-Checked $lockf } catch { Fail $_.Exception.Message }
    'RJ-RELEASE OK'
    exit 0
  }
  'kitsum' {
    $target = $kitHome
    if ($KitDir) { $target = Join-Path $R $KitDir }
    if ((Test-RealDir $R) -ne 'ok') { Fail 'the root is missing or not a real folder' }
    if ((Test-RealDir $target) -eq 'missing') { 'RJ-KITSUM NONE'; exit 0 }
    $ks = Get-KitSum $target
    if (-not $ks.Sum) { Fail $ks.Reason }
    foreach ($l in $ks.Lines) { "RJ-SUM $l" }
    "RJ-KITSUM $($ks.Sum)"
    exit 0
  }
  'swap' {
    Assert-Mark
    if (-not $KitDir) { Fail 'no new kit folder named' }
    $nk = Join-Path $R $KitDir
    Assert-Layout @($nk)
    if ((Read-Lock $lockf).State -ne 'none') { 'RJ-DEPLOY BUSY a job holds the lock'; exit 0 }
    $b = Get-Busy $jobs ''
    if ($b) { "RJ-DEPLOY BUSY $b"; exit 0 }
    $ks = Get-KitSum $nk
    if ($ks.Sum -cne $KitSum) { Fail ('the new kit differs from this one ' + $ks.Reason) }
    try {
      $src = Join-Path $R 'drafts.env'
      if (Get-ItemOrNull $src) {
        Remove-Checked (Join-Path $nk 'drafts.env')
        $why = Copy-Out $src (Join-Path $nk 'drafts.env') 1048576
        if ($why) { throw ('drafts.env in the root: ' + $why) }
      }
      $gsrc = Join-Path $kitHome 'gate.log'
      if (Get-ItemOrNull $gsrc) {
        Remove-Checked (Join-Path $nk 'gate.log')
        $why = Copy-Out $gsrc (Join-Path $nk 'gate.log') 1073741824
        if ($why) { throw ('the kit''s gate.log: ' + $why) }
      }
    } catch { Fail $_.Exception.Message }
    $old = Join-Path $R ('kit-old-' + (New-Hex 8))
    $hadKit = [bool](Get-ItemOrNull $kitHome)
    if ($hadKit) {
      try { [IO.Directory]::Move($kitHome, $old) } catch { Fail ('could not move the old kit aside: ' + $_.Exception.Message) }
    }
    try { [IO.Directory]::Move($nk, $kitHome) }
    catch {
      $msg = $_.Exception.Message
      $back = $false
      if ($hadKit) { try { [IO.Directory]::Move($old, $kitHome); $back = $true } catch { } }
      if ($hadKit -and -not $back) { Fail ('the new kit could not be put in place and the old one could not be put back: THERE IS NO KIT NOW; the old one is ' + (Split-Path -Leaf $old)) }
      Fail ('the new kit could not be put in place; the old one is back: ' + $msg)
    }
    $ks = Get-KitSum $kitHome
    if ($ks.Sum -cne $KitSum) { Fail ('the kit differs after the swap ' + $ks.Reason) }
    if ($hadKit) {
      try { Remove-Tree $old } catch { }
      if (Get-ItemOrNull $old) { 'RJ-DEPLOY WARN the old kit could not be removed: ' + (Split-Path -Leaf $old) + ' (it may hold a copy of drafts.env)' }
    }
    if (-not (Get-ItemOrNull (Join-Path $kitHome 'drafts.env'))) { 'RJ-DEPLOY NOTE no drafts.env in the root: write <root>/drafts.env (README.md)' }
    'RJ-DEPLOY OK'
    exit 0
  }
}
