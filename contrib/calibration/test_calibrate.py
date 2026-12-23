r"""Tests for calibrate.py. Standard library only; every test works in temporary folders.

  python -m unittest test_calibrate -v     (run from this folder)
"""
import ast
import contextlib
import copy
import datetime
import io
import json
import os
import re
import shlex
import shutil
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import calibrate  # noqa: E402


def numbered(path, n=70):
    """A case text: a file name and numbered lines (the numbers are what a key's lines refer to)."""
    return "Review %s.\n\n" % path + "".join("%2d: code line\n" % i for i in range(1, n + 1))


CASES = {"alpha": numbered("src/a.go"), "beta": numbered("lib/b.go"), "ctrl": numbered("src/c.go")}
KEY = {"version": 1, "cases": {
    "alpha": {"defects": [
        {"id": "alpha-one", "file": "src/a.go", "line": 20, "severity": "P1",
         "note": "The retry loop never stops after the limit."},
        {"id": "alpha-two", "file": "src/a.go", "line": 40, "line_end": 42, "severity": "P2",
         "note": "The cache is read before it is filled."}]},
    "beta": {"defects": [
        {"id": "beta-one", "file": "lib/b.go", "line": 10, "severity": "P3",
         "note": "The result is rounded the wrong way."}]},
    "ctrl": {"defects": []}}}
# Points: alpha-one 2, alpha-two 2, beta-one 1: five at most, three defects.


def write(path, text):
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def block(cid, *finds):
    """A well-formed reply block; each find is 'P1 path:line'."""
    if not finds:
        return "CASE %s\nNOTHING\nEND CASE\n" % cid
    return "CASE %s\n%sEND CASE\n" % (cid, "".join("FOUND: %s | statement text\n" % f for f in finds))


def hit_ids(run, cid):
    return [h["defect"] for h in run["cases"][cid]["hits"]]


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = os.path.realpath(tmp.name)
        self.pack = os.path.join(self.root, "pack")
        self.keyfile = os.path.join(self.root, "key", "key.json")
        self.out = os.path.join(self.root, "out")
        self.n = 0
        self.make()

    def make(self, cases=None, key=None):
        cases = CASES if cases is None else cases
        key = KEY if key is None else key
        shutil.rmtree(self.pack, ignore_errors=True)
        os.makedirs(os.path.join(self.pack, "cases"))
        for cid, text in cases.items():
            write(os.path.join(self.pack, "cases", cid + ".md"), text)
        os.makedirs(os.path.dirname(self.keyfile), exist_ok=True)
        write(self.keyfile, json.dumps(key, indent=1))

    def run_cli(self, *argv):
        so, se = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(so), contextlib.redirect_stderr(se):
            code = calibrate.main(list(argv))
        return code, so.getvalue(), se.getvalue()

    def check(self):
        return self.run_cli("check", "--pack", self.pack, "--key", self.keyfile)

    def score(self, replies, *extra, reviewer="r1", out=None):
        """Scores reply texts (written without changing line ends). Returns (code, stdout, stderr, newest run)."""
        self.n += 1
        out = out or os.path.join(self.root, "out%d" % self.n)
        argv = ["score", "--pack", self.pack, "--key", self.keyfile]
        for text in replies:
            self.n += 1
            path = os.path.join(self.root, "replies", "reply%d.txt" % self.n)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            write(path, text)
            argv += ["--reply", path]
        argv += ["--reviewer", reviewer, "--out", out] + list(extra)
        code, so, se = self.run_cli(*argv)
        run = None
        if os.path.isdir(out):
            names = sorted(n for n in os.listdir(out) if n.endswith(".json"))
            if names:
                run = load(os.path.join(out, names[-1]))
        return code, so, se, run

    def with_gamma(self, first="gam-one", second="gam-two"):
        cases = dict(CASES)
        cases["gamma"] = numbered("src/g.go")
        key = copy.deepcopy(KEY)
        defects = [
            {"id": "gam-one", "file": "src/g.go", "line": 10, "severity": "P2", "note": "The loop bound is one too large."},
            {"id": "gam-two", "file": "src/g.go", "line": 14, "severity": "P2", "note": "The lock is released twice."}]
        if first == "gam-two":
            defects.reverse()
        key["cases"]["gamma"] = {"defects": defects}
        self.make(cases, key)


# ------------------------------------------------------------------ R1

class TestStandardLibraryOnly(Base):
    def source(self):
        with open(os.path.join(HERE, "calibrate.py"), "rb") as f:
            return f.read()

    def test_imports_are_standard_library_and_no_network_or_shell(self):
        allowed = {"argparse", "datetime", "hashlib", "itertools", "json", "math", "os", "re", "sys", "tempfile"}
        tree = ast.parse(self.source())
        found = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                found.update(a.name.split(".")[0] for a in node.names)
            elif isinstance(node, ast.ImportFrom):
                found.add((node.module or "").split(".")[0])
        self.assertLessEqual(found, allowed)

    def test_no_eval_exec_or_process_calls(self):
        tree = ast.parse(self.source())
        banned_names = {"eval", "exec", "compile", "__import__"}
        banned_attrs = {"system", "popen", "Popen", "run", "call", "check_output", "spawn", "startfile"}
        for node in ast.walk(tree):
            if isinstance(node, ast.Name):
                self.assertNotIn(node.id, banned_names)
            if isinstance(node, ast.Attribute):
                self.assertNotIn(node.attr, banned_attrs)

    def test_source_is_ascii(self):
        self.source().decode("ascii")

    def test_written_files_are_utf8_with_lf(self):
        code, so, se, run = self.score([block("alpha", "P1 src/a.go:20")], reviewer="Zo" + chr(0xe9))
        self.assertEqual(code, 0, se)
        out = os.path.join(self.root, "out%d" % (self.n - 1))
        names = os.listdir(out)
        with open(os.path.join(out, names[0]), "rb") as f:
            data = f.read()
        self.assertNotIn(b"\r", data)
        self.assertEqual(json.loads(data.decode("utf-8"))["reviewer"], "Zo" + chr(0xe9))

    def test_brief_reads_utf8_and_crlf_and_bom_and_prints_lf(self):
        text = chr(0xfeff) + "caf" + chr(0xe9) + " line one\r\nline two\r\n"
        with open(os.path.join(self.pack, "cases", "alpha.md"), "wb") as f:
            f.write(text.encode("utf-8"))
        code, so, se = self.run_cli("brief", "--pack", self.pack, "--case", "alpha")
        self.assertEqual(code, 0, se)
        self.assertIn("caf" + chr(0xe9) + " line one\nline two\n", so)
        self.assertNotIn("\r", so)
        self.assertNotIn(chr(0xfeff), so)


