#!/usr/bin/env bash
# Tests remote-job.sh with no network and no real ssh: fake ssh and scp scripts come first on PATH (in a mktemp
# folder) and act on a fake remote root, a local folder, through a small Python stand-in for remote-job.ps1 (the
# PowerShell itself is not run here). The local side is real: a scratch repository, real bundles, real git apply.
#   bash test-remote-job.sh
# Set DRAFTS_PYTHON when python3 is not a working Python 3 on this machine. bash 3.2 or later.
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
import base64, os, re, shutil, subprocess, sys

T = os.environ["FAKE_T"]
REM = os.path.join(T, "remote")
ROOTW = "C:/rj/root"
MODE = os.environ.get("FAKE_MODE", "good")
NL = chr(10)
CRLF = chr(13) + chr(10)


def log(s):
    with open(os.path.join(T, "calls"), "a") as f:
        f.write(s + NL)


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


def rpath(spec):
    host, _, path = spec.partition(":")
    if host != os.environ["FAKE_HOST"] or not path.startswith(ROOTW + "/"):
        log("bad remote path " + spec)
        sys.exit(9)
    parts = path[len(ROOTW) + 1:].split("/")
    if any(p in ("", ".", "..") for p in parts):
        log("bad remote path " + spec)
        sys.exit(9)
    return os.path.join(REM, *parts)


def run_job(name, sha, jd):
    """What the detached job leaves behind, by mode."""
    state = os.path.join(REM, "state")
    os.makedirs(state, exist_ok=True)
    if MODE == "dead":
        with open(os.path.join(jd, "pid"), "w") as f:
            f.write("4242 1")
        with open(os.path.join(jd, "console.txt"), "w") as f:
            f.write("Model: fake" + NL + "partial work line" + NL)
        return
    pname = name + "-20250101-000000.patch"
    if os.environ.get("FAKE_PATCH"):
        shutil.copyfile(os.environ["FAKE_PATCH"], os.path.join(state, pname))
    con = ["Model: fake", "Exit code: 0", "Outcome: ok (turns: 3, wall: 10s, changes: True, denied tool calls: 0)",
           "Raw output: C:/rj/root/state/run-x.json",
           "Worktree: C:/rj/root/repo/.claude/worktrees/%s  (branch worker/%s, base %s)" % (name, name, sha),
           "Patch: C:/rj/root/state/" + pname, "Clean up: git -C C:/rj/root/repo worktree remove", "---",
           "Final report: done.", "Patch: model text stays as it is"]
    with open(os.path.join(jd, "console.txt"), "wb") as f:
        f.write(CRLF.join(con).encode("utf-16") if MODE == "good" else CRLF.join(con).encode("utf-8"))
    with open(os.path.join(jd, "done"), "w") as f:
        f.write(os.environ.get("FAKE_RC", "0"))


