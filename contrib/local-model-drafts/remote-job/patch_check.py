r"""Checks a patch that came back from the remote machine before it is applied here.

usage: patch_check.py --base-tree FILE PATCH
  FILE is the output of `git ls-tree -r -z <base>` (the base the patch is applied to; required).
  Prints "ok" (exit 0) or "refused: <reason>" (exit 1); 2 = unreadable input or wrong use (also a refusal).

The patch is read as bytes and treated as untrusted. Only the output of `git diff --cached --binary` is accepted,
parsed strictly from the first line to the last: every line must be a header this checker knows, a counted hunk
line, or a line of a binary block. Anything else is refused, so no header can hide where `git apply` would read it
and this checker would not. Refused:
- a mode or index line with mode 120000 (symbolic link) or 160000 (gitlink), or any mode but 100644 and 100755;
- any old or new name, or any parent folder of one, that is a symbolic link or gitlink in the base (git apply takes
  the mode of the existing entry when the patch names none, so a rename, copy or edit of a link stays a link);
- a path (diff --git, ---, +++, rename from/to, copy from/to; C-style quoted names decoded) that is absolute, has a
  drive letter, a backslash, a colon (NTFS stream), a control byte, an empty, "." or ".." part, a part equal to
  .git in any letter case (also with trailing dots or spaces, Unicode characters that some file systems ignore, or
  the short name git~1), a part ending in a dot or a space, a part with "~" and a digit (a Windows short name), a
  Windows device name (CON PRN AUX NUL COM0-9 LPT0-9 CONIN$ CONOUT$ CLOCK$, any case, any extension), a path
  over 400 bytes, or that is not UTF-8;
- a name, or a folder of one, that equals a link or gitlink of the base only after Unicode NFC and case folding;
- two target names that are equal after Unicode NFC and case folding; a target's folder that folds onto another
  target (a file and a folder of one name; a deleted file and a folder of exactly its spelling are allowed), or
  onto another target's folder with a different spelling; and a new name that equals a path (or folder) of the
  base only after folding;
- names that do not agree between the diff --git line and the ---, +++, rename and copy lines;
- contradictions git would refuse: new and deleted mode together, a rename or copy that is also new or deleted, a
  repeated header, a similarity over 100%, a lone old or new mode line, a file patch with nothing in it, a binary
  patch without a full index line, an empty patch;
- over 5000 file patches, over 200 MB of binary output;
- a binary block (both blocks of a binary patch, forward and reverse) that does not decode: each block's base85
  lines are decoded and inflated, never past the cap; "literal N" must inflate to exactly N bytes, which count
  against the 200 MB; "delta N" must inflate to its N bytes of delta, and the target size in the delta's header
  counts against the 200 MB; at most 400 MB are inflated per patch;
- a line it cannot parse, a hunk with too few or too many lines, a patch not ending in a newline, over 20 MB.
"""
import base64
import re
import sys
import unicodedata
import zlib

LIMIT = 20 * 1024 * 1024
MAX_FILES = 5000
MAX_PATH = 400
MAX_BINARY = 200 * 1024 * 1024
DEVICES = set(["con", "prn", "aux", "nul", "conin$", "conout$", "clock$"] +
              ["com%d" % d for d in range(0, 10)] + ["lpt%d" % d for d in range(0, 10)] +
              ["com" + chr(c) for c in (0xB9, 0xB2, 0xB3)] + ["lpt" + chr(c) for c in (0xB9, 0xB2, 0xB3)])