# ------------------------------------------------------------------ R2

class TestCheck(Base):
    def test_good_pack_passes(self):
        code, so, se = self.check()
        self.assertEqual((code, se), (0, ""))
        self.assertIn("ok: 3 cases, 3 defects, 1 clean controls", so)

    def test_key_inside_pack_fails(self):
        shutil.copy(self.keyfile, os.path.join(self.pack, "key.json"))
        code, so, se = self.run_cli("check", "--pack", self.pack, "--key", os.path.join(self.pack, "key.json"))
        self.assertEqual(code, 1)
        self.assertIn("inside the pack", se)

    def test_key_inside_pack_through_relative_path_with_dotdot(self):
        shutil.copy(self.keyfile, os.path.join(self.pack, "key.json"))
        cwd = os.getcwd()
        os.chdir(self.root)
        self.addCleanup(os.chdir, cwd)
        tricky = os.path.join("key", "..", "pack", "cases", "..", "key.json")
        code, so, se = self.run_cli("check", "--pack", "pack", "--key", tricky)
        self.assertEqual(code, 1)
        self.assertIn("inside the pack", se)

    def test_key_in_a_folder_that_only_shares_the_pack_name_prefix_is_fine(self):
        other = os.path.join(self.root, "pack-keys")
        os.makedirs(other)
        shutil.copy(self.keyfile, os.path.join(other, "key.json"))
        code, so, se = self.run_cli("check", "--pack", self.pack, "--key", os.path.join(other, "key.json"))
        self.assertEqual((code, se), (0, ""))

    def test_case_without_key_entry_and_key_without_case(self):
        write(os.path.join(self.pack, "cases", "extra.md"), numbered("src/x.go"))
        os.remove(os.path.join(self.pack, "cases", "beta.md"))
        code, so, se = self.check()
        self.assertEqual(code, 1)
        self.assertIn("case 'extra' has no entry in the key", se)
        self.assertIn("the key has case 'beta' but the pack has no such case file", se)

    def test_bad_case_id(self):
        write(os.path.join(self.pack, "cases", "Bad_ID.md"), numbered("src/x.go"))
        code, so, se = self.check()
        self.assertEqual(code, 1)
        self.assertIn("case id 'Bad_ID' is not [a-z0-9-]{1,40}", se)
        write(os.path.join(self.pack, "cases", "Bad_ID.md"), "x")
        os.remove(os.path.join(self.pack, "cases", "Bad_ID.md"))
        write(os.path.join(self.pack, "cases", "a" * 41 + ".md"), numbered("src/x.go"))
        code, so, se = self.check()
        self.assertEqual(code, 1)
        self.assertIn("is not [a-z0-9-]{1,40}", se)

    def test_leaked_defect_id(self):
        write(os.path.join(self.pack, "cases", "beta.md"), CASES["beta"] + "see alpha-two here\n")
        code, so, se = self.check()
        self.assertEqual(code, 1)
        self.assertIn("case 'beta' contains the id of defect alpha-two", se)

    def test_defect_id_inside_a_longer_word_is_not_a_leak(self):
        write(os.path.join(self.pack, "cases", "beta.md"), CASES["beta"] + "an alpha-twofold thing\n")
        code, so, se = self.check()
        self.assertEqual((code, se), (0, ""))

    def test_leaked_note_ignoring_spaces_and_case_and_never_printed(self):
        leak = "the   RETRY loop never\nstops after the limit."
        write(os.path.join(self.pack, "cases", "ctrl.md"), CASES["ctrl"] + leak + "\n")
        code, so, se = self.check()
        self.assertEqual(code, 1)
        self.assertIn("case 'ctrl' contains the note of defect alpha-one", se)
        self.assertNotIn("retry", se.lower())

    def test_short_note_is_not_checked(self):
        key = copy.deepcopy(KEY)
        key["cases"]["beta"]["defects"][0]["note"] = "rounding"
        self.make(key=key)
        write(os.path.join(self.pack, "cases", "beta.md"), CASES["beta"] + "rounding\n")
        code, so, se = self.check()
        self.assertEqual((code, se), (0, ""))

    def test_no_clean_control(self):
        key = copy.deepcopy(KEY)
        key["cases"]["ctrl"]["defects"] = [
            {"id": "ctrl-one", "file": "src/c.go", "line": 3, "severity": "P3", "note": "A different small slip."}]
        self.make(key=key)
        code, so, se = self.check()
        self.assertEqual(code, 1)
        self.assertIn("no clean control", se)


# ------------------------------------------------------------------ R3