def ssh(args):
    if "BatchMode=yes" not in args:
        log("ssh-without-batchmode")
        sys.exit(255)
    m = re.search("-EncodedCommand ([A-Za-z0-9+/=]+)$", args[-1])
    text = base64.b64decode(m.group(1)).decode("utf-16-le")
    verb = re.search("-Verb '([a-z]+)'", text).group(1)
    name = re.search("-Name '([a-z0-9-]+)'", text).group(1)
    sha = re.search("-Sha '([0-9a-f]{40})'", text).group(1)
    if re.search("-ne '([0-9a-f]{64})'", text).group(1) != os.environ["FAKE_KITHASH"]:
        out("RJ-KIT differs")
        sys.exit(5)
    salvage = "-Salvage" in text
    log("ssh " + verb + (" salvage" if salvage else ""))
    jd = os.path.join(REM, "jobs", name)
    repo = os.path.join(REM, "repo")
    if verb == "prep":
        if MODE == "busy":
            out("RJ-PREP BUSY other-job")
            return
        shutil.rmtree(jd, ignore_errors=True)
        os.makedirs(jd)
        if not os.path.isdir(os.path.join(repo, ".git")):
            git("init", "-q", repo)
        out("RJ-PREP OK")
    elif verb == "has":
        r = git("-C", repo, "cat-file", "-t", sha)
        out("RJ-HAS commit" if r.returncode == 0 and r.stdout.strip() == "commit" else "RJ-HAS none")
    elif verb == "fetch":
        k = bump("fetch")
        bf = os.path.join(jd, "sync.bundle")
        shutil.copyfile(bf, os.path.join(T, "bundle.%d" % k))
        with open(os.path.join(T, "heads.%d" % k), "w") as f:
            f.write(git("-C", repo, "bundle", "list-heads", bf).stdout)
        r = git("-C", repo, "fetch", "-q", bf, "+refs/remote-job/tip/%s:refs/remote-job/incoming/%s" % (name, name))
        os.remove(bf)
        if r.returncode != 0:
            out("RJ-FETCH FAIL the bundle was refused")
            return
        git("-C", repo, "update-ref", "refs/remote-job/done/" + sha, sha)
        out("RJ-FETCH OK")
    elif verb == "start":
        bump("start")
        if MODE == "lostnone":
            sys.exit(255)
        run_job(name, sha, jd)
        if MODE == "loststart":
            sys.exit(255)
        out("RJ-START OK 4242")
    elif verb == "poll":
        k = bump("poll")
        if MODE == "pollfail" and k == 1:
            sys.exit(255)
        done = os.path.join(jd, "done")
        if os.path.exists(done):
            out("RJ-STATE DONE " + open(done).read().strip())
        elif MODE == "dead":
            out("RJ-STATE DEAD")
        else:
            out("RJ-STATE NONE")
    elif verb == "stop":
        out("RJ-STOP 0")
    elif verb == "collect":
        pp = os.path.join(jd, "job.patch")
        src = os.path.join(REM, "state", name + "-20250101-000000.patch")
        if salvage:
            src = os.environ.get("FAKE_SALVAGE", "")
        if src and os.path.exists(src):
            shutil.copyfile(src, pp)
            out("RJ-PATCH %d" % os.path.getsize(pp))
        else:
            out("RJ-PATCH NONE")
        with open(os.path.join(jd, "gate.lines"), "w") as f:
            f.write("gate: ok go test ./pkg/" + NL)
        out("RJ-GATE 1")
        out("RJ-COLLECT OK")
    elif verb == "clean":
        shutil.rmtree(jd, ignore_errors=True)
        out("RJ-CLEAN OK")


def scp(args):
    if "BatchMode=yes" not in args:
        log("scp-without-batchmode")
        sys.exit(255)
    src, dst = args[-2], args[-1]
    host = os.environ["FAKE_HOST"] + ":"
    if src.startswith(host):
        p = rpath(src)
        log("scp down " + os.path.basename(p))
        if MODE == "patchfail" and p.endswith("job.patch") and bump("patchcopy") == 1:
            sys.exit(1)
        if not os.path.isfile(p):
            sys.exit(1)
        shutil.copyfile(p, dst)
    elif dst.startswith(host):
        p = rpath(dst)
        log("scp up " + os.path.basename(p))
        if not os.path.isdir(os.path.dirname(p)):
            sys.exit(1)
        shutil.copyfile(src, p)
    else:
        sys.exit(2)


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
export FAKE_T=$T0 FAKE_PY=$PY FAKE_HOST=fakehost
FAKE_KITHASH=$("$PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$TD/remote-job.ps1")
export FAKE_KITHASH
export DRAFTS_ENV=$T0/no-such.env DRAFTS_REMOTE_JOB_HOST=fakehost DRAFTS_REMOTE_JOB_ROOT=C:/rj/root
export DRAFTS_REMOTE_JOB_POLL=1 DRAFTS_REMOTE_JOB_RETRY_WAIT=0 DRAFTS_STATE=$T0/st DRAFTS_GATE_LOG=$T0/gate.log
export DRAFTS_REMOTE_JOB_PYTHON=$PY

# ---------- the scratch repository: two commits, another branch, a stash, an untracked file ----------
R0=$T0/repo
mkdir -p "$R0/pkg"
tg -C "$R0" init -q
tg -C "$R0" config user.email t@example.invalid; tg -C "$R0" config user.name t; tg -C "$R0" config core.autocrlf false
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

# The job's patch, made by git in a scratch clone: an edit and a new file.
G2=$T0/gen
tg clone -q -c core.autocrlf=false "$R0" "$G2"
tg -C "$G2" checkout -q --detach "$BASE"
echo 'changed line' > "$G2/b.txt"
mkdir -p "$G2/pkg/new"; echo 'package new' > "$G2/pkg/new/c.go"
tg -C "$G2" add -A
tg -c diff.noprefix=false -c diff.mnemonicPrefix=false -C "$G2" diff --cached --binary --no-color --no-ext-diff \
  --src-prefix=a/ --dst-prefix=b/ "$BASE" > "$T0/good.patch"
# A symbolic-link patch, by hand.
lines 'diff --git a/link b/link' 'new file mode 120000' 'index 0000000..1111111' '--- /dev/null' '+++ b/link' \
  '@@ -0,0 +1 @@' '+../../outside' > "$T0/sym.patch"

