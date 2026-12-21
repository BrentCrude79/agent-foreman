<#
  Shared helpers for the local model (dot-source this file). Used by wait-window.ps1, yield-guard.ps1 and
  run-model-task.ps1.

  Settings come from drafts.env (the file named by DRAFTS_ENV, else the one beside this script); a variable
  already set in the environment wins. See drafts.env.example for every key.

  The model server is yours: DRAFTS_MODEL_LAUNCH is a command that makes sure it is up (exit 0 = ready, anything
  else = NOT STARTED). DRAFTS_MODEL_STOP, if set, unloads it. Nothing here starts a model by itself.
  Rules kept here: never load when less than DRAFTS_MIN_FREE_VRAM_MB of graphics memory is free; pause for a game;
  stay out of the quiet hours (a peak window you name).
#>
$script:DraftsDir = $PSScriptRoot

# A setting: the environment first, then drafts.env. Lines are KEY=VALUE or KEY="VALUE"; $HOME and ~ expand.
function Get-DraftsConf([string]$Key, [string]$Default = '') {
  $v = [Environment]::GetEnvironmentVariable($Key)
  if ($null -eq $v) {
    $path = [Environment]::GetEnvironmentVariable('DRAFTS_ENV')
    if (-not $path) { $path = Join-Path $script:DraftsDir 'drafts.env' }
    if (Test-Path -LiteralPath $path) {
      foreach ($line in Get-Content -LiteralPath $path) {
        if ($line -match ('^\s*(?:export\s+)?' + [regex]::Escape($Key) + '=(.*?)\s*$')) {
          $v = $Matches[1]
          if ($v.Length -ge 2 -and ($v[0] -eq '"' -or $v[0] -eq "'") -and $v[$v.Length - 1] -eq $v[0]) { $v = $v.Substring(1, $v.Length - 2) }
          break
        }
      }
    }
  }
  if ($null -eq $v -or $v -eq '') { return $Default }
  $home1 = [Environment]::GetFolderPath('UserProfile')
  $v = $v.Replace('${HOME}', $home1).Replace('$HOME', $home1)
  if ($v -eq '~' -or $v.StartsWith('~/') -or $v.StartsWith('~\')) { $v = $home1 + $v.Substring(1) }
  return $v
}

function Get-DraftsHome {
  $h = Get-DraftsConf 'DRAFTS_HOME'
  if (-not $h) { $h = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.agent-foreman\drafts' }
  return $h
}
# A full path, taken against the folder this started in: the model runner later starts Claude Code in the job's
# worktree, where a relative state folder would name a folder the model can write.
$script:StateDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
  (Get-DraftsConf 'DRAFTS_STATE' (Join-Path (Get-DraftsHome) 'state')))
$script:ModelUrl = Get-DraftsConf 'DRAFTS_MODEL_URL' 'http://127.0.0.1:8080'
$script:ModelName = Get-DraftsConf 'DRAFTS_MODEL' 'local-model'
$script:MinFreeVramMiB = [int](Get-DraftsConf 'DRAFTS_MIN_FREE_VRAM_MB' '8192')
$script:GameQuietMin = 10
$script:IdleNeededSec = 1800
$script:NightStartHour = [int](Get-DraftsConf 'DRAFTS_NIGHT_START' '21')
$script:NightEndHour = [int](Get-DraftsConf 'DRAFTS_NIGHT_END' '6')
$script:GameSeenFile = Join-Path $script:StateDir 'game-seen.txt'
$script:VramStreakFile = Join-Path $script:StateDir 'vram-streak.txt'
$script:GpuCounterWarned = $false

# A positive-integer setting, or the default when unset or not a positive integer (with a warning line).
function Get-PositiveIntConf([string]$Key, [int]$Default) {
  $v = Get-DraftsConf $Key
  if ($null -eq $v -or $v -eq '') { return $Default }
  if ($v -match '^[0-9]+$' -and [int]$v -gt 0) { return [int]$v }
  Write-Warning "$Key is not a positive integer ($v); using the default $Default"
  return $Default
}

# The model server's key, from the file DRAFTS_MODEL_KEY_FILE when one is set (never printed), else a placeholder.
function Get-ModelKey {
  $f = Get-DraftsConf 'DRAFTS_MODEL_KEY_FILE'
  if ($f -and (Test-Path -LiteralPath $f)) { return (Get-Content -Raw -LiteralPath $f).Trim() }
  return 'local'
}

# Free graphics memory in MiB on the first NVIDIA card, or $null if it can't be read.
function Get-FreeVramMiB {
  try {
    $line = & nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits 2>$null | Select-Object -First 1
    if ($line -match '^\s*(\d+)') { return [int]$Matches[1] }
  } catch {}
  return $null
}

# "HH:MM" to minutes since midnight, or $null when it is not a valid time.
function ConvertTo-Minutes([string]$Hhmm) {
  if ($Hhmm -cmatch '^([01]?[0-9]|2[0-3]):([0-5][0-9])\z') { return [int]$Matches[1] * 60 + [int]$Matches[2] }
  return $null
}

# True when the quiet-hours setting is malformed: only one of DRAFTS_QUIET_START and DRAFTS_QUIET_END set, or one
# that is not HH:MM. The bash runner refuses such a setting; here it counts as quiet all day, so nothing starts and
# a running job yields (fails closed) instead of ignoring the window.
function Test-QuietMalformed {
  $rs = Get-DraftsConf 'DRAFTS_QUIET_START'; $re = Get-DraftsConf 'DRAFTS_QUIET_END'
  if (-not $rs -and -not $re) { return $false }
  return ($null -eq (ConvertTo-Minutes $rs) -or $null -eq (ConvertTo-Minutes $re))
}

# True when $Now falls in the quiet hours (DRAFTS_QUIET_START to DRAFTS_QUIET_END, local time, start inclusive, end
# exclusive; a window that crosses midnight is fine). No window configured = never quiet; a malformed one = always.
function Test-InQuiet([datetime]$Now = (Get-Date)) {
  if (Test-QuietMalformed) { return $true }
  $s = ConvertTo-Minutes (Get-DraftsConf 'DRAFTS_QUIET_START')
  $e = ConvertTo-Minutes (Get-DraftsConf 'DRAFTS_QUIET_END')
  if ($null -eq $s -or $null -eq $e -or $s -eq $e) { return $false }
  $m = $Now.Hour * 60 + $Now.Minute
  if ($s -lt $e) { return ($m -ge $s -and $m -lt $e) }
  return ($m -ge $s -or $m -lt $e)
}

# Why the model must pause for a game right now, as a one-line string, or $null when no signal shows. The string
# names the rule that fired (steam, vram or launcher) and the program's name, nothing more.
# Signal 1 (Windows Steam, when DRAFTS_GAME_CHECK is not off): HKCU\Software\Valve\Steam, the value RunningAppID, a
#           DWORD, present and non-zero.
# Signal 2: a program other than the model's own processes (names in DRAFTS_MODEL_PROCESSES) and dwm holding more
#           than DRAFTS_GAME_VRAM_GB (default 3) GB of dedicated graphics memory ("GPU Process Memory" counter
#           set, summed per pid), seen on TWO checks in a row: the streak count lives in a small file in the state
#           folder, so one check alone is not a signal (a brief spike must not stop the queue).
# Signal 3: a python process whose parent chain (walk parent process IDs, at most 8 steps) reaches a name in
#           DRAFTS_GAME_LAUNCHERS (process names and parent IDs only; never a command line).
# -Samples, -SteamAppId, -Procs, -StreakFile and -GameVramGB are for tests only.
function Get-GameSignal {
  param([hashtable]$Samples, $SteamAppId, [string[]]$ModelNames, [array]$Procs, [string]$StreakFile, [double]$GameVramGB)
  if ((Get-DraftsConf 'DRAFTS_GAME_CHECK' 'on') -eq 'off') { return $null }
  if (-not $ModelNames) { $ModelNames = @((Get-DraftsConf 'DRAFTS_MODEL_PROCESSES') -split '[\s,]+' | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() }) }
  if (-not $StreakFile) { $StreakFile = $script:VramStreakFile }
  if (-not $PSBoundParameters.ContainsKey('GameVramGB')) {
    $raw = Get-DraftsConf 'DRAFTS_GAME_VRAM_GB' '3'
    $GameVramGB = if ($raw -match '^[0-9]+(\.[0-9]+)?$' -and [double]$raw -gt 0) { [double]$raw } else { 3.0 }
  }
  $limitBytes = $GameVramGB * 1GB
  $reasons = @()
  $app = if ($PSBoundParameters.ContainsKey('SteamAppId')) { $SteamAppId }
         else { try { [Microsoft.Win32.Registry]::GetValue('HKEY_CURRENT_USER\Software\Valve\Steam', 'RunningAppID', $null) } catch { $null } }
  if ($app -is [int] -and $app -ne 0) { $reasons += "steam: game app $app" }
  $perPid = @{}; $note = $null
  if ($PSBoundParameters.ContainsKey('Samples')) {
    foreach ($k in $Samples.Keys) { $perPid[[int]$k] = @{ Name = [string]$Samples[$k].Name; Bytes = [double]$Samples[$k].Bytes } }
  } else {
    try {
      $c = Get-Counter -Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction Stop
      foreach ($s in $c.CounterSamples) {
        if ($s.InstanceName -notmatch '^pid_(\d{1,9})_') { continue }
        $id = [int]$Matches[1]
        if (-not $perPid.ContainsKey($id)) {
          $pn = try { (Get-Process -Id $id -ErrorAction Stop).ProcessName } catch { "pid$id" }
          $perPid[$id] = @{ Name = $pn; Bytes = 0.0 }
        }
        if ($s.CookedValue -gt 0) { $perPid[$id].Bytes += [double]$s.CookedValue }
      }
    } catch { $note = 'graphics-memory counters unreadable, relying on the Steam signal' }
  }
  $over = @()
  foreach ($id in ($perPid.Keys | Sort-Object)) {
    $e = $perPid[$id]
    if ($e.Bytes -le $limitBytes) { continue }
    if ($e.Name -ieq 'dwm' -or $ModelNames -contains $e.Name.ToLowerInvariant()) { continue }
    $over += $e
  }
  if ($over.Count) {
    # Two checks in a row: the first sighting only raises the streak; the second one is a signal.
    $prev = 0
    try { $prev = [int]((Get-Content -LiteralPath $StreakFile -ErrorAction Stop | Select-Object -First 1) -replace '[^0-9]', '') } catch { $prev = 0 }
    try {
      New-Item -ItemType Directory -Force (Split-Path $StreakFile) | Out-Null
      Set-Content -LiteralPath $StreakFile -Encoding utf8 -Value ([Math]::Min($prev + 1, 2))
    } catch {}
    if ($prev -ge 1) { foreach ($e in $over) { $reasons += "vram: $($e.Name)" } }
  } else {
    try { Set-Content -LiteralPath $StreakFile -Encoding utf8 -Value 0 } catch {}
  }
  if ($note -and $reasons.Count -and -not $script:GpuCounterWarned) { $script:GpuCounterWarned = $true; $reasons += $note }
  # Launcher trees: a python process under a launcher-named ancestor (at most 8 parent steps).
  $launchers = @((Get-DraftsConf 'DRAFTS_GAME_LAUNCHERS') -split '[\s,]+' | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() })
  if ($launchers.Count) {
    $plist = $null
    if ($PSBoundParameters.ContainsKey('Procs')) { $plist = $Procs }
    else {
      try { $plist = @(Get-CimInstance Win32_Process -ErrorAction Stop | ForEach-Object { @{ Name = $_.Name; Id = $_.ProcessId; ParentId = $_.ParentProcessId } }) } catch { $plist = @() }
    }
    $byId = @{}
    foreach ($p in $plist) { if ($null -ne $p.Id) { $byId[[int]$p.Id] = $p } }
    foreach ($p in $plist) {
      $pname = ([string]$p.Name) -replace '\.exe$', ''
      if ($pname -notmatch '^python(w|3)?$') { continue }
      $cur = $p
      for ($step = 0; $step -lt 8; $step++) {
        if ($null -eq $cur.ParentId -or -not $byId.ContainsKey([int]$cur.ParentId)) { break }
        $cur = $byId[[int]$cur.ParentId]
        if ($launchers -contains (([string]$cur.Name) -replace '\.exe$', '').ToLowerInvariant()) { $reasons += "launcher: $pname"; break }
      }
    }
  }
  if (-not $reasons.Count) { return $null }
  return ($reasons -join '; ')
}

