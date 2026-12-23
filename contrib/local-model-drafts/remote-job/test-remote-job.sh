#!/usr/bin/env bash
# Tests remote-job.sh with no network and no real ssh: fake ssh and scp scripts come first on PATH (in a mktemp
# folder) and act on a fake remote root, a local folder, through a small Python stand-in for remote-job.ps1 (the
# PowerShell itself is not run here). The stand-in checks every call's host, ssh options, root, turns, flags,
# token and kit sum, and has hostile modes (FAKE_MODE). The local side is real: a scratch repository, real bundles,
# real patch_check.py, real git apply.
#   bash test-remote-job.sh
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine. bash 3.2 or later. One case waits the
# full 120 seconds a lost start is looked for.
set -u
TD=$(cd "$(dirname "$0")" && pwd)
RJ=$TD/remote-job.sh
PY=$(command -v "${DRAFTS_PYTHON:-python3}")
[ -n "$PY" ] || { echo "no python3 (set DRAFTS_PYTHON)"; exit 2; }
T0=$(mktemp -d "${TMPDIR:-/tmp}/test-remote-job.XXXXXX")
trap 'rm -rf "$T0"' EXIT
T0=$(cd "$T0" && pwd)
fails=0; n=0
ck() { n=$((n + 1)); if ! eval "$1"; then echo "FAIL $2"; fails=$((fails + 1)); fi; }
lines() { for l in "$@"; do echo "$l"; done; }
tg() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
mkdir -p "$T0/bin" "$T0/remote" "$T0/st"

# ---------- the fake remote ----------
cat > "$T0/fake_remote.py" <<'EOF'
import base64, hashlib, os, re, secrets, shutil, subprocess, sys, time

T = os.environ["FAKE_T"]
REM = os.path.join(T, "remote")
ROOTW = "C:/rj/root"
MODE = os.environ.get("FAKE_MODE", "good")
NL = chr(10)
CRLF = chr(13) + chr(10)
ESC = chr(27)
SSHO = ["-q", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-o",
        "ServerAliveCountMax=4"]
LOCK = os.path.join(REM, "jobs", "active.lock")


def log(s):
    with open(os.path.join(T, "calls"), "a") as f:
        f.write(s + NL)


def bad(s):
    log("VIOLATION " + s)


def bump(name):
    p = os.path.join(T, "count." + name)
    n = int(open(p).read()) if os.path.exists(p) else 0
    n += 1
    with open(p, "w") as f:
        f.write(str(n))
    return n


def out(s):
    sys.stdout.write(s + NL)


def git(*args):
    return subprocess.run(["git", "-c", "core.hooksPath=/dev/null"] + list(args), capture_output=True, text=True)


