"""Tests for patch_check.py (python3 -m unittest test_patch_check, from this folder; Python 3.9 or later).

Patches are built from lists of lines joined with a newline byte, so no test text needs escape sequences. The
GitApply class makes real patches with git in a scratch repository, checks them against the real base tree
(`git ls-tree -r -z`) and applies the accepted ones with `git apply --index --binary`."""
import base64
import os
import random
import shutil
import subprocess
import sys
import tempfile
import unittest
import zlib
from unittest import skipUnless

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import patch_check  # noqa: E402

NL = bytes([10])
CR = bytes([13])
TAB = bytes([9])
NUL = bytes([0])
BSL = bytes([92])
DQ = bytes([34])
H1 = b"index 1111111..2222222 100644"
FULL = "index " + "0" * 40 + ".." + "5" * 40
HERE = os.path.dirname(os.path.abspath(__file__))


def P(*lines):
    out = []
    for ln in lines:
        out.append(ln if isinstance(ln, bytes) else ln.encode("utf-8"))
    return NL.join(out) + NL


def edit(path="pkg/a.go", old="old line", new="new line"):
    return P("diff --git a/%s b/%s" % (path, path), "index 1111111..2222222 100644",
             "--- a/%s" % path, "+++ b/%s" % path, "@@ -1,2 +1,2 @@", " package a", "-" + old, "+" + new)


def add(path="pkg/new.go", body=("package a",)):
    return P("diff --git a/%s b/%s" % (path, path), "new file mode 100644", "index 0000000..3333333",
             "--- /dev/null", "+++ b/%s" % path, "@@ -0,0 +1,%d @@" % len(body), *["+" + b for b in body])


def rename(a, b):
    return P("diff --git a/%s b/%s" % (a, b), "similarity index 100%", "rename from " + a, "rename to " + b)


def copy(a, b):
    return P("diff --git a/%s b/%s" % (a, b), "similarity index 100%", "copy from " + a, "copy to " + b)


def git_line(path):
    """diff --git line with the same path on both sides (bytes path)."""
    return b"diff --git a/" + path + b" b/" + path


def tree(*entries):
    """A base tree list as `git ls-tree -r -z` prints it: (mode, path) pairs."""
    out = b""
    for mode, path in entries:
        kind = {"160000": "commit"}.get(mode, "blob")
        out += ("%s %s %s" % (mode, kind, "a" * 40)).encode() + TAB + path.encode("utf-8") + NUL
    return out


LINKS = tree(("100644", "pkg/a.go"), ("120000", "link"), ("120000", "ld"), ("160000", "sub"),
             ("100644", "README.md"), ("100644", "Docs/guide.md"))
EMPTY_LITERAL = ("literal 0", "HcmV?d00001", "")


def b85_lines(data, deflate=True):
    """data as git writes a binary block's lines: zlib, then 52 bytes a line, a length letter and base85."""
    z = zlib.compress(data) if deflate else data
    out = []
    for k in range(0, len(z), 52):
        chunk = z[k:k + 52]
        n = len(chunk)
        c = chr(ord("A") + n - 1) if n <= 26 else chr(ord("a") + n - 27)
        out.append(c.encode("ascii") + base64.b85encode(chunk, pad=True))
    return out


def binary(kind, size, data, deflate=True, reverse=EMPTY_LITERAL):
    """A binary modification of x.bin: one block of the given kind and declared size, then the reverse block."""
    return P("diff --git a/x.bin b/x.bin", FULL, "GIT binary patch", "%s %d" % (kind, size),
             *b85_lines(data, deflate), "", *reverse)


def delete(path):
    return P("diff --git a/%s b/%s" % (path, path), "deleted file mode 100644", "index 4444444..0000000",
             "--- a/%s" % path, "+++ /dev/null", "@@ -1 +0,0 @@", "-a")


class SmallCap(object):
    """patch_check.MAX_BINARY set to n for a with block."""

    def __init__(self, n):
        self.n = n

    def __enter__(self):
        self.old = patch_check.MAX_BINARY
        patch_check.MAX_BINARY = self.n

    def __exit__(self, *a):
        patch_check.MAX_BINARY = self.old


