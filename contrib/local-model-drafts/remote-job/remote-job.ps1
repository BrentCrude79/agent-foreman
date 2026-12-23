<#
  Remote side of remote-job.sh: one local-model job run wholly on this machine, next to the model.
  Never run as a .ps1 file by remote-job.sh: it sends a short -EncodedCommand that reads this file from <root>\kit,
  checks its SHA-256 against the copy on the queue's machine and runs it as a script block. Only the job itself
  (run-model-task.ps1 and its yield guard) runs as files, in their own detached process, with
  -ExecutionPolicy Bypass for that process only.
  Every answer is a line that starts with RJ-. Verbs:
    prep     refuse while a job runs; move an old job folder and worktree of this name to <root>\kept (never
             deleted); make <root>\repo (git init), <root>\state, <root>\jobs\<name>
    has      RJ-HAS commit when the base commit is in <root>\repo
    fetch    fetch jobs\<name>\sync.bundle; write refs/remote-job/done/<sha> only after git cat-file -t says commit
    start    start the job DETACHED (Win32_Process Create), outside the ssh session, so a drop never ends it
    run      the detached launcher: pid file (process id and start time), the job, then its exit code (done,
             written last, by rename)
    poll     RJ-STATE DONE <code> | RUNNING | STARTING | DEAD | NONE
    stop     stop this job's own process tree (the launcher checked by id and start time; children started after it)
    collect  the job's patch to jobs\<name>\job.patch (-Salvage: made from the worktree), the gate's new log lines
             to jobs\<name>\gate.lines, the names of the capped-run marks
    clean    remove this job's worktree (only inside <root>\repo\.claude\worktrees), branch and job folder
  Layout under <root>: kit (deploy-kit.sh), repo, jobs, state (DRAFTS_STATE of the job), kept, drafts.env (yours).
#>
param(
  [string]$Verb = '',
  [string]$Root = '',
  [string]$Name = '',
  [string]$Sha = '',
  [int]$Turns = 0,
  [string]$Flags = '',
  [switch]$Salvage
)
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# The same checks as remote-job.sh, again here: these values become paths and arguments below.
if ($Verb -cnotmatch '^(prep|has|fetch|start|run|poll|stop|collect|clean)\z') { 'RJ-ERROR bad verb'; exit 2 }
if ($Root -cnotmatch '^[A-Za-z]:(/[A-Za-z0-9._-]+)+\z' -or $Root -match '(^|/)\.+(/|\z)' -or $Root -match '\.(/|\z)') {
  'RJ-ERROR bad root'; exit 2
}
if ($Name -cnotmatch '^[a-z0-9][a-z0-9-]{0,80}\z') { 'RJ-ERROR bad name'; exit 2 }
if ($Sha -cnotmatch '^[0-9a-f]{40}\z') { 'RJ-ERROR bad base'; exit 2 }
if ($Turns -lt 1 -or $Turns -gt 999) { 'RJ-ERROR bad turns'; exit 2 }
$flagList = @($Flags -split ' ' | Where-Object { $_ })
foreach ($f in $flagList) {
  if (@('-ApplyTextCalls', '-WindowOverride', '-StopAfter') -cnotcontains $f) { 'RJ-ERROR bad flag'; exit 2 }
}

