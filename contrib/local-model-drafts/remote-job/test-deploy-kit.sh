#!/usr/bin/env bash
# Tests deploy-kit.sh with no network and no real ssh: a copy of deploy-kit.sh and remote-job.ps1 sits in a scratch
# tools tree (with stand-in kit files), and fake ssh and scp scripts come first on PATH. They act on fake remote
# roots (local folders) through a small Python stand-in for the remote PowerShell (not run here): the ownership
# mark, the lock, kit-new, the kit sums and the swap. The stand-in checks host, ssh options and paths, and has
# hostile modes (FAKE_MODE).
#   bash test-deploy-kit.sh
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine. bash 3.2 or later.
set -u
TD=$(cd "$(dirname "$0")" && pwd)
PY=$(command -v "${DRAFTS_PYTHON:-python3}")
[ -n "$PY" ] || { echo "no python3 (set DRAFTS_PYTHON)"; exit 2; }
T0=$(mktemp -d "${TMPDIR:-/tmp}/test-deploy-kit.XXXXXX")
trap 'rm -rf "$T0"' EXIT
T0=$(cd "$T0" && pwd)
fails=0; n=0
ck() { n=$((n + 1)); if ! eval "$1"; then echo "FAIL $2"; fails=$((fails + 1)); fi; }
lines() { for l in "$@"; do echo "$l"; done; }
show() { tr -cd 'A-Za-z0-9 ._:/()=,-' < "$T0/out" | cut -c1-400; }
mkdir -p "$T0/bin" "$T0/r"

# ---------- the scratch tools tree ----------
K=$T0/tools
mkdir -p "$K/shim" "$K/lists" "$K/remote-job"
for f in run-model-task.ps1 drafts-server.ps1 textcall.ps1 yield-guard.ps1 wait-window.ps1 drafts_gate.py drafts-env.sh shim/go shim/gofmt; do
  echo "stand-in $f" > "$K/$f"
done
echo 'load_drafts_env() { return 0; }' > "$K/drafts-env.sh"
echo 'one' > "$K/lists/a.txt"
echo 'two' > "$K/lists/b.txt"
cp "$TD/deploy-kit.sh" "$TD/remote-job.ps1" "$K/remote-job/"
DK=$K/remote-job/deploy-kit.sh

cat > "$T0/fake_remote.py" <<'EOF'
import base64, hashlib, os, re, secrets, shutil, sys

T = os.environ["FAKE_T"]
MODE = os.environ.get("FAKE_MODE", "good")
NL = chr(10)
SSHO = ["-q", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-o",
        "ServerAliveCountMax=4"]


def log(s):
    with open(os.path.join(T, "calls"), "a") as f:
        f.write(s + NL)


def out(s):
    sys.stdout.write(s + NL)


def local(root):
    """C:/rj/<name> -> the fake root folder."""
    m = re.fullmatch("C:/rj/([a-z0-9]+)", root)
    if not m:
        log("VIOLATION root " + root)
        sys.exit(9)
    return os.path.join(T, "r", m.group(1))


def sums(d):
    """(lines, sum) as remote-job.ps1 computes them, or (None, reason)."""
    rows = []
    for dp, dirs, files in os.walk(d):
        for nm in dirs + files:
            p = os.path.join(dp, nm)
            rel = os.path.relpath(p, d).replace(os.sep, "/")
            if os.path.islink(p):
                return None, "a link or junction in the kit: " + rel
            if nm in dirs:
                continue
            if "/" not in rel and nm in ("drafts.env", "gate.log"):
                continue
            rows.append((rel, hashlib.sha256(open(p, "rb").read()).hexdigest()))
    rows.sort()
    lines = ["%s %s" % (h, r) for r, h in rows]
    text = "".join(l + NL for l in lines)
    return lines, hashlib.sha256(text.encode("ascii")).hexdigest()