class TestKeyFormat(Base):
    def refuse(self, key, *words):
        self.make(key=key)
        code, so, se = self.check()
        self.assertEqual(code, 2, se)
        self.assertEqual(se.count("\n"), 1, se)
        self.assertNotIn("Traceback", se)
        for w in words:
            self.assertIn(w, se)

    def edited(self, fn):
        key = copy.deepcopy(KEY)
        fn(key)
        return key

    def test_unknown_versions(self):
        for v in (2, 0, "1", True, 1.0, None):
            with self.subTest(version=v):
                self.refuse(self.edited(lambda k: k.update(version=v)), "version")

    def test_duplicate_defect_id_names_the_case(self):
        self.refuse(self.edited(lambda k: k["cases"]["beta"]["defects"][0].update(id="alpha-one")),
                    "case 'beta'", "duplicate defect id")

    def test_duplicate_case_in_the_json_text(self):
        self.make()
        write(self.keyfile, '{"version": 1, "cases": {"alpha": {"defects": []}, "alpha": {"defects": []}}}')
        code, so, se = self.check()
        self.assertEqual(code, 2)
        self.assertIn("duplicate", se)

    def test_wrong_types_each_name_the_case(self):
        bad = [
            ("line", "20"), ("line", 0), ("line", True), ("line", 2.5), ("line_end", 5), ("line_end", "9"),
            ("severity", "P4"), ("severity", 1), ("points", 0), ("points", True), ("points", "2"), ("note", ""),
            ("note", 5), ("file", ""), ("file", 3), ("id", "Bad Id"), ("id", 7),
        ]
        for field, value in bad:
            with self.subTest(field=field, value=value):
                self.refuse(self.edited(lambda k: k["cases"]["alpha"]["defects"][0].update({field: value})),
                            "case 'alpha'", field)

    def test_structure_errors(self):
        self.refuse(self.edited(lambda k: k["cases"]["alpha"].update(defects={})), "case 'alpha'", "defects")
        self.refuse(self.edited(lambda k: k["cases"].update(alpha=[])), "case 'alpha'")
        self.refuse(self.edited(lambda k: k["cases"]["alpha"]["defects"].append(5)), "case 'alpha'", "defect #3")
        self.refuse(self.edited(lambda k: k["cases"]["alpha"]["defects"][0].update(lnie=3)), "case 'alpha'", "lnie")
        self.refuse(self.edited(lambda k: k["cases"]["alpha"]["defects"][0].pop("note")), "case 'alpha'", "note")
        self.refuse(self.edited(lambda k: k.update(extra=1)), "extra")
        self.refuse(self.edited(lambda k: k.update(cases=[])), "cases")

    def test_not_json_and_not_an_object(self):
        self.make()
        write(self.keyfile, "{not json")
        self.assertEqual(self.check()[0], 2)
        write(self.keyfile, "[]")
        self.assertEqual(self.check()[0], 2)

    def test_default_points_and_clean_control(self):
        cases = calibrate.parse_key(copy.deepcopy(KEY))
        self.assertEqual([d["points"] for d in cases["alpha"]], [2, 2])
        self.assertEqual([d["points"] for d in cases["beta"]], [1])
        self.assertEqual(cases["ctrl"], [])
        key = copy.deepcopy(KEY)
        key["cases"]["beta"]["defects"][0]["points"] = 7
        key["cases"]["alpha"]["defects"][0]["severity"] = "P3"
        got = calibrate.parse_key(key)
        self.assertEqual(got["beta"][0]["points"], 7)
        self.assertEqual(got["alpha"][0]["points"], 1)
        self.assertEqual(got["alpha"][1]["line_end"], 42)
        self.assertEqual(got["alpha"][0]["line_end"], 20)


# ------------------------------------------------------------------ R4

class TestBrief(Base):
    def test_brief_has_fixed_instructions_then_the_case_text(self):
        code, so, se = self.run_cli("brief", "--pack", self.pack, "--case", "alpha")
        self.assertEqual((code, se), (0, ""))
        for line in ("CASE <id>", "FOUND: P1 path/to/file.go:123 | one-line statement", "NOTHING", "END CASE"):
            self.assertIn(line, so)
        self.assertIn("The id of this case is: alpha", so)
        self.assertTrue(so.endswith(CASES["alpha"]))
        self.assertLess(so.index("END CASE"), so.index(CASES["alpha"]))

    def test_brief_works_with_no_key_present(self):
        shutil.rmtree(os.path.dirname(self.keyfile))
        code, so, se = self.run_cli("brief", "--pack", self.pack, "--case", "beta")
        self.assertEqual((code, se), (0, ""))
        self.assertTrue(so.endswith(CASES["beta"]))

    def test_brief_prints_nothing_from_a_key_and_never_opens_one(self):
        key = copy.deepcopy(KEY)
        key["cases"]["alpha"]["defects"][0]["note"] = "zebra marker sentence for the key"
        self.make(key=key)
        real_open = open
        opened = []

        def spy(path, *a, **k):
            opened.append(str(path))
            return real_open(path, *a, **k)

        with mock.patch("builtins.open", spy), \
                mock.patch.object(calibrate, "load_key", side_effect=AssertionError("brief read a key")), \
                mock.patch.object(calibrate, "check_all", side_effect=AssertionError("brief ran check")):
            code, so, se = self.run_cli("brief", "--pack", self.pack, "--case", "alpha")
        self.assertEqual((code, se), (0, ""))
        for word in ("zebra", "alpha-one", "key.json"):
            self.assertNotIn(word, so)
        self.assertIn(os.path.join(self.pack, "cases", "alpha.md"), opened)
        for p in opened:
            self.assertNotEqual(os.path.realpath(p), os.path.realpath(self.keyfile))
            self.assertFalse(p.endswith("key.json"), p)

    def test_brief_takes_no_key_argument(self):
        code, so, se = self.run_cli("brief", "--pack", self.pack, "--case", "alpha", "--key", self.keyfile)
        self.assertEqual(code, 2)
        self.assertEqual(so, "")

    def test_brief_refuses_odd_and_missing_case_ids(self):
        for cid in ("../x", "..", "a/b", "Alpha", "", "a" * 41, "nope"):
            with self.subTest(case=cid):
                code, so, se = self.run_cli("brief", "--pack", self.pack, "--case", cid)
                self.assertEqual(code, 2)
                self.assertEqual(so, "")
                self.assertEqual(se.count("\n"), 1)

    def test_readme_explains_one_case_per_job(self):
        with open(os.path.join(HERE, "README.md"), encoding="utf-8") as f:
            text = f.read()
        self.assertIn("One case per job", text)
        self.assertIn("A wider job finds less", text)


# ------------------------------------------------------------------ R5

