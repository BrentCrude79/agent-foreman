# Runs ON the model host, sent over ssh as a script on stdin to a short -EncodedCommand bootstrap. $Mode is prepended by foreman.
# Modes: start | status | stop. Never prints the key, a command line or an address. Touches only the two
# llama-servers it started (pid files under run\), never any other process.
$ErrorActionPreference = 'Stop'
# $ModelRoot, $EmbedPort, $RerankPort and $KeyFile are set by foreman (the
# config keys modelRoot, embedPort, rerankPort and keyFile); the fallbacks are
# embed's own defaults, kept so the script still runs on its own. The folder
# holds models\, logs\ and run\. $ServerExe is the llama-server program (the
# config key serverExe), $EmbedModelFile and $RerankModelFile are the model
# files the two servers load (embedModelFile and rerankModelFile), by name in
# models\; the script keeps no program or model names of its own, so start
# refuses when any is missing. $SkipGameCheck (the config key skipGameCheck)
# turns off the Windows Steam running-game check.
$root = Join-Path $env:USERPROFILE 'agent-foreman-models'
if ($ModelRoot) { $root = $ModelRoot }
$models = Join-Path $root 'models'; $logDir = Join-Path $root 'logs'; $runDir = Join-Path $root 'run'
$keyFile = Join-Path $runDir 'pair-key.txt'
if ($KeyFile) { $keyFile = $KeyFile }
if (-not $EmbedPort) { $EmbedPort = 18181 }
if (-not $RerankPort) { $RerankPort = 18182 }
if (-not $MaxCardUsedGB) { $MaxCardUsedGB = 12 }
$exe = $ServerExe
$specs = @(
  @{ n = 'embed'; port = $EmbedPort; m = $EmbedModelFile; x = @('--embedding', '--pooling', 'last') },
  @{ n = 'rerank'; port = $RerankPort; m = $RerankModelFile; x = @('--reranking') })
