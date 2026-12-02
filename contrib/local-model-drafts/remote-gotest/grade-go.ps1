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
  [string]$FlipB64 = ''
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
(Get-Process -Id $PID).PriorityClass = 'BelowNormal'
if ($Nonce -cnotmatch '^[0-9a-f]{16,64}$') { Write-Output 'remote-grade: bad nonce'; exit 97 }
function Done([int]$c) { Write-Output "remote-grade-exit=$c $Nonce"; exit $c }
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
Done $code
