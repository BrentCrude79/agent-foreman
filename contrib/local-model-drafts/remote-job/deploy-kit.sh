#!/usr/bin/env bash
# deploy-kit.sh - copy the remote job kit to DRAFTS_REMOTE_JOB_ROOT/kit on DRAFTS_REMOTE_JOB_HOST (see README.md).
#   deploy-kit.sh            stage, copy, compare SHA-256 on both sides, say what changed, then swap the new kit in
#   deploy-kit.sh --check    only compare the remote kit with this one (no copy)
#   deploy-kit.sh --kit-sum  only print the one SHA-256 of the staged kit (remote-job.sh passes it to every job,
#                            whose start recomputes it over <root>/kit and refuses on a difference)
# The kit: run-model-task.ps1 and its helpers, the gate, the shims, the lists and remote-job.ps1, staged here from
# an explicit list: a symbolic link, a name that looks like a settings file, key or token, or a file whose first
# bytes are a private-key header, is refused. The new kit goes to a new folder this script makes on the remote
# (kit-new-<random>; it must not exist) and is renamed to kit only after every file matched; a job never sees half
# a kit, and it refuses while a remote job holds the lock or runs. The root must hold the ownership mark
# agent-foreman-remote.txt, which the first deploy writes only into a new or empty root. Your own settings file on
# the remote, <root>/drafts.env, is copied into the new kit there (on the remote; it never passes through here).
# Every way out removes kit-new; a kit-new or kit-old that cannot be removed is a WARNING with exit 3.
# Exit: 0 deployed (or, with --check, the same); 2 wrong use; 3 failed, different or a warning; 6 a job holds the
# remote.
set -u
set -o pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TOOLS=$(cd "$HERE/.." && pwd)
usage() { echo "deploy-kit: $*"; exit 2; }
plain() { printf '%s' "$1" | LC_ALL=C tr -cd 'A-Za-z0-9 ._:/()=,-' | cut -c1-200; }
MODE=deploy
for a in "$@"; do
  case $a in
    --check) MODE=check ;;
    --kit-sum) MODE=sum ;;
    *) usage "usage: deploy-kit.sh [--check | --kit-sum]" ;;
  esac
