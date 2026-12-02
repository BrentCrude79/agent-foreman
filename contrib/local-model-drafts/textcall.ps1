# Carries out a Write or Edit that the model handed back as plain text (its own
# <tool_call><function=...><parameter=...> form) when the endpoint did not turn
# it into a real tool call. Used by run-model-task.ps1 -ApplyTextCalls.
# Only Write and Edit, only inside the job's worktree, never inside .git or .claude
# and never through an 8.3 short name; any other call is left for the model to send again.

function Get-TextToolCall([string]$Text) {
  $m = [regex]::Match($Text, '(?s)<tool_call>\s*<function=([A-Za-z_]+)>(.*?)</function>')
  if (-not $m.Success) { return $null }
  $params = @{}
  foreach ($p in [regex]::Matches($m.Groups[2].Value, '(?s)<parameter=([A-Za-z_]+)>\r?\n?(.*?)\r?\n?</parameter>')) {
    $params[$p.Groups[1].Value] = $p.Groups[2].Value
  }
  [pscustomobject]@{ Name = $m.Groups[1].Value; Params = $params }
}

# Returns one line saying what happened, for the model and the log. Never throws: a path the system cannot use (a
# NUL, a name over the length limit, a character it refuses) is reported back like any other failed call, since an
# exception would end the whole run.
function Invoke-TextToolCall($Call, [string]$WorkDir) {
  try { Invoke-TextToolCallCore $Call $WorkDir }
  catch { "not carried out: the call could not be carried out ($($_.Exception.GetBaseException().GetType().Name))" }
}

function Invoke-TextToolCallCore($Call, [string]$WorkDir) {
  if (-not $Call) { return 'no tool call found in the text' }
  $p = $Call.Params
  $kind = $(if ($p.ContainsKey('old_string') -and $p.ContainsKey('new_string')) { 'Edit' }
            elseif ($p.ContainsKey('content')) { 'Write' } else { '' })
  if ($Call.Name -notin @('Write', 'Edit') -or -not $kind) {
    return "not carried out: only Write and Edit are carried out from text (this was $($Call.Name))"
  }
  $raw = [string]$p['file_path']
  if (-not $raw) { return "not carried out: $kind has no file_path" }
  # A colon past the drive names an NTFS stream or index (.claude::$INDEX_ALLOCATION\settings.json is .claude\...).
  if ($raw.Trim() -replace '^[A-Za-z]:', '' -match ':') {
    return "not carried out: $raw is outside the job's worktree, inside .git or .claude, or names an 8.3 short name or a stream"
  }
  $root = [IO.Path]::GetFullPath($WorkDir).TrimEnd('\') + '\'
  $full = $(if ([IO.Path]::IsPathRooted($raw.Trim())) { [IO.Path]::GetFullPath($raw.Trim()) } else { [IO.Path]::GetFullPath((Join-Path $root $raw.Trim())) })
  # Never .git, never .claude (a settings file there would be loaded by the --resume relaunch), and no part with an
  # 8.3 short name (GIT~1, CLAUDE~1), which GetFullPath does not expand. -match ignores case.
  if (-not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase) -or
      $full.Substring($root.Length) -match '(^|\\)(\.git[. ]*|\.claude[. ]*|[^\\]*~\d[^\\]*)(\\|$)') {
    return "not carried out: $raw is outside the job's worktree, inside .git or .claude, or names an 8.3 short name"
  }
  $rel = $full.Substring($root.Length)
  # A Windows device name in any part (con, aux.go, com1\x) opens the device, not a file in the worktree.
  if ($rel -match '(^|\\)(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³]|conin\$|conout\$) *(\.[^\\]*)?(\\|\z)') {
    return "not carried out: $rel names a Windows device (con, prn, aux, nul, com1-9, lpt1-9)"
  }
  # A junction or link inside the worktree could lead out of it.
  $probe = $full
  while ($probe.Length -gt $root.Length) {
    if ((Test-Path -LiteralPath $probe) -and ((Get-Item -LiteralPath $probe -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      return "not carried out: $rel goes through a link"
    }
    $probe = Split-Path -Parent $probe
  }
  $utf8 = New-Object Text.UTF8Encoding $false
  # A folder at the path, or a file the system will not open, is reported back like any other failed call: an
  # exception here would end the whole run (the caller runs with ErrorAction Stop).
  if (Test-Path -LiteralPath $full -PathType Container) { return "not carried out: $rel is a folder" }
  if ($kind -eq 'Write') {
    $body = [string]$p['content']
    if (-not $body.EndsWith("`n")) { $body += "`n" }
    $dir = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return "not carried out: the folder of $rel does not exist" }
    try { [IO.File]::WriteAllText($full, $body, $utf8) } catch { return "Write failed: $rel could not be written ($($_.Exception.GetBaseException().GetType().Name))" }
    return "Write carried out: $rel now holds $(($body -split "`n").Count - 1) lines"
  }
  if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return "Edit failed: $rel does not exist (create it with Write first)" }
  try { $text = [IO.File]::ReadAllText($full, $utf8) } catch { return "Edit failed: $rel could not be read ($($_.Exception.GetBaseException().GetType().Name))" }
  $old = [string]$p['old_string']; $new = [string]$p['new_string']
  if (-not $old) { return 'Edit failed: old_string is empty' }
  $count = ([regex]::Matches($text, [regex]::Escape($old))).Count
  if ($count -eq 0) { return "Edit failed: old_string was not found in $rel" }
  $all = ([string]$p['replace_all']).Trim() -eq 'true'
  if ($count -gt 1 -and -not $all) { return "Edit failed: old_string matches $count places in $rel; make it unique" }
  $idx = $text.IndexOf($old, [StringComparison]::Ordinal)
  $text = $(if ($all) { $text.Replace($old, $new) } else { $text.Substring(0, $idx) + $new + $text.Substring($idx + $old.Length) })
  try { [IO.File]::WriteAllText($full, $text, $utf8) } catch { return "Edit failed: $rel could not be written ($($_.Exception.GetBaseException().GetType().Name))" }
  return "Edit carried out on $rel ($(if ($all) { "$count places" } else { 'one place' }))"
}
