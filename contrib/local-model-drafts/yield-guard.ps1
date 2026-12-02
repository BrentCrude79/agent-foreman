<#
  yield-guard.ps1 - started hidden by run-model-task.ps1 while its Claude Code runs on the local model. Every
  few seconds it checks whether the job must give way; when it must, it ends every child tree of -ParentPid (Claude
  Code under any process name) but its own and the console hosts', and writes -Marker so run-model-task.ps1
  reports the job as yielded (exit 8: the runner waits and retries it). A yield that ended nothing says ERROR in
  the marker. The reasons, in this order:
    hook:         DRAFTS_YIELD_HOOK, an optional command you provide; exit code 0 means "yield now" (for example
                  another program wants the model server or the graphics card). Anything else, or no hook: no yield.
    game:         Get-GameSignal (checked every 10 s): Steam's RunningAppID or another program over 3 GB of
                  graphics memory.
    quiet-hours:  the quiet hours (DRAFTS_QUIET_START to DRAFTS_QUIET_END) began, unless -NoQuietYield (given for
                  window-override runs; a game still ends the job).
  It ends by itself when -ParentPid ends.
#>
param(
  [Parameter(Mandatory = $true)][int]$ParentPid,
  [Parameter(Mandatory = $true)][string]$Marker,
  [int]$EverySec = 5,
  [switch]$NoQuietYield
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'drafts-server.ps1')
# Why to yield according to the optional hook, or $null.
function Get-HookWhy {
  $hook = Get-DraftsConf 'DRAFTS_YIELD_HOOK'
  if (-not $hook) { return $null }
  try {
    & "$env:SystemRoot\System32\cmd.exe" /c $hook | Out-Null
    if ($LASTEXITCODE -eq 0) { return 'the yield hook asked the job to give way' }
  } catch {}
  $null
}
# The yield decision, pure so it can be tested: returns @{ Kind = 'hook'|'game'|'quiet-hours'; Why } or $null.
# Order: the hook first, then a game, then the clock (unless -NoQuietYield).
function Get-YieldDecision {
  param([string]$HookWhy, [string]$GameWhy, [datetime]$Now = (Get-Date), [switch]$NoQuietYield)
  if ($HookWhy) { return @{ Kind = 'hook'; Why = $HookWhy } }
  if ($GameWhy) { return @{ Kind = 'game'; Why = $GameWhy } }
  if (-not $NoQuietYield -and (Test-InQuiet $Now)) {
    $why = $(if (Test-QuietMalformed) { 'the quiet hours setting is malformed (both HH:MM, or both empty)' }
             else { "the quiet hours started ($(Get-DraftsConf 'DRAFTS_QUIET_START')-$(Get-DraftsConf 'DRAFTS_QUIET_END'))" })
    return @{ Kind = 'quiet-hours'; Why = $why }
  }
  return $null
}
# The job's own processes: every child of -ParentPid but this guard, the console host it runs in, and the job's own
# console host. Not only processes named claude*: an npm install of Claude Code runs as node.exe (claude.ps1 runs
# inside the job's own process), and claude.cmd as cmd.exe, so a name filter could miss the job entirely.
function Get-JobChildren {
  $me = Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -ErrorAction SilentlyContinue
  $mine = @($PID); if ($me) { $mine += [int]$me.ParentProcessId }
  @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $ParentPid" -ErrorAction SilentlyContinue |
    Where-Object { $mine -notcontains [int]$_.ProcessId -and $_.Name -notin @('conhost.exe', 'OpenConsole.exe') })
}
# Ends each child's whole tree; returns how many were ended.
function Stop-JobChildren {
  $n = 0
  foreach ($k in @(Get-JobChildren)) {
    & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $k.ProcessId 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { $n++ }
  }
  return $n
}
# Dot-sourced (tests): define the functions only.
if ($MyInvocation.InvocationName -eq '.') { return }
$lastGame = [DateTime]::MinValue; $gameWhy = $null
while (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue) {
  $hookWhy = Get-HookWhy
  # The game check is the slower one: every 10 s, not every pass.
  if (([DateTime]::UtcNow - $lastGame).TotalSeconds -ge 10) {
    $lastGame = [DateTime]::UtcNow
    $gameWhy = Get-GameSignal
    if ($gameWhy) { Register-GameSeen $gameWhy }
  }
  $d = Get-YieldDecision -HookWhy $hookWhy -GameWhy $gameWhy -NoQuietYield:$NoQuietYield
  if ($d) {
    $n = Stop-JobChildren
    # Ending nothing is an error: the job may be running on in a process this guard cannot see.
    $line = "{0}: {1} ({2}); ended Claude Code ({3} process tree(s))" -f $d.Kind, $d.Why, (Get-Date -Format s), $n
    if ($n -eq 0) { $line += '; ERROR: no process of the job was found to end' }
    Set-Content -LiteralPath $Marker -Encoding utf8 -Value $line
    # A resumed run (text-call retry) would start a new claude: keep watching, ending any that appears.
    while (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue) {
      Stop-JobChildren | Out-Null
      Start-Sleep -Seconds 2
    }
    break
  }
  Start-Sleep -Seconds $EverySec
}
