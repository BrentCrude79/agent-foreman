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
  [string]$TestEnv = ''
)
$ErrorActionPreference = 'Stop'
# Children (the go tool, compilers, test binaries) inherit BelowNormal.
(Get-Process -Id $PID).PriorityClass = 'BelowNormal'

if ($Label -notmatch '^[A-Za-z0-9._-]{1,80}$') { Write-Output "bad label"; exit 2 }
# a relative folder inside the snapshot (remote-gotest.sh checks it too, before sending)
if ($Dir -notmatch '^[A-Za-z0-9._\\/-]+$' -or $Dir -match '(^|[\\/])\.\.([\\/]|$)' -or $Dir -match '^[\\/]') { Write-Output "bad Dir"; exit 2 }
$root = Join-Path $env:USERPROFILE 'agent-foreman-build'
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
exit $code