def refused(data, base=b""):
    try:
        patch_check.check_bytes(data, base=patch_check.read_base_tree(base))
    except patch_check.Refused as e:
        return str(e)
    return None


class Accepted(unittest.TestCase):
    def ok(self, data, base=b""):
        r = refused(data, base)
        self.assertIsNone(r, r)

    def test_edit(self):
        self.ok(edit())

    def test_add(self):
        self.ok(add())

    def test_empty_new_file(self):
        self.ok(P("diff --git a/e.txt b/e.txt", "new file mode 100644", "index 0000000..e69de29"))

    def test_delete(self):
        self.ok(P("diff --git a/pkg/old.go b/pkg/old.go", "deleted file mode 100644", "index 4444444..0000000",
                  "--- a/pkg/old.go", "+++ /dev/null", "@@ -1,2 +0,0 @@", "-package a", "-var x = 1"))

    def test_rename(self):
        self.ok(P("diff --git a/pkg/x.go b/pkg/y.go", "similarity index 90%", "rename from pkg/x.go",
                  "rename to pkg/y.go", H1, "--- a/pkg/x.go", "+++ b/pkg/y.go", "@@ -1 +1 @@", "-a", "+b"))

    def test_pure_rename_and_mode_change_of_regular_files(self):
        base = tree(("100644", "x.sh"), ("100644", "run.sh"))
        self.ok(rename("x.sh", "y.sh") + P("diff --git a/run.sh b/run.sh", "old mode 100644", "new mode 100755"),
                base)

    def test_copy_of_a_regular_file(self):
        self.ok(copy("pkg/a.go", "pkg/b.go"), LINKS)

    def test_edit_next_to_links(self):
        self.ok(edit(), LINKS)
        self.ok(add("linked.txt"), LINKS)        # a name that starts like "link" is not inside it
        self.ok(add("Docs/new.md"), LINKS)       # the same folder, the same letter case

    def test_binary(self):
        self.ok(P("diff --git a/img/a.bin b/img/a.bin", "new file mode 100644", FULL,
                  "GIT binary patch", "literal 0", "HcmV?d00001", "", "literal 0", "HcmV?d00001", ""))

    def test_binary_literal_and_delta_that_decode(self):
        body = bytes(range(256)) * 3
        self.ok(binary("literal", len(body), body))
        delta = bytes([10, 0xAC, 0x02]) + b"ops"          # source 10, target 300
        self.ok(binary("delta", len(delta), delta))

    def test_file_replaced_by_a_folder_and_shared_folders(self):
        self.ok(delete("x") + add("x/y"))
        self.ok(add("x/y") + delete("x"))
        self.ok(add("dir/x") + add("dir/y"))

    def test_two_files_and_no_newline_marker(self):
        self.ok(edit() + P("diff --git a/b.txt b/b.txt", H1, "--- a/b.txt", "+++ b/b.txt", "@@ -1 +1 @@", "-x",
                           "+y", BSL + b" No newline at end of file"))

    def test_header_like_text_inside_a_hunk(self):
        body = ["diff --git a/.git/config b/.git/config", "new file mode 120000", "rename to ../../x",
                "--- a/.git/hooks/x", "+++ b/C:/x", "index 1111111..2222222 160000", "@@ -1 +1 @@", "GIT binary patch"]
        data = P("diff --git a/doc.md b/doc.md", H1, "--- a/doc.md", "+++ b/doc.md",
                 "@@ -1,2 +1,%d @@" % (len(body) + 1), " top", "-gone", *["+" + b for b in body])
        self.ok(data)
        data = P("diff --git a/doc.md b/doc.md", H1, "--- a/doc.md", "+++ b/doc.md", "@@ -1,2 +1,1 @@",
                 " diff --git a/.git/x b/.git/x", "-- a/.git/x")
        self.ok(data)

    def test_crlf_content(self):
        data = P("diff --git a/w.txt b/w.txt", H1, "--- a/w.txt", "+++ b/w.txt", "@@ -1 +1 @@",
                 b"-old" + CR, b"+new" + CR)
        self.ok(data)

    def test_path_with_space_and_tab_after_name(self):
        self.ok(P("diff --git a/my dir/f.go b/my dir/f.go", H1, b"--- a/my dir/f.go" + TAB,
                  b"+++ b/my dir/f.go" + TAB, "@@ -1 +1 @@", "-a", "+b"))

    def test_quoted_non_ascii_name(self):
        q = DQ + b"a/caf" + BSL + b"303" + BSL + b"251.txt" + DQ
        q2 = DQ + b"b/caf" + BSL + b"303" + BSL + b"251.txt" + DQ
        self.ok(P(b"diff --git " + q + b" " + q2, H1, b"--- " + q, b"+++ " + q2, "@@ -1 +1 @@", "-a", "+b"))

    def test_names_that_only_look_special(self):
        for p in ("x.git", ".gitignore", "console.go", "nul2.txt", "com10", "auxiliary.c", "a~b", "v1.2/x"):
            self.ok(add(p))

    def test_limits_at_the_edge(self):
        self.ok(add("d/" + "x" * 398))                     # 400 bytes
        many = b"".join(add("f%d.txt" % k) for k in range(patch_check.MAX_FILES))
        self.ok(many)