def ssh(args):
    if args[:-2] != SSHO or args[-2] != os.environ["FAKE_HOST"]:
        log("VIOLATION ssh arguments " + " ".join(args[:-1]))
        sys.exit(255)
    m = re.fullmatch("powershell -NoProfile -NonInteractive -EncodedCommand ([A-Za-z0-9+/=]+)", args[-1])
    if not m:
        log("VIOLATION ssh command")
        sys.exit(255)
    text = base64.b64decode(m.group(1)).decode("utf-16-le")
    if "RJ-MK" in text:
        root = re.search(r"GetFullPath\('([^']*)'\)", text).group(1)
        new = re.search("'(kit-new-[0-9a-f]{16})'", text).group(1)
        log("ssh mk " + new)
        r = local(root)
        mark = os.path.join(r, "agent-foreman-remote.txt")
        if not os.path.exists(r):
            os.makedirs(r)
        if not os.path.exists(mark):
            if os.listdir(r):
                out("RJ-MK FAIL the root is not empty and has no agent-foreman-remote.txt: not a root made by deploy-kit.sh")
                return
            open(mark, "w").write("ours")
            out("RJ-INFO marked the new, empty root as ours (agent-foreman-remote.txt)")
        if os.path.exists(os.path.join(r, "jobs", "active.lock")):
            out("RJ-MK BUSY")
            return
        if os.path.exists(os.path.join(r, new)):
            out("RJ-MK FAIL the new kit folder exists already")
            return
        os.makedirs(os.path.join(r, new))
        out("RJ-MK OK")
        return
    if "RJ-RM" in text:
        root = re.search(r"GetFullPath\('([^']*)'\)", text).group(1)
        new = re.search("'(kit-new-[0-9a-f]{16})'", text).group(1)
        log("ssh rm " + new)
        if MODE in ("rmfail", "scprmfail"):
            out("RJ-RM FAIL")
            return
        shutil.rmtree(os.path.join(local(root), new), ignore_errors=True)
        out("RJ-RM OK")
        return
    f = re.search(r"\$f = '([^']*)/remote-job.ps1'", text).group(1)
    root, _, kit = f.rpartition("/")
    r = local(root)
    if re.search("-Root '([^']*)'", text).group(1) != root or not re.fullmatch("kit|kit-new-[0-9a-f]{16}", kit):
        log("VIOLATION boot paths")
    script = os.path.join(r, kit, "remote-job.ps1")
    if not os.path.isfile(script):
        out("RJ-KIT missing")
        sys.exit(5)
    if hashlib.sha256(open(script, "rb").read()).hexdigest() != re.search("-ne '([0-9a-f]{64})'", text).group(1):
        out("RJ-KIT differs")
        sys.exit(5)
    verb = re.search("-Verb '([a-z]+)'", text).group(1)
    kitdir = re.search("-KitDir '([^']*)'", text).group(1)
    kitsum = re.search("-KitSum '([0-9a-f]{64})'", text).group(1)
    log("ssh %s %s %s" % (verb, kit, kitdir))
    if verb == "kitsum":
        d = os.path.join(r, kitdir or "kit")
        if not os.path.isdir(d):
            out("RJ-KITSUM NONE")
            return
        if MODE == "tamper" and kitdir:
            open(os.path.join(d, "lists", "a.txt"), "a").write("tampered" + NL)
        lines, s = sums(d)
        if lines is None:
            out("RJ-KITSUM FAIL " + s)
            return
        for l in lines:
            out("RJ-SUM " + l)
        out("RJ-KITSUM " + s)
    elif verb == "swap":
        if MODE == "swapfail":
            out("RJ-DEPLOY FAIL the new kit could not be put in place; the old one is back")
            return
        if os.path.exists(os.path.join(r, "jobs", "active.lock")):
            out("RJ-DEPLOY BUSY a job holds the lock")
            return
        nk = os.path.join(r, kitdir)
        if sums(nk)[1] != kitsum:
            out("RJ-DEPLOY FAIL the new kit differs from this one")
            return
        if os.path.isfile(os.path.join(r, "drafts.env")):
            shutil.copyfile(os.path.join(r, "drafts.env"), os.path.join(nk, "drafts.env"))
        k = os.path.join(r, "kit")
        old = os.path.join(r, "kit-old-" + secrets.token_hex(8))
        had = os.path.isdir(k)
        if had:
            os.rename(k, old)
        os.rename(nk, k)
        if had:
            if MODE == "oldstuck":
                out("RJ-DEPLOY WARN the old kit could not be removed: " + os.path.basename(old) + " (it may hold a copy of drafts.env)")
            else:
                shutil.rmtree(old)
        if not os.path.isfile(os.path.join(k, "drafts.env")):
            out("RJ-DEPLOY NOTE no drafts.env in the root: write <root>/drafts.env (README.md)")
        out("RJ-DEPLOY OK")
    else:
        log("VIOLATION verb " + verb)


def scp(args):
    if args[:len(SSHO)] != SSHO or args[len(SSHO)] != "-r":
        log("VIOLATION scp arguments " + " ".join(args))
        sys.exit(255)
    srcs, dst = args[len(SSHO) + 1:-1], args[-1]
    m = re.fullmatch(os.environ["FAKE_HOST"] + ":(C:/rj/[a-z0-9]+)/(kit-new-[0-9a-f]{16})/", dst)
    if not m:
        log("VIOLATION scp destination " + dst)
        sys.exit(9)
    log("scp up " + m.group(2))
    if MODE in ("scpfail", "scprmfail"):
        sys.exit(1)
    d = os.path.join(local(m.group(1)), m.group(2))
    if not os.path.isdir(d):
        sys.exit(1)
    for s in srcs:
        if os.path.isdir(s):
            shutil.copytree(s, os.path.join(d, os.path.basename(s)))
        else:
            shutil.copyfile(s, os.path.join(d, os.path.basename(s)))