NL = 10
BS = 92  # backslash
DQ = 34  # double quote
MODES_OK = (b"100644", b"100755")
MODES_LINK = (b"120000", b"160000")
# Code points some file systems ignore in names (so ".g" + one of them + "it" can be .git there).
IGNORABLE = set([0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                 0x206A, 0x206B, 0x206C, 0x206D, 0x206E, 0x206F, 0xFEFF])
B85 = set(b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~")
C_ESC = {ord("a"): 7, ord("b"): 8, ord("t"): 9, ord("n"): 10, ord("v"): 11, ord("f"): 12, ord("r"): 13,
         DQ: DQ, BS: BS}

RE_HUNK = re.compile(rb"@@ -(\d{1,9})(?:,(\d{1,9}))? \+(\d{1,9})(?:,(\d{1,9}))? @@(?: .*)?")
RE_INDEX = re.compile(rb"index ([0-9a-f]{7,64})\.\.([0-9a-f]{7,64})(?: ([0-9]{6}))?")
RE_MODE = re.compile(rb"(old mode|new mode|deleted file mode|new file mode) ([0-9]{6})")
RE_SIM = re.compile(rb"(similarity|dissimilarity) index (\d{1,3})%")
RE_FULL = re.compile(rb"[0-9a-f]{40}|[0-9a-f]{64}")
RE_TREE = re.compile(rb"([0-7]{6}) (blob|tree|commit) ([0-9a-f]{40}|[0-9a-f]{64})\t(.+)", re.S)
RE_BIN = re.compile(rb"(literal|delta) (\d{1,10})")


class Refused(Exception):
    pass


def unquote(s):
    """A C-style quoted name (s starts with a double quote) -> (bytes, rest after the closing quote)."""
    out = bytearray()
    i = 1
    while i < len(s):
        c = s[i]
        if c == DQ:
            return bytes(out), s[i + 1:]
        if c == BS:
            if i + 1 >= len(s):
                break
            n = s[i + 1]
            if n in C_ESC:
                out.append(C_ESC[n])
                i += 2
                continue
            o = s[i + 1:i + 4]
            if len(o) == 3 and all(48 <= x <= 55 for x in o):
                v = int(o.decode("ascii"), 8)
                if v > 255:
                    raise Refused("bad octal escape in a quoted name")
                out.append(v)
                i += 4
                continue
            raise Refused("unknown escape in a quoted name")
        out.append(c)
        i += 1
    raise Refused("unterminated quoted name")


def one_name(s):
    """The whole rest of a line as one name: quoted (nothing may follow) or as is."""
    if s[:1] == bytes([DQ]):
        name, rest = unquote(s)
        if rest:
            raise Refused("text after a quoted name")
        return name
    return s


def check_path(p):
    """None when the path (without its a/ or b/ prefix) is safe, else the reason."""
    if not p:
        return "an empty path"
    if len(p) > MAX_PATH:
        return "a path over %d bytes" % MAX_PATH
    if any(c < 32 or c == 127 for c in p):
        return "a control byte in a path"
    if p[:1] == b"/":
        return "an absolute path"
    if len(p) >= 2 and p[1:2] == b":" and p[:1].isalpha():
        return "a drive letter in a path"
    if BS in p:
        return "a backslash in a path"
    if b":" in p:
        return "a colon (NTFS stream) in a path"
    try:
        text = p.decode("utf-8")
    except UnicodeDecodeError:
        return "a path that is not UTF-8"
    for part in text.split("/"):
        if part == "":
            return "an empty part in a path"
        if part in (".", ".."):
            return "a .. or . part in a path"
        bare = "".join(ch for ch in part if ord(ch) not in IGNORABLE)
        stripped = bare.rstrip(". ")
        if stripped == "":
            return "a part of only dots or spaces in a path"
        low = stripped.lower()
        if low == ".git":
            return "a .git part in a path"
        if re.fullmatch(r"git~[0-9]+", low):
            return "a git~1 (short .git) part in a path"
        if part[-1] in ". ":
            return "a part ending in a dot or a space in a path"
        if re.search(r"~[0-9]", part):
            return "a ~ and a digit (a Windows short name) in a path"
        if bare.split(".")[0].rstrip(" ").lower() in DEVICES:
            return "a Windows device name in a path"
    return None


def fold(p):
    """The name as a case-insensitive, normalising file system may see it (p is checked UTF-8)."""
    return unicodedata.normalize("NFC", p.decode("utf-8")).casefold()


def parents(p):
    """p and every parent folder of it: b"a/b/c" -> [b"a", b"a/b", b"a/b/c"]."""
    parts = p.split(b"/")
    return [b"/".join(parts[:k]) for k in range(1, len(parts) + 1)]


def read_base_tree(data):
    """`git ls-tree -r -z` output -> {path: mode}. Raises Refused when it does not parse."""
    out = {}
    if not data:
        return out
    if data[-1:] != b"\0":
        raise Refused("the base tree list does not end with a NUL")
    for ent in data[:-1].split(b"\0"):
        m = RE_TREE.fullmatch(ent)
        if not m or m.group(4) in out:
            raise Refused("the base tree list does not parse")
        out[m.group(4)] = m.group(1)
    return out


class Base(object):
    """The base tree: its modes, and every path and folder of it after folding."""

    def __init__(self, modes):
        self.modes = modes
        self.folded = {}
        self.link_folds = set()
        for p in modes:
            for q in parents(p):
                try:
                    self.folded.setdefault(fold(q), set()).add(q)
                except UnicodeDecodeError:
                    pass
            if modes[p] in MODES_LINK:
                try:
                    self.link_folds.add(fold(p))
                except UnicodeDecodeError:
                    pass

    def check_link(self, p):
        """p (a checked UTF-8 path) or a folder of it is a link or gitlink of the base, also only after folding."""
        for q in parents(p):
            if self.modes.get(q) in MODES_LINK:
                return "a name in or at a link or gitlink of the base (%s)" % q.decode("utf-8", "replace")
            if fold(q) in self.link_folds:
                return "a name in or at a link or gitlink of the base only after case folding (%s)" % \
                    q.decode("utf-8", "replace")
        return None

    def check_new(self, p):
        """A new name: none of its folders or itself may equal a base path only after folding."""
        for q in parents(p):
            seen = self.folded.get(fold(q))
            if seen and q not in seen:
                return "a new name that equals a path of the base only after case folding"
        return None


def git_line_names(rest):
    """Every (old, new) split of the rest of a diff --git line with prefixes a/ and b/ (prefixes removed)."""
    cands = []
    if rest[:1] == bytes([DQ]):
        a, tail = unquote(rest)
        if tail[:1] != b" ":
            raise Refused("unparsable diff --git line")
        b = one_name(tail[1:])
        cands.append((a, b))
    else:
        for i in range(len(rest)):
            if rest[i:i + 1] != b" ":
                continue
            tail = rest[i + 1:]
            if tail[:1] == bytes([DQ]):
                try:
                    cands.append((rest[:i], one_name(tail)))
                except Refused:
                    pass
            elif tail[:2] == b"b/":
                cands.append((rest[:i], tail))
    out = []
    for a, b in cands:
        if a[:2] == b"a/" and b[:2] == b"b/":
            out.append((a[2:], b[2:]))
    if not out:
        raise Refused("unparsable diff --git line")
    return out


def side_name(s, prefix):
    """--- / +++ name: /dev/null -> None; else the name without its prefix. git may end the name with a TAB."""
    if s[:1] != bytes([DQ]) and s.endswith(bytes([9])):
        s = s[:-1]
    if s == b"/dev/null":
        return None
    n = one_name(s)
    if n[:2] != prefix:
        raise Refused("a ---/+++ name without the %s prefix" % prefix.decode())
    return n[2:]


def b85_line_ok(line):
    if len(line) < 6:
        return False
    c = line[0]
    if 65 <= c <= 90:
        n = c - 64
    elif 97 <= c <= 122:
        n = c - 96 + 26
    else:
        return False
    body = line[1:]
    if len(body) != ((n + 3) // 4) * 5:
        return False
    return all(x in B85 for x in body)


def b85_line_bytes(line, at):
    """The bytes of one checked base85 line (b85_line_ok): its length letter says how many of the decoded bytes
    count."""
    c = line[0]
    n = c - 64 if 65 <= c <= 90 else c - 96 + 26
    try:
        raw = base64.b85decode(line[1:])
    except ValueError:
        raise Refused("binary patch data that does not decode at line %d" % at)
    return raw[:n]


def inflate_exact(raw, size, at):
    """raw inflated (zlib), at most size + 1 bytes made; refused unless it is one whole stream of exactly size
    bytes."""
    d = zlib.decompressobj()
    try:
        out = d.decompress(raw, size + 1)
    except zlib.error:
        raise Refused("binary patch data that does not inflate at line %d" % at)
    if len(out) != size or not d.eof or d.unused_data or d.unconsumed_tail:
        raise Refused("binary patch data that does not inflate to its declared size at line %d" % at)
    return out


def delta_target_size(data, at):
    """The target size of a git binary delta: its header is two sizes (source, then target), each 7 bits a byte,
    low bits first, the high bit set on every byte but the last."""
    i = 0
    vals = []
    for _ in range(2):
        v = 0
        shift = 0
        while True:
            if i >= len(data) or shift > 63:
                raise Refused("a binary delta with a bad header at line %d" % at)
            c = data[i]
            i += 1
            v |= (c & 0x7F) << shift
            shift += 7
            if not c & 0x80:
                break
        vals.append(v)
    return vals[1]


class Run(object):
    """What one patch has used so far: targets, their folders, binary bytes."""

    def __init__(self, base):
        self.base = base
        self.targets = {}    # folded target name -> (name, is a deletion)
        self.folders = {}    # folded folder of a target -> (spelling, every target under it is a deletion)
        self.binary = 0
        self.inflated = 0


def check_bytes(data, limit=LIMIT, base=None):
    """Raises Refused with the reason; returns the number of file patches. base: {path: mode} of the base tree
    (read_base_tree); None is an empty base."""
    if len(data) > limit:
        raise Refused("the patch is over %d bytes" % limit)
    if not data:
        raise Refused("an empty patch")
    if data[-1] != NL:
        raise Refused("the patch does not end with a newline")
    run = Run(Base(base or {}))
    lines = data[:-1].split(bytes([NL]))
    i = 0
    files = 0
    total = len(lines)
    while i < total:
        line = lines[i]
        if not line.startswith(b"diff --git "):
            raise Refused("line %d is not a diff --git header" % (i + 1))
        files += 1
        if files > MAX_FILES:
            raise Refused("over %d file patches" % MAX_FILES)
        i = check_file(lines, i, run)
    return files


def check_names(run, a, b, is_new, is_del, start):
    """The picked old name a and new name b of one file patch, against the base and the other targets."""
    for p in (a, b):
        r = run.base.check_link(p)
        if r:
            raise Refused("%s (line %d)" % (r, start))
    if a != b or is_new:
        r = run.base.check_new(b)
        if r:
            raise Refused("%s (line %d)" % (r, start))
    t = fold(b)
    if t in run.targets:
        raise Refused("two target names that are equal after case folding (line %d)" % start)
    # A file and a folder of one name, in any spelling, is refused; a deleted file and a folder of exactly its
    # spelling (a file replaced by a folder, or the other way round) is not.
    if t in run.folders:
        q, only_del = run.folders[t]
        if q != b or not (is_del or only_del):
            raise Refused("a target name that folds onto a folder of another target (line %d)" % start)
    for q in parents(b)[:-1]:
        fq = fold(q)
        if fq in run.targets:
            name, was_del = run.targets[fq]
            if name != q or not (is_del or was_del):
                raise Refused("a folder of a target that folds onto another target (line %d)" % start)
        if fq in run.folders:
            name, only_del = run.folders[fq]
            if name != q:
                raise Refused("two folders of targets that are equal only after case folding (line %d)" % start)
            run.folders[fq] = (name, only_del and is_del)
        else:
            run.folders[fq] = (q, is_del)
    run.targets[t] = (b, is_del)


def check_file(lines, i, run=None):
    """One file patch starting at lines[i] (its diff --git line). Returns the index of the next line."""
    if run is None:
        run = Run(Base({}))
    start = i + 1
    cands = git_line_names(lines[i][len(b"diff --git "):])
    for a, b in cands:
        for p in (a, b):
            r = check_path(p)
            if r:
                raise Refused("%s (line %d)" % (r, start))
    i += 1
    total = len(lines)
    seen = {}
    names = {}
    is_new = is_del = False
    while i < total:
        line = lines[i]
        m = RE_MODE.fullmatch(line)
        if m:
            if m.group(2) in MODES_LINK:
                raise Refused("mode %s (link or gitlink) at line %d" % (m.group(2).decode(), i + 1))
            if m.group(2) not in MODES_OK:
                raise Refused("unexpected mode %s at line %d" % (m.group(2).decode(), i + 1))
            key = m.group(1)
            if key in seen:
                raise Refused("a repeated header at line %d" % (i + 1))
            seen[key] = 1
            is_new = is_new or key == b"new file mode"
            is_del = is_del or key == b"deleted file mode"
            i += 1
            continue
        m = RE_INDEX.fullmatch(line)
        if m:
            if m.group(3) is not None and m.group(3) in MODES_LINK:
                raise Refused("mode %s (link or gitlink) at line %d" % (m.group(3).decode(), i + 1))
            if m.group(3) is not None and m.group(3) not in MODES_OK:
                raise Refused("unexpected mode %s at line %d" % (m.group(3).decode(), i + 1))
            if b"index" in seen:
                raise Refused("a repeated header at line %d" % (i + 1))
            seen[b"index"] = 1
            if RE_FULL.fullmatch(m.group(1)) and RE_FULL.fullmatch(m.group(2)):
                seen[b"full index"] = 1
            i += 1
            continue
        m = RE_SIM.fullmatch(line)
        if m:
            if b"similarity" in seen:
                raise Refused("a repeated similarity header at line %d" % (i + 1))
            seen[b"similarity"] = 1
            if int(m.group(2)) > 100:
                raise Refused("a similarity over 100%% at line %d" % (i + 1))
            i += 1
            continue
        hit = False
        for key in (b"rename from ", b"rename to ", b"copy from ", b"copy to "):
            if line.startswith(key):
                if key in names:
                    raise Refused("a repeated header at line %d" % (i + 1))
                n = one_name(line[len(key):])
                r = check_path(n)
                if r:
                    raise Refused("%s (line %d)" % (r, i + 1))
                names[key] = n
                hit = True
                break
        if hit:
            i += 1
            continue
        break
    old = names.get(b"rename from ", names.get(b"copy from "))
    new = names.get(b"rename to ", names.get(b"copy to "))
    if (old is None) != (new is None) or (b"rename from " in names and b"copy to " in names) or \
            (b"copy from " in names and b"rename to " in names):
        raise Refused("incomplete rename or copy headers before line %d" % (i + 1))
    if is_new and is_del:
        raise Refused("new and deleted file mode together before line %d" % (i + 1))
    if old is not None and (is_new or is_del):
        raise Refused("a rename or copy that is also a new or deleted file before line %d" % (i + 1))
    if (b"old mode" in seen) != (b"new mode" in seen):
        raise Refused("a lone old or new mode line before line %d" % (i + 1))
    if (b"old mode" in seen) and (is_new or is_del):
        raise Refused("a mode change on a new or deleted file before line %d" % (i + 1))
    minus = plus = None
    has_sides = False
    if i < total and lines[i].startswith(b"--- "):
        if i + 1 >= total or not lines[i + 1].startswith(b"+++ "):
            raise Refused("a --- line without +++ at line %d" % (i + 1))
        minus = side_name(lines[i][4:], b"a/")
        plus = side_name(lines[i + 1][4:], b"b/")
        for p in (minus, plus):
            if p is not None:
                r = check_path(p)
                if r:
                    raise Refused("%s (line %d)" % (r, i + 1))
        if minus is None and not is_new:
            raise Refused("--- /dev/null without new file mode at line %d" % (i + 1))
        if plus is None and not is_del:
            raise Refused("+++ /dev/null without deleted file mode at line %d" % (i + 2))
        if is_new and minus is not None or is_del and plus is not None:
            raise Refused("a ---/+++ name that does not fit the file mode at line %d" % (i + 1))
        has_sides = True
    # The diff --git split that agrees with every other name this file patch gives.
    pick = []
    for a, b in cands:
        if old is not None and (a != old or b != new):
            continue
        if old is None and a != b:
            continue
        if minus is not None and minus != a:
            continue
        if plus is not None and plus != b:
            continue
        pick.append((a, b))
    if len(pick) != 1:
        raise Refused("names that do not agree (or an ambiguous diff --git line) at line %d" % (i + 1))
    check_names(run, pick[0][0], pick[0][1], is_new, is_del, start)
    if has_sides:
        i += 2
        if i >= total or not lines[i].startswith(b"@@ "):
            raise Refused("no hunk after the ---/+++ lines at line %d" % (i + 1))
        while i < total and lines[i].startswith(b"@@ "):
            i = check_hunk(lines, i)
        return i
    if i < total and lines[i] == b"GIT binary patch":
        if b"full index" not in seen:
            raise Refused("a binary patch without a full index line at line %d" % (i + 1))
        i += 1
        i = check_binary_block(lines, i, run)
        if i < total and RE_BIN.fullmatch(lines[i]):
            i = check_binary_block(lines, i, run)
        return i
    if i < total and not lines[i].startswith(b"diff --git "):
        raise Refused("line %d is not a header this checker knows" % (i + 1))
    if not (is_new or is_del or old is not None or b"old mode" in seen):
        raise Refused("a file patch with nothing in it at line %d" % start)
    return i


def check_hunk(lines, i):
    m = RE_HUNK.fullmatch(lines[i])
    if not m:
        raise Refused("unparsable hunk header at line %d" % (i + 1))
    old_n = int(m.group(2)) if m.group(2) is not None else 1
    new_n = int(m.group(4)) if m.group(4) is not None else 1
    if old_n == 0 and new_n == 0:
        raise Refused("an empty hunk at line %d" % (i + 1))
    i += 1
    total = len(lines)
    last = None
    while old_n > 0 or new_n > 0:
        if i >= total:
            raise Refused("the patch ends inside a hunk")
        line = lines[i]
        c = line[:1]
        if c == b" ":
            old_n -= 1
            new_n -= 1
        elif c == b"-":
            old_n -= 1
        elif c == b"+":
            new_n -= 1
        elif c == bytes([BS]) and last is not None:
            pass
        else:
            raise Refused("line %d inside a hunk is not a hunk line" % (i + 1))
        if old_n < 0 or new_n < 0:
            raise Refused("a hunk with more lines than its header says at line %d" % (i + 1))
        last = c
        i += 1
    # "\ No newline at end of file" may follow the last counted line.
    if i < total and lines[i][:1] == bytes([BS]):
        i += 1
    if i < total and not (lines[i].startswith(b"@@ ") or lines[i].startswith(b"diff --git ")):
        raise Refused("line %d after a hunk is not a header this checker knows" % (i + 1))
    return i


def check_binary_block(lines, i, run=None):
    total = len(lines)
    m = RE_BIN.fullmatch(lines[i]) if i < total else None
    if not m:
        raise Refused("a binary patch without a literal or delta line at line %d" % (i + 1))
    if run is None:
        run = Run(Base({}))
    at = i + 1
    kind, size = m.group(1), int(m.group(2))
    # Checked before anything is inflated: a literal's size is its output; a delta's size is the delta itself.
    if kind == b"literal":
        run.binary += size
        if run.binary > MAX_BINARY:
            raise Refused("over %d bytes of binary output at line %d" % (MAX_BINARY, at))
    elif size > MAX_BINARY:
        raise Refused("a binary delta over %d bytes at line %d" % (MAX_BINARY, at))
    run.inflated += size
    if run.inflated > 2 * MAX_BINARY:
        raise Refused("over %d bytes of binary data to inflate at line %d" % (2 * MAX_BINARY, at))
    i += 1
    raw = []
    while i < total and lines[i] != b"":
        if not b85_line_ok(lines[i]):
            raise Refused("line %d is not binary patch data" % (i + 1))
        raw.append(b85_line_bytes(lines[i], i + 1))
        i += 1
    if i >= total or not raw:
        raise Refused("an unterminated binary patch block before line %d" % (i + 1))
    data = inflate_exact(b"".join(raw), size, at)
    if kind == b"delta":
        run.binary += delta_target_size(data, at)
        if run.binary > MAX_BINARY:
            raise Refused("over %d bytes of binary output at line %d" % (MAX_BINARY, at))
    return i + 1


def main(argv):
    if len(argv) != 4 or argv[1] != "--base-tree":
        print("usage: patch_check.py --base-tree FILE PATCH")
        return 2
    try:
        with open(argv[2], "rb") as f:
            base = read_base_tree(f.read())
    except OSError as e:
        print("refused: the base tree list cannot be read (%s)" % e.__class__.__name__)
        return 2
    except Refused as e:
        print("refused: %s" % e)
        return 2
    try:
        with open(argv[3], "rb") as f:
            data = f.read(LIMIT + 1)
    except OSError as e:
        print("refused: the patch cannot be read (%s)" % e.__class__.__name__)
        return 2
    try:
        n = check_bytes(data, base=base)
    except Refused as e:
        print("refused: %s" % e)
        return 1
    print("ok (%d file patches)" % n)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
