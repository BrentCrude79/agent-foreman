"""Tests for patch_check.py (python3 -m unittest test_patch_check, from this folder; Python 3.9 or later).

Patches are built from lists of lines joined with a newline byte, so no test text needs escape sequences."""
import os
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import patch_check  # noqa: E402

NL = bytes([10])
CR = bytes([13])
TAB = bytes([9])
BSL = bytes([92])
DQ = bytes([34])
H1 = b"index 1111111..2222222 100644"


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


def git_line(path):
    """diff --git line with the same path on both sides (bytes path)."""
    return b"diff --git a/" + path + b" b/" + path


def refused(data):
    try:
        patch_check.check_bytes(data)
    except patch_check.Refused as e:
        return str(e)
    return None


class Accepted(unittest.TestCase):
    def ok(self, data):
        r = refused(data)
        self.assertIsNone(r, r)

    def test_empty(self):
        self.ok(b"")

    def test_edit(self):
        self.ok(edit())

    def test_add(self):
        self.ok(add())

    def test_delete(self):
        self.ok(P("diff --git a/pkg/old.go b/pkg/old.go", "deleted file mode 100644", "index 4444444..0000000",
                  "--- a/pkg/old.go", "+++ /dev/null", "@@ -1,2 +0,0 @@", "-package a", "-var x = 1"))

    def test_rename(self):
        self.ok(P("diff --git a/pkg/x.go b/pkg/y.go", "similarity index 90%", "rename from pkg/x.go",
                  "rename to pkg/y.go", H1, "--- a/pkg/x.go", "+++ b/pkg/y.go", "@@ -1 +1 @@", "-a", "+b"))

    def test_pure_rename_and_mode_change(self):
        self.ok(P("diff --git a/x.sh b/y.sh", "similarity index 100%", "rename from x.sh", "rename to y.sh",
                  "diff --git a/run.sh b/run.sh", "old mode 100644", "new mode 100755"))

    def test_binary(self):
        self.ok(P("diff --git a/img/a.bin b/img/a.bin", "new file mode 100644",
                  "index 0000000000000000000000000000000000000000..5555555555555555555555555555555555555555",
                  "GIT binary patch", "literal 0", "HcmV?d00001", "", "literal 0", "HcmV?d00001", ""))

    def test_two_files_and_no_newline_marker(self):
        self.ok(edit() + P("diff --git a/b.txt b/b.txt", H1, "--- a/b.txt", "+++ b/b.txt", "@@ -1 +1 @@", "-x",
                           "+y", BSL + b" No newline at end of file"))

    def test_header_like_text_inside_a_hunk(self):
        body = ["diff --git a/.git/config b/.git/config", "new file mode 120000", "rename to ../../x",
                "--- a/.git/hooks/x", "+++ b/C:/x", "index 1111111..2222222 160000", "@@ -1 +1 @@", "GIT binary patch"]
        data = P("diff --git a/doc.md b/doc.md", H1, "--- a/doc.md", "+++ b/doc.md",
                 "@@ -1,2 +1,%d @@" % (len(body) + 1), " top", "-gone", *["+" + b for b in body])
        self.ok(data)
        # the same text as removed and as context lines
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


class Refusals(unittest.TestCase):
    def no(self, data, word):
        r = refused(data)
        self.assertIsNotNone(r, "accepted")
        self.assertIn(word, r)

    def test_symlink_new_file(self):
        self.no(P("diff --git a/l b/l", "new file mode 120000", "index 0000000..1111111", "--- /dev/null",
                  "+++ b/l", "@@ -0,0 +1 @@", "+/etc/passwd"), "120000")

    def test_gitlink_in_index_line(self):
        self.no(P("diff --git a/sub b/sub", "index 1111111..2222222 160000", "--- a/sub", "+++ b/sub",
                  "@@ -1 +1 @@", "-Subproject commit 1", "+Subproject commit 2"), "160000")

    def test_mode_change_to_link(self):
        self.no(P("diff --git a/x b/x", "old mode 100644", "new mode 120000"), "120000")

    def test_odd_mode(self):
        self.no(P("diff --git a/x b/x", "old mode 100644", "new mode 100777"), "unexpected mode")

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

    def test_dot_git_trailing_dot_or_space(self):
        self.no(edit(path=".git./config"), ".git")
        self.no(edit(path=".git /config"), ".git")

    def test_short_name(self):
        self.no(edit(path="GIT~1/config"), "git~1")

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

    def test_crlf_headers(self):
        data = P(b"diff --git a/w.txt b/w.txt" + CR, H1.decode() + chr(13), b"--- a/w.txt" + CR,
                 b"+++ b/w.txt" + CR, "@@ -1 +1 @@", "-a", "+b")
        self.assertIsNotNone(refused(data))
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
        self.no(P("diff --git a/x.bin b/x.bin", H1, "GIT binary patch", "literal 3", "diff --git a/y b/y", ""),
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

    def test_ambiguous_names(self):
        # no split gives the same name twice and no rename line says which split is meant
        self.no(P("diff --git a/p b/q b/r", "old mode 100644", "new mode 100755"), "ambiguous")
        # the same name twice ("x b/y" on both sides) is one clear split, as git reads it
        self.assertIsNone(refused(P("diff --git a/x b/y b/x b/y", "old mode 100644", "new mode 100755")))


class Cli(unittest.TestCase):
    def run_cli(self, data):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "x.patch")
            with open(p, "wb") as f:
                f.write(data)
            here = os.path.dirname(os.path.abspath(__file__))
            r = subprocess.run([sys.executable, "-I", os.path.join(here, "patch_check.py"), p],
                               capture_output=True, text=True)
            return r.returncode, r.stdout

    def test_ok_and_refused(self):
        rc, out = self.run_cli(edit())
        self.assertEqual(rc, 0, out)
        self.assertTrue(out.startswith("ok"))
        rc, out = self.run_cli(edit(path=".git/config"))
        self.assertEqual(rc, 1, out)
        self.assertTrue(out.startswith("refused: "))


if __name__ == "__main__":
    unittest.main()