$R = $Root.Replace('/', '\')
$kit = Join-Path $R 'kit'
$repo = Join-Path $R 'repo'
$jobs = Join-Path $R 'jobs'
$state = Join-Path $R 'state'
$kept = Join-Path $R 'kept'
$jd = Join-Path $jobs $Name
$wtRoot = Join-Path $repo '.claude\worktrees'
$wt = Join-Path $wtRoot $Name
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$refBase = 'refs/remote-job'

function Clean-Text([string]$s) {
  $t = ($s -replace '[^A-Za-z0-9 ._:/()=,-]', ' ').Trim()
  if ($t.Length -gt 200) { $t = $t.Substring(0, 200) }
  return $t
}

# git with no hooks and no fsmonitor; output (stdout and stderr) as text, exit code in $script:GitRc.
function G {
  $out = & git -c core.hooksPath=/dev/null -c core.fsmonitor=false @args 2>&1 | ForEach-Object { "$_" }
  $script:GitRc = $LASTEXITCODE
  return $out
}

function Write-Ascii([string]$path, [string]$text) { [IO.File]::WriteAllText($path, $text, [Text.Encoding]::ASCII) }

# The pid file: "<id> <start time, UTC ticks>". A process counts as the job only when both match.
function Get-PidRecord([string]$f) {
  if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return $null }
  $t = "$(Get-Content -LiteralPath $f -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
  if ($t -notmatch '^(\d{1,9}) (\d{1,19})\z') { return $null }
  return [pscustomobject]@{ Id = [int]$Matches[1]; Ticks = [long]$Matches[2] }
}
function Test-Ours($rec) {
  if (-not $rec) { return $false }
  $p = Get-Process -Id $rec.Id -ErrorAction SilentlyContinue
  if (-not $p) { return $false }
  try { return ($p.StartTime.ToUniversalTime().Ticks -eq $rec.Ticks) } catch { return $false }
}
# The name of a job whose launcher still runs, or ''.
function Get-Busy {
  if (-not (Test-Path -LiteralPath $jobs)) { return '' }
  foreach ($d in @(Get-ChildItem -LiteralPath $jobs -Directory -ErrorAction SilentlyContinue)) {
    if (Test-Path -LiteralPath (Join-Path $d.FullName 'done')) { continue }
    if (Test-Ours (Get-PidRecord (Join-Path $d.FullName 'pid'))) { return $d.Name }
  }
  return ''
}

function Test-Inside([string]$p, [string]$base) {
  try {
    $b = [IO.Path]::GetFullPath($base).TrimEnd('\') + '\'
    $f = [IO.Path]::GetFullPath($p)
    return ($f.StartsWith($b, [StringComparison]::OrdinalIgnoreCase) -and $f.Length -gt $b.Length)
  } catch { return $false }
}

# Delete a folder tree without ever following a link or junction: a link is removed as a link.
function Remove-Tree([string]$p) {
  $it = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
  if (-not $it) { return }
  if ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) {
    if ($it.PSIsContainer) { [IO.Directory]::Delete($it.FullName, $false) } else { [IO.File]::Delete($it.FullName) }
    return
  }
  if ($it.PSIsContainer) {
    foreach ($c in @(Get-ChildItem -LiteralPath $it.FullName -Force -ErrorAction SilentlyContinue)) { Remove-Tree $c.FullName }
    [IO.Directory]::Delete($it.FullName, $false)
  } else {
    $it.Attributes = [IO.FileAttributes]::Normal
    [IO.File]::Delete($it.FullName)
  }
}

# The gate's log: DRAFTS_GATE_LOG in the kit's drafts.env (an absolute path), else gate.log in the kit, as the gate.
function Get-GateLog {
  $envf = Join-Path $kit 'drafts.env'
  if (Test-Path -LiteralPath $envf) {
    foreach ($line in @(Get-Content -LiteralPath $envf)) {
      if ($line -match '^\s*(?:export\s+)?DRAFTS_GATE_LOG=(.*?)\s*$') {
        $v = $Matches[1]
        if ($v.Length -ge 2 -and ($v[0] -eq '"' -or $v[0] -eq "'") -and $v[$v.Length - 1] -eq $v[0]) { $v = $v.Substring(1, $v.Length - 2) }
        if ($v -match '^[A-Za-z]:[\\/]') { return $v }
        break
      }
    }
  }
  return (Join-Path $kit 'gate.log')
}
function Get-LineCount([string]$f) {
  if (Test-Path -LiteralPath $f -PathType Leaf) { return @(Get-Content -LiteralPath $f).Count }
  return 0
}