# Hooks in the scratch repository: none may fire.
for h in post-checkout reference-transaction post-index-change post-commit; do
  lines '#!/bin/sh' "echo $h >> '$T0/hookfired'" > "$R0/.git/hooks/$h"
  chmod +x "$R0/.git/hooks/$h"
done
echo 'Write a test.' > "$T0/brief.md"

fresh() { rm -f "$T0"/calls "$T0"/count.* "$T0"/bundle.* "$T0"/heads.*; }
run() {  # $1 job name, then extra arguments
  local nm=$1; shift
  fresh
  bash "$RJ" "$nm" "$T0/brief.md" "$BASE" 5 -ApplyTextCalls "$@" > "$T0/out" 2>&1; RC=$?
}
count() { if [ -f "$T0/count.$1" ]; then cat "$T0/count.$1"; else echo 0; fi; }
prereqs() { awk 'NR > 1 && /^$/ { exit } NR > 1 && /^-/ { c++ } END { print c + 0 }' "$1"; }
show() { tr -cd 'A-Za-z0-9 ._:/()=,-' < "$T0/out" | cut -c1-300; }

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
refuse "poll not a number" env DRAFTS_REMOTE_JOB_POLL=x bash "$RJ" cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "name upper case" bash "$RJ" Cc-fq-a "$T0/brief.md" "$BASE" 5
refuse "name with _" bash "$RJ" cc_fq "$T0/brief.md" "$BASE" 5
refuse "name starting with -" bash "$RJ" -cc "$T0/brief.md" "$BASE" 5
refuse "name too long" bash "$RJ" "$LONG" "$T0/brief.md" "$BASE" 5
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

# ---------- a good run; the incremental bundle is refused once (a stale done ref), then a full one ----------
tg -C "$R0" update-ref refs/remote-job/done/"$C1" "$C1"   # claims the remote has C1; the fake remote is empty
export FAKE_MODE=good FAKE_PATCH=$T0/good.patch
run cc-fq-t1
W1=$R0/.claude/worktrees/cc-fq-t1
ck '[ $RC = 0 ]' "good run: rc $RC: $(show)"
ck '[ "$(count fetch)" = 2 ] && [ "$(prereqs "$T0/bundle.1")" -ge 1 ] && [ "$(prereqs "$T0/bundle.2")" = 0 ]' \
  "incremental refusal falls back once to a full bundle (fetches $(count fetch))"
ck '[ "$(awk "{print \$2}" "$T0/heads.2")" = refs/remote-job/tip/cc-fq-t1 ] && [ "$(wc -l < "$T0/heads.2" | tr -d " ")" = 1 ]' \
  "the bundle holds one ref only: $(cat "$T0/heads.2" 2>/dev/null)"
ck '! git -C "$T0/remote/repo" cat-file -e "$OTHER" 2>/dev/null' "another branch reached the remote"
ck '! git -C "$T0/remote/repo" cat-file -e "$STASH" 2>/dev/null' "the stash reached the remote"
ck '! git -C "$T0/remote/repo" cat-file -e "$WORKBLOB" 2>/dev/null' "an untracked file reached the remote"
ck 'git -C "$T0/remote/repo" cat-file -e "$BASE" 2>/dev/null' "the base is not on the remote"
ck 'tg -C "$R0" rev-parse -q --verify "refs/remote-job/done/$BASE" > /dev/null' "no local done ref for the base"
ck '! tg -C "$R0" rev-parse -q --verify "refs/remote-job/tip/cc-fq-t1" > /dev/null' "the tip ref was left behind"
ck 'grep -q -F "Worktree: $W1  (branch worker/cc-fq-t1, base $BASE" "$T0/out"' "no local Worktree line: $(show)"
P1=$(grep -a '^Patch: ' "$T0/out" | head -1 | cut -c8-)
ck 'case $P1 in "$T0/st/cc-fq-t1-"*.patch) [ -f "$P1" ] ;; *) false ;; esac' "no local Patch line: $P1"
ck 'grep -q -F "Patch: model text stays as it is" "$T0/out"' "the model's text after --- was changed"
ck '! grep -E "^(Patch|Worktree|Clean up): " "$T0/out" | grep -q "C:/rj"' "a remote path is left in a Patch, Worktree or Clean up line"
ck 'grep -q "^Raw output (on the remote): C:/rj/root/state/run-x.json" "$T0/out"' "the Raw output line is not marked as remote"
ck '[ "$(cat "$W1/b.txt" 2>/dev/null)" = "changed line" ] && [ -f "$W1/pkg/new/c.go" ]' "the patch was not applied"
ck 'tg -C "$W1" diff --cached --name-only | grep -q pkg/new/c.go' "the patch is not in the index"
ck 'grep -q "^ssh clean$" "$T0/calls"' "the remote was not cleaned after a good run"
ck 'grep -q "^\[remote\] gate: ok go test" "$T0/gate.log"' "the gate's lines did not reach the local gate log"
ck '! grep -q -i warning "$T0/out"' "a warning in a good run: $(show)"
ck '! grep -q without-batchmode "$T0/calls"' "an ssh or scp call without BatchMode"