# Records a game signal seen at $Now (UTC ISO line, then the reason) in the state file.
function Register-GameSeen([string]$Reason, [datetime]$Now = (Get-Date), [string]$File = $script:GameSeenFile) {
  try {
    New-Item -ItemType Directory -Force (Split-Path $File) | Out-Null
    Set-Content -LiteralPath $File -Encoding utf8 -Value @($Now.ToUniversalTime().ToString('o'), ($Reason -replace '[\r\n]+', ' '))
  } catch {}
}

# Reads the state file: @{ At = <UTC datetime>; Reason } or $null (missing, unreadable or malformed).
function Get-GameSeen([string]$File = $script:GameSeenFile) {
  try {
    $l = @(Get-Content -LiteralPath $File -ErrorAction Stop)
    $at = [datetime]::MinValue
    if ($l.Count -lt 1 -or -not [datetime]::TryParse($l[0], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$at)) { return $null }
    return @{ At = $at.ToUniversalTime(); Reason = $(if ($l.Count -gt 1) { [string]$l[1] } else { '' }) }
  } catch { return $null }
}

if (-not ([System.Management.Automation.PSTypeName]'DraftsIdle').Type) {
  Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class DraftsIdle {
  [StructLayout(LayoutKind.Sequential)]
  struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO info);
  public static uint IdleMilliseconds() {
    LASTINPUTINFO info = new LASTINPUTINFO();
    info.cbSize = (uint)Marshal.SizeOf(info);
    if (!GetLastInputInfo(ref info)) return 0;
    return unchecked((uint)Environment.TickCount - info.dwTime);
  }
}
'@
}