# The worktree's .git must still be the one-line file git wrote, pointing at this worktree's folder in the repo.
function Test-GitFile {
  $g = Join-Path $wt '.git'
  $it = Get-Item -LiteralPath $g -Force -ErrorAction SilentlyContinue
  if (-not $it -or $it.PSIsContainer -or ($it.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
  $lines = @(Get-Content -LiteralPath $g)
  if ($lines.Count -ne 1 -or $lines[0] -notmatch '^gitdir: (.+)\z') { return $false }
  try {
    $want = [IO.Path]::GetFullPath((Join-Path $repo ".git\worktrees\$Name"))
    return ([IO.Path]::GetFullPath($Matches[1].Trim()) -ieq $want)
  } catch { return $false }
}

function Get-StartTime {
  $m = Join-Path $jd 'start.marker'
  $v = "$(Get-Content -LiteralPath $m -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
  if ($v -match '^\d{1,19}\z') { return (New-Object DateTime ([long]$v, [DateTimeKind]::Utc)) }
  return $null
}

switch -CaseSensitive ($Verb) {
  'prep' {
    foreach ($d in @($jobs, $state, $kept)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    $b = Get-Busy
    if ($b) { "RJ-PREP BUSY $b"; exit 0 }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    try {
      if (Test-Path -LiteralPath $jd) { Move-Item -LiteralPath $jd -Destination (Join-Path $kept "$Name-$stamp-job") -ErrorAction Stop }
      if (Test-Path -LiteralPath $wt) { Move-Item -LiteralPath $wt -Destination (Join-Path $kept "$Name-$stamp-worktree") -ErrorAction Stop }
    } catch { 'RJ-PREP FAIL could not move the old job aside: ' + (Clean-Text $_.Exception.Message); exit 0 }
    if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) {
      $null = G init -q $repo
      if ($GitRc -ne 0) { 'RJ-PREP FAIL git init failed'; exit 0 }
    }
    $null = G -C $repo worktree prune
    $null = G -C $repo branch -D "worker/$Name"
    New-Item -ItemType Directory -Force -Path $jd | Out-Null
    'RJ-PREP OK'
    exit 0
  }
  'has' {
    if (Test-Path -LiteralPath (Join-Path $repo '.git')) {
      $t = G -C $repo cat-file -t $Sha
      if ($GitRc -eq 0 -and "$t".Trim() -ceq 'commit') { 'RJ-HAS commit'; exit 0 }
    }
    'RJ-HAS none'
    exit 0
  }
  'fetch' {
    $bf = Join-Path $jd 'sync.bundle'
    if (-not (Test-Path -LiteralPath $bf -PathType Leaf)) { 'RJ-FETCH FAIL no bundle'; exit 0 }
    $o = G -C $repo fetch -q --no-tags $bf "+$refBase/tip/${Name}:$refBase/incoming/$Name"
    $frc = $GitRc
    Remove-Item -Force -LiteralPath $bf -ErrorAction SilentlyContinue
    if ($frc -ne 0) { 'RJ-FETCH FAIL ' + (Clean-Text ("$o")); exit 0 }
    $t = G -C $repo cat-file -t $Sha
    if ($GitRc -ne 0 -or "$t".Trim() -cne 'commit') { 'RJ-FETCH FAIL the base is not a commit after the fetch'; exit 0 }
    $null = G -C $repo update-ref "$refBase/done/$Sha" $Sha
    $urc = $GitRc
    $null = G -C $repo update-ref -d "$refBase/incoming/$Name"
    if ($urc -ne 0) { 'RJ-FETCH FAIL update-ref failed'; exit 0 }
    'RJ-FETCH OK'
    exit 0
  }
  'start' {
    $b = Get-Busy
    if ($b) { "RJ-START BUSY $b"; exit 0 }
    if (-not (Test-Path -LiteralPath (Join-Path $jd 'brief.md') -PathType Leaf)) { 'RJ-START FAIL no brief'; exit 0 }
    foreach ($f in @('console.txt', 'console.err', 'done', 'done.tmp', 'pid', 'pid.tmp', 'job.patch', 'gate.lines', 'gate.start', 'start.marker')) {
      Remove-Item -Force -LiteralPath (Join-Path $jd $f) -ErrorAction SilentlyContinue
    }
    try {
      Write-Ascii (Join-Path $jd 'gate.start') ("" + (Get-LineCount (Get-GateLog)))
      Write-Ascii (Join-Path $jd 'start.marker') ("" + [DateTime]::UtcNow.Ticks)
    } catch { 'RJ-START FAIL ' + (Clean-Text $_.Exception.Message); exit 0 }
    $kitFile = Join-Path $kit 'remote-job.ps1'
    $boot = "`$t = [IO.File]::ReadAllText('$kitFile').TrimStart([char]0xFEFF); & ([scriptblock]::Create(`$t)) -Verb run -Root '$Root' -Name '$Name' -Sha '$Sha' -Turns $Turns -Flags '$Flags'"
    $cl = "`"$psExe`" -NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand " + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($boot))
    try {
      $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cl; CurrentDirectory = $R } -ErrorAction Stop
    } catch { 'RJ-START FAIL ' + (Clean-Text $_.Exception.Message); exit 0 }
    if ($r.ReturnValue -ne 0) { "RJ-START FAIL create returned $($r.ReturnValue)"; exit 0 }
    for ($i = 0; $i -lt 40 -and -not (Test-Path -LiteralPath (Join-Path $jd 'pid')); $i++) { Start-Sleep -Milliseconds 500 }
    "RJ-START OK $($r.ProcessId)"
    exit 0
  }
  'run' {
    try { (Get-Process -Id $PID).PriorityClass = 'BelowNormal' } catch {}
    $me = Get-Process -Id $PID
    Write-Ascii (Join-Path $jd 'pid.tmp') ("$PID " + $me.StartTime.ToUniversalTime().Ticks)
    Move-Item -Force -LiteralPath (Join-Path $jd 'pid.tmp') -Destination (Join-Path $jd 'pid')
    $c = 99
    try {
      # The job's state folder is fixed here (the environment wins over drafts.env), so its patch has a known place.
      $env:DRAFTS_STATE = [IO.Path]::GetFullPath($state)
      $a = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $kit 'run-model-task.ps1'),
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
      try { [IO.File]::AppendAllText((Join-Path $jd 'console.err'), 'launch error: ' + (Clean-Text "$_")) } catch {}
    }
    Write-Ascii (Join-Path $jd 'done.tmp') "$c"
    Move-Item -Force -LiteralPath (Join-Path $jd 'done.tmp') -Destination (Join-Path $jd 'done')
    exit 0
  }
  'poll' {
    $df = Join-Path $jd 'done'
    function Done-Line {
      $v = "$(Get-Content -LiteralPath $df -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
      if ($v -notmatch '^-?\d{1,10}\z') { $v = '99' }
      return "RJ-STATE DONE $v"
    }
    if (Test-Path -LiteralPath $df) { Done-Line; exit 0 }
    $pf = Join-Path $jd 'pid'
    if (Test-Ours (Get-PidRecord $pf)) { 'RJ-STATE RUNNING'; exit 0 }
    if (Test-Path -LiteralPath $df) { Done-Line; exit 0 }
    if (Test-Path -LiteralPath $pf) { 'RJ-STATE DEAD'; exit 0 }
    $st = Get-StartTime
    if ($st) {
      if (([DateTime]::UtcNow - $st).TotalSeconds -lt 120) { 'RJ-STATE STARTING' } else { 'RJ-STATE DEAD' }
      exit 0
    }
    'RJ-STATE NONE'
    exit 0
  }
  'stop' {
    $rec = Get-PidRecord (Join-Path $jd 'pid')
    if (-not $rec) { 'RJ-STOP NONE'; exit 0 }
    $start = New-Object DateTime ($rec.Ticks, [DateTimeKind]::Utc)
    $from = $start.AddSeconds(-1)
    $cut = [DateTime]::MaxValue
    $kill = New-Object System.Collections.ArrayList
    $alive = Get-Process -Id $rec.Id -ErrorAction SilentlyContinue
    if ($alive) {
      $t = $null
      try { $t = $alive.StartTime.ToUniversalTime() } catch {}
      if ($t -and $t.Ticks -eq $rec.Ticks) { [void]$kill.Add($rec.Id) }
      elseif ($t) { $cut = $t }   # the id was given to another process: only children older than it are ours
      else { $cut = $start }      # unreadable: take no children of that id
    }
    $all = @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue)
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($rec.Id)
    $seen = @{}
    while ($queue.Count -gt 0) {
      $cur = [int]$queue.Dequeue()
      foreach ($p in $all) {
        $id = [int]$p.ProcessId
        if ([int]$p.ParentProcessId -ne $cur -or $id -eq $rec.Id -or $seen.ContainsKey($id) -or -not $p.CreationDate) { continue }
        $ct = ([DateTime]$p.CreationDate).ToUniversalTime()
        if ($ct -lt $from) { continue }
        if ($cur -eq $rec.Id -and $ct -ge $cut) { continue }
        $seen[$id] = $true
        [void]$kill.Add($id)
        $queue.Enqueue($id)
      }
    }
    foreach ($id in $kill) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    "RJ-STOP $($kill.Count)"
    exit 0
  }
  'collect' {
    $pp = Join-Path $jd 'job.patch'
    Remove-Item -Force -LiteralPath $pp -ErrorAction SilentlyContinue
    if ($Salvage) {
      # Whatever the worktree holds now, staged and diffed against the base, as run-model-task.ps1 does at its end.
      if (Test-Path -LiteralPath $wt) {
        if (Test-GitFile) {
          $null = G -C $wt add -A
          $null = G -C $wt diff --cached --binary --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ "--output=$pp" $Sha
          if ($GitRc -ne 0) { 'RJ-NOTE the salvage diff failed'; Remove-Item -Force -LiteralPath $pp -ErrorAction SilentlyContinue }
        } else { 'RJ-NOTE the worktree''s .git is not the file git wrote; no salvage patch was made' }
      }
    } else {
      # The patch the run named, in its log before the first "---" line (the model's text comes after it), and only
      # when it is <root>\state\<name>-<stamp>.patch.
      $named = $null
      foreach ($l in @(Get-Content -LiteralPath (Join-Path $jd 'console.txt') -ErrorAction SilentlyContinue)) {
        if ($l -ceq '---') { break }
        if ($l -cmatch '^Patch: (.+)\z') { $named = $Matches[1].Trim() }
      }
      if ($named) {
        $ok = $false
        try {
          $full = [IO.Path]::GetFullPath($named)
          $ok = ([IO.Path]::GetDirectoryName($full) -ieq [IO.Path]::GetFullPath($state).TrimEnd('\')) -and
            ((Split-Path -Leaf $full) -cmatch ('^' + $Name + '-\d{8}-\d{6}\.patch\z'))
        } catch { $ok = $false }
        if (-not $ok) { 'RJ-NOTE the Patch line does not name a file in the state folder; ignored' }
        elseif (Test-Path -LiteralPath $full -PathType Leaf) { Copy-Item -LiteralPath $full -Destination $pp -Force }
      }
    }
    if (Test-Path -LiteralPath $pp -PathType Leaf) { "RJ-PATCH $((Get-Item -LiteralPath $pp).Length)" } else { 'RJ-PATCH NONE' }
    # The gate's log lines written since the start.
    $g0 = 0
    $v = "$(Get-Content -LiteralPath (Join-Path $jd 'gate.start') -TotalCount 1 -ErrorAction SilentlyContinue)".Trim()
    if ($v -match '^\d{1,9}\z') { $g0 = [int]$v }
    $gl = Get-GateLog
    $new = @()
    if (Test-Path -LiteralPath $gl -PathType Leaf) { $new = @(Get-Content -LiteralPath $gl | Select-Object -Skip $g0) }
    [IO.File]::WriteAllLines((Join-Path $jd 'gate.lines'), [string[]]$new)
    "RJ-GATE $($new.Count)"
    # Capped-run marks of this run (the queue's continuation step looks for them).
    $since = Get-StartTime
    if ($since -and (Test-Path -LiteralPath $state)) {
      foreach ($f in @(Get-ChildItem -LiteralPath $state -File -Filter "run-$Name-*-capped.json" -ErrorAction SilentlyContinue)) {
        if ($f.Name -cmatch ('^run-' + $Name + '-\d{8}-\d{6}-capped\.json\z') -and $f.LastWriteTimeUtc -ge $since) { "RJ-CAPPED $($f.Name)" }
      }
    }
    'RJ-COLLECT OK'
    exit 0
  }
  'clean' {
    if (-not (Test-Path -LiteralPath (Join-Path $jd 'done')) -and (Test-Ours (Get-PidRecord (Join-Path $jd 'pid')))) { 'RJ-CLEAN BUSY'; exit 0 }
    if (-not (Test-Inside $wt $wtRoot) -or -not (Test-Inside $jd $jobs)) { 'RJ-CLEAN FAIL a path is outside its folder'; exit 0 }
    try {
      if (Test-Path -LiteralPath $wt) {
        $null = G -C $repo worktree remove --force $wt
        if (Test-Path -LiteralPath $wt) { Remove-Tree $wt }
      }
      $null = G -C $repo worktree prune
      $null = G -C $repo branch -D "worker/$Name"
      if (Test-Path -LiteralPath $jd) { Remove-Tree $jd }
    } catch { 'RJ-CLEAN FAIL ' + (Clean-Text $_.Exception.Message); exit 0 }
    'RJ-CLEAN OK'
    exit 0
  }
}