# ---------- the base already on the remote: no bundle ----------
run cc-fq-t2
ck '[ $RC = 0 ] && [ "$(count fetch)" = 0 ]' "second run: rc $RC, fetches $(count fetch)"

# ---------- a symbolic-link patch: refused, exit 3, patch kept, remote not cleaned ----------
FAKE_PATCH=$T0/sym.patch run cc-fq-t3
W3=$R0/.claude/worktrees/cc-fq-t3
P3=$(grep -a '^Patch: ' "$T0/out" | head -1 | cut -c8-)
ck '[ $RC = 3 ]' "symlink patch: rc $RC"
ck '[ "$(grep -c "^WARNING" "$T0/out")" = 1 ] && grep -q "^WARNING: remote-job: the patch was refused (mode 120000" "$T0/out"' "symlink patch: one WARNING line: $(show)"
ck '[ -f "$P3" ] && cmp -s "$P3" "$T0/sym.patch" && grep "^WARNING" "$T0/out" | grep -q -F "$P3"' "symlink patch not kept where the log names it: $P3"
ck '! grep -q "^ssh clean$" "$T0/calls"' "the remote was cleaned after a refused patch"
ck '[ -d "$W3" ] && [ ! -e "$W3/link" ] && [ ! -L "$W3/link" ]' "a link was made"

# ---------- a lost answer to the start call: the job is found, never started twice ----------
FAKE_MODE=loststart run cc-fq-t4
ck '[ $RC = 0 ] && [ "$(count start)" = 1 ] && [ -f "$R0/.claude/worktrees/cc-fq-t4/pkg/new/c.go" ]' "lost start answer: rc $RC, starts $(count start): $(show)"
FAKE_MODE=lostnone run cc-fq-t5
ck '[ $RC = 6 ] && [ "$(count start)" = 1 ]' "lost start, nothing there: rc $RC, starts $(count start)"
ck 'grep -q "^NOT STARTED" "$T0/out"' "lost start, nothing there: no NOT STARTED line"

# ---------- a failed poll is only a retry ----------
FAKE_MODE=pollfail run cc-fq-t6
ck '[ $RC = 0 ] && [ "$(count poll)" -ge 2 ]' "failed poll: rc $RC, polls $(count poll): $(show)"

# ---------- two dead polls: salvage, console kept, exit 8 ----------
FAKE_MODE=dead run cc-fq-t7
ck '[ $RC = 8 ] && [ "$(count poll)" = 2 ]' "dead launcher: rc $RC, polls $(count poll)"
ck 'grep -q "partial work line" "$T0/out"' "dead launcher: the console was not salvaged: $(show)"
ck 'grep -q "^ssh stop$" "$T0/calls" && grep -q "^ssh collect salvage$" "$T0/calls"' "dead launcher: no stop or salvage call"
ck 'grep -q "^Outcome: yielded" "$T0/out" && grep -q -F "Worktree: $R0/.claude/worktrees/cc-fq-t7" "$T0/out"' "dead launcher: no Outcome/Worktree lines"

# ---------- the patch copy fails once: one retry ----------
FAKE_MODE=patchfail run cc-fq-t8
ck '[ $RC = 0 ] && [ "$(count patchcopy)" = 2 ]' "patch copy retry: rc $RC, copies $(count patchcopy)"

# ---------- another job running on the remote; a remote kit that differs ----------
FAKE_MODE=busy run cc-fq-t9
ck '[ $RC = 6 ] && ! grep -q "^ssh start" "$T0/calls"' "busy remote: rc $RC"
FAKE_KITHASH=0000000000000000000000000000000000000000000000000000000000000000 run cc-fq-t10
ck '[ $RC = 6 ] && grep -q deploy-kit "$T0/out"' "differing kit: rc $RC: $(show)"

ck '[ ! -f "$T0/hookfired" ]' "a hook in the scratch repository fired: $(paste -sd ' ' "$T0/hookfired" 2>/dev/null)"

echo "test-remote-job: $n checks, $fails failed"
[ $fails = 0 ]
