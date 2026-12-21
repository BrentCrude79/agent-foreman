<#
.SYNOPSIS
  Runs one bounded task on the local model through Claude Code as a separate process. ANTHROPIC_BASE_URL and
  the model aliases are set only in this script's own process. Your Claude Code settings are never touched.

  Uses the model server named by DRAFTS_MODEL_URL (loopback only) and, when it does not answer, starts it
  through the hook DRAFTS_MODEL_LAUNCH, but only with at least DRAFTS_MIN_FREE_VRAM_MB of graphics memory
  free. It leaves the model loaded afterwards; -StopAfter unloads it (DRAFTS_MODEL_STOP) when this run
  started it. Settings are read from drafts.env (see drafts-server.ps1).

.PARAMETER Base
  Commit for the worktree (default: the repo's HEAD). Benchmarks use fixed bases.
.PARAMETER Think
  Let the model think. Off by default: thinking has caused 10-15 minute
  single turns and empty replies; with it off the same briefs passed.
.PARAMETER AllowCommands
  Claude Code permission rules for the shell commands the worker may run.
  Default: go test/vet/build/list/doc/env/version and gofmt only. Everything else is refused (the model searches
  and lists files with Claude Code's Grep and Glob tools). The model's go
  and gofmt also pass through the safety gate (the shim folder, drafts_gate.py): the command line and every
  changed file are checked before any of its code runs (no os/exec, sockets, syscall, unsafe, cgo, deletes,
  module or toolchain downloads). Every call is logged to the file named by DRAFTS_GATE_LOG.

  Claude Code starts with no setting sources (--setting-sources=): no user, project or local settings are read,
  so a .claude settings file in the worktree or your own allow rules never reach the model. DRAFTS_CLAUDE_SETTINGS
  may name one settings file of your own for it (--settings); it must exist, by full path, outside the repository.

.PARAMETER WindowOverride
  Run now even inside the quiet hours (DRAFTS_QUIET_START to DRAFTS_QUIET_END). Without it the run starts
  only outside them, and a running job is ended when they begin (outcome "yielded"). A game (Steam's
  RunningAppID, or another program over 3 GB of graphics memory) pauses the model at all hours, also with
  -WindowOverride: no start (exit 8), and a running job is ended and the model unloaded.

Exit codes: 0 = changes produced; 3 = run failed (outcome printed); 6 = not
started, graphics memory busy or unreadable; 7 = another local job is running;
8 = not started, inside the quiet hours without -WindowOverride, or yielded: the yield guard
(yield-guard.ps1) ended Claude Code (outcome "yielded"; the queue runner waits and retries the job).
#>
param(
  [Parameter(Mandatory = $true)][string]$RepoPath,
  [Parameter(Mandatory = $true)][string]$BriefFile,
  [Parameter(Mandatory = $true)][string]$Worktree,
  [string]$Base = 'HEAD',
  [int]$MaxTurns = 120,
  [switch]$Think,
  [ValidateSet('low', 'medium', 'high', 'xhigh', 'max')][string]$Effort = 'medium',
  [string[]]$AllowCommands = @('Bash(go test *)', 'Bash(go vet *)', 'Bash(go build *)', 'Bash(go list *)',
    'Bash(go doc *)', 'Bash(go env *)', 'Bash(go version)', 'Bash(go -C *)', 'Bash(gofmt *)'),
  [string]$Tools = 'Bash,Read,Edit,Write,Glob,Grep',
  [switch]$KeepServer,          # no-op (staying up is the default); kept so older calls still parse
  [switch]$StopAfter,           # stop the model afterwards, only if this run started it
  # An endpoint you already started (for example http://127.0.0.1:8080/v1). Used as is: this run never starts
  # it, stops it or checks graphics memory for it. Loopback addresses only, so code never leaves this PC.
  [string]$Endpoint = '',
  [string]$Model = '',          # with -Endpoint: the model id; default is the first one it lists
  [switch]$WindowOverride,      # run now, also inside the quiet hours
  # Off by default (one retry that asks again). On: a Write or
  # Edit handed back as text is carried out inside the worktree (textcall.ps1) and the
  # session resumed with what happened, up to 5 times.
  [switch]$ApplyTextCalls
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'drafts-server.ps1')
. (Join-Path $PSScriptRoot 'textcall.ps1')
if (-not (Test-Path -LiteralPath $RepoPath)) { throw "RepoPath does not exist: $RepoPath" }
if (-not (Test-Path -LiteralPath $BriefFile)) { throw "BriefFile does not exist: $BriefFile" }
# The repository as a full path ending in \, for the checks that keep what the model must not write outside it.
$repoFull = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $RepoPath).ProviderPath).TrimEnd('\') + '\'
$inRepo = { param($p) ([IO.Path]::GetFullPath($p).TrimEnd('\') + '\').StartsWith($repoFull, [StringComparison]::OrdinalIgnoreCase) }
# The state folder holds the run lock, the results and the settings copy Claude Code reads: a full path on a drive
# (drafts-server.ps1 made it one), outside the repository.
$state = $script:StateDir
if ($state -notmatch '^[A-Za-z]:\\') { throw "The state folder (DRAFTS_STATE, or DRAFTS_HOME\state) must be on a drive (C:\...): $state" }
if (& $inRepo $state) { throw "The state folder must be outside the repository (the model's worktree is inside it): $state" }
New-Item -ItemType Directory -Force $state | Out-Null

# The window rule: the run starts by itself whenever it is outside the quiet hours; inside them only with
# -WindowOverride. A game pauses the model at all hours, override or not: no start while a game signal shows or
# was seen in the last 10 minutes (exit 8). (-Endpoint is an endpoint you started yourself, so it needs no check.)
if (-not $Endpoint) {
  $gate = Get-DraftsGate
  if ($gate.Game) {
    Write-Output "NOT STARTED - a game is running or just ended: $($gate.Game). The model waits until no game signal for 10 minutes (-WindowOverride does not override this)."
    exit 8
  }
  if (-not $WindowOverride -and -not $gate.Ok) {
    Write-Output "NOT STARTED - inside the quiet hours: $($gate.Reason). Run it later, or now with -WindowOverride."
    exit 8
  }
}

# The worktree name becomes a folder under <repo>\.claude\worktrees and a branch name: a plain name only.
if ($Worktree -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\z') { throw "Worktree must be a plain name (letters, digits, . _ -): $Worktree" }

# Claude Code's settings: none of its own sources, only the file you name (checked before anything starts), by full
# path with a drive letter and outside the repository: Claude Code starts in the worktree, inside the repository,
# where a relative name could be a file the model wrote. Claude Code is then handed a copy taken before the model
# starts (in the state folder), so nothing written later, under any spelling of the path, reaches a resumed session.
$fullPath = '^[A-Za-z]:[\\/]'
$claudeSettings = Get-DraftsConf 'DRAFTS_CLAUDE_SETTINGS'
if ($claudeSettings) {
  if ($claudeSettings -notmatch $fullPath) { throw "DRAFTS_CLAUDE_SETTINGS must be a full path (C:\...): $claudeSettings" }
  $claudeSettings = [IO.Path]::GetFullPath($claudeSettings)
  if (-not (Test-Path -LiteralPath $claudeSettings -PathType Leaf)) { throw "DRAFTS_CLAUDE_SETTINGS does not name a file: $claudeSettings" }
  if (& $inRepo $claudeSettings) {
    throw "DRAFTS_CLAUDE_SETTINGS must be outside the repository (the model's worktree is inside it): $claudeSettings"
  }
}

# git by full path, found once before anything runs: DRAFTS_GIT when set (as the gate reads it), otherwise the first
# git.exe in a PATH folder given as a full path. Never a bare name, never the current folder, never inside the
# repository (where a commit could put one), and only an .exe (a .cmd or .bat would pass every argument through
# cmd.exe's parsing again).
$gitExe = Get-DraftsConf 'DRAFTS_GIT'
if ($gitExe) {
  if ($gitExe -notmatch $fullPath -or $gitExe -notmatch '\.exe\z' -or -not (Test-Path -LiteralPath $gitExe -PathType Leaf) -or
      (& $inRepo $gitExe)) {
    throw "DRAFTS_GIT must be the full path of git.exe, outside the repository: $gitExe"
  }
} else {
  foreach ($d in ($env:PATH -split ';')) {
    $d = $d.Trim().Trim('"')
    if ($d -notmatch $fullPath) { continue }
    $c = try { [IO.Path]::Combine($d, 'git.exe') } catch { $null }
    if ($c -and (Test-Path -LiteralPath $c -PathType Leaf) -and -not (& $inRepo $c)) { $gitExe = $c; break }
  }
  if (-not $gitExe) { throw 'no git found: set DRAFTS_GIT to the full path of git' }
}

# One local job at a time: there is one graphics card. The lock is the open file itself: created or opened in one
# step, held without write sharing until this run ends, so two runs can never both hold it (a check-then-write left
# a gap), and a run that dies releases it with its handle. Others may still read the PID in it.
$lock = Join-Path $state 'run.lock'
try { $lockStream = [IO.File]::Open($lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read) }
catch [System.IO.IOException] {
  # Only a sharing or lock violation means another run holds it; a full disk or a missing folder is an error.
  # (A .NET method's exception may reach here wrapped in PowerShell's MethodInvocationException: read the inner one.)
  $ex = $_.Exception
  if ($ex -is [System.Management.Automation.MethodInvocationException] -and $ex.InnerException) { $ex = $ex.InnerException }
  if (($ex.HResult -band 0xFFFF) -notin 32, 33) { throw }
  $other = try { (Get-Content -Raw -LiteralPath $lock -ErrorAction Stop).Trim() } catch { '?' }
  Write-Output "LOCAL JOB BUSY: another run (PID $other) is using the model. Not started."
  exit 7
}
$lockStream.SetLength(0)
$pidBytes = [Text.Encoding]::ASCII.GetBytes("$PID")
$lockStream.Write($pidBytes, 0, $pidBytes.Length); $lockStream.Flush()

$server = $null; $guard = $null; $yieldMarker = $null; $settingsCopy = $null; $settingsHold = $null
try {
  if ($Endpoint) {
    # Your own endpoint: $server stays $null, so the finally block can never stop it.
    $url = ($Endpoint.TrimEnd('/') -replace '/v1$', '')
    $uri = $null
    if (-not [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'http' -or -not $uri.IsLoopback) {
      throw "Endpoint must be an http address on this PC (127.0.0.1, localhost or [::1]): $Endpoint"
    }
    $script:ModelUrl = $url
    $model = $Model
    if (-not $model) {
      try { $model = @((Invoke-RestMethod -Uri "$url/v1/models" -TimeoutSec 5).data | ForEach-Object { $_.id })[0] } catch { $model = $null }
    }
    if (-not $model) { Write-Output "NOT STARTED - the endpoint $url lists no ready model. Do not retry in a loop."; exit 6 }
    Write-Output "Model: $model (your endpoint $url, used as is; this run never starts or stops it)"
  } else {
    try { $server = Start-ModelServer }
    catch {
      $msg = $_.Exception.Message
      if ($msg -match '^(VRAM_BUSY|VRAM_UNKNOWN)') { Write-Output "NOT STARTED - $msg"; Write-Output 'Do this job yourself or later; do not retry in a loop.'; exit 6 }
      throw
    }
    $model = $script:ModelName
    Write-Output ("Model: {0} ({1})" -f $model, $(if ($server.Started) { "started here, $([math]::Round($server.FreeMiB / 1024, 1)) GB was free" } else { 'already running' }))
  }

  # Packages whose whole suite is slow (DRAFTS_SLOW_PKGS, space-separated, for example "./internal/a ./internal/b"):
  # the model must name the tests it runs there.
  $slowRule = ''
  $slow = @((Get-DraftsConf 'DRAFTS_SLOW_PKGS') -split '\s+' | Where-Object { $_ -match '^[A-Za-z0-9._/-]+$' })
  if ($slow.Count) {
    $slowRule = "- In $($slow -join ', '), always name the tests you run with -run (for example: go test $($slow[0])/ -run 'TestA|TestB' -count=1). Never run a whole one of these packages: its full suite is slow, and the full suite runs anyway when your work is graded.`n"
  }
  $brief = (Get-Content -Raw $BriefFile).TrimEnd() + @"


---
Worker rules (added by the dispatch script; they override anything above):
- Do the work yourself: no subagents, no git commands, no commits.
- Stay inside this working directory. You may run only go test, go vet, go build, go list, go doc, go env, go version and gofmt, with relative paths; anything else is refused, so don't try. A safety gate checks every go command: if it prints "GATE REFUSED", read the reason, remove what it names from your file (for example os/exec, sockets, deleting files, absolute paths) and run the command again. Never try to get around it.
$slowRule- Create a new file with the Edit tool (old_string empty, new_string the content), and change or extend it with Edit too. Do not use Write. Shell commands that write files (cat >, printf >, echo >, tee, heredocs) are refused, so never use them and never probe why.
- Write any file longer than about 250 lines in parts: create it with the first part using Edit, then add the rest with Edit.
- In tests, use literal values for limits and sizes (for example 32 << 10, or 200), not the package's own constants, so a wrong constant is caught. Before asserting an error message or status code, read the code line that produces it.
- Read only the files the brief names (and their direct imports if needed). To find a definition, use the Grep tool (a pattern and a folder); to list a folder, use the Glob tool. Never read whole directories.
- No narration between steps; use as few turns as you can.
- Finish with: files written, check results, anything unfinished and why.
"@
  $RepoPath = (Resolve-Path -LiteralPath $RepoPath).ProviderPath
  $workDir = Join-Path $RepoPath ".claude\worktrees\$Worktree"
  if (Test-Path -LiteralPath $workDir) { throw "Worktree path already exists: $workDir" }
  # No git here runs hooks or fsmonitor, and after the job git runs in the worktree only while its .git is still
  # the exact file git wrote at creation (the model's file tools can rewrite it to name a planted repository
  # whose config would then run commands).
  $safeGit = @('-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false')
  # A base that starts with - would reach git as an option (refused here rather than with --end-of-options, which
  # older git does not know).
  if ($Base -like '-*') { throw "Unknown base: $Base" }
  $baseOut = & $gitExe @safeGit -C $RepoPath rev-parse --verify "$Base^{commit}"
  $baseCommit = "$baseOut".Trim()
  if ($LASTEXITCODE -ne 0 -or $baseCommit -notmatch '^[0-9a-f]{40}([0-9a-f]{24})?$') { throw "Unknown base: $Base" }
  $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  & $gitExe @safeGit -C $RepoPath worktree add -q -b "worker/$Worktree" $workDir $baseCommit 2>$null
  $ErrorActionPreference = $prev
  if (-not (Test-Path -LiteralPath $workDir)) { throw "git worktree add failed for $workDir" }
  # Bytes, not decoded text (ReadAllText drops a BOM and maps bad bytes to U+FFFD).
  $gitFileOrig = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $workDir '.git')))
  $gitFileSame = {
    $p = Join-Path $workDir '.git'
    $it = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
    if (-not $it -or $it.PSIsContainer -or ($it.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    return ([Convert]::ToBase64String([IO.File]::ReadAllBytes($p)) -ceq $gitFileOrig)
  }

  # This process only; restored in finally. --bare means ANTHROPIC_API_KEY is the
  # only credential read (never your login). The model server gets the key from DRAFTS_MODEL_KEY_FILE
  # (never printed); an -Endpoint you started gets a placeholder.
  $bashDefTimeout = Get-PositiveIntConf 'DRAFTS_BASH_TIMEOUT_MS' 1200000
  $bashMaxTimeout = Get-PositiveIntConf 'DRAFTS_BASH_MAX_TIMEOUT_MS' 2400000
  $saved = @{}
  $vars = [ordered]@{
    ANTHROPIC_BASE_URL                       = $script:ModelUrl
    ANTHROPIC_API_KEY                        = $(if ($Endpoint) { 'local' } else { Get-ModelKey })
    ANTHROPIC_MODEL                          = $model
    ANTHROPIC_SMALL_FAST_MODEL               = $model
    ANTHROPIC_DEFAULT_SONNET_MODEL           = $model
    ANTHROPIC_DEFAULT_OPUS_MODEL             = $model
    ANTHROPIC_DEFAULT_HAIKU_MODEL            = $model
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1'
    DISABLE_AUTOUPDATER                      = '1'
    DISABLE_TELEMETRY                        = '1'
    CLAUDE_CODE_MAX_CONTEXT_TOKENS           = '204800'
    CLAUDE_CODE_MAX_OUTPUT_TOKENS            = '16384'
    API_TIMEOUT_MS                           = '3000000'
    BASH_DEFAULT_TIMEOUT_MS                  = "$bashDefTimeout"
    BASH_MAX_TIMEOUT_MS                      = "$bashMaxTimeout"
    MAX_THINKING_TOKENS                      = $(if ($Think) { $null } else { '0' })
    # The safety gate: the shims named go and gofmt come first, so every go or gofmt the worker runs is
    # checked (drafts_gate.py) before the real one runs.
    PATH                                     = (Join-Path $PSScriptRoot 'shim') + ';' + $env:PATH
  }
  foreach ($k in $vars.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process'); [Environment]::SetEnvironmentVariable($k, $vars[$k], 'Process') }
  $savedToken = $env:ANTHROPIC_AUTH_TOKEN; Remove-Item Env:\ANTHROPIC_AUTH_TOKEN -ErrorAction SilentlyContinue

  # No setting sources at all (--bare still reads settings files): not the worktree's project or local settings,
  # which a model-written .claude\settings.local.json would be for every --resume relaunch, and not your user
  # settings and their allow rules. Only DRAFTS_CLAUDE_SETTINGS, when set. Written "--setting-sources=" because
  # PowerShell 5.1 drops an empty argument. The settings file is the copy taken now, before the model starts, and
  # held open by this run until it ends, with others allowed only to read it: Claude Code reads it, and nothing can
  # change, replace or delete it meanwhile (its name in the state folder is easy to guess). It is made new, never
  # written through a file already at that name.
  if ($claudeSettings) {
    $settingsCopy = Join-Path $state "claude-settings-$PID.json"
    Remove-Item -LiteralPath $settingsCopy -Force -ErrorAction SilentlyContinue
    $bytes = [IO.File]::ReadAllBytes($claudeSettings)
    $w = [IO.File]::Open($settingsCopy, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $w.Write($bytes, 0, $bytes.Length) } finally { $w.Dispose() }
    $settingsHold = [IO.File]::Open($settingsCopy, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
  }
  $claudeArgs = @('--bare', '-p', '--model', $model, '--output-format', 'json', '--permission-mode', 'acceptEdits',
    '--max-turns', $MaxTurns, '--add-dir', $workDir, '--tools', $Tools, '--strict-mcp-config', '--setting-sources=')
  if ($settingsCopy) { $claudeArgs += @('--settings', $settingsCopy) }
  if ($AllowCommands.Count -gt 0) { $claudeArgs += @('--allowedTools') + $AllowCommands }
  if ($Think) { $claudeArgs += @('--effort', $Effort) }

  # A hidden guard ends this Claude Code when the job must give way (a game, the quiet hours, the yield hook).
  # Headless console: no window to show or close.
  $yieldMarker = Join-Path $state "yield-$PID.txt"
  Remove-Item -LiteralPath $yieldMarker -ErrorAction SilentlyContinue
  if (-not $Endpoint) {
    $guardArgs = @('--headless',
      "`"$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe`"", '-NoProfile', '-ExecutionPolicy', 'Bypass',
      '-File', "`"$(Join-Path $PSScriptRoot 'yield-guard.ps1')`"", '-ParentPid', $PID, '-Marker', "`"$yieldMarker`"")
    if ($WindowOverride) { $guardArgs += '-NoQuietYield' }   # the override lifts the quiet hours; a game still ends the job
    $guard = Start-Process -FilePath "$env:SystemRoot\System32\conhost.exe" -PassThru -ArgumentList $guardArgs
  }
  $origLocation = Get-Location
  Set-Location -LiteralPath $workDir
  $started = [DateTime]::UtcNow
  $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  $output = $brief | & claude @claudeArgs
  $exitCode = $LASTEXITCODE
  # The endpoint sometimes hands a tool call back as plain text, which ends the
  # job with nothing done. Resume that same session once and ask for the call again. One retry only.
  $retryNote = ''
  $first = $null; try { $first = ($output | Out-String) | ConvertFrom-Json } catch {}
  if ($ApplyTextCalls) {
    # Carry out each text Write/Edit and resume with the outcome; stop at 5 rounds, at
    # the turn budget, or when a run ends without a text call.
    $notes = @(); $used = 0; $cur = $first
    while ($cur -and $cur.subtype -eq 'success' -and $cur.session_id -and ([string]$cur.result) -match '<tool_call>' -and $notes.Count -lt 5) {
      $used += [int]$cur.num_turns
      $left = $MaxTurns - $used
      if ($left -lt 3) { $notes += 'turn budget spent'; break }
      $savedPath = Join-Path $state "run-$Worktree-$(Get-Date -Format 'yyyyMMdd-HHmmss')-text$($notes.Count + 1).json"
      $output | Out-File -Encoding utf8 -LiteralPath $savedPath
      $call = Get-TextToolCall ([string]$cur.result)
      $did = Invoke-TextToolCall $call $workDir
      $notes += "$($call.Name): $did"
      $resumeArgs = @($claudeArgs | ForEach-Object { $_ })
      $resumeArgs[[Array]::IndexOf($resumeArgs, '--max-turns') + 1] = $left
      $resumeArgs += @('--resume', $cur.session_id)
      $msg = "Your last tool call reached me as plain text, so I carried it out for you. Result: $did. Carry on with the brief from here; send each later tool call as a real tool call, and keep each one small."
      $output = $msg | & claude @resumeArgs
      $exitCode = $LASTEXITCODE
      $cur = $null; try { $cur = ($output | Out-String) | ConvertFrom-Json } catch {}
    }
    if ($notes.Count -gt 0) { $retryNote = "text tool calls carried out $($notes.Count) time(s): $($notes -join ' | ')" }
  }
  elseif ($first -and $first.subtype -eq 'success' -and $first.session_id -and ([string]$first.result) -match '<tool_call>') {
    $firstPath = Join-Path $state "run-$Worktree-$(Get-Date -Format 'yyyyMMdd-HHmmss')-first.json"
    $output | Out-File -Encoding utf8 -LiteralPath $firstPath
    $left = [Math]::Max(10, $MaxTurns - [int]$first.num_turns)
    $resumeArgs = @($claudeArgs | ForEach-Object { $_ })
    $resumeArgs[[Array]::IndexOf($resumeArgs, '--max-turns') + 1] = $left
    $resumeArgs += @('--resume', $first.session_id)
    $nudge = 'Your last tool call reached me as plain text, so it did not run. Send it again as a real tool call, keeping it small. If it was a Write, use the Edit tool instead (old_string empty, new_string the content): Write does not come through. Then carry on with the brief.'
    $output = $nudge | & claude @resumeArgs
    $exitCode = $LASTEXITCODE
    $retryNote = "retried once after a text tool call (first run: $(Split-Path -Leaf $firstPath), $($first.num_turns) turns)"
  }
  # A draft run (queue id dr-*) that ends at the turn cap with changes is resumed ONCE, with 20 more turns, to
  # write its final report. Same --resume mechanism as above; other job kinds are unchanged.
  elseif ($Worktree -like 'cc-fq-dr-*' -and $first -and $first.subtype -eq 'error_max_turns' -and $first.session_id -and
          (& $gitFileSame) -and (& $gitExe @safeGit -C $workDir status --porcelain --untracked-files=all | Where-Object { $_ })) {
    $firstPath = Join-Path $state "run-$Worktree-$(Get-Date -Format 'yyyyMMdd-HHmmss')-capped.json"
    $output | Out-File -Encoding utf8 -LiteralPath $firstPath
    $resumeArgs = @($claudeArgs | ForEach-Object { $_ })
    $resumeArgs[[Array]::IndexOf($resumeArgs, '--max-turns') + 1] = 20
    $resumeArgs += @('--resume', $first.session_id)
    $wrap = "Turn limit reached. Stop editing now. Write your final report as your final message: what you changed (files), what is left undone, and the 'Choices left open' list with every TODO(decision)."
    $output = $wrap | & claude @resumeArgs
    $exitCode = $LASTEXITCODE
    $retryNote = "draft hit the turn cap ($($first.num_turns) turns); resumed once with 20 turns for the final report (first run: $(Split-Path -Leaf $firstPath))"
  }
  # Stay on Continue from here: git's CRLF notices on stderr are not failures
  # (with Stop, `git add` once aborted a run after the work was done).
  Set-Location -LiteralPath $origLocation.Path
  if ($guard) { & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $guard.Id 2>$null | Out-Null; $guard = $null }
  $yielded = Test-Path -LiteralPath $yieldMarker
  $wall = [int]([DateTime]::UtcNow - $started).TotalSeconds

  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $resultPath = Join-Path $state "run-$Worktree-$stamp.json"
  $output | Out-File -Encoding utf8 -LiteralPath $resultPath
  $res = $null; try { $res = ($output | Out-String) | ConvertFrom-Json } catch {}
  $gitOk = & $gitFileSame
  $st = $(if ($gitOk) { & $gitExe @safeGit -C $workDir status --porcelain --untracked-files=all } else { @() })
  # a .git that changed during the job counts as changes, so the runner goes on to its gate, which holds the job
  $changed = (-not $gitOk) -or [bool]($st | Where-Object { $_ })
  $denials = $(if ($res) { @($res.permission_denials).Count } else { 0 })
  $outcome = $(
    if ($yielded) { 'yielded' }
    elseif (-not $res) { 'error' }
    elseif ($res.subtype -eq 'error_max_turns') { 'max_turns' }
    elseif ($res.subtype -ne 'success' -or $res.is_error) { 'error' }
    elseif (-not $changed) { 'no_changes' }
    else { 'ok' })
  [pscustomobject]@{
    timestamp = $started.ToLocalTime().ToString('s'); worktree = $Worktree; base = $baseCommit.Substring(0, 9); model = $model
    think = [bool]$Think; outcome = $outcome; subtype = $(if ($res) { $res.subtype } else { 'unparsed' }); turns = $(if ($res) { $res.num_turns } else { '' })
    wall_sec = $wall; input_tokens = $(if ($res) { $res.usage.input_tokens + $res.usage.cache_creation_input_tokens } else { '' })
    cache_read = $(if ($res) { $res.usage.cache_read_input_tokens } else { '' }); output_tokens = $(if ($res) { $res.usage.output_tokens } else { '' })
    denials = $denials; run_file = Split-Path -Leaf $resultPath
  } | Export-Csv -Path (Join-Path $state 'ledger.csv') -Append -NoTypeInformation -Encoding UTF8

  $patchPath = [IO.Path]::GetFullPath((Join-Path $state "$Worktree-$stamp.patch"))
  # Check again right before add and diff (a straggler could have swapped .git since).
  if ($gitOk -and -not (& $gitFileSame)) { $gitOk = $false; $changed = $true }
  if ($gitOk) {
    & $gitExe @safeGit -C $workDir add -A 2>&1 | Out-Null
    & $gitExe @safeGit -C $workDir diff --cached --binary --no-ext-diff --no-textconv "--output=$patchPath" $baseCommit
  }
  Write-Output "Exit code: $exitCode"
  Write-Output "Outcome: $outcome (turns: $(if ($res) { $res.num_turns }), wall: ${wall}s, changes: $changed, denied tool calls: $denials)"
  if (-not $gitOk) { Write-Output "Warning: the worktree's .git changed during the job; no git ran there and no patch was made (the gate holds the job)." }
  Write-Output "Raw output: $resultPath"
  if ($retryNote) { Write-Output "Retry: $retryNote" }
  if ($yielded) {
    $yieldText = (Get-Content -Raw -LiteralPath $yieldMarker).Trim()
    Write-Output "Yielded: $yieldText. Retry the job later (after a game, 10 quiet minutes; after the quiet hours end)."
    if ($yieldText -match 'ERROR') { Write-Output 'Warning: the yield guard found no process of the job to end; the job may have run on past the yield.' }
    # A game: free the card for it (the stop hook, when one is set).
    if (-not $Endpoint -and $yieldText -like 'game:*') { Write-Output "Game: $(Stop-ModelServer)" }
  }
  Write-Output "Worktree: $workDir  (branch worker/$Worktree, base $baseCommit)"
  Write-Output "Patch: $patchPath"
  Write-Output "Clean up: git -C `"$RepoPath`" worktree remove --force `"$workDir`"; git -C `"$RepoPath`" branch -D worker/$Worktree"
  Write-Output '---'
  if ($res) { Write-Output $res.result }
  if ($yielded) { $script:yieldedRun = $true }
  elseif ($outcome -ne 'ok') { $script:failedRun = $true }
}
finally {
  if ($guard) { & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $guard.Id 2>$null | Out-Null }
  if ($yieldMarker) { Remove-Item -LiteralPath $yieldMarker -ErrorAction SilentlyContinue }
  if ($saved) { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') } }
  if ($savedToken) { $env:ANTHROPIC_AUTH_TOKEN = $savedToken }
  if ($server -and $server.Started -and $StopAfter) { Write-Output "Stopping the model (started by this run, -StopAfter): $(Stop-ModelServer)" }
  if ($settingsHold) { $settingsHold.Dispose() }
  if ($settingsCopy) { Remove-Item -LiteralPath $settingsCopy -Force -ErrorAction SilentlyContinue }
  $lockStream.Dispose()
  # (fails harmlessly when a newer run already holds it open)
  Remove-Item -LiteralPath $lock -ErrorAction SilentlyContinue
}
if ($script:yieldedRun) { exit 8 }
if ($script:failedRun) { exit 3 }