done
[ $# -le 1 ] || usage "usage: deploy-kit.sh [--check | --kit-sum]"
if [ $MODE != sum ] && [ -f "$TOOLS/drafts-env.sh" ]; then
  . "$TOOLS/drafts-env.sh" || usage "cannot read drafts-env.sh"
  load_drafts_env "$TOOLS" 2>/dev/null || usage "cannot read drafts.env"
fi
PYN=${DRAFTS_REMOTE_JOB_PYTHON:-${DRAFTS_PYTHON:-python3}}
PY=$(command -v -- "$PYN" 2>/dev/null) || usage "no Python 3 (DRAFTS_REMOTE_JOB_PYTHON or DRAFTS_PYTHON)"
TMPB=${TMPDIR:-/tmp}
case $TMPB in /*|[A-Za-z]:/*) ;; *) usage "TMPDIR must be an absolute path" ;; esac

TMP=$(mktemp -d "${TMPB%/}/deploy-kit.XXXXXX") || usage "mktemp failed"
TMP=$(cd -- "$TMP" && pwd) || usage "mktemp failed"
NEWMADE=0; SWAPPED=0; NEW=""
trap 'exit 3' INT TERM HUP

# ---------- the kit, staged here: an explicit list, nothing else (shared with remote-job.sh by --kit-sum) ----------
STAGE=$TMP/kit
stage_kit() {
  local f n=0
  mkdir -p -- "$STAGE/shim" "$STAGE/lists" || return 1
  for f in run-model-task.ps1 drafts-server.ps1 textcall.ps1 yield-guard.ps1 wait-window.ps1 drafts_gate.py drafts-env.sh \
           shim/go shim/gofmt; do
    [ ! -L "$TOOLS/$f" ] || { echo "refused: $f is a symbolic link"; return 1; }
    [ -f "$TOOLS/$f" ] || { echo "missing $f"; return 1; }
    cp -- "$TOOLS/$f" "$STAGE/$f" || { echo "cannot copy $f"; return 1; }
  done
  [ -d "$TOOLS/lists" ] && [ ! -L "$TOOLS/lists" ] || { echo "missing the lists folder"; return 1; }
  for f in "$TOOLS"/lists/*.txt; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ ! -L "$f" ] || { echo "refused: lists/$(basename -- "$f") is a symbolic link"; return 1; }
    [ -f "$f" ] || { echo "refused: lists/$(basename -- "$f") is not a file"; return 1; }
    cp -- "$f" "$STAGE/lists/" || { echo "cannot copy lists/$(basename -- "$f")"; return 1; }
    n=$((n + 1))
  done
  [ $n -ge 1 ] || { echo "no lists/*.txt"; return 1; }
  [ ! -L "$HERE/remote-job.ps1" ] && [ -f "$HERE/remote-job.ps1" ] || { echo "missing remote-job.ps1"; return 1; }
  cp -- "$HERE/remote-job.ps1" "$STAGE/remote-job.ps1" || { echo "cannot copy remote-job.ps1"; return 1; }
  # A second guard over what was staged, then the sums: "<sha256> <path>" sorted by path, and one SHA-256 of them.
  # shellcheck disable=SC2016
  "$PY" -I -c '
import hashlib, os, re, sys
top, out = sys.argv[1], sys.argv[2]
bad_name = re.compile(r"(\.env$|key|token|_private|secret|\.pem$|id_rsa|id_ed25519|id_ecdsa)", re.I)
heads = [b"PRIVATE" + b" KEY", b"OPENSSH" + b" PRIVATE", b"PuTTY-User-Key" + b"-File", b"PGP PRIVATE" + b" KEY"]
rows = []
for d, dirs, files in os.walk(top):
    for n in dirs + files:
        p = os.path.join(d, n)
        rel = os.path.relpath(p, top).replace(os.sep, "/")
        if os.path.islink(p):
            sys.exit("refused: %s is a symbolic link" % rel)
        if not re.fullmatch(r"[A-Za-z0-9._-]+", n):
            sys.exit("refused: %s has a name with other characters" % rel)
        if n in dirs:
            continue
        if bad_name.search(rel):
            sys.exit("refused: the kit would hold %s" % rel)
        b = open(p, "rb").read()
        if len(b) > 16 * 1024 * 1024:
            sys.exit("refused: %s is over 16 MB" % rel)
        if any(h in b[:8192] for h in heads):
            sys.exit("refused: %s starts like a private key" % rel)
        rows.append((rel, hashlib.sha256(b).hexdigest()))
rows.sort()
text = "".join("%s %s%s" % (h, r, chr(10)) for r, h in rows)
open(out, "w", newline="").write(text)
print(hashlib.sha256(text.encode("ascii")).hexdigest())
' "$STAGE" "$TMP/local.sums" 2>&1
}
KITSUM=$(stage_kit) || { rm -rf -- "$TMP"; usage "$(plain "$KITSUM")"; }
[[ $KITSUM =~ ^[0-9a-f]{64}$ ]] || { rm -rf -- "$TMP"; usage "cannot sum the kit"; }
if [ $MODE = sum ]; then rm -rf -- "$TMP"; echo "$KITSUM"; exit 0; fi

HOST=${DRAFTS_REMOTE_JOB_HOST:-}
RROOT=${DRAFTS_REMOTE_JOB_ROOT:-}
[ -n "$HOST" ] || { rm -rf -- "$TMP"; usage "remote jobs are off: DRAFTS_REMOTE_JOB_HOST is not set"; }
re_host='^[A-Za-z0-9._-]+$'
{ [[ $HOST =~ $re_host ]] && [[ $HOST != -* ]] && [ ${#HOST} -le 253 ]; } ||
  { rm -rf -- "$TMP"; usage "DRAFTS_REMOTE_JOB_HOST must be an ssh host alias (letters, digits, . _ -; not starting with -)"; }
re_root='^[A-Za-z]:(/[A-Za-z0-9._-]+)+$'
re_dots='(^|/)[.]+(/|$)'
re_enddot='[.](/|$)'
re_dev='/([Cc][Oo][Nn]|[Pp][Rr][Nn]|[Aa][Uu][Xx]|[Nn][Uu][Ll]|[Cc][Oo][Mm][1-9]|[Ll][Pp][Tt][1-9])([.][^/]*)?(/|$)'
{ [[ $RROOT =~ $re_root ]] && ! [[ $RROOT =~ $re_dots ]] && ! [[ $RROOT =~ $re_enddot ]] && ! [[ $RROOT =~ $re_dev ]] &&
  [ ${#RROOT} -le 200 ]; } ||
  { rm -rf -- "$TMP"; usage "DRAFTS_REMOTE_JOB_ROOT must be an absolute Windows folder like C:/name/name (letters, digits, . _ -; no . or .. part, no part ending in a dot, no device name)"; }
command -v timeout > /dev/null 2>&1 || { rm -rf -- "$TMP"; usage "the timeout command is missing"; }
HASH=$("$PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$STAGE/remote-job.ps1")
TOKEN=$("$PY" -I -c 'import secrets; print(secrets.token_hex(16))')
NEW=kit-new-$("$PY" -I -c 'import secrets; print(secrets.token_hex(8))')
{ [[ $HASH =~ ^[0-9a-f]{64}$ ]] && [[ $TOKEN =~ ^[0-9a-f]{32}$ ]] && [[ $NEW =~ ^kit-new-[0-9a-f]{16}$ ]]; } ||
  { rm -rf -- "$TMP"; usage "no hash or random name"; }

# ---------- remote calls: fixed PowerShell text with validated values only, as -EncodedCommand ----------
SSHO=(-q -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
enc() { "$PY" -I -c 'import base64, sys; sys.stdout.write(base64.b64encode(sys.stdin.read().encode("utf-16-le")).decode("ascii"))'; }
fsize() { [ -f "$1" ] || { echo 0; return 1; }; echo $(( $(wc -c < "$1") )); }
# rcall SECONDS TEXT: one PowerShell text on the remote; its answer, control characters removed, at most 1 MB.
# Fails when ssh fails or the answer is longer.
rcall() {
  local rc
  timeout "$1" ssh "${SSHO[@]}" "$HOST" "powershell -NoProfile -NonInteractive -EncodedCommand $(printf '%s' "$2" | enc)" \
    < /dev/null 2>> "$TMP/ssh.err" | head -c 1048577 > "$TMP/ans.raw"
  rc=$?
  LC_ALL=C tr -d '\000-\010\013-\037\177' < "$TMP/ans.raw"
  [ "$rc" = 0 ] && [ "$(fsize "$TMP/ans.raw")" -le 1048576 ]
}
answer() {  # TEXT ERE: the last whole line matching ERE; two different matching lines fail
  local m
  m=$(printf '%s\n' "$1" | LC_ALL=C grep -a -E -x -e "$2") || return 1
  [ "$(printf '%s\n' "$m" | LC_ALL=C sort -u | wc -l | tr -d ' ')" = 1 ] || return 1
  printf '%s\n' "$m" | tail -n 1
}
# The kit's own remote-job.ps1 (in the folder KIT under the root), run after its SHA-256 was checked against this one.
BOOT_T=""
IFS= read -r -d '' BOOT_T <<'EOF' || true
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$f = '@ROOT@/@KIT@/remote-job.ps1'; $b = $null
try { $b = [IO.File]::ReadAllBytes($f) } catch { }
if ($null -eq $b) { 'RJ-KIT missing'; exit 5 }
$h = -join ([Security.Cryptography.SHA256]::Create().ComputeHash($b) | ForEach-Object { $_.ToString('x2') })
if ($h -ne '@HASH@') { 'RJ-KIT differs'; exit 5 }
$t = [Text.Encoding]::UTF8.GetString($b).TrimStart([char]0xFEFF)
& ([scriptblock]::Create($t)) -Verb '@VERB@' -Root '@ROOT@' -Name 'deploy' -Sha '0000000000000000000000000000000000000000' -Turns 1 -Flags '' -Token '@TOKEN@' -KitSum '@KITSUM@' -ScriptHash '@HASH@' -KitDir '@KITDIR@'
EOF
boot() {  # SECONDS KIT VERB KITDIR
  local c
  case $2 in kit|"$NEW") ;; *) return 2 ;; esac
  case $3 in kitsum|swap) ;; *) return 2 ;; esac
  case $4 in ''|"$NEW") ;; *) return 2 ;; esac
  c=${BOOT_T//@ROOT@/$RROOT}
  c=${c//@KIT@/$2}
  c=${c//@VERB@/$3}
  c=${c//@KITDIR@/$4}
  c=${c//@HASH@/$HASH}
  c=${c//@TOKEN@/$TOKEN}
  c=${c//@KITSUM@/$KITSUM}
  rcall "$1" "$c"
}
MK_T=""
IFS= read -r -d '' MK_T <<'EOF' || true
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
function Has([string]$p) { try { $null = Get-Item -LiteralPath $p -Force -ErrorAction Stop; return $true } catch { return (Test-Path -LiteralPath $p) } }
function Real([string]$p) { $i = $null; try { $i = Get-Item -LiteralPath $p -Force -ErrorAction Stop } catch { }; return [bool]($i -and $i.PSIsContainer -and (([int]$i.Attributes -band 0x400) -eq 0)) }
try {
  $r = [IO.Path]::GetFullPath('@ROOT@'); $m = Join-Path $r 'agent-foreman-remote.txt'
  if (-not (Has $r)) { [void][IO.Directory]::CreateDirectory($r) }
  if (-not (Real $r)) { 'RJ-MK FAIL the root is not a real folder'; exit 0 }
  if (-not (Has $m)) {
    if (@(Get-ChildItem -LiteralPath $r -Force).Count -ne 0) { 'RJ-MK FAIL the root is not empty and has no agent-foreman-remote.txt: not a root made by deploy-kit.sh'; exit 0 }
    $s = New-Object IO.FileStream($m, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $b = [Text.Encoding]::ASCII.GetBytes('Agent Foreman remote job root, made by deploy-kit.sh.'); $s.Write($b, 0, $b.Length); $s.Close()
    'RJ-INFO marked the new, empty root as ours (agent-foreman-remote.txt)'
  }
  $mi = Get-Item -LiteralPath $m -Force
  if ($mi.PSIsContainer -or (([int]$mi.Attributes -band 0x400) -ne 0)) { 'RJ-MK FAIL agent-foreman-remote.txt is not a plain file'; exit 0 }
  foreach ($x in @('kit', 'jobs')) { $p = Join-Path $r $x; if ((Has $p) -and -not (Real $p)) { "RJ-MK FAIL $x is not a real folder"; exit 0 } }
  if (Has (Join-Path $r 'jobs\active.lock')) { 'RJ-MK BUSY'; exit 0 }
  $n = Join-Path $r '@NEW@'
  if (Has $n) { 'RJ-MK FAIL the new kit folder exists already'; exit 0 }
  [void][IO.Directory]::CreateDirectory($n)
  if (-not (Real $n) -or @(Get-ChildItem -LiteralPath $n -Force).Count -ne 0) { 'RJ-MK FAIL the new kit folder is not a fresh real folder'; exit 0 }
  'RJ-MK OK'
} catch { 'RJ-MK FAIL ' + (($_.Exception.Message -replace '[^A-Za-z0-9 ._:/()=,-]', ' ').Trim()) }
EOF
RM_T=""
IFS= read -r -d '' RM_T <<'EOF' || true
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$n = Join-Path ([IO.Path]::GetFullPath('@ROOT@')) '@NEW@'
function RT([string]$p) {
  $i = $null; try { $i = Get-Item -LiteralPath $p -Force -ErrorAction Stop } catch { return }
  if (([int]$i.Attributes -band 0x400) -ne 0) { if ($i.PSIsContainer) { [IO.Directory]::Delete($i.FullName, $false) } else { [IO.File]::Delete($i.FullName) }; return }
  if ($i.PSIsContainer) { foreach ($c in @(Get-ChildItem -LiteralPath $i.FullName -Force)) { RT $c.FullName }; [IO.Directory]::Delete($i.FullName, $false) }
  else { $i.Attributes = [IO.FileAttributes]::Normal; [IO.File]::Delete($i.FullName) }
}
try { RT $n } catch { }
$left = $true; try { $null = Get-Item -LiteralPath $n -Force -ErrorAction Stop } catch { $left = (Test-Path -LiteralPath $n) }
if ($left) { 'RJ-RM FAIL' } else { 'RJ-RM OK' }
EOF
{ [ -n "$BOOT_T" ] && [ -n "$MK_T" ] && [ -n "$RM_T" ]; } || { rm -rf -- "$TMP"; usage "internal: no remote command text"; }
fill() { local c=${1//@ROOT@/$RROOT}; printf '%s' "${c//@NEW@/$NEW}"; }

# Every way out: a kit-new this run made and did not swap in is removed, and that is checked.
cleanup() {
  local st=$? o
  trap - EXIT
  if [ "$NEWMADE" = 1 ] && [ "$SWAPPED" = 0 ]; then
    o=$(rcall 300 "$(fill "$RM_T")")
    if [ "$(answer "$o" 'RJ-RM (OK|FAIL)')" != "RJ-RM OK" ]; then
      echo "WARNING: deploy-kit: the new kit folder $NEW could not be removed from the remote root (it may hold a copy of drafts.env); remove it yourself"
      st=3
    fi
  fi
  rm -rf -- "$TMP"
  exit "$st"
}
trap cleanup EXIT

infos() { printf '%s\n' "$1" | LC_ALL=C grep -a -E -x -e 'RJ-INFO .{1,300}' | head -n 20 |
  while IFS= read -r l; do echo "deploy-kit: remote: $(plain "${l#RJ-INFO }")"; done; }
# The RJ-SUM lines of an answer as "<sha> <path>" sorted by path.
sumlines() { printf '%s\n' "$1" | LC_ALL=C grep -a -E -x -e 'RJ-SUM [0-9a-f]{64} [A-Za-z0-9._/-]{1,300}' | cut -c8- | LC_ALL=C sort -k2; }
changes() {  # $1 old sums, $2 new sums: what changed, as lines
  awk 'NR == FNR { old[$2] = $1; next } { seen[$2] = 1; if (!($2 in old)) print "  new:     " $2; else if (old[$2] != $1) print "  changed: " $2 }
       END { for (p in old) if (!(p in seen)) print "  removed: " p }' "$1" "$2"
}
nfiles=$(( $(wc -l < "$TMP/local.sums") ))

if [ $MODE = check ]; then
  o=$(boot 300 kit kitsum '')
  if answer "$o" 'RJ-KIT (missing|differs)' > /dev/null; then
    echo "deploy-kit: the remote kit differs from this one (its remote-job.ps1 is missing or different)"; exit 3
  fi
  line=$(answer "$o" 'RJ-KITSUM ([0-9a-f]{64}|NONE|FAIL .{1,300})') || { echo "deploy-kit: no answer from the remote"; exit 3; }
  if [ "$line" = "RJ-KITSUM $KITSUM" ]; then echo "deploy-kit: the remote kit matches this one ($nfiles files)"; exit 0; fi
  echo "deploy-kit: the remote kit differs from this one: $(plain "${line#RJ-KITSUM }" | cut -c1-80)"
  sumlines "$o" > "$TMP/old.sums"
  changes "$TMP/old.sums" "$TMP/local.sums"
  exit 3
fi

# 1. the root: ours (or new and empty, then marked), no lock; a fresh kit-new made there
o=$(rcall 120 "$(fill "$MK_T")")
infos "$o"
line=$(answer "$o" 'RJ-MK (OK|BUSY|FAIL .{1,300})') || line=""
case $line in
  "RJ-MK OK") NEWMADE=1 ;;
  "RJ-MK BUSY") echo "deploy-kit: a remote job holds the lock; not deployed (try again when it ends)"; exit 6 ;;
  "RJ-MK FAIL "*) echo "deploy-kit: cannot prepare the remote root: $(plain "${line#RJ-MK FAIL }")"; exit 3 ;;
  *) echo "deploy-kit: no answer from the remote"; exit 3 ;;
esac
# 2. the copy, into the folder made above
if ! timeout 1800 scp "${SSHO[@]}" -r "$STAGE"/* "$HOST:$RROOT/$NEW/" < /dev/null > /dev/null 2>> "$TMP/scp.err"; then
  echo "deploy-kit: the copy to the remote failed"; exit 3
fi
# 3. the copy's sums, by its own (checked) remote-job.ps1
o=$(boot 300 "$NEW" kitsum "$NEW")
line=$(answer "$o" 'RJ-KITSUM ([0-9a-f]{64}|NONE|FAIL .{1,300})') || line=""
if [ "$line" != "RJ-KITSUM $KITSUM" ]; then
  echo "deploy-kit: the copies on the remote differ from these; not deployed: $(plain "${line:-no answer}" | cut -c1-120)"
  sumlines "$o" > "$TMP/new.sums"
  changes "$TMP/local.sums" "$TMP/new.sums" | head -20
  exit 3
fi
o=$(boot 300 "$NEW" kitsum '')
: > "$TMP/old.sums"
case $(answer "$o" 'RJ-KITSUM ([0-9a-f]{64}|NONE|FAIL .{1,300})') in
  "RJ-KITSUM NONE") ;;
  "RJ-KITSUM FAIL "*) echo "deploy-kit: the old kit could not be summed (it is replaced anyway): $(plain "$(answer "$o" 'RJ-KITSUM FAIL .{1,300}' | cut -c16-)")" ;;
  *) sumlines "$o" > "$TMP/old.sums" ;;
esac
# 4. the swap: your <root>/drafts.env (and the gate's log, when it lives in the kit) go into the new kit on the
# remote; kit -> kit-old-<random>, kit-new -> kit (put back if the second rename fails), the sums checked again,
# the old one removed.
o=$(boot 600 "$NEW" swap "$NEW")
printf '%s\n' "$o" | LC_ALL=C grep -a -E -x -e 'RJ-DEPLOY NOTE .{1,300}' | while IFS= read -r l; do echo "deploy-kit: $(plain "${l#RJ-DEPLOY NOTE }")"; done
warn=$(printf '%s\n' "$o" | LC_ALL=C grep -a -E -x -e 'RJ-DEPLOY WARN .{1,300}' | head -n 1)
line=$(answer "$o" 'RJ-DEPLOY (OK|BUSY .{1,300}|FAIL .{1,300})') || line=""
case $line in
  "RJ-DEPLOY OK") SWAPPED=1 ;;
  "RJ-DEPLOY BUSY "*) echo "deploy-kit: a remote job started meanwhile; not deployed"; exit 6 ;;
  "RJ-DEPLOY FAIL "*) echo "deploy-kit: the swap failed: $(plain "${line#RJ-DEPLOY FAIL }")"; exit 3 ;;
  *) echo "deploy-kit: the swap's answer was lost; it may or may not have happened: run deploy-kit.sh --check"; exit 3 ;;
esac
# 5. the kit in place, summed again by its own remote-job.ps1
o=$(boot 300 kit kitsum '')
if [ "$(answer "$o" 'RJ-KITSUM ([0-9a-f]{64}|NONE|FAIL .{1,300})')" != "RJ-KITSUM $KITSUM" ]; then
  echo "deploy-kit: after the swap the remote kit does not match this one: run deploy-kit.sh again"; exit 3
fi
echo "deploy-kit: deployed $nfiles files to the remote kit; all match"
d=$(changes "$TMP/old.sums" "$TMP/local.sums")
if [ -n "$d" ]; then echo "$d"; else echo "  (no file changed)"; fi
if [ -n "$warn" ]; then echo "WARNING: deploy-kit: $(plain "${warn#RJ-DEPLOY WARN }")"; exit 3; fi
exit 0