if sys.argv[1] == "ssh":
    ssh(sys.argv[2:])
else:
    scp(sys.argv[2:])
EOF
lines '#!/usr/bin/env bash' 'exec "$FAKE_PY" "$FAKE_T/fake_remote.py" ssh "$@"' > "$T0/bin/ssh"
lines '#!/usr/bin/env bash' 'exec "$FAKE_PY" "$FAKE_T/fake_remote.py" scp "$@"' > "$T0/bin/scp"
chmod +x "$T0/bin/ssh" "$T0/bin/scp"
if ! command -v timeout > /dev/null 2>&1; then
  lines '#!/usr/bin/env bash' 'shift' 'exec "$@"' > "$T0/bin/timeout"; chmod +x "$T0/bin/timeout"
fi
export PATH="$T0/bin:$PATH"
export FAKE_T=$T0 FAKE_PY=$PY FAKE_HOST=fakehost FAKE_MODE=good
export DRAFTS_ENV=$T0/no-such.env DRAFTS_REMOTE_JOB_HOST=fakehost DRAFTS_REMOTE_JOB_ROOT=C:/rj/root DRAFTS_REMOTE_JOB_PYTHON=$PY
REM=$T0/r/root

dk() { rm -f "$T0/calls"; bash "$DK" "$@" > "$T0/out" 2>&1; RC=$?; }
noviol() { [ ! -f "$T0/calls" ] || ! grep -q VIOLATION "$T0/calls"; }
nonew() { ! ls -d "$T0"/r/*/kit-new-* > /dev/null 2>&1; }
kitsum_of() {  # the sum remote-job.ps1 computes, done here in Python over a folder
  "$PY" -I -c '
import hashlib, os, sys
d = sys.argv[1]
rows = []
for dp, dirs, files in os.walk(d):
    for nm in files:
        rel = os.path.relpath(os.path.join(dp, nm), d).replace(os.sep, "/")
        if "/" not in rel and nm in ("drafts.env", "gate.log"):
            continue
        rows.append((rel, hashlib.sha256(open(os.path.join(dp, nm), "rb").read()).hexdigest()))
rows.sort()
print(hashlib.sha256("".join("%s %s%s" % (h, r, chr(10)) for r, h in rows).encode()).hexdigest())' "$1"
}

# ---------- --kit-sum: the staged kit's one sum; refusals while staging (exit 2, no ssh) ----------
dk --kit-sum
S1=$(cat "$T0/out")
ck '[ $RC = 0 ] && [[ $S1 =~ ^[0-9a-f]{64}$ ]] && [ ! -f "$T0/calls" ]' "--kit-sum: rc $RC: $(show)"
echo 'three' > "$K/lists/c.txt"
dk --kit-sum
ck '[ $RC = 0 ] && [ "$(cat "$T0/out")" != "$S1" ]' "--kit-sum did not change with a new list file"
rm "$K/lists/c.txt"
dk --kit-sum
ck '[ "$(cat "$T0/out")" = "$S1" ]' "--kit-sum is not stable"
stage_refused() {  # $1 label: the kit tree holds something staging must refuse
  dk --kit-sum
  ck '[ $RC = 2 ] && [ ! -f "$T0/calls" ] && grep -q refused "$T0/out"' "staging did not refuse $1: rc $RC: $(show)"
  dk
  ck '[ $RC = 2 ] && [ ! -f "$T0/calls" ]' "deploy did not refuse $1 before any ssh: rc $RC"
}
ln -s ../drafts-env.sh "$K/lists/l.txt"
stage_refused "a symbolic link in lists"
rm "$K/lists/l.txt"
echo x > "$K/lists/token.txt"
stage_refused "a token-like name"
rm "$K/lists/token.txt"
printf '%s%s\n%s\n' '-----BEGIN OPENSSH' ' PRIVATE KEY-----' 'not a real key' > "$K/lists/k.txt"
stage_refused "a file that starts like a private key"
rm "$K/lists/k.txt"
echo x > "$K/lists/a b.txt"
stage_refused "a name with a space"
rm "$K/lists/a b.txt"
mv "$K/shim/go" "$K/go.bak"; ln -s ../go.bak "$K/shim/go"
stage_refused "a kit file that is a symbolic link"
rm "$K/shim/go"; mv "$K/go.bak" "$K/shim/go"

# ---------- the first deploy, into a root that does not exist yet: marked ours, no kit-new left ----------
dk
ck '[ $RC = 0 ] && noviol && [ -f "$REM/agent-foreman-remote.txt" ] && [ -f "$REM/kit/remote-job.ps1" ] && nonew' "first deploy: rc $RC: $(show)"
ck '[ "$(kitsum_of "$REM/kit")" = "$S1" ]' "the deployed kit's sum is not the staged one"
ck 'grep -q "no drafts.env in the root" "$T0/out"' "first deploy: no note about drafts.env"
echo 'DRAFTS_PYTHON=x' > "$REM/drafts.env"
dk
ck '[ $RC = 0 ] && [ -f "$REM/kit/drafts.env" ] && grep -q "no file changed" "$T0/out" && ! ls -d "$REM"/kit-old-* > /dev/null 2>&1' "second deploy: rc $RC: $(show)"
dk --check
ck '[ $RC = 0 ] && grep -q matches "$T0/out"' "--check after a deploy: rc $RC: $(show)"
echo 'one more' >> "$K/lists/a.txt"
dk --check
ck '[ $RC = 3 ] && grep -q "changed: lists/a.txt" "$T0/out"' "--check with a changed list: rc $RC: $(show)"
dk
ck '[ $RC = 0 ] && grep -q "changed: lists/a.txt" "$T0/out"' "deploy with a changed list: rc $RC: $(show)"

# ---------- the remote kit holds a link, or an extra file (even one named drafts.env below the top) ----------
ln -s ../drafts.env "$REM/kit/lists/x.txt"
dk --check
ck '[ $RC = 3 ] && grep -q differs "$T0/out"' "a link in the remote kit: rc $RC: $(show)"
dk
ck '[ $RC = 0 ] && [ ! -L "$REM/kit/lists/x.txt" ]' "a deploy did not replace a kit with a link: rc $RC: $(show)"
echo x > "$REM/kit/shim/drafts.env"
dk --check
ck '[ $RC = 3 ]' "an extra drafts.env below the kit's top passed --check: rc $RC"
dk

# ---------- a root that is not ours; a job holding the lock ----------
mkdir -p "$T0/r/other"; echo 'my file' > "$T0/r/other/notes.txt"
DRAFTS_REMOTE_JOB_ROOT=C:/rj/other dk
ck '[ $RC = 3 ] && grep -q "not a root made by deploy-kit.sh" "$T0/out" && [ ! -e "$T0/r/other/kit" ] && [ "$(cat "$T0/r/other/notes.txt")" = "my file" ]' \
  "a root that is not ours: rc $RC: $(show)"
mkdir -p "$REM/jobs"; echo "cc-fq-x 0123456789abcdef0123456789abcdef" > "$REM/jobs/active.lock"
dk
ck '[ $RC = 6 ] && ! grep -q "^scp" "$T0/calls" && nonew' "a lock on the remote: rc $RC: $(show)"
rm "$REM/jobs/active.lock"

# ---------- failures: kit-new is always removed, or the failure to remove it is a WARNING ----------
before=$(kitsum_of "$REM/kit")
FAKE_MODE=tamper dk
ck '[ $RC = 3 ] && grep -q "differ from these" "$T0/out" && nonew && [ "$(kitsum_of "$REM/kit")" = "$before" ]' "a copy that differs: rc $RC: $(show)"
FAKE_MODE=scpfail dk
ck '[ $RC = 3 ] && grep -q "copy to the remote failed" "$T0/out" && nonew && grep -q "^ssh rm" "$T0/calls"' "a failed copy: rc $RC: $(show)"
FAKE_MODE=scprmfail dk
ck '[ $RC = 3 ] && grep -q "^WARNING: deploy-kit: the new kit folder kit-new-" "$T0/out"' "a kit-new that cannot be removed: rc $RC: $(show)"
rm -rf "$REM"/kit-new-*
FAKE_MODE=swapfail dk
ck '[ $RC = 3 ] && grep -q "the swap failed" "$T0/out" && nonew' "a failed swap: rc $RC: $(show)"
FAKE_MODE=oldstuck dk
ck '[ $RC = 3 ] && grep -q "^WARNING: deploy-kit: the old kit could not be removed" "$T0/out"' "an old kit left behind: rc $RC: $(show)"
ck 'noviol' "a call broke the contract: $(grep VIOLATION "$T0/calls" 2>/dev/null | head -3 | tr '\n' ' ')"

echo "test-deploy-kit: $n checks, $fails failed"
[ $fails = 0 ]
