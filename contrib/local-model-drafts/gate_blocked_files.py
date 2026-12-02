r"""Go files the model cannot edit at all: files whose current text the safety gate (drafts_gate.py) already
refuses, so any change to one of them makes every go command refuse (work that touches these files goes to a
human or another writer, and draft briefs list them up front).

  python -I gate_blocked_files.py [REPO]                       every refused non-test .go file in REPO's work tree
  python -I gate_blocked_files.py --brief FILE --base REV [REPO]  the paragraph a draft brief gets (empty: none named)

REPO defaults to the first repository in DRAFTS_REPOS. Read-only: it reads files (at REV through git show) and runs nothing else.
drafts_enqueue.py calls note_for_brief() for draft (logtriage) jobs.
"""
import os
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.append(os.path.dirname(os.path.abspath(__file__)))
import drafts_gate  # noqa: E402

MARK = "Files you cannot edit"
GO_TOKEN = re.compile(r"(?<![A-Za-z0-9_./-])((?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_-][A-Za-z0-9_.-]*\.go)(?![A-Za-z0-9_])")
PKG_ROOTS = drafts_gate._conf("DRAFTS_PKG_ROOTS", "internal|cmd")
# It becomes part of DIR_TOKEN, so it must be plain folder names: refused otherwise.
if not re.fullmatch(r"[A-Za-z0-9_-]+(\|[A-Za-z0-9_-]+)*", PKG_ROOTS):
    sys.exit("DRAFTS_PKG_ROOTS must be folder names separated by | (letters, digits, _ and -): %r" % PKG_ROOTS)
DIR_TOKEN = re.compile(r"(?<![A-Za-z0-9_./-])((?:%s)(?:/[A-Za-z0-9_.-]+)+)" % PKG_ROOTS)
REV_RE = re.compile(r"^[0-9a-f]{7,40}$")


def git(repo, *args):
    """git as the gate runs it: by absolute path (DRAFTS_GIT), from the scripts' folder, with no hooks and no
    fsmonitor. The repository path is made absolute first, since git does not run in the caller's folder."""
    try:
        argv = drafts_gate.git_argv("-C", os.path.abspath(repo), *args)
    except drafts_gate.Refused as e:
        raise RuntimeError(str(e))
    r = subprocess.run(argv, cwd=drafts_gate.HERE, capture_output=True)
    if r.returncode != 0:
        raise RuntimeError("git %s failed" % args[0])
    return r.stdout


def go_files(repo, rev=None):
    out = git(repo, "ls-tree", "-r", "-z", "--name-only", rev, "--") if rev else git(repo, "ls-files", "-z", "--", "*.go")
    return [p for p in out.decode("utf-8", "replace").split("\0") if p.endswith(".go")]


def refusal(repo, rel, rev=None):
    """The gate's reason for refusing the file as it stands (at rev when given), or None."""
    if rev is None:
        path, tmp = os.path.join(repo, rel), None
    else:
        fd, tmp = tempfile.mkstemp(suffix=".go")
        with os.fdopen(fd, "wb") as f:
            f.write(git(repo, "show", "%s:%s" % (rev, rel)))
        path = tmp
    try:
        drafts_gate.load_lists()
        drafts_gate.check_go_file(path, rel)
        return None
    except drafts_gate.Refused as e:
        return str(e).split(": ", 1)[-1]
    finally:
        if tmp:
            os.unlink(tmp)


def blocked(repo):
    out = []
    for rel in sorted(go_files(repo)):
        if rel.endswith("_test.go") or "/testdata/" in "/" + rel or rel.startswith("vendor/"):
            continue
        why = refusal(repo, rel)
        if why:
            out.append((rel, why))
    return out


def named_files(text, all_files):
    """The repository .go files a brief names: a path names the files it ends; a bare name names its file in a
    directory the brief also names, or the one file with that name."""
    dirs = set(DIR_TOKEN.findall(text))
    for tok in GO_TOKEN.findall(text):
        if "/" in tok:
            dirs.add(tok.rsplit("/", 1)[0])
    found = set()
    for tok in set(GO_TOKEN.findall(text)):
        hits = [f for f in all_files if f == tok or f.endswith("/" + tok)]
        if "/" not in tok and len(hits) > 1:
            near = [f for f in hits if f.rsplit("/", 1)[0] in dirs]
            hits = near
        found.update(hits)
    return sorted(found)


def paragraph(rows):
    if not rows:
        return ""
    lines = [MARK + ": the safety gate checks the whole of every changed Go file, and these already hold a name "
             "it refuses, so any edit to one of them, even a comment, makes every go command refuse. Do not edit "
             "them and do not try to prove the block. A brief item that needs one of them is for a Claude writer: "
             "list it in your final message as \"needs another writer: <file>\" and carry on with the rest."]
    lines += ["- %s" % rel for rel, _ in rows]
    return "\n".join(lines) + "\n"


def note_for_brief(repo, rev, text):
    """The paragraph for a draft brief (empty when it names no refused file or already carries the note)."""
    if MARK in text:
        return ""
    if not REV_RE.match(rev):
        raise ValueError("base must be a hex commit")
    rows = []
    for rel in named_files(text, go_files(repo, rev)):
        why = refusal(repo, rel, rev)
        if why:
            rows.append((rel, why))
    return paragraph(rows)


def default_repo():
    """The path of the first repository in DRAFTS_REPOS (the default repository), or the gate repository setting."""
    gate_repo = drafts_gate._conf("DRAFTS_GATE_REPO")
    if gate_repo:
        return gate_repo
    pairs = [p.split("=", 1) for p in drafts_gate._conf("DRAFTS_REPOS").split() if "=" in p]
    if not pairs:
        raise SystemExit("no repository: set DRAFTS_REPOS or DRAFTS_GATE_REPO")
    return pairs[0][1]


def main(args):
    if "--brief" in args:
        i, j = args.index("--brief"), args.index("--base")
        brief, rev = args[i + 1], args[j + 1]
        rest = [a for k, a in enumerate(args) if k not in (i, i + 1, j, j + 1)]
        repo = rest[0] if rest else default_repo()
        with open(brief, encoding="utf-8") as f:
            sys.stdout.write(note_for_brief(repo, rev, f.read()))
        return 0
    repo = args[0] if args else default_repo()
    rows = blocked(repo)
    for rel, why in rows:
        print("%s\t%s" % (rel, re.split(r"['\"]", why, maxsplit=1)[0].strip()))  # never print the matched literal
    print("%d files" % len(rows), file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