# GpuUsedGB is $null when no counter sample comes back (no WDDM GPU counters, a driver problem): unknown, never 0.
function GpuUsedGB { $s = $null; try { $s = (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples } catch {}; if (-not $s) { return $null }; [math]::Round(($s | Measure-Object CookedValue -Maximum).Maximum / 1GB, 2) }
function GpuOfPid($id) { $c = (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction SilentlyContinue).CounterSamples | Where-Object { $_.InstanceName -match "pid_$($id)_" }; [math]::Round((($c | Measure-Object CookedValue -Sum).Sum) / 1GB, 2) }
function PidFile($s) { Join-Path $runDir ("pair-" + $s.n + ".pid") }
function OurProc($s) {
  $f = PidFile $s
  if (-not (Test-Path $f)) { return $null }
  $id = 0; if (-not [int]::TryParse(((Get-Content $f -Raw).Trim()), [ref]$id)) { return $null }
  $p = Get-Process -Id $id -ErrorAction SilentlyContinue
  if ($p -and $p.Name -eq 'llama-server') { return $p }
  return $null
}
function Healthy($s) { try { (Invoke-WebRequest -UseBasicParsing -TimeoutSec 3 ("http://127.0.0.1:" + $s.port + "/health")).StatusCode -eq 200 } catch { $false } }
# Windows Steam check: Steam keeps the running game's id in this registry value (0 or absent: none).
function SteamApp { if ($SkipGameCheck) { return $null }; (Get-ItemProperty 'HKCU:\Software\Valve\Steam' -Name RunningAppID -ErrorAction SilentlyContinue).RunningAppID }
function LoadLine {
  $steam = SteamApp
  $gt = @(Get-Process | Where-Object { $_.Name -like '*.test' }).Count
  $cpu = [int](Get-Counter '\Processor(_Total)\% Processor Time').CounterSamples[0].CookedValue
  $py = @(Get-Process -Name python* -ErrorAction SilentlyContinue).Count
  "load: go test processes $gt, cpu $cpu%, python processes $py, card used $(GpuUsedGB) GB, steam app $steam"
}
New-Item -ItemType Directory -Force $runDir, $logDir | Out-Null

if ($Mode -eq 'status') {
  LoadLine
  foreach ($s in $specs) {
    $p = OurProc $s
    if ($p) { $p.Refresh(); "{0}: running, healthy {1}, card {2} GB, RAM {3:N2} GB, up {4:N0} min" -f $s.n, (Healthy $s), (GpuOfPid $p.Id), ($p.PrivateMemorySize64 / 1GB), ((Get-Date) - $p.StartTime).TotalMinutes }
    else { "{0}: not running" -f $s.n }
  }
  exit 0
}
if ($Mode -eq 'stop') {
  foreach ($s in $specs) {
    $p = OurProc $s
    if ($p) { Stop-Process -Id $p.Id -Force; "{0}: stopped" -f $s.n } else { "{0}: not running" -f $s.n }
    Remove-Item (PidFile $s) -ErrorAction SilentlyContinue
  }
  exit 0
}
if ($Mode -ne 'start') { "bad mode"; exit 2 }
foreach ($s in $specs) { if (-not $s.m) { ("REFUSED: no model file for " + $s.n + " (set the config keys embedModelFile and rerankModelFile)"); exit 2 } }
if (-not $exe) { "REFUSED: no server program (set the config key serverExe)"; exit 2 }
if (-not (Test-Path $exe)) { "REFUSED: the server program does not exist (config key serverExe)"; exit 2 }

$app = SteamApp
if ($app -and [int]$app -ne 0) { "REFUSED: a Steam game is running"; exit 8 }
LoadLine
$todo = @($specs | Where-Object { -not ((OurProc $_) -and (Healthy $_)) })
if ($todo.Count -eq 0) { "both servers already running"; exit 0 }
$used = GpuUsedGB
if ($null -eq $used) { "REFUSED: cannot read the graphics memory in use (no GPU Adapter Memory counter), so the card may be busy"; exit 8 }
if ($used -gt $MaxCardUsedGB) { "REFUSED: graphics memory in use is $used GB, above $MaxCardUsedGB (config key maxCardUsedGB)"; exit 8 }
if (-not (Test-Path $keyFile)) {
  $b = New-Object byte[] 32
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
  [IO.File]::WriteAllText($keyFile, (-join ($b | ForEach-Object { $_.ToString('x2') })))
}
$stamp = Get-Date -Format 'MMdd-HHmmss'
$sw = [Diagnostics.Stopwatch]::StartNew()
$started = @()
foreach ($s in $todo) {
  $old = OurProc $s; if ($old) { Stop-Process -Id $old.Id -Force }
  # Win32_Process.Create (not Start-Process): the process must outlive this ssh session's job object.
  $cl = '"' + $exe + '" -m "' + (Join-Path $models $s.m) + '" --port ' + $s.port + ' --host 127.0.0.1 --api-key-file "' + $keyFile + '" --no-webui' +
        ' -c ' + $PairCtx + ' -np ' + $PairNp + ' -b ' + $PairUb + ' -ub ' + $PairUb + ' -ngl 99 ' + ($s.x -join ' ') +
        ' --log-file "' + (Join-Path $logDir ("pair-" + $s.n + "-" + $stamp + ".log.txt")) + '"'
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cl; CurrentDirectory = (Split-Path $exe) }
  if ($r.ReturnValue -ne 0) { "FAILED: could not start " + $s.n; exit 4 }
  $p = Get-Process -Id $r.ProcessId
  try { $p.PriorityClass = 'BelowNormal' } catch {}
  Set-Content -Path (PidFile $s) -Value $p.Id
  $started += @{ s = $s; p = $p }
}
foreach ($q in $started) {
  $ok = $false
  while ($sw.Elapsed.TotalSeconds -lt 90 -and -not $q.p.HasExited) { if (Healthy $q.s) { $ok = $true; break }; Start-Sleep -Milliseconds 500 }
  if (-not $ok) {
    "FAILED: {0} not ready (exited {1}); last log lines:" -f $q.s.n, $q.p.HasExited
    Get-Content (Join-Path $logDir ("pair-" + $q.s.n + "-" + $stamp + ".log.txt")) -Tail 6 | ForEach-Object { "  $_" }
    if (-not $q.p.HasExited) { Stop-Process -Id $q.p.Id -Force }
    Remove-Item (PidFile $q.s) -ErrorAction SilentlyContinue
    exit 4
  }
}
"started {0} server(s) in {1:N1} s (ctx $PairCtx, slots $PairNp, batch $PairUb)" -f $started.Count, $sw.Elapsed.TotalSeconds
foreach ($q in $started) { $q.p.Refresh(); "  {0}: card {1} GB, RAM {2:N2} GB" -f $q.s.n, (GpuOfPid $q.p.Id), ($q.p.PrivateMemorySize64 / 1GB) }
"card used now {0} GB (before {1})" -f (GpuUsedGB), $used
exit 0