# @{ Ok; OffPeak; Night; Game; Away; IdleSec; Locked; Reason }. Ok = OffPeak (outside the quiet hours) -and -not Game.
# Game is the reason text while a game signal shows now or showed within the last 10 minutes (else ''). A signal seen
# now is written to the state file. -Now, -SeenFile and -SignalProvider are for tests.
function Get-DraftsGate {
  param([datetime]$Now = (Get-Date), [string]$SeenFile = $script:GameSeenFile, [scriptblock]$SignalProvider = { Get-GameSignal })
  $night = ($Now.Hour -ge $script:NightStartHour) -or ($Now.Hour -lt $script:NightEndHour)
  $offPeak = -not (Test-InQuiet $Now)
  $idle = [int]([DraftsIdle]::IdleMilliseconds() / 1000)
  $locked = [bool](Get-Process -Name LogonUI -ErrorAction SilentlyContinue)
  $away = $locked -or $idle -ge $script:IdleNeededSec
  $game = ''
  $sig = & $SignalProvider
  if ($sig) {
    $game = [string]$sig
    Register-GameSeen $game $Now $SeenFile
  } else {
    $seen = Get-GameSeen $SeenFile
    if ($seen) {
      $ageMin = ($Now.ToUniversalTime() - $seen.At).TotalMinutes
      if ($ageMin -lt $script:GameQuietMin) {
        $game = "a game signal was seen {0:N0} min ago ({1}); the model resumes after {2} quiet minutes" -f [math]::Max(0, $ageMin), $seen.Reason, $script:GameQuietMin
      }
    }
  }
  $why = @()
  if (Test-QuietMalformed) { $why += "the quiet hours setting is malformed (DRAFTS_QUIET_START and DRAFTS_QUIET_END must both be HH:MM, or both empty)" }
  elseif (-not $offPeak) { $why += "it is $($Now.ToString('HH:mm')), inside the quiet hours ($(Get-DraftsConf 'DRAFTS_QUIET_START')-$(Get-DraftsConf 'DRAFTS_QUIET_END'))" }
  if ($game) { $why += "game: $game" }
  return @{ Ok = ($offPeak -and -not $game); OffPeak = $offPeak; Night = $night; Game = $game; Away = $away; IdleSec = $idle; Locked = $locked; Reason = ($why -join '; ') }
}