class Refusals(unittest.TestCase):
    def no(self, data, word, base=b""):
        r = refused(data, base)
        self.assertIsNotNone(r, "accepted")
        self.assertIn(word, r)

    def test_empty(self):
        self.no(b"", "empty patch")

    def test_symlink_new_file(self):
        self.no(P("diff --git a/l b/l", "new file mode 120000", "index 0000000..1111111", "--- /dev/null",
                  "+++ b/l", "@@ -0,0 +1 @@", "+/etc/passwd"), "120000")

    def test_gitlink_in_index_line(self):
        self.no(P("diff --git a/sub b/sub", "index 1111111..2222222 160000", "--- a/sub", "+++ b/sub",
                  "@@ -1 +1 @@", "-Subproject commit 1", "+Subproject commit 2"), "160000")

    def test_mode_change_to_link(self):
        self.no(P("diff --git a/x b/x", "old mode 100644", "new mode 120000"), "120000")
        self.no(P("diff --git a/x b/x", "old mode 120000", "new mode 100644"), "120000")
        self.no(P("diff --git a/x b/x", "deleted file mode 160000", "index 1111111..0000000"), "160000")

    def test_odd_mode(self):
        self.no(P("diff --git a/x b/x", "old mode 100644", "new mode 100777"), "unexpected mode")
        self.no(P("diff --git a/x b/x", "old mode 100644", "new mode 100664"), "unexpected mode")

    # ---- the base tree (P1-1): a link or gitlink is never a name, or a folder of one, of the patch ----
    def test_modeless_rename_of_a_link(self):
        self.no(rename("link", "link2"), "link or gitlink of the base", LINKS)

    def test_modeless_copy_of_a_link_and_a_gitlink(self):
        self.no(copy("link", "l2"), "link or gitlink of the base", LINKS)
        self.no(copy("sub", "sub2"), "link or gitlink of the base", LINKS)
        self.no(rename("sub", "sub2"), "link or gitlink of the base", LINKS)

    def test_edit_of_a_link_in_place(self):
        self.no(P("diff --git a/link b/link", "--- a/link", "+++ b/link", "@@ -1 +1 @@", "-../x", "+/etc/shadow"),
                "link or gitlink of the base", LINKS)

    def test_copy_retargeting_a_link(self):
        self.no(P("diff --git a/link b/l3", "similarity index 50%", "copy from link", "copy to l3", H1,
                  "--- a/link", "+++ b/l3", "@@ -1 +1 @@", "-../x", "+/etc/shadow"), "link or gitlink", LINKS)

    def test_a_file_under_a_linked_folder_or_gitlink(self):
        self.no(add("ld/newfile"), "link or gitlink of the base", LINKS)
        self.no(add("sub/x.go"), "link or gitlink of the base", LINKS)
        self.no(rename("pkg/a.go", "ld/a.go"), "link or gitlink of the base", LINKS)

    def test_delete_of_a_link(self):
        self.no(P("diff --git a/link b/link", "deleted file mode 100644", "index 1111111..0000000",
                  "--- a/link", "+++ /dev/null", "@@ -1 +0,0 @@", "-../x"), "link or gitlink", LINKS)

    def test_base_tree_list_bad(self):
        with self.assertRaises(patch_check.Refused):
            patch_check.read_base_tree(b"100644 blob abc" + TAB + b"x" + NUL)
        with self.assertRaises(patch_check.Refused):
            patch_check.read_base_tree(tree(("100644", "x"))[:-1])
        with self.assertRaises(patch_check.Refused):
            patch_check.read_base_tree(tree(("100644", "x"), ("100644", "x")))

    # ---- names ----
    def test_absolute(self):
        self.no(edit(path="/etc/x"), "absolute")

    def test_drive_letter(self):
        self.no(edit(path="C:/x/y"), "drive letter")

    def test_backslash(self):
        p = b"a" + BSL + b"b.go"
        self.no(P(git_line(p), H1, b"--- a/" + p, b"+++ b/" + p, "@@ -1 +1 @@", "-a", "+b"), "backslash")

    def test_dotdot(self):
        self.no(edit(path="pkg/../../x"), "..")

    def test_dot_git_any_case(self):
        self.no(edit(path="sub/.GiT/config"), ".git")
        self.no(edit(path="sub/.git"), ".git")

    def test_dot_git_trailing_dot_or_space(self):
        self.no(edit(path=".git./config"), ".git")
        self.no(edit(path=".git /config"), ".git")

    def test_short_name(self):
        self.no(edit(path="GIT~1/config"), "git~1")
        self.no(edit(path="git~2/config"), "git~1")

    def test_trailing_dot_or_space(self):
        self.no(add("existing.txt."), "ending in a dot")
        self.no(add("existing.txt "), "ending in a dot or a space")
        self.no(add("dir./x"), "ending in a dot")

    def test_windows_short_names(self):
        self.no(add("LONGFI~1.TXT"), "short name")
        self.no(add("LONGDI~1/x"), "short name")

    def test_device_names(self):
        for p in ("CON", "aux.txt", "nul", "com1", "lpt9.txt", "CONIN$", "conout$.txt", "clock$", "dir/Prn.tar.gz",
                  "COM" + chr(0xB9), "COM0", "lpt0.txt", "dir/Com0"):
            self.no(add(p), "device name")

    def test_case_and_nfc_pairs(self):
        self.no(add("Config.txt") + add("config.txt"), "folding")
        nfc = "caf" + chr(0xE9) + ".txt"
        nfd = "cafe" + chr(0x301) + ".txt"
        self.no(add(nfc) + add(nfd), "folding")

    def test_a_folded_target_and_a_folder_of_another(self):
        self.no(add("a") + add("A/b"), "folds onto")
        self.no(add("x/y") + add("X"), "folds onto")
        self.no(add("x/y") + add("x"), "folds onto")           # a file and a folder of one name, same spelling
        self.no(add("Dir/x") + add("dir/y"), "only after case folding")
        self.no(add("Dir/x") + delete("dir/y"), "only after case folding")
        self.no(delete("x") + add("X/y"), "folds onto")          # a deleted file, a folder of another spelling

    def test_a_link_of_the_base_hit_only_after_folding(self):
        self.no(edit(path="LINK"), "link or gitlink of the base only after case folding", LINKS)
        self.no(edit(path="Ld/x"), "link or gitlink of the base only after case folding", LINKS)
        self.no(edit(path="SUB/x.go"), "link or gitlink of the base only after case folding", LINKS)
        self.no(delete("lInk"), "link or gitlink of the base only after case folding", LINKS)

    def test_new_name_folds_onto_the_base(self):
        self.no(add("readme.md"), "only after case folding", LINKS)
        self.no(add("docs/other.md"), "only after case folding", LINKS)
        self.no(rename("pkg/a.go", "PKG/a.go"), "only after case folding", LINKS)

    def test_path_too_long(self):
        self.no(add("d/" + "x" * 399), "over 400 bytes")

    def test_ntfs_stream(self):
        self.no(edit(path=".git::$INDEX_ALLOCATION/x"), "colon")

    def test_ignorable_code_point(self):
        p = (".g" + chr(0x200C) + "it/config").encode("utf-8")
        self.no(P(git_line(p), H1, b"--- a/" + p, b"+++ b/" + p, "@@ -1 +1 @@", "-a", "+b"), ".git")

    def test_not_utf8(self):
        p = b"x" + bytes([0xFF]) + b".go"
        self.no(P(git_line(p), H1, b"--- a/" + p, b"+++ b/" + p, "@@ -1 +1 @@", "-a", "+b"), "UTF-8")

    def test_control_byte_in_quoted_name(self):
        q = DQ + b"a/x" + BSL + b"ty" + DQ
        q2 = DQ + b"b/x" + BSL + b"ty" + DQ
        self.no(P(b"diff --git " + q + b" " + q2, H1, b"--- " + q, b"+++ " + q2, "@@ -1 +1 @@", "-a", "+b"),
                "control byte")

    def test_quoted_name_decoded_to_dot_git(self):
        q = DQ + b"a/" + BSL + b"056git/config" + DQ
        q2 = DQ + b"b/" + BSL + b"056git/config" + DQ
        self.no(P(b"diff --git " + q + b" " + q2, "--- " + "a/x", "+++ b/x", "@@ -1 +1 @@", "-a", "+b"), ".git")

    def test_rename_to_bad(self):
        self.no(P("diff --git a/x b/y", "similarity index 100%", "rename from x", "rename to ../y"), "..")

    def test_copy_from_bad(self):
        self.no(P("diff --git a/x b/y", "similarity index 100%", "copy from .git/HEAD", "copy to y"), ".git")

    def test_plus_plus_plus_bad(self):
        self.no(P("diff --git a/x b/x", H1, "--- a/x", "+++ b/.git/x", "@@ -1 +1 @@", "-a", "+b"), ".git")

    def test_names_disagree(self):
        self.no(P("diff --git a/x b/x", H1, "--- a/x", "+++ b/y", "@@ -1 +1 @@", "-a", "+b"), "agree")

    def test_rename_names_disagree(self):
        self.no(P("diff --git a/x b/y", "rename from x", "rename to z"), "agree")

    # ---- contradictions (P3-2) ----
    def test_new_and_deleted(self):
        self.no(P("diff --git a/x b/x", "new file mode 100644", "deleted file mode 100644"), "new and deleted")

    def test_rename_that_is_new(self):
        self.no(P("diff --git a/x b/y", "new file mode 100644", "rename from x", "rename to y"), "also a new")

    def test_repeated_headers(self):
        self.no(P("diff --git a/x b/y", "similarity index 90%", "similarity index 90%", "rename from x",
                  "rename to y"), "repeated")
        self.no(P("diff --git a/x b/x", "old mode 100644", "old mode 100644", "new mode 100755"), "repeated")
        self.no(P("diff --git a/x b/x", H1, H1, "--- a/x", "+++ b/x", "@@ -1 +1 @@", "-a", "+b"), "repeated")

    def test_similarity_over_100(self):
        self.no(P("diff --git a/x b/y", "similarity index 999%", "rename from x", "rename to y"), "over 100")

    def test_lone_mode_line(self):
        self.no(P("diff --git a/x b/x", "old mode 100644"), "lone")
        self.no(P("diff --git a/x b/x", "new mode 100755"), "lone")

    def test_file_patch_with_nothing_in_it(self):
        self.no(P("diff --git a/x b/x"), "nothing in it")
        self.no(P("diff --git a/x b/x", H1), "nothing in it")

    def test_the_same_file_twice(self):
        self.no(edit() + edit(), "folding")

    def test_binary_without_full_index(self):
        self.no(P("diff --git a/x.bin b/x.bin", "new file mode 100644", "index 0000000..5555555",
                  "GIT binary patch", "literal 0", "HcmV?d00001", ""), "full index")

    def test_binary_size_cap(self):
        # The declared size of a literal counts before anything is inflated.
        n = patch_check.MAX_BINARY + 1
        self.no(P("diff --git a/x.bin b/x.bin", "new file mode 100644", FULL, "GIT binary patch",
                  "literal %d" % n, "HcmV?d00001", "", "literal 0", "HcmV?d00001", ""), "binary output")
        # Both blocks count: 60 + 60 over a cap of 100.
        body = bytes(range(60))
        with SmallCap(100):
            self.assertIsNone(refused(binary("literal", 60, body)))
            self.no(binary("literal", 60, body, reverse=["literal 60"] + b85_lines(body) + [""]), "binary output")

    def test_binary_literal_of_a_wrong_size(self):
        body = bytes(range(200))
        self.no(binary("literal", 199, body), "declared size")
        self.no(binary("literal", 201, body), "declared size")
        self.no(binary("literal", 0, body), "declared size")

    def test_binary_data_that_does_not_inflate(self):
        self.no(binary("literal", 7, b"notzlib", deflate=False), "does not inflate")
        whole = zlib.compress(bytes(range(100)))
        self.no(binary("literal", 100, whole[:-6], deflate=False), "does not inflate")      # cut short
        self.no(binary("literal", 100, whole + b"junk", deflate=False), "declared size")    # text after it
        self.no(binary("literal", 3, b"abc", reverse=["literal 0", "H~~~~~00001", ""]), "does not decode")

    def test_binary_delta_target_counts(self):
        delta = bytes([10, 0xAC, 0x02]) + b"ops"          # source 10, target 300; 6 bytes of delta
        with SmallCap(299):
            self.no(binary("delta", len(delta), delta), "binary output")
        with SmallCap(300):
            self.assertIsNone(refused(binary("delta", len(delta), delta)))
        self.no(binary("delta", len(delta) + 1, delta), "declared size")
        self.no(binary("delta", 1, bytes([0x80])), "bad header")
        self.no(binary("delta", 2, bytes([5, 0x81])), "bad header")
        self.no(binary("delta", patch_check.MAX_BINARY + 1, delta), "binary delta over")

    def test_reverse_block_is_checked_too(self):
        body = bytes(range(50))
        self.no(binary("literal", 50, body, reverse=["literal 49"] + b85_lines(body) + [""]), "declared size")

    def test_too_many_files(self):
        many = b"".join(add("f%d.txt" % k) for k in range(patch_check.MAX_FILES + 1))
        self.no(many, "over 5000")

    # ---- parsing ----
    def test_crlf_headers(self):
        data = P(b"diff --git a/w.txt b/w.txt" + CR, H1.decode() + chr(13), b"--- a/w.txt" + CR,
                 b"+++ b/w.txt" + CR, "@@ -1 +1 @@", "-a", "+b")
        self.no(data, "control byte")

    def test_text_before_first_header(self):
        self.no(b"Subject: hi" + NL + edit(), "not a diff --git")

    def test_traditional_diff(self):
        self.no(P("--- a/x", "+++ b/x", "@@ -1 +1 @@", "-a", "+b"), "not a diff --git")

    def test_header_hidden_after_hunk(self):
        data = P("diff --git a/x b/x", H1, "--- a/x", "+++ b/x", "@@ -1 +1 @@", "-a", "+b", "+c")
        self.no(data, "after a hunk")
        data = P("diff --git a/x b/x", H1, "--- a/x", "+++ b/x", "@@ -1 +1 @@", "-a", "+b", "",
                 "diff --git a/y b/y", "new file mode 120000")
        self.no(data, "after a hunk")

    def test_hunk_too_short(self):
        data = P("diff --git a/x b/x", H1, "--- a/x", "+++ b/x", "@@ -1,3 +1,3 @@", " a",
                 "diff --git a/y b/y", "new file mode 100644")
        self.no(data, "not a hunk line")
        self.no(P("diff --git a/x b/x", H1, "--- a/x", "+++ b/x", "@@ -1,2 +1,2 @@", " a"), "ends inside")

    def test_empty_line_in_hunk(self):
        self.no(P("diff --git a/x b/x", H1, "--- a/x", "+++ b/x", "@@ -1,2 +1,2 @@", " a", "", " b"),
                "not a hunk line")

    def test_binary_files_differ_line(self):
        self.no(P("diff --git a/x.bin b/x.bin", H1, "Binary files a/x.bin and b/x.bin differ"), "knows")

    def test_bad_binary_data(self):
        self.no(P("diff --git a/x.bin b/x.bin", FULL, "GIT binary patch", "literal 3", "diff --git a/y b/y", ""),
                "binary patch data")

    def test_unknown_header(self):
        self.no(P("diff --git a/x b/x", "Index: x", "--- a/x", "+++ b/x", "@@ -1 +1 @@", "-a", "+b"), "knows")

    def test_no_final_newline(self):
        self.no(edit()[:-1], "newline")

    def test_too_big(self):
        r = None
        try:
            patch_check.check_bytes(edit(), limit=10)
        except patch_check.Refused as e:
            r = str(e)
        self.assertIn("over", r or "")
        self.assertEqual(patch_check.LIMIT, 20 * 1024 * 1024)

    def test_ambiguous_names(self):
        self.no(P("diff --git a/p b/q b/r", "old mode 100644", "new mode 100755"), "ambiguous")
        self.assertIsNone(refused(P("diff --git a/x b/y b/x b/y", "old mode 100644", "new mode 100755")))