class TestMatching(Base):
    def one(self, reply, *extra):
        code, so, se, run = self.score([reply], *extra)
        self.assertEqual(code, 0, se)
        return run

    def test_slack_boundary_exactly_and_one_past(self):
        cases = [
            ("alpha", "P1 src/a.go:%d", 25, True), ("alpha", "P1 src/a.go:%d", 26, False),
            ("alpha", "P1 src/a.go:%d", 15, True), ("alpha", "P1 src/a.go:%d", 14, False),
            ("alpha", "P2 src/a.go:%d", 47, True), ("alpha", "P2 src/a.go:%d", 48, False),
            ("alpha", "P2 src/a.go:%d", 35, True), ("alpha", "P2 src/a.go:%d", 34, False),
            ("beta", "P3 lib/b.go:%d", 15, True), ("beta", "P3 lib/b.go:%d", 16, False),
        ]
        for cid, fmt, line, should_hit in cases:
            with self.subTest(case=cid, line=line):
                run = self.one(block(cid, fmt % line))
                rec = run["cases"][cid]
                self.assertEqual(len(rec["hits"]), 1 if should_hit else 0)
                self.assertEqual(len(rec["unkeyed"]), 0 if should_hit else 1)
                self.assertEqual(run["totals"]["false_alarms"], 0)

    def test_slack_option(self):
        run = self.one(block("alpha", "P1 src/a.go:21"), "--slack", "0")
        self.assertEqual(hit_ids(run, "alpha"), [])
        run = self.one(block("alpha", "P1 src/a.go:20"), "--slack", "0")
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one"])
        run = self.one(block("alpha", "P1 src/a.go:30"), "--slack", "10")
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one"])

    def test_two_findings_near_one_defect_give_one_hit_and_one_unkeyed(self):
        code, so, se, run = self.score([block("alpha", "P1 src/a.go:22", "P1 src/a.go:20")])
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one"])
        self.assertEqual([u["line"] for u in run["cases"]["alpha"]["unkeyed"]], [22])
        self.assertEqual(run["totals"]["false_alarms"], 0)
        self.assertEqual(run["totals"]["ungraded"], 1)
        self.assertIn("UNKEYED alpha src/a.go:22", so)
        self.assertIn("statement text", so)

    def test_two_defects_near_one_finding_closest_then_key_order(self):
        for first in ("gam-one", "gam-two"):
            self.with_gamma(first)
            for line, expected in ((12, first), (11, "gam-one"), (13, "gam-two")):
                with self.subTest(first=first, line=line):
                    code, so, se, run = self.score([block("gamma", "P2 src/g.go:%d" % line)])
                    self.assertEqual(code, 0, se)
                    self.assertEqual(hit_ids(run, "gamma"), [expected])
                    self.assertEqual(len(run["cases"]["gamma"]["missed"]), 1)

    def test_result_does_not_depend_on_reply_order(self):
        a1, a2 = "P1 src/a.go:18", "P2 src/a.go:22"  # equally far from alpha-one at line 20
        b = block("beta", "P3 lib/b.go:10")
        c1, so1, se1, run1 = self.score([block("alpha", a1, a2), b], reviewer="x1")
        c2, so2, se2, run2 = self.score([b, block("alpha", a2, a1)], reviewer="x2")
        self.assertEqual((c1, c2), (0, 0))
        self.assertEqual(run1["cases"], run2["cases"])
        self.assertEqual(run1["totals"], run2["totals"])
        self.assertEqual(run1["cases"]["alpha"]["hits"][0]["called"], "P1")
        self.assertEqual(run1["cases"]["alpha"]["unkeyed"][0]["line"], 22)

    def test_false_alarm_on_a_clean_control(self):
        code, so, se, run = self.score([block("ctrl", "P2 src/c.go:3")])
        self.assertEqual(run["totals"]["false_alarms"], 1)
        self.assertEqual(run["totals"]["false_alarms_on_controls"], 1)
        self.assertEqual(len(run["cases"]["ctrl"]["control_findings"]), 1)
        self.assertIn("FALSE ALARM ctrl", so)

    def test_nothing_on_a_control_is_correct_and_unanswered_is_not_nothing(self):
        reply = block("alpha") + block("ctrl")  # beta has no block at all
        code, so, se, run = self.score([reply])
        self.assertEqual(run["cases"]["alpha"]["status"], "nothing")
        self.assertEqual(run["cases"]["ctrl"]["status"], "nothing")
        self.assertEqual(run["cases"]["beta"]["status"], "not_answered")
        self.assertEqual(run["totals"]["not_answered"], 1)
        self.assertEqual(run["totals"]["false_alarms"], 0)
        self.assertEqual(run["cases"]["alpha"]["missed"], ["alpha-one", "alpha-two"])

    def test_unreadable_blocks_are_not_answered(self):
        bad_blocks = [
            "CASE beta\nFOUND: P1 somewhere\nEND CASE\n",
            "CASE beta\nFOUND: P9 lib/b.go:10 | x\nEND CASE\n",
            "CASE beta\nFOUND: P1 lib/b.go:ten | x\nEND CASE\n",
            "CASE beta\nFOUND: P3 lib/b.go:10 | x\n",  # no END CASE
            "CASE beta\nEND CASE\n",
            "CASE beta\nNOTHING\nFOUND: P3 lib/b.go:10 | x\nEND CASE\n",
            "CASE beta\nI am not sure.\nEND CASE\n",
        ]
        for text in bad_blocks:
            with self.subTest(text=text):
                code, so, se, run = self.score([text])
                self.assertEqual(code, 0, se)
                self.assertEqual(run["cases"]["beta"]["status"], "not_answered")
                self.assertEqual(run["cases"]["beta"]["hits"], [])
                self.assertIn("case 'beta'", se)

    def test_duplicate_blocks_last_one_counts_with_a_warning(self):
        hit, none = block("alpha", "P1 src/a.go:20"), block("alpha")
        code, so, se, run = self.score([hit + none])
        self.assertEqual(run["cases"]["alpha"]["status"], "nothing")
        self.assertIn("answered more than once", se)
        code, so, se, run = self.score([none, hit])
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one"])
        self.assertIn("answered more than once", se)

    def test_unknown_case_in_reply_is_ignored_with_a_warning(self):
        code, so, se, run = self.score([block("zzz", "P1 x.go:1") + block("alpha", "P1 src/a.go:20")])
        self.assertEqual(code, 0)
        self.assertIn("case 'zzz'", se)
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one"])

    def test_crlf_and_markdown_noise(self):
        reply = ("Sure, here is my review.\r\n\r\n## **CASE alpha**\r\n"
                 "- **FOUND:** P1 `src\\a.go:18-21` | The `loop` never ends.\r\n"
                 "* FOUND: P2 **src/a.go:41** | other thing\r\n"
                 "1. FOUND: P3 `lib\\b.go:10` | third\r\n"
                 "**END CASE**\r\n\r\nHope this helps!\r\n")
        code, so, se, run = self.score([reply])
        self.assertEqual(code, 0, se)
        rec = run["cases"]["alpha"]
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one", "alpha-two"])
        self.assertEqual([h["call"] for h in rec["hits"]], ["right", "right"])
        self.assertEqual([(u["file"], u["line"]) for u in rec["unkeyed"]], [("lib/b.go", 10)])

    def test_parse_reply_directly(self):
        text = "x\r\n> CASE <alpha>\r\n  - FOUND: P2 `a.go:7-9` | s\r\nEND CASE.\r\ncase beta:\r\nnothing.\r\nend case\r\n"
        blocks = calibrate.parse_reply(text)
        self.assertEqual([(b[0], b[1]) for b in blocks], [("alpha", "found"), ("beta", "nothing")])
        f = blocks[0][2][0]
        self.assertEqual((f["sev"], f["path"], f["a"], f["b"]), ("P2", "a.go", 7, 9))

    def test_file_matching_by_whole_components_from_the_right(self):
        cases = [
            ("a.go", True), ("src/a.go", True), ("x/src/a.go", True), ("/work/proj/src/a.go", True),
            ("C:\\proj\\src\\a.go", True), ("./src/a.go", True), ("other/a.go", False), ("xa.go", False),
            ("a.go.txt", False), ("lib/a.go", False), ("src/b.go", False),
        ]
        for path, should_hit in cases:
            with self.subTest(path=path):
                run = self.one(block("alpha", "P1 %s:20" % path))
                self.assertEqual(len(run["cases"]["alpha"]["hits"]), 1 if should_hit else 0)

    def test_line_and_column_form(self):
        run = self.one(block("alpha", "P1 src/a.go:20:7"))
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one"])


