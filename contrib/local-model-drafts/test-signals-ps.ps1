param([string]$Scripts = $PSScriptRoot)
# PowerShell tests for CG-13 (game signal: Steam, two-in-a-row VRAM, launcher trees) and CG-15 (positive-integer
# timeout settings). Fakes the process list, the graphics-memory reading and Steam's value; reads no real process,
# GPU or registry. Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File test-signals-ps.ps1 [-Scripts <folder>]
. (Join-Path $Scripts 'drafts-server.ps1')
$pass = 0; $fail = 0
function Ok { $script:pass++ }
function Bad([string]$name) { $script:fail++; Write-Output "FAIL: $name" }
$streak = Join-Path ([IO.Path]::GetTempPath()) "vram-streak-test-$PID.txt"
Remove-Item -LiteralPath $streak -ErrorAction SilentlyContinue
$env:DRAFTS_GAME_CHECK = 'on'
$env:DRAFTS_MODEL_PROCESSES = 'llama-server'
$env:DRAFTS_GAME_LAUNCHERS = 'steam'

# CG-13: Steam's RunningAppID is a game signal.
$g = Get-GameSignal -SteamAppId 1234 -Samples @{} -StreakFile $streak
if ($g -and $g -match '^steam:') { Ok } else { Bad "steam signal: $g" }
# CG-13: no Steam app, no signal.
$g = Get-GameSignal -SteamAppId 0 -Samples @{} -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "idle steam signalled: $g" }
# CG-13: a program over the VRAM limit on one check alone is not a signal; two checks in a row are.
$big = @{ 7 = @{ Name = 'game'; Bytes = 4GB } }
$g = Get-GameSignal -SteamAppId 0 -Samples $big -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "first VRAM check signalled: $g" }
$g = Get-GameSignal -SteamAppId 0 -Samples $big -StreakFile $streak
if ($g -and $g -match '^vram: game$') { Ok } else { Bad "second VRAM check: $g" }
# CG-13: an under-limit check resets the streak.
$small = @{ 7 = @{ Name = 'game'; Bytes = 1GB } }
$g = Get-GameSignal -SteamAppId 0 -Samples $small -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "under-limit signalled: $g" }
$g = Get-GameSignal -SteamAppId 0 -Samples $big -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "streak not reset: $g" }
# CG-13: the model's own processes never count, however much graphics memory they hold.
$modelBig = @{ 9 = @{ Name = 'llama-server'; Bytes = 6GB } }
$g = Get-GameSignal -SteamAppId 0 -Samples $modelBig -StreakFile $streak
$g = Get-GameSignal -SteamAppId 0 -Samples $modelBig -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "model process counted: $g" }
# CG-13: DRAFTS_GAME_CHECK=off silences every rule.
$env:DRAFTS_GAME_CHECK = 'off'
$g = Get-GameSignal -SteamAppId 1234 -Samples $big -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "off still signalled: $g" }
$env:DRAFTS_GAME_CHECK = 'on'
# CG-13: a python process under a launcher-named parent is a game.
$procs = @(
  @{ Name = 'python'; Id = 2; ParentId = 1 },
  @{ Name = 'steam'; Id = 1; ParentId = 0 }
)
$g = Get-GameSignal -SteamAppId 0 -Samples @{} -Procs $procs -StreakFile $streak
if ($g -and $g -match 'launcher: python') { Ok } else { Bad "launcher parent: $g" }
# CG-13: the parent chain is walked (python under cmd under the launcher).
$procs = @(
  @{ Name = 'python'; Id = 2; ParentId = 3 },
  @{ Name = 'cmd'; Id = 3; ParentId = 1 },
  @{ Name = 'steam'; Id = 1; ParentId = 0 }
)
$g = Get-GameSignal -SteamAppId 0 -Samples @{} -Procs $procs -StreakFile $streak
if ($g -and $g -match 'launcher: python') { Ok } else { Bad "launcher grandparent: $g" }
# CG-13: a python process under a non-launcher is not a game.
$procs = @(
  @{ Name = 'python'; Id = 2; ParentId = 3 },
  @{ Name = 'explorer'; Id = 3; ParentId = 0 }
)
$g = Get-GameSignal -SteamAppId 0 -Samples @{} -Procs $procs -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "python under explorer signalled: $g" }
# CG-13: the parent walk stops after 8 steps (the launcher is the 9th parent here).
$procs = @( @{ Name = 'python'; Id = 1; ParentId = 2 } )
for ($i = 2; $i -le 9; $i++) { $procs += @{ Name = 'mid'; Id = $i; ParentId = $i + 1 } }
$procs += @{ Name = 'steam'; Id = 10; ParentId = 0 }
$g = Get-GameSignal -SteamAppId 0 -Samples @{} -Procs $procs -StreakFile $streak
if ($null -eq $g) { Ok } else { Bad "parent walk went past 8 steps: $g" }
# CG-15: a valid positive-integer timeout is read as is.
$env:DRAFTS_BASH_TIMEOUT_MS = '600000'
if ((Get-PositiveIntConf 'DRAFTS_BASH_TIMEOUT_MS' 1200000) -eq 600000) { Ok } else { Bad "valid timeout read: $env:DRAFTS_BASH_TIMEOUT_MS" }
Remove-Item Env:\DRAFTS_BASH_TIMEOUT_MS
# CG-15: unset falls back to the default.
if ((Get-PositiveIntConf 'DRAFTS_BASH_TIMEOUT_MS' 1200000) -eq 1200000) { Ok } else { Bad "unset timeout default" }
# CG-15: an invalid value falls back to the default with a warning line.
foreach ($v in @('abc', '0', '-5', '12.5')) {
  $env:DRAFTS_BASH_TIMEOUT_MS = $v
  $out = @(Get-PositiveIntConf 'DRAFTS_BASH_TIMEOUT_MS' 1200000 3>&1)
  $val = $out | Where-Object { $_ -is [int] } | Select-Object -First 1
  $warned = ($out | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count -gt 0
  if ($val -eq 1200000 -and $warned) { Ok } else { Bad "invalid timeout '$v': val=$val warned=$warned" }
}
Remove-Item Env:\DRAFTS_BASH_TIMEOUT_MS
$env:DRAFTS_BASH_MAX_TIMEOUT_MS = '2400000'
if ((Get-PositiveIntConf 'DRAFTS_BASH_MAX_TIMEOUT_MS' 2400000) -eq 2400000) { Ok } else { Bad "max timeout read" }
Remove-Item Env:\DRAFTS_BASH_MAX_TIMEOUT_MS
Remove-Item -LiteralPath $streak -ErrorAction SilentlyContinue
Write-Output "test-signals-ps: $pass passed, $fail failed ($Scripts)"
if ($fail -gt 0) { exit 1 }