def run_cli(args):
    r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "patch_check.py")] + args,
                       capture_output=True, text=True)
    return r.returncode, r.stdout


class Cli(unittest.TestCase):
    def test_ok_and_refused(self):
        with tempfile.TemporaryDirectory() as d:
            t = os.path.join(d, "base.tree")
            with open(t, "wb") as f:
                f.write(LINKS)
            p = os.path.join(d, "x.patch")
            for data, want in ((edit(), 0), (edit(path=".git/config"), 1), (rename("link", "l2"), 1)):
                with open(p, "wb") as f:
                    f.write(data)
                rc, out = run_cli(["--base-tree", t, p])
                self.assertEqual(rc, want, out)
                self.assertTrue(out.startswith("ok" if want == 0 else "refused: "), out)

    def test_base_tree_required(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "x.patch")
            with open(p, "wb") as f:
                f.write(edit())
            self.assertEqual(run_cli([p])[0], 2)
            rc, out = run_cli(["--base-tree", os.path.join(d, "missing"), p])
            self.assertEqual(rc, 2, out)
            self.assertTrue(out.startswith("refused: "), out)
            bad = os.path.join(d, "bad.tree")
            with open(bad, "wb") as f:
                f.write(b"not a tree list")
            self.assertEqual(run_cli(["--base-tree", bad, p])[0], 2)