# ------------------------------------------------------------------ R6

class TestGrades(Base):
    REPLY = block("alpha", "P1 src/a.go:30", "P2 src/a.go:60", "P3 src/a.go:70")

    def grades(self, items):
        path = os.path.join(self.root, "grades.json")
        write(path, json.dumps(items))
        return path

    def test_real_is_an_extra_false_alarm_is_a_false_alarm_rest_ungraded(self):
        path = self.grades([{"case": "alpha", "file": "src/a.go", "line": 30, "verdict": "real"},
                            {"case": "alpha", "file": "a.go", "line": 60, "verdict": "false_alarm"}])
        code, so, se, run = self.score([self.REPLY], "--grades", path)
        self.assertEqual(code, 0, se)
        t = run["totals"]
        self.assertEqual((t["extras"], t["false_alarms"], t["ungraded"], t["points"]), (1, 1, 1, 0))
        verdicts = [u["verdict"] for u in run["cases"]["alpha"]["unkeyed"]]
        self.assertEqual(verdicts, ["real", "false_alarm", "ungraded"])

    def test_without_grades_everything_unkeyed_is_ungraded(self):
        code, so, se, run = self.score([self.REPLY])
        t = run["totals"]
        self.assertEqual((t["extras"], t["false_alarms"], t["ungraded"]), (0, 0, 3))

    def test_a_grade_that_matches_nothing_is_warned_about(self):
        path = self.grades([{"case": "beta", "file": "lib/b.go", "line": 99, "verdict": "real"}])
        code, so, se, run = self.score([self.REPLY], "--grades", path)
        self.assertEqual(code, 0)
        self.assertIn("matches no unkeyed finding", se)
        self.assertEqual(run["totals"]["extras"], 0)

    def test_wrong_grades_files_are_refused(self):
        good = {"case": "alpha", "file": "src/a.go", "line": 30, "verdict": "real"}
        for items in ({"a": 1}, [5], [dict(good, verdict="maybe")], [dict(good, line="30")], [dict(good, file="")],
                      [dict(good, case=3)], [dict(good, extra=1)], [{"case": "alpha"}]):
            with self.subTest(items=items):
                code, so, se, run = self.score([self.REPLY], "--grades", self.grades(items))
                self.assertEqual(code, 2)
                self.assertEqual(se.count("\n"), 1)
                self.assertIsNone(run)


# ------------------------------------------------------------------ R7

