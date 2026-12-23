#!/usr/bin/env bash
# deploy-kit.sh - copy the remote job kit to DRAFTS_REMOTE_JOB_ROOT/kit on DRAFTS_REMOTE_JOB_HOST (see README.md).
#   deploy-kit.sh            copy, compare SHA-256 on both sides, say what changed, then swap the new kit in
#   deploy-kit.sh --check    only compare the remote kit with this one (no copy)
# The kit: run-model-task.ps1 and its helpers, the gate, the shims, the lists and remote-job.ps1. It never copies
# a key or a .env file. The new kit goes to a new folder (kit-new-<stamp>) and is renamed to kit only after every
# file matched, so a job never sees half a kit; it refuses while a remote job is running. Your own settings file on
# the remote, <root>/drafts.env, is copied into the new kit there (on the remote; it never passes through here).
# Exit: 0 deployed (or, with --check, the same); 2 wrong use; 3 failed or different; 6 a remote job is running.
set -u
set -o pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TOOLS=$(cd "$HERE/.." && pwd)
usage() { echo "deploy-kit: $*"; exit 2; }
CHECK=0
for a in "$@"; do case $a in --check) CHECK=1 ;; *) usage "usage: deploy-kit.sh [--check]" ;; esac; done
if [ -f "$TOOLS/drafts-env.sh" ]; then
  . "$TOOLS/drafts-env.sh"
  load_drafts_env "$TOOLS" 2>/dev/null
fi
HOST=${DRAFTS_REMOTE_JOB_HOST:-}
RROOT=${DRAFTS_REMOTE_JOB_ROOT:-}
[ -n "$HOST" ] || usage "remote jobs are off: DRAFTS_REMOTE_JOB_HOST is not set"
re_host='^[A-Za-z0-9._-]+$'
{ [[ $HOST =~ $re_host ]] && [[ $HOST != -* ]]; } || usage "DRAFTS_REMOTE_JOB_HOST must be an ssh host alias (letters, digits, . _ -; not starting with -)"
re_root='^[A-Za-z]:(/[A-Za-z0-9._-]+)+$'
re_dots='(^|/)[.]+(/|$)'
re_enddot='[.](/|$)'
{ [[ $RROOT =~ $re_root ]] && ! [[ $RROOT =~ $re_dots ]] && ! [[ $RROOT =~ $re_enddot ]]; } ||
  usage "DRAFTS_REMOTE_JOB_ROOT must be an absolute Windows folder like C:/name/name (letters, digits, . _ -; no . or .. part)"
PYN=${DRAFTS_REMOTE_JOB_PYTHON:-${DRAFTS_PYTHON:-python3}}
PY=$(command -v "$PYN" 2>/dev/null) || usage "no Python 3 (DRAFTS_REMOTE_JOB_PYTHON or DRAFTS_PYTHON)"
command -v timeout > /dev/null 2>&1 || usage "the timeout command is missing"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/deploy-kit.XXXXXX") || usage "mktemp failed"
trap 'rm -rf "$TMP"' EXIT
STAMP=$(date +%Y%m%d%H%M%S)
[[ $STAMP =~ ^[0-9]{14}$ ]] || usage "bad date"

# ---------- the kit, staged here: an explicit list, nothing else ----------
STAGE=$TMP/kit
mkdir -p "$STAGE/shim" "$STAGE/lists"
for f in run-model-task.ps1 drafts-server.ps1 textcall.ps1 yield-guard.ps1 wait-window.ps1 drafts_gate.py drafts-env.sh \
         shim/go shim/gofmt; do
  [ -f "$TOOLS/$f" ] || usage "missing $TOOLS/$f"
  cp "$TOOLS/$f" "$STAGE/$f" || usage "cannot copy $f"