@skipUnless(shutil.which("git"), "git is not on PATH")
class GitApply(unittest.TestCase):
    """Real patches from git, checked against the real base tree, applied with git apply."""

    def git(self, *args, **kw):
        cmd = ["git", "-c", "core.hooksPath=/dev/null", "-c", "core.autocrlf=false", "-c", "user.email=t@invalid",
               "-c", "user.name=t", "-C", self.repo] + list(args)
        return subprocess.run(cmd, capture_output=True, check=kw.get("check", True), input=kw.get("input"))

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.repo = os.path.join(self.tmp, "r")
        os.makedirs(os.path.join(self.repo, "pkg"))
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        for name, text in (("pkg/a.go", "package a" + chr(10) + "old line" + chr(10)), ("b.txt", "one" + chr(10)),
                           ("run.sh", "echo hi" + chr(10)), ("gone.txt", "bye" + chr(10))):
            with open(os.path.join(self.repo, name), "w") as f:
                f.write(text)
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").stdout.strip().decode()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def patch_of_changes(self):
        self.git("add", "-A")
        d = self.git("diff", "--cached", "--binary", "--no-color", "--no-ext-diff", "--src-prefix=a/",
                     "--dst-prefix=b/", "-M", "-C", self.base).stdout
        self.git("reset", "-q", "--hard", self.base)
        self.git("clean", "-fdq")
        return d

    def check_and_apply(self, patch):
        t = self.git("ls-tree", "-r", "-z", self.base).stdout
        patch_check.check_bytes(patch, base=patch_check.read_base_tree(t))
        p = os.path.join(self.tmp, "x.patch")
        with open(p, "wb") as f:
            f.write(patch)
        r = self.git("apply", "--index", "--binary", p, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_edit_add_delete_rename_mode_binary(self):
        with open(os.path.join(self.repo, "pkg/a.go"), "w") as f:
            f.write("package a" + chr(10) + "new line" + chr(10))
        os.makedirs(os.path.join(self.repo, "pkg/new"))
        with open(os.path.join(self.repo, "pkg/new/c.go"), "w") as f:
            f.write("package new" + chr(10))
        os.remove(os.path.join(self.repo, "gone.txt"))
        os.rename(os.path.join(self.repo, "b.txt"), os.path.join(self.repo, "moved.txt"))
        os.chmod(os.path.join(self.repo, "run.sh"), 0o755)
        with open(os.path.join(self.repo, "img.bin"), "wb") as f:
            f.write(bytes(range(256)) * 4)
        patch = self.patch_of_changes()
        self.check_and_apply(patch)
        names = self.git("diff", "--cached", "--name-status", "-M").stdout.decode()
        for want in ("pkg/new/c.go", "img.bin", "moved.txt", "gone.txt", "pkg/a.go"):
            self.assertIn(want, names)

    def test_a_symbolic_link_in_the_base_is_refused_by_the_tree(self):
        blob = self.git("hash-object", "-w", "--stdin", input=b"pkg").stdout.strip().decode()
        self.git("update-index", "--add", "--cacheinfo", "120000,%s,ln" % blob)
        self.git("commit", "-qm", "link")
        self.base = self.git("rev-parse", "HEAD").stdout.strip().decode()
        t = self.git("ls-tree", "-r", "-z", self.base).stdout
        for data in (rename("ln", "ln2"), copy("ln", "ln3"), add("ln/x.go")):
            with self.assertRaises(patch_check.Refused):
                patch_check.check_bytes(data, base=patch_check.read_base_tree(t))

    def commit_blob(self, name, data):
        with open(os.path.join(self.repo, name), "wb") as f:
            f.write(data)
        self.git("add", "-A")
        self.git("commit", "-qm", "add " + name)
        self.base = self.git("rev-parse", "HEAD").stdout.strip().decode()

    def test_a_modified_binary_gives_a_delta_whose_target_counts(self):
        rng = random.Random(7)
        body = bytes(rng.getrandbits(8) for _ in range(4096))
        self.commit_blob("blob.bin", body)
        with open(os.path.join(self.repo, "blob.bin"), "wb") as f:
            f.write(body[:2000] + b"changed in the middle" + body[2021:])
        patch = self.patch_of_changes()
        self.assertIn(b"GIT binary patch", patch)
        self.assertEqual(patch.count(NL + b"delta "), 2, patch[:400])   # forward and reverse are deltas
        self.check_and_apply(patch)
        # The deltas are small, their target is 4096 bytes: a cap of 4095 refuses, 2 * 4096 passes.
        t = self.git("ls-tree", "-r", "-z", self.base).stdout
        with SmallCap(4095):
            with self.assertRaises(patch_check.Refused) as cm:
                patch_check.check_bytes(patch, base=patch_check.read_base_tree(t))
            self.assertIn("binary output", str(cm.exception))
        with SmallCap(2 * 4096):
            patch_check.check_bytes(patch, base=patch_check.read_base_tree(t))

    def test_a_literal_with_a_wrong_size(self):
        with open(os.path.join(self.repo, "img.bin"), "wb") as f:
            f.write(bytes(range(256)) * 4)
        patch = self.patch_of_changes()
        self.assertIn(b"literal 1024" + NL, patch)
        t = self.git("ls-tree", "-r", "-z", self.base).stdout
        for wrong in (b"literal 1023", b"literal 1025"):
            with self.assertRaises(patch_check.Refused) as cm:
                patch_check.check_bytes(patch.replace(b"literal 1024", wrong, 1),
                                        base=patch_check.read_base_tree(t))
            self.assertIn("declared size", str(cm.exception))

    def test_a_base_link_hit_only_by_case(self):
        with open(os.path.join(self.repo, "b.txt"), "w") as f:
            f.write("two" + chr(10))
        patch = self.patch_of_changes()                      # git's own edit of b.txt
        self.assertIn(b"diff --git a/b.txt b/b.txt", patch)
        blob = self.git("hash-object", "-w", "--stdin", input=b"pkg").stdout.strip().decode()
        self.git("rm", "-q", "--cached", "b.txt")
        self.git("update-index", "--add", "--cacheinfo", "120000,%s,B.TXT" % blob)
        self.git("commit", "-qm", "a link B.TXT in place of b.txt")
        t = self.git("ls-tree", "-r", "-z", "HEAD").stdout
        with self.assertRaises(patch_check.Refused) as cm:
            patch_check.check_bytes(patch, base=patch_check.read_base_tree(t))
        self.assertIn("only after case folding", str(cm.exception))


if __name__ == "__main__":
    unittest.main()