class TestTotals(Base):
    def test_points_hits_by_severity_and_severity_calls(self):
        reply = (block("alpha", "P1 src/a.go:20", "P3 src/a.go:41") + block("beta", "P1 lib/b.go:10") +
                 block("ctrl"))
        code, so, se, run = self.score([reply])
        t = run["totals"]
        self.assertEqual((t["points"], t["max_points"], t["hit"], t["defects"]), (5, 5, 3, 3))
        self.assertEqual(t["by_severity"], {"P1": {"hit": 1, "total": 1}, "P2": {"hit": 1, "total": 1},
                                            "P3": {"hit": 1, "total": 1}})
        # a P3 call for a P2 defect is too low; a P1 call for a P3 defect is too high; both still earn points
        self.assertEqual((t["severity_right"], t["severity_too_low"], t["severity_too_high"]), (1, 1, 1))
        self.assertEqual((t["false_alarms"], t["extras"], t["ungraded"], t["not_answered"]), (0, 0, 0, 0))
        self.assertIn("points: 5 of 5; defects hit 3 of 3 (P1 1/1, P2 1/1, P3 1/1)", so)
        self.assertIn("severity calls: 1 right, 1 too low, 1 too high", so)

    def test_partial_score(self):
        code, so, se, run = self.score([block("alpha", "P2 src/a.go:41") + block("beta") + block("ctrl")])
        t = run["totals"]
        self.assertEqual((t["points"], t["hit"]), (2, 1))
        self.assertEqual(t["by_severity"]["P1"], {"hit": 0, "total": 1})

    def test_custom_points_count(self):
        key = copy.deepcopy(KEY)
        key["cases"]["beta"]["defects"][0]["points"] = 9
        self.make(key=key)
        code, so, se, run = self.score([block("beta", "P3 lib/b.go:10")])
        self.assertEqual((run["totals"]["points"], run["totals"]["max_points"]), (9, 13))

    def test_seconds_and_cost_are_kept_when_given(self):
        code, so, se, run = self.score([block("ctrl")], "--seconds", "12.5", "--cost", "0.31")
        self.assertEqual((run["seconds"], run["cost"]), (12.5, 0.31))
        self.assertIn("seconds: 12.5; cost: 0.31", so)
        code, so, se, run = self.score([block("ctrl")])
        self.assertEqual((run["seconds"], run["cost"]), (None, None))
        self.assertNotIn("seconds:", so)

    def test_bad_numbers_are_refused(self):
        for opt, value in (("--seconds", "-1"), ("--seconds", "nan"), ("--cost", "inf"), ("--cost", "x"),
                           ("--slack", "-2"), ("--slack", "1.5")):
            with self.subTest(opt=opt, value=value):
                code, so, se, run = self.score([block("ctrl")], opt, value)
                self.assertEqual(code, 2)
                self.assertEqual(se.count("\n"), 1)


# ------------------------------------------------------------------ R8

class TestKeptRuns(Base):
    def test_file_name_and_content(self):
        code, so, se, run = self.score([block("alpha", "P1 src/a.go:20")], reviewer="Model A (big)")
        out = os.path.join(self.root, "out%d" % (self.n - 1))
        names = os.listdir(out)
        self.assertEqual(len(names), 1)
        self.assertRegex(names[0], r"^model-a-big-\d{8}T\d{6}Z\.json$")
        self.assertEqual(run["reviewer"], "Model A (big)")
        self.assertRegex(run["pack_sha256"], r"^[0-9a-f]{64}$")
        self.assertRegex(run["key_sha256"], r"^[0-9a-f]{64}$")
        self.assertIn("saved: " + os.path.join(out, names[0]), so)

    def test_never_overwritten(self):
        fixed = datetime.datetime(2030, 1, 2, 3, 4, 5, tzinfo=datetime.timezone.utc)
        with mock.patch.object(calibrate, "utc_now", return_value=fixed):
            seen = []
            for i in range(3):
                code, so, se, run = self.score([block("alpha", "P1 src/a.go:20")], out=self.out)
                self.assertEqual(code, 0, se)
                with open(os.path.join(self.out, "r1-20300102T030405Z.json"), "rb") as f:
                    seen.append(f.read())
        self.assertEqual(sorted(os.listdir(self.out)),
                         ["r1-20300102T030405Z-2.json", "r1-20300102T030405Z-3.json", "r1-20300102T030405Z.json"])
        self.assertEqual(seen[0], seen[1])
        self.assertEqual(seen[1], seen[2])

    def test_no_temporary_files_are_left_and_out_folder_is_created(self):
        nested = os.path.join(self.root, "a", "b", "out")
        code, so, se, run = self.score([block("ctrl")], out=nested)
        self.assertEqual(code, 0, se)
        names = os.listdir(nested)
        self.assertEqual(len(names), 1)
        self.assertTrue(names[0].endswith(".json"))

    def test_a_reviewer_name_cannot_leave_the_out_folder(self):
        code, so, se, run = self.score([block("ctrl")], reviewer="../../Evil Name!", out=self.out)
        self.assertEqual(code, 0, se)
        self.assertEqual(len(os.listdir(self.out)), 1)
        self.assertTrue(os.listdir(self.out)[0].startswith("evil-name-"))
        self.assertEqual(sorted(os.listdir(self.root)), ["key", "out", "pack", "replies"])

    def test_stores_ids_not_note_texts_or_statements(self):
        code, so, se, run = self.score([block("alpha", "P1 src/a.go:20", "P1 src/a.go:30")], out=self.out)
        with open(os.path.join(self.out, os.listdir(self.out)[0]), encoding="utf-8") as f:
            text = f.read()
        self.assertNotIn("retry loop", text)
        self.assertNotIn("statement text", text)
        self.assertIn("alpha-one", text)
        self.assertIn("alpha-two", text)

    def test_hashes_follow_pack_and_key_content_not_line_ends_or_spacing(self):
        run1 = self.score([block("ctrl")])[3]
        run2 = self.score([block("ctrl")])[3]
        self.assertEqual((run1["pack_sha256"], run1["key_sha256"]), (run2["pack_sha256"], run2["key_sha256"]))
        for cid, text in CASES.items():  # the same cases with CRLF
            with open(os.path.join(self.pack, "cases", cid + ".md"), "wb") as f:
                f.write(text.replace("\n", "\r\n").encode("utf-8"))
        write(self.keyfile, json.dumps(KEY))  # the same key, other spacing
        run3 = self.score([block("ctrl")])[3]
        self.assertEqual((run1["pack_sha256"], run1["key_sha256"]), (run3["pack_sha256"], run3["key_sha256"]))
        write(os.path.join(self.pack, "cases", "ctrl.md"), CASES["ctrl"] + "one more line\n")
        run4 = self.score([block("ctrl")])[3]
        self.assertNotEqual(run1["pack_sha256"], run4["pack_sha256"])
        self.assertEqual(run1["key_sha256"], run4["key_sha256"])
        key = copy.deepcopy(KEY)
        key["cases"]["beta"]["defects"][0]["line"] = 11
        write(self.keyfile, json.dumps(key))
        run5 = self.score([block("ctrl")])[3]
        self.assertNotEqual(run1["key_sha256"], run5["key_sha256"])

    def test_score_refuses_a_pack_that_fails_the_check(self):
        shutil.copy(self.keyfile, os.path.join(self.pack, "key.json"))
        self.keyfile = os.path.join(self.pack, "key.json")
        code, so, se, run = self.score([block("ctrl")])
        self.assertEqual(code, 1)
        self.assertIsNone(run)


