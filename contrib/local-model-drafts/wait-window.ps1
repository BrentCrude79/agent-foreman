<#
  Waits until the window rule allows the local model to run: open whenever it is outside the quiet hours
  (DRAFTS_QUIET_START to DRAFTS_QUIET_END; none by default) and no game signal showed in the last 10 minutes
  (when DRAFTS_GAME_CHECK is on: Steam's RunningAppID, another program over DRAFTS_GAME_VRAM_GB (default 3) GB
  of graphics memory seen on two checks in a row, or a python process under a DRAFTS_GAME_LAUNCHERS launcher).
  There is no idle condition. Checks every 60 s; prints one line and exits 0 when the rule opens, or exits 3 at
  -GiveUp (default 24 hours from now). While it waits and a game signal shows, it unloads the model through
  DRAFTS_MODEL_STOP (when set) if it is up and no job holds state\run.lock.
  -Check: no waiting; prints one JSON line {"ok","offpeak","night","away","game","reason"} and exits
  0 when open, 8 when closed.
  It starts nothing itself.
#>
param([datetime]$GiveUp = (Get-Date).AddHours(24), [switch]$Check)
. (Join-Path $PSScriptRoot 'drafts-server.ps1')
if ($Check) {
  $g = Get-DraftsGate
  [ordered]@{ ok = [bool]$g.Ok; offpeak = [bool]$g.OffPeak; night = [bool]$g.Night; away = [bool]$g.Away
    game = [string]$g.Game; reason = [string]$g.Reason } | ConvertTo-Json -Compress
  if ($g.Ok) { exit 0 } else { exit 8 }
}
while ((Get-Date) -lt $GiveUp) {
  $g = Get-DraftsGate
  if ($g.Ok) { "GATE OPEN $(Get-Date -Format 'yyyy-MM-dd HH:mm')"; exit 0 }
  if ($g.Game -and -not (Get-DraftsWorkerJob) -and (Test-ModelUp)) {
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm') game signal, unloading the model: $(Stop-ModelServer)"
  }
  Start-Sleep -Seconds 60
}
"GAVE UP $(Get-Date -Format 'yyyy-MM-dd HH:mm'): the rule never opened (last reason: $($g.Reason))"
exit 3