done
for f in "$TOOLS"/lists/*.txt; do [ -f "$f" ] && cp "$f" "$STAGE/lists/"; done
cp "$HERE/remote-job.ps1" "$STAGE/remote-job.ps1" || usage "cannot copy remote-job.ps1"
# A second guard: no settings file, key or token ever goes.
bad=$(cd "$STAGE" && find . -type f | grep -i -E '(\.env$|key|token|_private|secret|\.pem$)' | head -1)
[ -z "$bad" ] || usage "refused: the kit holds $bad"
# shellcheck disable=SC2016
"$PY" -I -c '
import hashlib, os, sys
top = sys.argv[1]
rows = []
for d, _, files in os.walk(top):
    for n in files:
        p = os.path.join(d, n)
        rel = os.path.relpath(p, top).replace(os.sep, "/")
        rows.append("%s %s" % (hashlib.sha256(open(p, "rb").read()).hexdigest(), rel))
sys.stdout.write("".join(r + chr(10) for r in rows))
' "$STAGE" > "$TMP/local.raw" || usage "cannot hash the kit"
LC_ALL=C sort -k2 "$TMP/local.raw" > "$TMP/local.sums"

# ---------- remote calls: fixed PowerShell text with validated values only, as -EncodedCommand ----------
SSHO=(-q -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
enc() { "$PY" -I -c 'import base64, sys; sys.stdout.write(base64.b64encode(sys.stdin.read().encode("utf-16-le")).decode("ascii"))'; }
rps() {  # $1 seconds, $2 PowerShell text with @ROOT@ and @STAMP@
  local c=${2//@ROOT@/$RROOT}
  c=${c//@STAMP@/$STAMP}
  timeout "$1" ssh "${SSHO[@]}" "$HOST" "powershell -NoProfile -NonInteractive -EncodedCommand $(printf '%s' "$c" | enc)" \
    < /dev/null 2>> "$TMP/ssh.err" | awk '{ sub(/[[:cntrl:]]+$/, ""); print }'
}
HELPERS=""
IFS= read -r -d '' HELPERS <<'EOF' || true
$ErrorActionPreference = 'Continue'; $ProgressPreference = 'SilentlyContinue'
$r = [IO.Path]::GetFullPath('@ROOT@')
function Get-Busy {
  $j = Join-Path $r 'jobs'
  if (-not (Test-Path -LiteralPath $j)) { return '' }
  foreach ($d in @(Get-ChildItem -LiteralPath $j -Directory -ErrorAction SilentlyContinue)) {
    $pf = Join-Path $d.FullName 'pid'
    if ((Test-Path -LiteralPath (Join-Path $d.FullName 'done')) -or -not (Test-Path -LiteralPath $pf)) { continue }
    $t = "$(Get-Content -LiteralPath $pf -TotalCount 1)".Trim()
    if ($t -notmatch '^(\d{1,9}) (\d{1,19})\z') { continue }
    $id = [int]$Matches[1]; $ticks = [long]$Matches[2]
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($p) { try { if ($p.StartTime.ToUniversalTime().Ticks -eq $ticks) { return $d.Name } } catch {} }
  }
  return ''
}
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
  } else { $it.Attributes = [IO.FileAttributes]::Normal; [IO.File]::Delete($it.FullName) }
}
function Get-Sums([string]$k) {
  if (Test-Path -LiteralPath $k) {
    $k = [IO.Path]::GetFullPath($k).TrimEnd('\')
    Get-ChildItem -LiteralPath $k -Recurse -File -Force | Where-Object { $_.Name -ne 'drafts.env' -and $_.Name -ne 'gate.log' } | ForEach-Object {
      $h = (Get-FileHash -Algorithm SHA256 -LiteralPath $_.FullName).Hash.ToLower()
      'RJ-SUM ' + $h + ' ' + $_.FullName.Substring($k.Length + 1).Replace('\', '/')
    }
  }
  'RJ-SUMS END'
}
EOF
[ -n "$HELPERS" ] || usage "internal: no remote helper text"
sums() {  # $1 folder name under the root -> "sha rel" lines sorted by path; fails without the end line
  local o
  o=$(rps 300 "$HELPERS
Get-Sums (Join-Path \$r '$1')")
  printf '%s\n' "$o" | grep -q '^RJ-SUMS END$' || return 1
  printf '%s\n' "$o" | grep -a -E '^RJ-SUM [0-9a-f]{64} ' | cut -c8- | LC_ALL=C sort -k2
}
changes() {  # $1 old sums, $2 new sums: what changed, as lines
  awk 'NR == FNR { old[$2] = $1; next } { seen[$2] = 1; if (!($2 in old)) print "  new:     " $2; else if (old[$2] != $1) print "  changed: " $2 }
       END { for (p in old) if (!(p in seen)) print "  removed: " p }' "$1" "$2"
}

sums kit > "$TMP/old.sums" || { echo "deploy-kit: no answer from $HOST"; exit 3; }
if [ $CHECK = 1 ]; then
  d=$(changes "$TMP/old.sums" "$TMP/local.sums")
  if [ -z "$d" ]; then echo "deploy-kit: the remote kit matches this one ($(wc -l < "$TMP/local.sums" | tr -d ' ') files)"; exit 0; fi
  echo "deploy-kit: the remote kit differs from this one:"; echo "$d"; exit 3
fi

busy=$(rps 60 "$HELPERS
\$b = Get-Busy; if (\$b) { 'RJ-BUSY yes ' + \$b } else { 'RJ-BUSY no' }" | grep -a -m1 '^RJ-BUSY ')
case $busy in
  "RJ-BUSY no") ;;
  "RJ-BUSY yes"*) echo "deploy-kit: a remote job is running; not deployed (try again when it ends)"; exit 6 ;;
  *) echo "deploy-kit: no answer from $HOST"; exit 3 ;;
esac
mk=$(rps 60 "$HELPERS
New-Item -ItemType Directory -Force -Path \$r | Out-Null; if (Test-Path -LiteralPath (Join-Path \$r 'kit-new-@STAMP@')) { 'RJ-MK exists' } else { 'RJ-MK ok' }" | grep -a -m1 '^RJ-MK ')
[ "$mk" = "RJ-MK ok" ] || { echo "deploy-kit: cannot prepare $RROOT on $HOST"; exit 3; }
if ! timeout 1800 scp "${SSHO[@]}" -r "$STAGE" "$HOST:$RROOT/kit-new-$STAMP" < /dev/null > /dev/null 2>> "$TMP/scp.err"; then
  echo "deploy-kit: the copy to $HOST failed"
  rps 300 "$HELPERS
Remove-Tree (Join-Path \$r 'kit-new-@STAMP@')" > /dev/null
  exit 3
fi
sums "kit-new-$STAMP" > "$TMP/new.sums" || { echo "deploy-kit: no answer from $HOST"; exit 3; }
if ! diff "$TMP/local.sums" "$TMP/new.sums" > "$TMP/diff.out"; then
  echo "deploy-kit: the copies on $HOST differ from these; not deployed:"
  head -20 "$TMP/diff.out"
  rps 300 "$HELPERS
Remove-Tree (Join-Path \$r 'kit-new-@STAMP@')" > /dev/null
  exit 3
fi

# The swap: your <root>/drafts.env (and the gate's log, when it lives in the kit) go into the new kit on the
# remote; then kit -> kit-old-<stamp>, kit-new-<stamp> -> kit (put back if the second rename fails), old one removed.
sw=$(rps 300 "$HELPERS
\$n = Join-Path \$r 'kit-new-@STAMP@'; \$k = Join-Path \$r 'kit'; \$o = Join-Path \$r 'kit-old-@STAMP@'
\$b = Get-Busy; if (\$b) { 'RJ-DEPLOY BUSY'; exit 0 }
try {
  \$s = Join-Path \$r 'drafts.env'; if (Test-Path -LiteralPath \$s -PathType Leaf) { Copy-Item -LiteralPath \$s -Destination (Join-Path \$n 'drafts.env') -Force -ErrorAction Stop }
  \$g = Join-Path \$k 'gate.log'; if (Test-Path -LiteralPath \$g -PathType Leaf) { Copy-Item -LiteralPath \$g -Destination (Join-Path \$n 'gate.log') -Force -ErrorAction Stop }
  if (Test-Path -LiteralPath \$k) { Rename-Item -LiteralPath \$k -NewName 'kit-old-@STAMP@' -ErrorAction Stop }
  try { Rename-Item -LiteralPath \$n -NewName 'kit' -ErrorAction Stop }
  catch { if (Test-Path -LiteralPath \$o) { Rename-Item -LiteralPath \$o -NewName 'kit' }; throw }
} catch { 'RJ-DEPLOY FAIL ' + ((\$_.Exception.Message -replace '[^A-Za-z0-9 ._:/()=,-]', ' ').Trim()); exit 0 }
try { if (Test-Path -LiteralPath \$o) { Remove-Tree \$o } } catch { 'RJ-DEPLOY NOTE the old kit could not be removed: kit-old-@STAMP@' }
if (-not (Test-Path -LiteralPath (Join-Path \$k 'drafts.env'))) { 'RJ-DEPLOY NOTE no drafts.env in the root: write <root>/drafts.env (README.md)' }
'RJ-DEPLOY OK'")
printf '%s\n' "$sw" | grep -a '^RJ-DEPLOY NOTE ' | cut -c16- | sed 's/^/deploy-kit: /'
case $(printf '%s\n' "$sw" | grep -a -m1 -E '^RJ-DEPLOY (OK|BUSY|FAIL)') in
  "RJ-DEPLOY OK") ;;
  "RJ-DEPLOY BUSY") echo "deploy-kit: a remote job started meanwhile; not deployed (kit-new-$STAMP left on the remote)"; exit 6 ;;
  *) echo "deploy-kit: the swap failed: $(printf '%s\n' "$sw" | grep -a -m1 '^RJ-DEPLOY FAIL' | cut -c16- | cut -c1-200)"; exit 3 ;;
esac
d=$(changes "$TMP/old.sums" "$TMP/local.sums")
echo "deploy-kit: deployed $(wc -l < "$TMP/local.sums" | tr -d ' ') files to $HOST $RROOT/kit; all match"
if [ -n "$d" ]; then echo "$d"; else echo "  (no file changed)"; fi
exit 0