# ------------------------------------------------------------------ R9

class TestTable(Base):
    def table(self, *extra):
        code, so, se = self.run_cli("table", "--out", self.out, *extra)
        self.assertEqual(code, 0, se)
        return so

    def add(self, reviewer, reply, *extra):
        code, so, se, run = self.score([reply], *extra, reviewer=reviewer, out=self.out)
        self.assertEqual(code, 0, se)

    FULL = block("alpha", "P1 src/a.go:20", "P2 src/a.go:41") + block("beta", "P3 lib/b.go:10") + block("ctrl")
    NONE = block("alpha") + block("beta") + block("ctrl")

    def test_best_score_first(self):
        self.add("r_low", self.NONE)
        self.add("r_high", self.FULL)
        so = self.table()
        self.assertLess(so.index("\n| r_high | "), so.index("\n| r_low | "))
        self.assertIn("## Pack ", so)
        self.assertIn("| Reviewer | Run | Points | Max |", so)

    def test_names_are_escaped_and_never_break_a_row(self):
        self.add("a|b\nc", self.FULL)
        so = self.table()
        self.assertTrue(any(l.startswith("| a\\|b c | ") for l in so.splitlines()), so)
        self.assertFalse(any(l.startswith("c ") or l == "c" for l in so.splitlines()))

    def test_different_packs_go_into_separate_labelled_tables(self):
        self.add("r1", self.FULL)
        write(os.path.join(self.pack, "cases", "ctrl.md"), CASES["ctrl"] + "a changed line\n")
        self.add("r2", self.FULL)
        so = self.table()
        self.assertEqual(len([l for l in so.splitlines() if l.startswith("## Pack ")]), 2)
        first, second = so.split("## Pack ")[1:3]
        self.assertTrue(("| r1 | " in first) != ("| r1 | " in second))
        self.assertTrue(("| r2 | " in first) != ("| r2 | " in second))
        self.assertFalse("| r1 | " in first and "| r2 | " in first)
        self.assertFalse("| r1 | " in second and "| r2 | " in second)

    def test_pack_option_shows_only_runs_on_that_pack(self):
        self.add("r1", self.FULL)
        write(os.path.join(self.pack, "cases", "ctrl.md"), CASES["ctrl"] + "a changed line\n")
        self.add("r2", self.FULL)
        so = self.table("--pack", self.pack)
        self.assertIn("\n| r2 | ", so)
        self.assertNotIn("\n| r1 | ", so)

    def test_defect_ids_each_reviewer_hit_and_missed(self):
        self.add("r1", block("alpha", "P1 src/a.go:20") + block("beta") + block("ctrl"))
        so = self.table()
        row = [l for l in so.splitlines() if l.startswith("| r1 | ") and "alpha-one" in l]
        self.assertEqual(len(row), 1)
        self.assertTrue(row[0].endswith("| alpha-one | alpha-two, beta-one |"), row[0])

    def test_pairs_show_defects_found_together(self):
        self.add("r1", block("alpha", "P1 src/a.go:20") + block("beta") + block("ctrl"))
        self.add("r2", block("alpha", "P2 src/a.go:41") + block("beta", "P3 lib/b.go:10") + block("ctrl"))
        self.add("r3", block("alpha", "P1 src/a.go:20") + block("beta") + block("ctrl"))
        so = self.table()
        self.assertIn("| r1 | r2 | 3 | 5 |", so)
        self.assertIn("| r2 | r3 | 3 | 5 |", so)
        self.assertIn("| r1 | r3 | 1 | 2 |", so)

    def test_one_reviewer_has_no_pairs(self):
        self.add("r1", self.FULL)
        self.assertIn("Fewer than two reviewers", self.table())

    def test_two_runs_of_one_reviewer_are_not_paired_with_each_other(self):
        self.add("r1", self.FULL)
        self.add("r1", self.NONE)
        so = self.table()
        self.assertIn("Fewer than two reviewers", so)
        self.assertEqual(len([l for l in so.splitlines() if l.startswith("| r1 | r1-")]), 4)

    def test_unusable_files_in_the_folder_are_skipped_with_a_warning(self):
        self.add("r1", self.FULL)
        write(os.path.join(self.out, "junk.json"), "{not json")
        write(os.path.join(self.out, "other.json"), '{"hello": 1}')
        write(os.path.join(self.out, "notes.txt"), "x")
        code, so, se = self.run_cli("table", "--out", self.out)
        self.assertEqual(code, 0)
        self.assertIn("junk.json", se)
        self.assertIn("other.json", se)
        self.assertIn("\n| r1 | ", so)

    def test_no_runs(self):
        os.makedirs(self.out)
        code, so, se = self.run_cli("table", "--out", self.out)
        self.assertEqual(code, 0)
        self.assertIn("No runs found", so)


# ------------------------------------------------------------------ R10