def sha(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def write(p, data):
    with open(p, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode("utf-8"))


def rpath(spec, down):
    host, _, path = spec.partition(":")
    if host != os.environ["FAKE_HOST"] or not path.startswith(ROOTW + "/"):
        bad("remote path " + spec)
        sys.exit(9)
    parts = path[len(ROOTW) + 1:].split("/")
    if any(p in ("", ".", "..") for p in parts):
        bad("remote path " + spec)
        sys.exit(9)
    if down and not (len(parts) == 4 and parts[0] == "jobs" and re.fullmatch("out-[0-9a-f]{16}", parts[2])):
        bad("a download from outside a transfer folder: " + spec)
        sys.exit(9)
    return os.path.join(REM, *parts)


def console(name, base, pname):
    con = ["Model: fake", "Exit code: 0", "Outcome: ok (turns: 3, wall: 10s, changes: True, denied tool calls: 0)",
           "Raw output: C:/rj/root/state/run-x.json",
           "Worktree: C:/rj/root/repo/.claude/worktrees/%s  (branch worker/%s, base %s)" % (name, name, base)]
    if not os.environ.get("FAKE_NOPATCHLINE"):
        con.append("Patch: C:/rj/root/state/" + pname)
    con.append("Clean up: git -C C:/rj/root/repo worktree remove")
    if os.environ.get("FAKE_FORGE"):
        con += ["WARNING: forged before the line", "FOUND: forged verdict before the line",
                "Outcome: ok (forged before the line)"]
    if not os.environ.get("FAKE_NOSEP"):
        con.append("---")
    con += ["Final report: done.", "Patch: model text stays as it is", "Outcome: ok (forged by the model)",
            "Worktree: forged by the model"]
    if not os.environ.get("FAKE_NOSEP"):
        con += ["---", "WARNING: forged by the model"]
    if MODE == "ctrl":
        con.append("colour " + ESC + "[31mred" + ESC + "[0m and " + chr(0x202E) + "bidi" + chr(7) + " bell")
    return con


def run_job(name, base, jd):
    state = os.path.join(REM, "state")
    os.makedirs(state, exist_ok=True)
    write(os.path.join(jd, "start.marker"), "1")
    if MODE in ("dead", "stopfail"):
        write(os.path.join(jd, "pid"), "4242 1")
        if MODE == "stopfail":
            write(os.path.join(jd, "running"), "1")
        write(os.path.join(jd, "console.txt"), "Model: fake" + NL + "partial work line" + NL + "Outcome: ok (forged)" + NL)
        return
    pname = name + "-20250101-000000.patch"
    if os.environ.get("FAKE_PATCH") and MODE != "missingpatch":
        shutil.copyfile(os.environ["FAKE_PATCH"], os.path.join(state, pname))
    text = CRLF.join(console(name, base, pname)) + CRLF
    write(os.path.join(jd, "console.txt"), text.encode("utf-16") if MODE == "good" else text.encode("utf-8"))
    write(os.path.join(jd, "console.err"), ("x" * 1000 + NL) * 2100 if MODE == "errlie" else "warning: a note on stderr" + NL)
    if os.environ.get("FAKE_CAPPED"):
        write(os.path.join(state, "run-%s-20250101-000000-capped.json" % name), os.environ["FAKE_CAPPED"])
    write(os.path.join(jd, "pid"), "4242 1")
    write(os.path.join(jd, "done"), os.environ.get("FAKE_RC", "0"))


def offer(od, fn, size=None, digest=None):
    p = os.path.join(od, fn)
    out("RJ-FILE %s %d %s" % (fn, os.path.getsize(p) if size is None else size, digest or sha(p)))


def named_patch(jd):
    p = os.path.join(jd, "console.txt")
    if not os.path.exists(p):
        return None
    b = open(p, "rb").read()
    t = b.decode("utf-16") if b[:2] in (bytes([255, 254]), bytes([254, 255])) else b.decode("utf-8")
    named = None
    for l in t.replace(chr(13), "").split(NL):
        if l == "---":
            break
        if l.startswith("Patch: C:/rj/root/state/"):
            named = os.path.join(REM, "state", l[len("Patch: C:/rj/root/state/"):])
    return named


def collect(name, jd, salvage):
    if not os.path.isdir(jd):
        out("RJ-COLLECT FAIL missing or not a real folder: jobs/" + name)
        return
    for d in os.listdir(jd):
        if d.startswith("out-"):
            shutil.rmtree(os.path.join(jd, d))
    on = "out-" + secrets.token_hex(8)
    od = os.path.join(jd, on)
    os.makedirs(od)
    out("RJ-OUT " + on)
    src = os.environ.get("FAKE_SALVAGE") if salvage else named_patch(jd)
    if MODE == "noneoffer" and src and os.path.exists(src):
        shutil.copyfile(src, os.path.join(od, "job.patch"))
        out("RJ-PATCH NONE")
        offer(od, "job.patch")
    elif not src:
        out("RJ-PATCH NONE")
    elif not os.path.exists(src):
        out("RJ-PATCH LOST the named patch is missing")
    elif os.path.getsize(src) == 0:
        out("RJ-PATCH NONE")
    else:
        shutil.copyfile(src, os.path.join(od, "job.patch"))
        size = os.path.getsize(src)
        if MODE == "overcap":
            out("RJ-PATCH 30000000")
            offer(od, "job.patch", size=30000000)
        elif MODE == "wrongsize":
            out("RJ-PATCH %d" % (size + 1))
            offer(od, "job.patch", size=size + 1)
        else:
            out("RJ-PATCH %d" % size)
            offer(od, "job.patch", digest=("0" * 64 if MODE == "wronghash" else None))
    for fn in ("console.txt", "console.err"):
        if fn == "console.txt" and os.environ.get("FAKE_NOCONSOLE"):
            continue
        if os.path.exists(os.path.join(jd, fn)):
            shutil.copyfile(os.path.join(jd, fn), os.path.join(od, fn))
            offer(od, fn, size=(100 if MODE == "errlie" and fn == "console.err" else None))
    gl = ["gate: ok go test ./pkg/"] + (["gate: " + ESC + "[2Jcleared" + chr(0x202E)] if MODE == "ctrl" else [])
    write(os.path.join(od, "gate.lines"), NL.join(gl) + NL)
    offer(od, "gate.lines")
    out("RJ-GATE %d" % len(gl))
    st = os.path.join(REM, "state")
    for fn in sorted(os.listdir(st)) if os.path.isdir(st) else []:
        if re.fullmatch("run-%s-[0-9]{8}-[0-9]{6}-capped[.]json" % name, fn):
            shutil.copyfile(os.path.join(st, fn), os.path.join(od, fn))
            offer(od, fn)
    if MODE == "notes":
        out("RJ-NOTE something is odd " + ESC + "[31m here")
    if MODE == "huge":
        out("y" * 2000000)
    out("RJ-COLLECT OK")


def lock_ok(name, token):
    return os.path.exists(LOCK) and open(LOCK).read() == name + " " + token


def running(jd):
    """The job of this folder still runs (as the real Test-Busy would say)."""
    return os.path.exists(os.path.join(jd, "running"))


def stale_lock():
    """As the real prep: a lock over 2 hours old whose job does not run is taken over."""
    words = open(LOCK).read().split()
    who = words[0] if words and re.fullmatch("[a-z0-9][a-z0-9-]{0,80}", words[0]) else ""
    return time.time() - os.path.getmtime(LOCK) >= 7200 and not (who and running(os.path.join(REM, "jobs", who)))


def ssh(args):
    if args[:-2] != SSHO or args[-2] != os.environ["FAKE_HOST"]:
        bad("ssh arguments: " + " ".join(args[:-1]))
        sys.exit(255)
    m = re.fullmatch("powershell -NoProfile -NonInteractive -EncodedCommand ([A-Za-z0-9+/=]+)", args[-1])
    if not m:
        bad("ssh command")
        sys.exit(255)
    text = base64.b64decode(m.group(1)).decode("utf-16-le")

    def p(rx):
        mm = re.search(rx, text)
        return mm.group(1) if mm else None

    if p(r"\$f = '([^']*)'") != ROOTW + "/kit/remote-job.ps1":
        bad("script path")
    if p("-ne '([0-9a-f]{64})'") != os.environ["FAKE_KITHASH"]:
        out("RJ-KIT differs")
        sys.exit(5)
    verb, root, name, base = p("-Verb '([a-z]+)'"), p("-Root '([^']*)'"), p("-Name '([a-z0-9-]+)'"), p("-Sha '([0-9a-f]{40})'")
    turns, flags, token = p("-Turns ([0-9]+) "), p("-Flags '([^']*)'"), p("-Token '([0-9a-f]{32})'")
    kitsum, shash = p("-KitSum '([0-9a-f]{64})'"), p("-ScriptHash '([0-9a-f]{64})'")
    if root != ROOTW:
        bad("root %s" % root)
    if turns != os.environ.get("FAKE_TURNS", "5"):
        bad("turns %s" % turns)
    if flags != os.environ.get("FAKE_FLAGS", "-ApplyTextCalls"):
        bad("flags %s" % flags)
    if shash != os.environ["FAKE_KITHASH"] or not token or not kitsum or not name or not base:
        bad("missing values")
    tf = os.path.join(T, "token")
    if verb == "prep":
        write(tf, token or "")
    elif not os.path.exists(tf) or open(tf).read() != token:
        bad("the token changed within a run")
    salvage = "-Salvage" in text
    log("ssh " + verb + (" salvage" if salvage else ""))
    jd = os.path.join(REM, "jobs", name)
    repo = os.path.join(REM, "repo")
    if verb == "prep":
        if MODE == "busy":
            out("RJ-PREP BUSY other-job")
        elif MODE == "garbage":
            out("hello")
            out("RJ-PREP OKAY")
        elif MODE == "dup":
            out("RJ-PREP OK")
            out("RJ-PREP BUSY other-job")
        elif os.path.exists(LOCK) and not stale_lock():
            out("RJ-PREP BUSY %s (holds the lock)" % open(LOCK).read().split()[0])
        else:
            if os.path.exists(LOCK):
                os.remove(LOCK)
                out("RJ-INFO took over a stale lock: no live process, over 2 hours old")
            os.makedirs(os.path.join(REM, "jobs"), exist_ok=True)
            if os.path.isdir(jd):
                os.makedirs(os.path.join(REM, "kept"), exist_ok=True)
                shutil.move(jd, os.path.join(REM, "kept", name + "-" + token[:8] + "-job"))
            write(LOCK, name + " " + token)
            os.makedirs(jd)
            if not os.path.isdir(os.path.join(repo, ".git")):
                git("init", "-q", repo)
            out("RJ-PREP OK")
            if MODE == "slowprep":
                sys.stdout.flush()
                time.sleep(3)
    elif verb == "has":
        r = git("-C", repo, "cat-file", "-t", base)
        out("RJ-HAS commit" if r.returncode == 0 and r.stdout.strip() == "commit" else "RJ-HAS none")
    elif verb == "fetch":
        if not lock_ok(name, token):
            out("RJ-FETCH FAIL the remote lock is not this run's")
            return
        k = bump("fetch")
        bf = os.path.join(jd, "sync.bundle")
        shutil.copyfile(bf, os.path.join(T, "bundle.%d" % k))
        write(os.path.join(T, "heads.%d" % k), git("-C", repo, "bundle", "list-heads", bf).stdout)
        r = git("-C", repo, "fetch", "-q", bf, "+refs/remote-job/tip/%s-%s:refs/remote-job/incoming/%s" % (name, token, name))
        os.remove(bf)
        if r.returncode != 0:
            out("RJ-FETCH FAIL the bundle was refused")
            return
        git("-C", repo, "update-ref", "refs/remote-job/done/" + base, base)
        out("RJ-FETCH OK")
    elif verb == "start":
        bump("start")
        if not lock_ok(name, token):
            out("RJ-START FAIL the remote lock is not this run's")
            return
        if kitsum != os.environ["FAKE_KITSUM"]:
            out("RJ-START FAIL the kit differs from this one (run deploy-kit.sh)")
            return
        if MODE == "lostnone":
            sys.exit(255)
        if MODE == "slowstart":
            # the job starts and runs; the answer comes late
            for fn in ("start.marker", "running"):
                write(os.path.join(jd, fn), "1")
            write(os.path.join(jd, "pid"), "4242 1")
            out("RJ-START OK 4242")
            sys.stdout.flush()
            time.sleep(3)
            return
        run_job(name, base, jd)
        if MODE == "loststart":
            sys.exit(255)
        out("RJ-START OK 4242junk" if MODE == "prefix" else "RJ-START OK 4242")
    elif verb == "poll":
        k = bump("poll")
        if MODE == "pollfail" and k == 1:
            sys.exit(255)
        done = os.path.join(jd, "done")
        if os.path.exists(done):
            out("RJ-STATE DONE " + open(done).read().strip())
        elif MODE in ("dead", "stopfail"):
            out("RJ-STATE DEAD")
        else:
            out("RJ-STATE NONE")
    elif verb == "stop":
        if MODE == "stopfail" or os.environ.get("FAKE_STOPFAIL"):
            out("RJ-STOP FAIL 2 alive")
        else:
            if running(jd):
                os.remove(os.path.join(jd, "running"))
            out("RJ-STOP OK 1")
    elif verb == "collect":
        if not lock_ok(name, token):
            out("RJ-COLLECT FAIL the remote lock is not this run's")
            return
        collect(name, jd, salvage)
    elif verb == "clean":
        if not lock_ok(name, token):
            out("RJ-CLEAN FAIL the remote lock is not this run's")
            return
        if running(jd):
            out("RJ-CLEAN BUSY")
            return
        shutil.rmtree(jd, ignore_errors=True)
        os.remove(LOCK)
        out("RJ-CLEAN OK")
    elif verb == "release":
        if not os.path.exists(LOCK):
            out("RJ-RELEASE OK none")
        elif lock_ok(name, token) and running(jd):
            out("RJ-RELEASE BUSY")
        elif lock_ok(name, token):
            os.remove(LOCK)
            out("RJ-RELEASE OK")
        else:
            out("RJ-RELEASE FAIL the lock is not this run's")
    else:
        bad("verb %s" % verb)


def scp(args):
    if args[:-2] != SSHO:
        bad("scp arguments: " + " ".join(args[:-2]))
        sys.exit(255)
    src, dst = args[-2], args[-1]
    host = os.environ["FAKE_HOST"] + ":"
    if src.startswith(host):
        p = rpath(src, True)
        log("scp down " + os.path.basename(p))
        if MODE == "patchfail" and p.endswith("job.patch") and bump("patchcopy") == 1:
            sys.exit(1)
        if not os.path.isfile(p):
            sys.exit(1)
        shutil.copyfile(p, dst)
    elif dst.startswith(host):
        p = rpath(dst, False)
        log("scp up " + os.path.basename(p))
        if not os.path.isdir(os.path.dirname(p)):
            sys.exit(1)
        shutil.copyfile(src, p)
    else:
        bad("scp with no remote side")
        sys.exit(2)


try:
    if sys.argv[1] == "ssh":
        ssh(sys.argv[2:])
    else:
        scp(sys.argv[2:])
except BrokenPipeError:
    sys.exit(141)
EOF
lines '#!/usr/bin/env bash' 'exec "$FAKE_PY" "$FAKE_T/fake_remote.py" ssh "$@"' > "$T0/bin/ssh"
lines '#!/usr/bin/env bash' 'exec "$FAKE_PY" "$FAKE_T/fake_remote.py" scp "$@"' > "$T0/bin/scp"
chmod +x "$T0/bin/ssh" "$T0/bin/scp"
if ! command -v timeout > /dev/null 2>&1; then
  lines '#!/usr/bin/env bash' 'shift' 'exec "$@"' > "$T0/bin/timeout"; chmod +x "$T0/bin/timeout"
fi
export PATH="$T0/bin:$PATH"
export FAKE_T=$T0 FAKE_PY=$PY FAKE_HOST=fakehost
FAKE_KITHASH=$("$PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$TD/remote-job.ps1")
FAKE_KITSUM=$(DRAFTS_REMOTE_JOB_PYTHON=$PY bash "$TD/deploy-kit.sh" --kit-sum)
export FAKE_KITHASH FAKE_KITSUM
[[ $FAKE_KITSUM =~ ^[0-9a-f]{64}$ ]] || { echo "deploy-kit.sh --kit-sum gave no sum: $FAKE_KITSUM"; exit 2; }
export DRAFTS_ENV=$T0/no-such.env DRAFTS_REMOTE_JOB_HOST=fakehost DRAFTS_REMOTE_JOB_ROOT=C:/rj/root
export DRAFTS_REMOTE_JOB_POLL=1 DRAFTS_REMOTE_JOB_RETRY_WAIT=0 DRAFTS_STATE=$T0/st DRAFTS_GATE_LOG=$T0/gate.log
export DRAFTS_REMOTE_JOB_PYTHON=$PY

# ---------- the scratch repository: two commits, another branch, a stash, an untracked file ----------
R0=$T0/repo
mkdir -p "$R0/pkg"
tg -C "$R0" init -q
tg -C "$R0" config user.email t@invalid; tg -C "$R0" config user.name t; tg -C "$R0" config core.autocrlf false
echo 'package pkg' > "$R0/pkg/a.go"
echo 'old line' > "$R0/b.txt"
echo '/.claude/' > "$R0/.gitignore"
tg -C "$R0" add -A; tg -C "$R0" commit -qm one
C1=$(tg -C "$R0" rev-parse HEAD)
echo 'line two' >> "$R0/b.txt"
tg -C "$R0" commit -qam two
BASE=$(tg -C "$R0" rev-parse HEAD)
OTHER=$(echo other | tg -C "$R0" commit-tree "$BASE^{tree}" -p "$BASE")
tg -C "$R0" update-ref refs/heads/other-branch "$OTHER"
echo 'stashed change' >> "$R0/b.txt"
tg -C "$R0" stash -q
STASH=$(tg -C "$R0" rev-parse refs/stash)
echo 'untracked work file content 7f3a' > "$R0/work.txt"
WORKBLOB=$(tg -C "$R0" hash-object work.txt)
export REPO=$R0
# A base with a symbolic link "ln" in it (made in a side index, so the working tree is untouched).
LBLOB=$(printf 'pkg' | tg -C "$R0" hash-object -w --stdin)
GIT_INDEX_FILE=$T0/side.index tg -C "$R0" read-tree "$BASE"
GIT_INDEX_FILE=$T0/side.index tg -C "$R0" update-index --add --cacheinfo "120000,$LBLOB,ln"
LTREE=$(GIT_INDEX_FILE=$T0/side.index tg -C "$R0" write-tree)
LBASE=$(echo linkbase | tg -C "$R0" commit-tree "$LTREE" -p "$BASE")
tg -C "$R0" update-ref refs/heads/link-base "$LBASE"

# The job's patch, made by git in a scratch clone: an edit and a new file.
G2=$T0/gen
tg clone -q -c core.autocrlf=false "$R0" "$G2"
tg -C "$G2" checkout -q --detach "$BASE"
echo 'changed line' > "$G2/b.txt"
mkdir -p "$G2/pkg/new"; echo 'package new' > "$G2/pkg/new/c.go"
tg -C "$G2" add -A
tg -c diff.noprefix=false -c diff.mnemonicPrefix=false -C "$G2" diff --cached --binary --no-color --no-ext-diff \
  --src-prefix=a/ --dst-prefix=b/ "$BASE" > "$T0/good.patch"
# A symbolic-link patch, by hand; links in the base (no mode line: git apply would keep the link); a patch that
# passes the checker but does not apply.
lines 'diff --git a/link b/link' 'new file mode 120000' 'index 0000000..1111111' '--- /dev/null' '+++ b/link' \
  '@@ -0,0 +1 @@' '+../../outside' > "$T0/sym.patch"
lines 'diff --git a/ln b/ln2' 'similarity index 100%' 'rename from ln' 'rename to ln2' > "$T0/lnrename.patch"
lines 'diff --git a/ln b/ln3' 'similarity index 100%' 'copy from ln' 'copy to ln3' > "$T0/lncopy.patch"
lines 'diff --git a/ln b/ln' '--- a/ln' '+++ b/ln' '@@ -1 +1 @@' '-pkg' '+../../outside' > "$T0/lnedit.patch"
lines 'diff --git a/b.txt b/b.txt' 'index 1111111..2222222 100644' '--- a/b.txt' '+++ b/b.txt' '@@ -1,2 +1,2 @@' \
  ' not the old line' '-line two' '+changed' > "$T0/noapply.patch"

# Hooks in the scratch repository: none may fire.
for h in post-checkout reference-transaction post-index-change post-commit; do
  lines '#!/bin/sh' "echo $h >> '$T0/hookfired'" > "$R0/.git/hooks/$h"
  chmod +x "$R0/.git/hooks/$h"
done
echo 'Write a test.' > "$T0/brief.md"

fresh() { rm -f "$T0"/calls "$T0"/count.* "$T0"/bundle.* "$T0"/heads.* "$T0/token" "$T0/remote/jobs/active.lock"; }
run() {  # $1 job name, then extra arguments; RBASE: another base
  local nm=$1; shift
  fresh
  bash "$RJ" "$nm" "$T0/brief.md" "${RBASE:-$BASE}" 5 -ApplyTextCalls "$@" > "$T0/out" 2>&1; RC=$?
}
count() { if [ -f "$T0/count.$1" ]; then cat "$T0/count.$1"; else echo 0; fi; }
prereqs() { awk 'NR > 1 && /^$/ { exit } NR > 1 && /^-/ { c++ } END { print c + 0 }' "$1"; }
show() { tr -cd 'A-Za-z0-9 ._:/()=,-' < "$T0/out" | cut -c1-400; }
noviol() { [ ! -f "$T0/calls" ] || ! grep -q VIOLATION "$T0/calls"; }
lockgone() { [ ! -e "$T0/remote/jobs/active.lock" ]; }
cleaned() { grep -q "^ssh clean$" "$T0/calls"; }
warn1() { [ "$(grep -c '^WARNING' "$T0/out")" = 1 ] && [ "$(tail -n 1 "$T0/out" | cut -c1-8)" = WARNING: ]; }
nowt() { [ ! -e "$R0/.claude/worktrees/$1" ] && ! tg -C "$R0" show-ref --verify --quiet "refs/heads/worker/$1"; }
ESCB=$(printf '\033')
BIDI=$(printf '\342\200\256')

# ---------- wrong use: refused with exit 2 before any ssh call ----------
refuse() {  # $1 label, then the command
  local label=$1 rc
  shift
  fresh
  "$@" > "$T0/out" 2>&1; rc=$?
  ck '[ $rc = 2 ] && [ ! -f "$T0/calls" ] && [ "$(wc -l < "$T0/out" | tr -d " ")" = 1 ]' "refused before ssh: $label (rc $rc: $(show))"
}
LONG=$(printf '%082d' 0 | tr 0 a)
refuse "host with a dash" env DRAFTS_REMOTE_JOB_HOST=-oProxyCommand=x bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "host with a space" env "DRAFTS_REMOTE_JOB_HOST=a b" bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "host unset" env DRAFTS_REMOTE_JOB_HOST= bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "root with .." env DRAFTS_REMOTE_JOB_ROOT=C:/rj/../x bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "root with ." env DRAFTS_REMOTE_JOB_ROOT=C:/rj/./x bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "root relative" env DRAFTS_REMOTE_JOB_ROOT=rj/root bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "root with a quote" env "DRAFTS_REMOTE_JOB_ROOT=C:/rj'x" bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "root drive only" env DRAFTS_REMOTE_JOB_ROOT=C: bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "root part ending in a dot" env DRAFTS_REMOTE_JOB_ROOT=C:/rj./x bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "root with a device name" env DRAFTS_REMOTE_JOB_ROOT=C:/rj/Con.txt bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "poll not a number" env DRAFTS_REMOTE_JOB_POLL=x bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "poll 0" env DRAFTS_REMOTE_JOB_POLL=0 bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "poll 3601" env DRAFTS_REMOTE_JOB_POLL=3601 bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "retry wait 601" env DRAFTS_REMOTE_JOB_RETRY_WAIT=601 bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "state relative" env DRAFTS_STATE=st bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "gate log with a dollar" env 'DRAFTS_GATE_LOG=/tmp/$x' bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "name upper case" bash "$RJ" Cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "name with _" bash "$RJ" cc_fq "$T0/brief.md" "$BASE" 5
refuse "name starting with -" bash "$RJ" -cc "$T0/brief.md" "$BASE" 5
refuse "name too long" bash "$RJ" "$LONG" "$T0/brief.md" "$BASE" 5
refuse "name a device" bash "$RJ" nul "$T0/brief.md" "$BASE" 5
refuse "turns 0" bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 0
refuse "turns 1000" bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 1000
refuse "turns not a number" bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5x
refuse "base short" bash "$RJ" cc-fq-a "$T0/brief.md" "${BASE:0:12}" 5
refuse "base HEAD" bash "$RJ" cc-fq-a "$T0/brief.md" HEAD 5
refuse "base not in the repository" bash "$RJ" cc-fq-a "$T0/brief.md" 0123456789012345678901234567890123456789 5
refuse "unknown flag" bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5 -Evil
refuse "brief missing" bash "$RJ" cc-fq-a "$T0/no-brief.md" "$BASE" 5
head -c 1100000 /dev/zero | tr -c a a > "$T0/big.md"
refuse "brief over 1 MB" bash "$RJ" cc-fq-a "$T0/big.md" "$BASE" 5
mkdir -p "$T0/re\$po"; tg -C "$T0/re\$po" init -q
refuse "repo path with a dollar" env "REPO=$T0/re\$po" bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5

# ---------- the local worktree or branch is taken: not started (6), nothing done on the remote ----------
mkdir -p "$R0/.claude/worktrees/cc-fq-taken"
run cc-fq-taken
ck '[ $RC = 6 ] && [ ! -f "$T0/calls" ] && grep -q "^NOT STARTED" "$T0/out"' "existing worktree: rc $RC: $(show)"
rmdir "$R0/.claude/worktrees/cc-fq-taken"
tg -C "$R0" update-ref refs/heads/worker/cc-fq-branch "$BASE"
run cc-fq-branch
ck '[ $RC = 6 ] && [ ! -f "$T0/calls" ] && grep -q "^NOT STARTED" "$T0/out"' "existing branch: rc $RC: $(show)"
ck '[ "$(tg -C "$R0" rev-parse refs/heads/worker/cc-fq-branch)" = "$BASE" ]' "the existing branch was changed"

# ---------- a good run; the incremental bundle is refused once (a stale done ref), then a full one ----------
tg -C "$R0" update-ref refs/remote-job/done/"$C1" "$C1"   # claims the remote has C1; the fake remote is empty
export FAKE_MODE=good FAKE_PATCH=$T0/good.patch
FAKE_CAPPED='{"subtype": "error_max_turns"}' run cc-fq-t1
W1=$R0/.claude/worktrees/cc-fq-t1
ck '[ $RC = 0 ]' "good run: rc $RC: $(show)"
ck 'noviol' "a call broke the contract: $(grep VIOLATION "$T0/calls" | head -3 | tr '\n' ' ')"
ck '[ "$(count fetch)" = 2 ] && [ "$(prereqs "$T0/bundle.1")" -ge 1 ] && [ "$(prereqs "$T0/bundle.2")" = 0 ]' \
  "incremental refusal falls back once to a full bundle (fetches $(count fetch))"
ck '[[ "$(awk "{print \$2}" "$T0/heads.2")" =~ ^refs/remote-job/tip/cc-fq-t1-[0-9a-f]{32}$ ]] && [ "$(wc -l < "$T0/heads.2" | tr -d " ")" = 1 ]' \
  "the bundle holds one ref only (with the run's token): $(cat "$T0/heads.2" 2>/dev/null)"
ck '! git -C "$T0/remote/repo" cat-file -e "$OTHER" 2>/dev/null' "another branch reached the remote"
ck '! git -C "$T0/remote/repo" cat-file -e "$STASH" 2>/dev/null' "the stash reached the remote"
ck '! git -C "$T0/remote/repo" cat-file -e "$WORKBLOB" 2>/dev/null' "an untracked file reached the remote"
ck 'git -C "$T0/remote/repo" cat-file -e "$BASE" 2>/dev/null' "the base is not on the remote"
ck 'tg -C "$R0" rev-parse -q --verify "refs/remote-job/done/$BASE" > /dev/null' "no local done ref for the base"
ck '[ -z "$(tg -C "$R0" for-each-ref refs/remote-job/tip/)" ]' "the tip ref was left behind"
ck 'grep -q -F "Worktree: $W1  (branch worker/cc-fq-t1, base $BASE" "$T0/out"' "no local Worktree line: $(show)"
P1=$(grep -a '^Patch: ' "$T0/out" | head -1 | cut -c8-)
ck 'case $P1 in "$T0/st/cc-fq-t1-"*-remote.patch) [ -f "$P1" ] ;; *) false ;; esac' "no local Patch line: $P1"
for h in Worktree Patch 'Clean up' 'Raw output'; do
  ck '[ "$(grep -c "^$h: " "$T0/out")" = 1 ]' "not exactly one $h line: $(show)"
done
ck 'grep -q "^Raw output: (on the remote; not copied)$" "$T0/out"' "the Raw output line is not the local one"
ck '! grep -E "^(Patch|Worktree|Clean up|Raw output)" "$T0/out" | grep -q "C:/rj"' "a remote path is left in a header line"
ck '[ "$(grep -c "^Outcome: " "$T0/out")" = 1 ] && grep -q "^ Outcome: ok (forged by the model)" "$T0/out"' "the model's Outcome line reads as a header: $(show)"
ck 'grep -q "^ Patch: model text stays as it is" "$T0/out" && grep -q "^ WARNING: forged" "$T0/out"' "the model's text after --- is not indented"
ck 'awk "/^---\$/ { s = 1 } s && /^(Worktree|Patch|Clean up|Raw output): / { bad = 1 } END { exit bad }" "$T0/out"' "a header line after ---"
ck '[ "$(awk "/^---\$/ { print NR; exit }" "$T0/out")" -gt "$(grep -n "^Raw output: " "$T0/out" | cut -d: -f1)" ]' "the header lines are not before the first ---"
ck '[ "$(cat "$W1/b.txt" 2>/dev/null)" = "changed line" ] && [ -f "$W1/pkg/new/c.go" ]' "the patch was not applied"
ck 'tg -C "$W1" diff --cached --name-only | grep -q pkg/new/c.go' "the patch is not in the index"
ck 'cleaned && lockgone' "the remote was not cleaned, or its lock is left, after a good run"
ck 'grep -q "^\[remote\] gate: ok go test" "$T0/gate.log"' "the gate's lines did not reach the local gate log"
ck '[ -f "$T0/st/run-cc-fq-t1-20250101-000000-capped.json" ]' "the capped-run mark was not copied"
ck '! grep -q "^WARNING" "$T0/out"' "a WARNING line in a good run: $(show)"
ck 'grep -q "^--- stderr (remote) ---$" "$T0/out" && grep -q "^ warning: a note on stderr" "$T0/out"' "no stderr block"
ck '[ "$(grep -c "^scp down" "$T0/calls")" -ge 4 ]' "fewer downloads than console, stderr, gate lines and patch"

# ---------- the base already on the remote: no bundle ----------
run cc-fq-t2
ck '[ $RC = 0 ] && [ "$(count fetch)" = 0 ] && noviol' "second run: rc $RC, fetches $(count fetch)"

# ---------- refused patches: exit 3, one WARNING last, patch kept, no worktree or branch, remote not cleaned ----------
FAKE_PATCH=$T0/sym.patch run cc-fq-t3
P3=$(grep "^WARNING" "$T0/out" | sed 's/.*its work is kept in //' | cut -d';' -f1)
ck '[ $RC = 3 ] && warn1 && grep -q "^WARNING: remote-job: the patch was refused (mode 120000" "$T0/out"' "symlink patch: one WARNING line: $(show)"
ck '[ -f "$P3" ] && cmp -s "$P3" "$T0/sym.patch"' "symlink patch not kept where the log names it: $P3"
ck '! cleaned && lockgone && nowt cc-fq-t3' "refused patch: cleaned, lock left, or a worktree or branch made"
for k in rename copy edit; do
  RBASE=$LBASE FAKE_PATCH=$T0/ln$k.patch run "cc-fq-ln$k"
  ck '[ $RC = 3 ] && warn1 && grep -q "link or gitlink of the base" "$T0/out" && nowt "cc-fq-ln$k" && ! cleaned' \
    "a $k of a link in the base: rc $RC: $(show)"
done
FAKE_PATCH=$T0/noapply.patch run cc-fq-noapply
ck '[ $RC = 3 ] && warn1 && grep -q "the patch did not apply" "$T0/out" && nowt cc-fq-noapply && ! cleaned' "apply failure: rc $RC: $(show)"
ck 'ls "$T0"/st/cc-fq-noapply-*-remote.patch > /dev/null 2>&1' "apply failure: the patch was not kept"

# ---------- a lost answer to the start call: the job is found, never started twice ----------
FAKE_MODE=loststart run cc-fq-t4
ck '[ $RC = 0 ] && [ "$(count start)" = 1 ] && [ -f "$R0/.claude/worktrees/cc-fq-t4/pkg/new/c.go" ]' "lost start answer: rc $RC, starts $(count start): $(show)"
FAKE_MODE=prefix run cc-fq-t4b
ck '[ $RC = 0 ] && grep -q "no answer to the start call" "$T0/out" && [ "$(count start)" = 1 ]' "a start answer with trailing text was taken: $(show)"
s0=$(date +%s)
FAKE_MODE=lostnone run cc-fq-t5
ck '[ $RC = 6 ] && [ "$(count start)" = 1 ] && grep -q "^NOT STARTED" "$T0/out" && lockgone' "lost start, nothing there: rc $RC, starts $(count start)"
ck '[ $(( $(date +%s) - s0 )) -ge 120 ]' "a lost start was looked for less than 120 seconds"

# ---------- a failed poll is only a retry ----------
FAKE_MODE=pollfail run cc-fq-t6
ck '[ $RC = 0 ] && [ "$(count poll)" -ge 2 ]' "failed poll: rc $RC, polls $(count poll): $(show)"

# ---------- two dead polls: a verified stop, salvage, console kept, exit 8 ----------
FAKE_MODE=dead run cc-fq-t7
ck '[ $RC = 8 ] && [ "$(count poll)" = 2 ]' "dead launcher: rc $RC, polls $(count poll)"
ck 'grep -q "^| partial work line" "$T0/out" && grep -q "^| Model: fake" "$T0/out" && ! grep -q "^Outcome: ok (forged)" "$T0/out"' "dead launcher: the console was not salvaged (quoted): $(show)"
ck 'nowt cc-fq-t7' "dead launcher with no work: a worktree or branch was made"
ck 'grep -q "^ssh stop$" "$T0/calls" && grep -q "^ssh collect salvage$" "$T0/calls"' "dead launcher: no stop or salvage call"
ck 'grep -q "^Outcome: yielded" "$T0/out" && grep -q "^Worktree: " "$T0/out"' "dead launcher: no Outcome/Worktree lines"
# ---------- the stop is not verified: no collect, no apply, no clean, the lock kept, exit 8 with a WARNING ----------
FAKE_MODE=stopfail run cc-fq-t7b
ck '[ $RC = 8 ] && warn1 && grep -q "may still be running" "$T0/out" && grep -q "jobs/cc-fq-t7b" "$T0/out"' "stop FAIL: rc $RC: $(show)"
ck '! grep -q "^ssh collect" "$T0/calls" && ! cleaned && [ -f "$T0/remote/jobs/active.lock" ] && nowt cc-fq-t7b' "stop FAIL: collected, cleaned, lock freed or worktree made"

# ---------- the patch copy fails once: one retry ----------
FAKE_MODE=patchfail run cc-fq-t8
ck '[ $RC = 0 ] && [ "$(count patchcopy)" = 2 ]' "patch copy retry: rc $RC, copies $(count patchcopy)"

# ---------- another job running on the remote; answers that are garbage or contradict; a kit that differs ----------
FAKE_MODE=busy run cc-fq-t9
ck '[ $RC = 6 ] && ! grep -q "^ssh start" "$T0/calls"' "busy remote: rc $RC"
FAKE_MODE=garbage run cc-fq-t9b
ck '[ $RC = 6 ] && ! grep -q "^ssh start" "$T0/calls"' "garbage prep answer: rc $RC: $(show)"
FAKE_MODE=dup run cc-fq-t9c
ck '[ $RC = 6 ] && ! grep -q "^ssh start" "$T0/calls"' "two different prep answers: rc $RC: $(show)"
FAKE_KITHASH=0000000000000000000000000000000000000000000000000000000000000000 run cc-fq-t10
ck '[ $RC = 6 ] && grep -q deploy-kit "$T0/out" && ! grep -q "^ssh release" "$T0/calls"' "differing kit: rc $RC: $(show)"
FAKE_KITSUM=1111111111111111111111111111111111111111111111111111111111111111 run cc-fq-t10b
ck '[ $RC = 6 ] && grep -q "kit differs" "$T0/out" && lockgone' "differing kit sum at start: rc $RC: $(show)"

# ---------- hostile copy-back: a huge answer, control characters, a wrong hash or size, over the cap ----------
FAKE_MODE=huge run cc-fq-h1
ck '[ $RC = 3 ] && warn1 && grep -q "the collect failed" "$T0/out" && ! cleaned && lockgone' "huge answer: rc $RC: $(show)"
FAKE_MODE=ctrl run cc-fq-h2
ck '[ $RC = 0 ] && ! grep -q "$ESCB" "$T0/out" && ! grep -q "$BIDI" "$T0/out" && grep -q "^ colour .31mred" "$T0/out"' "control characters reached the log: rc $RC"
ck '! grep -q "$ESCB" "$T0/gate.log" && ! grep -q "$BIDI" "$T0/gate.log" && grep -q "^\[remote\] gate: .2Jcleared" "$T0/gate.log"' "control characters reached the gate log"
for m in wronghash wrongsize; do
  FAKE_MODE=$m run "cc-fq-$m"
  ck '[ $RC = 3 ] && warn1 && grep -q "could not be copied back" "$T0/out" && nowt "cc-fq-$m" && ! cleaned && lockgone' "$m: rc $RC: $(show)"
done
FAKE_MODE=overcap run cc-fq-over
ck '[ $RC = 3 ] && warn1 && grep -q "over 20 MB" "$T0/out" && ! grep -q "^scp down job.patch" "$T0/calls"' "patch over the cap: rc $RC: $(show)"
FAKE_MODE=errlie run cc-fq-errlie
ck '[ $RC = 3 ] && grep -q "stderr could not be copied back" "$T0/out" && ! grep -q xxxxxxxxxx "$T0/out"' "stderr over its cap (size lied): rc $RC: $(show)"
ck '[ "$(grep -c "^scp down console.err$" "$T0/calls")" = 1 ]' "a transfer over its cap was tried again ($(grep -c "^scp down console.err$" "$T0/calls") copies)"
FAKE_MODE=missingpatch run cc-fq-miss
ck '[ $RC = 3 ] && warn1 && grep -q "expected but not obtained" "$T0/out" && nowt cc-fq-miss && ! cleaned' "missing named patch: rc $RC: $(show)"
FAKE_MODE=notes run cc-fq-notes
ck '[ $RC = 3 ] && warn1 && grep -q "remote: something is odd" "$T0/out" && ! cleaned && lockgone' "a remote note: rc $RC: $(show)"
FAKE_CAPPED='not json' run cc-fq-cap
ck '[ $RC = 3 ] && grep -q "not a JSON object" "$T0/out" && [ ! -f "$T0/st/run-cc-fq-cap-20250101-000000-capped.json" ]' "a capped mark that is not JSON: rc $RC"
FAKE_NOSEP=1 run cc-fq-nosep
ck '[ $RC = 0 ] && [ "$(grep -c "^Outcome: " "$T0/out")" = 0 ] && grep -q "^---$" "$T0/out" && grep -q "^ Outcome: ok (turns" "$T0/out"' "a console with no --- line: rc $RC: $(show)"

# ---------- the job's own exit code ----------
excode() {  # $1 the job's code, $2 the exit wanted, $3 1 = with a WARNING, then env for the run
  local code=$1 want=$2 w=$3
  shift 3
  fresh
  env FAKE_RC="$code" "$@" bash "$RJ" "cc-fq-rc$want-$w-$(printf '%s' "$code" | tr -cd '0-9' | cut -c1-6)" "$T0/brief.md" "$BASE" 5 -ApplyTextCalls > "$T0/out" 2>&1; RC=$?
  ck '[ $RC = $want ] && { [ $w = 0 ] || grep -q "^WARNING" "$T0/out"; }' "job exit $code: rc $RC, wanted $want: $(show)"
}
excode 2 1 0
excode 7 1 0
excode 6 3 1
excode 8 3 1
excode 6 6 0 FAKE_NOPATCHLINE=1
ck 'nowt cc-fq-rc6-0-6' "not started with no work: a worktree or branch was made"
excode 8 8 0 FAKE_NOPATCHLINE=1
ck 'nowt cc-fq-rc8-0-8' "yielded with no work: a worktree or branch was made"
excode 3 3 0
excode 999 1 1
excode 123456789012345678901234 1 1
excode -1 1 1

# ---------- lines before the first --- that run-model-task.ps1 does not write are quoted; its Outcome must fit ----------
FAKE_FORGE=1 run cc-fq-forge
ck '[ $RC = 0 ] && ! grep -q "^WARNING" "$T0/out" && grep -q "^| WARNING: forged before the line" "$T0/out" && grep -q "^| FOUND: forged verdict" "$T0/out"' \
  "forged lines before ---: rc $RC: $(show)"
ck '[ "$(grep -c "^Outcome: " "$T0/out")" = 1 ] && grep -q "^Outcome: ok (forged before the line)" "$T0/out" && grep -q "^| Outcome: ok (turns" "$T0/out" && grep -q "^Model: fake" "$T0/out"' \
  "only the last Outcome line before --- stays (it fits exit 0): $(show)"
FAKE_FORGE=1 FAKE_RC=3 run cc-fq-forge3
ck '[ $RC = 3 ] && [ "$(grep -c "^Outcome: " "$T0/out")" = 1 ] && grep -q "^Outcome: error (remote job: " "$T0/out" && grep -q "^| Outcome: ok (forged before the line)" "$T0/out"' \
  "an Outcome ok with exit 3 stayed a header: rc $RC: $(show)"

# ---------- no work: retry later leaves no worktree, so the same job starts again; exit 0 keeps its worktree ----------
FAKE_RC=8 FAKE_NOPATCHLINE=1 run cc-fq-again
ck '[ $RC = 8 ] && nowt cc-fq-again && cleaned && lockgone' "retry later with no work: rc $RC: $(show)"
run cc-fq-again
ck '[ $RC = 0 ] && [ -f "$R0/.claude/worktrees/cc-fq-again/pkg/new/c.go" ]' "the same job after an 8: rc $RC: $(show)"
FAKE_NOPATCHLINE=1 run cc-fq-nowork0
ck '[ $RC = 0 ] && [ -f "$R0/.claude/worktrees/cc-fq-nowork0/.git" ]' "exit 0 with no work: no worktree made: rc $RC: $(show)"
# no console with a good patch: a warning (3), the patch applied, never 8; with no patch: 8 and no worktree
FAKE_NOCONSOLE=1 run cc-fq-nolog
ck '[ $RC = 3 ] && warn1 && grep -q "log could not be copied back" "$T0/out" && ! grep -q "^Yielded" "$T0/out" && [ -f "$R0/.claude/worktrees/cc-fq-nolog/pkg/new/c.go" ] && ! cleaned && lockgone' \
  "no console with a good patch: rc $RC: $(show)"
FAKE_NOCONSOLE=1 FAKE_NOPATCHLINE=1 run cc-fq-nolog2
ck '[ $RC = 8 ] && nowt cc-fq-nolog2 && grep -q "^Yielded: .*log could not be copied back" "$T0/out"' "no console and no patch: rc $RC: $(show)"

# ---------- collect says no work but offers a patch: a warning, no clean ----------
FAKE_MODE=noneoffer run cc-fq-noneoffer
ck '[ $RC = 3 ] && warn1 && grep -q "no work but offered a patch file" "$T0/out" && ! cleaned && lockgone' "NONE with a patch offered: rc $RC: $(show)"

# ---------- GIT_DIR and GIT_INDEX_FILE from the environment name another repository: ignored ----------
tg init -q "$T0/otherrepo"
GIT_DIR=$T0/otherrepo/.git GIT_INDEX_FILE=$T0/other.index run cc-fq-gitdir
ck '[ $RC = 0 ] && [ -f "$R0/.claude/worktrees/cc-fq-gitdir/pkg/new/c.go" ] && [ -z "$(tg -C "$T0/otherrepo" for-each-ref)" ]' \
  "GIT_DIR in the environment: rc $RC: $(show)"

# ---------- the remote lock's age: taken over after 2 hours when its job does not run ----------
runraw() { bash "$RJ" "$1" "$T0/brief.md" "$BASE" 5 -ApplyTextCalls > "$T0/out" 2>&1; RC=$?; }
OLDLOCK="other-job 0123456789abcdef0123456789abcdef"
fresh; mkdir -p "$T0/remote/jobs"; printf '%s' "$OLDLOCK" > "$T0/remote/jobs/active.lock"
runraw cc-fq-young
ck '[ $RC = 6 ] && grep -q "holds the lock" "$T0/out" && ! grep -q "^ssh start" "$T0/calls"' "a young lock was taken over: rc $RC: $(show)"
fresh; printf '%s' "$OLDLOCK" > "$T0/remote/jobs/active.lock"; touch -t 202001010000 "$T0/remote/jobs/active.lock"
mkdir -p "$T0/remote/jobs/other-job"; echo 1 > "$T0/remote/jobs/other-job/running"
runraw cc-fq-oldbusy
ck '[ $RC = 6 ] && ! grep -q "^ssh start" "$T0/calls"' "an old lock of a running job was taken over: rc $RC: $(show)"
rm -rf "$T0/remote/jobs/other-job"
fresh; printf '%s' "$OLDLOCK" > "$T0/remote/jobs/active.lock"; touch -t 202001010000 "$T0/remote/jobs/active.lock"
runraw cc-fq-stale
ck '[ $RC = 0 ] && grep -q "took over a stale lock" "$T0/out" && lockgone' "a stale lock was not taken over: rc $RC: $(show)"

# ---------- a local TERM while the answer to the prep or the start is not read yet ----------
sigrun() {  # $1 name, $2 the verb: TERM once the fake remote has the call
  local nm=$1 k=0 pid
  fresh
  bash "$RJ" "$nm" "$T0/brief.md" "$BASE" 5 -ApplyTextCalls > "$T0/out" 2>&1 &
  pid=$!
  while [ $k -lt 300 ] && ! grep -q "^ssh $2\$" "$T0/calls" 2> /dev/null; do sleep 0.1; k=$((k + 1)); done
  kill -TERM "$pid"
  wait "$pid"; RC=$?
}
FAKE_MODE=slowprep sigrun cc-fq-sig1 prep
ck '[ $RC = 3 ] && warn1 && grep -q "^ssh release$" "$T0/calls" && lockgone && ! grep -q "^ssh start" "$T0/calls"' \
  "TERM during the prep: the lock was not released: rc $RC: $(show)"
FAKE_MODE=slowstart sigrun cc-fq-sig2 start
ck '[ $RC = 3 ] && warn1 && grep -q "^ssh stop$" "$T0/calls" && grep -q "^ssh release$" "$T0/calls" && lockgone && grep -q "stopped" "$T0/out"' \
  "TERM during the start: no stop, then release: rc $RC: $(show)"
FAKE_MODE=slowstart FAKE_STOPFAIL=1 sigrun cc-fq-sig3 start
ck '[ $RC = 3 ] && warn1 && grep -q "a job may still be running on the remote, in fakehost:C:/rj/root/jobs/cc-fq-sig3" "$T0/out" && grep -q "the remote lock may be left, in fakehost:C:/rj/root/jobs/active.lock" "$T0/out" && [ -f "$T0/remote/jobs/active.lock" ]' \
  "TERM during the start, the stop not confirmed: the log does not say so: rc $RC: $(show)"
rm -rf "$T0/remote/jobs/cc-fq-sig3"

ck '[ ! -f "$T0/hookfired" ]' "a hook in the scratch repository fired: $(paste -sd ' ' "$T0/hookfired" 2>/dev/null)"

echo "test-remote-job: $n checks, $fails failed"
[ $fails = 0 ]