# PID of a job that is using the model now (the runner's lock file), or $null.
function Get-DraftsWorkerJob {
  $lock = Join-Path $script:StateDir 'run.lock'
  if (-not (Test-Path -LiteralPath $lock)) { return $null }
  $p = (Get-Content -Raw -LiteralPath $lock).Trim()
  if ($p -match '^\d+$' -and (Get-Process -Id ([int]$p) -ErrorAction SilentlyContinue)) { return [int]$p }
  return $null
}

# True when the model server answers on its loopback URL. The URL must be loopback: the model is never reached over a network.
function Test-ModelUp {
  try {
    $u = [Uri]$script:ModelUrl
    if ($u.Host -notin @('127.0.0.1', 'localhost', '[::1]', '::1')) { return $false }
    Invoke-RestMethod -Uri "$script:ModelUrl/v1/models" -Headers @{ Authorization = "Bearer $(Get-ModelKey)" } -TimeoutSec 10 | Out-Null
    return $true
  } catch { return $false }
}

# Makes sure the model is up, through DRAFTS_MODEL_LAUNCH (a command line run by cmd.exe; exit 0 = ready). Throws
# "VRAM_BUSY: ..." when less than the minimum graphics memory is free and the model is not up yet, and
# "START_FAILED: ..." when no launch hook is set or it fails. Returns @{ Started; FreeMiB }.
function Start-ModelServer {
  param([switch]$Quiet)
  if (Test-ModelUp) { return @{ Started = $false; FreeMiB = $null } }
  $launch = Get-DraftsConf 'DRAFTS_MODEL_LAUNCH'
  if (-not $launch) { throw 'START_FAILED: no DRAFTS_MODEL_LAUNCH is set, and the model does not answer.' }
  $free = Get-FreeVramMiB
  if ($null -eq $free) { throw 'VRAM_UNKNOWN: nvidia-smi did not report free graphics memory, so the model was not started.' }
  if ($free -lt $script:MinFreeVramMiB) {
    throw ("VRAM_BUSY: only {0:N1} GB of graphics memory is free (the rule is at least {1:N1} GB), so the model was not started." -f ($free / 1024), ($script:MinFreeVramMiB / 1024))
  }
  if (-not $Quiet) { Write-Host '  model: starting through DRAFTS_MODEL_LAUNCH' }
  & "$env:SystemRoot\System32\cmd.exe" /c $launch | Out-Null
  if ($LASTEXITCODE -ne 0 -or -not (Test-ModelUp)) { throw "START_FAILED: the launch hook ended with code $LASTEXITCODE or the model does not answer." }
  return @{ Started = $true; FreeMiB = $free }
}

# Unloads the model through DRAFTS_MODEL_STOP when one is set. Returns one line saying what happened.
function Stop-ModelServer {
  $stop = Get-DraftsConf 'DRAFTS_MODEL_STOP'
  if (-not $stop) { return 'no DRAFTS_MODEL_STOP is set; the model was left as it is.' }
  & "$env:SystemRoot\System32\cmd.exe" /c $stop | Out-Null
  if ($LASTEXITCODE -ne 0) { return "NOT UNLOADED - the stop hook ended with code $LASTEXITCODE." }
  return 'the model was unloaded.'
}