class TestExitCodes(Base):
    def test_codes(self):
        self.assertEqual(self.check()[0], 0)
        shutil.copy(self.keyfile, os.path.join(self.pack, "key.json"))
        self.assertEqual(self.run_cli("check", "--pack", self.pack, "--key", os.path.join(self.pack, "key.json"))[0], 1)

    def test_unreadable_input_and_wrong_use_are_two_with_one_line_and_no_traceback(self):
        missing = os.path.join(self.root, "nope")
        argvs = [
            ["check", "--pack", missing, "--key", self.keyfile],
            ["check", "--pack", self.pack, "--key", missing],
            ["check", "--pack", self.pack],
            ["score", "--pack", self.pack, "--key", self.keyfile, "--reply", missing, "--reviewer", "r",
             "--out", self.out],
            ["score", "--pack", self.pack, "--key", self.keyfile, "--reviewer", "r", "--out", self.out],
            ["table", "--out", missing],
            ["frobnicate"],
            [],
        ]
        for argv in argvs:
            with self.subTest(argv=argv):
                code, so, se = self.run_cli(*argv)
                self.assertEqual(code, 2)
                self.assertEqual(se.count("\n"), 1, se)
                self.assertNotIn("Traceback", se)
                self.assertTrue(se.startswith("calibrate: "))

    def test_reply_that_is_not_utf8_is_refused(self):
        path = os.path.join(self.root, "bad.txt")
        with open(path, "wb") as f:
            f.write(b"CASE alpha\n" + bytes([0xff, 0xfe, 0xfd]) + b"\n")
        code, so, se = self.run_cli("score", "--pack", self.pack, "--key", self.keyfile, "--reply", path,
                                    "--reviewer", "r", "--out", self.out)
        self.assertEqual(code, 2)
        self.assertIn("not UTF-8", se)

    def test_an_internal_error_is_still_one_line(self):
        with mock.patch.object(calibrate, "cmd_check", side_effect=RuntimeError("boom")):
            code, so, se = self.run_cli("check", "--pack", self.pack, "--key", self.keyfile)
        self.assertEqual(code, 2)
        self.assertEqual(se.count("\n"), 1)
        self.assertNotIn("Traceback", se)


# ------------------------------------------------------------------ R11

class TestLimits(Base):
    def reply_file(self, size):
        path = os.path.join(self.root, "big.txt")
        with open(path, "wb") as f:
            f.write(b"x" * size)
        return path

    def run_reply(self, path):
        return self.run_cli("score", "--pack", self.pack, "--key", self.keyfile, "--reply", path, "--reviewer", "r",
                            "--out", self.out)

    def test_reply_over_4_mb_is_refused_and_exactly_4_mb_is_read(self):
        code, so, se = self.run_reply(self.reply_file(4 * 1024 * 1024 + 1))
        self.assertEqual(code, 2)
        self.assertIn("4 MB", se)
        self.assertFalse(os.path.exists(self.out))
        code, so, se = self.run_reply(self.reply_file(4 * 1024 * 1024))
        self.assertEqual(code, 0, se)

    def test_pack_with_more_than_500_cases_is_refused(self):
        cases_dir = os.path.join(self.pack, "cases")
        for i in range(501 - len(CASES)):
            write(os.path.join(cases_dir, "c%03d.md" % i), "x\n")
        self.assertEqual(len(os.listdir(cases_dir)), 501)
        code, so, se = self.check()
        self.assertEqual(code, 2)
        self.assertIn("more than 500 cases", se)
        os.remove(os.path.join(cases_dir, "c000.md"))
        self.assertEqual(len(calibrate.load_pack(self.pack).texts), 500)

    def test_no_pattern_in_the_module_has_a_quantified_group(self):
        patterns = [v for v in vars(calibrate).values() if isinstance(v, type(re.compile("x")))]
        self.assertTrue(patterns)
        for p in patterns:
            self.assertIsNone(re.search(r"\)[*+{]", p.pattern), p.pattern)

    def test_nasty_reply_text_is_parsed_quickly(self):
        nasty = ("- " * 50000 + "\n" + "CASE " + "a-" * 20 + "\n" + "FOUND: P1 " + ":" * 100000 + "\n" +
                 "FOUND: P1 " + "a:" * 100000 + "| " + "x " * 100000 + "\n" + "CASE   " + " " * 500000 + "x\n" +
                 "*" * 300000 + "\n" + "END CASE\n" + block("alpha", "P1 src/a.go:20"))
        start = time.time()
        code, so, se, run = self.score([nasty])
        self.assertLess(time.time() - start, 5.0)
        self.assertEqual(code, 0, se)
        self.assertEqual(hit_ids(run, "alpha"), ["alpha-one"])


# ------------------------------------------------------------------ R12

class TestExample(Base):
    EXAMPLE = os.path.join(HERE, "example")

    def test_example_pack_passes_and_its_key_is_beside_the_pack(self):
        pack = os.path.join(self.EXAMPLE, "pack")
        key = os.path.join(self.EXAMPLE, "key", "key.json")
        self.assertFalse(calibrate.inside(key, pack))
        code, so, se = self.run_cli("check", "--pack", pack, "--key", key)
        self.assertEqual((code, se), (0, ""))
        self.assertIn("ok: 2 cases, 1 defects, 1 clean controls", so)

    def test_example_reply_scores_as_described(self):
        pack = os.path.join(self.EXAMPLE, "pack")
        key = os.path.join(self.EXAMPLE, "key", "key.json")
        reply = os.path.join(self.EXAMPLE, "reply-model-a.txt")
        grades = os.path.join(self.EXAMPLE, "grades-example.json")
        base = ["score", "--pack", pack, "--key", key, "--reply", reply, "--reviewer", "model-a"]
        code, so, se = self.run_cli(*(base + ["--out", self.out]))
        self.assertEqual(code, 0, se)
        self.assertIn("points: 2 of 2", so)
        self.assertIn("ungraded: 1", so)
        code, so, se = self.run_cli(*(base + ["--grades", grades, "--out", self.out + "2"]))
        self.assertEqual(code, 0, se)
        self.assertIn("extras: 1; ungraded: 0; not answered: 0", so)

    def test_readme_commands_run_as_written(self):
        with open(os.path.join(HERE, "README.md"), encoding="utf-8") as f:
            lines = f.read().splitlines()
        commands = [shlex.split(l.strip()) for l in lines if l.strip().startswith("python calibrate.py ")]
        self.assertGreaterEqual(len(commands), 4)
        cwd = os.getcwd()
        os.chdir(HERE)
        self.addCleanup(os.chdir, cwd)
        runs = os.path.join(self.root, "runs")
        for argv in commands:
            argv = argv[2:]
            if "--out" in argv:
                argv[argv.index("--out") + 1] = runs
            code, so, se = self.run_cli(*argv)
            self.assertEqual(code, 0, (argv, se))
        code, so, se = self.run_cli("table", "--out", runs)
        self.assertIn("| model-a | ", so)


if __name__ == "__main__":
    unittest.main()
