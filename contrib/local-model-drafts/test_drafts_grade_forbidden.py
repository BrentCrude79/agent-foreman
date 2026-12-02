r"""Tests for drafts_grade.py's forbidden check (Go identifiers, not raw substrings). Plain asserts.

  python -I test_drafts_grade_forbidden.py [--grader PATH]

--grader tests another copy of drafts_grade.py. The raw-text rule comes from lists/forbidden-raw.txt.
"""
import importlib.machinery
import importlib.util
import os
import re
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
# Settings for the test: no drafts.env, the example raw-text list (AppData, _private).
import tempfile  # noqa: E402
_tmp = tempfile.mkdtemp()
open(os.path.join(_tmp, "none.env"), "w").close()
os.environ["DRAFTS_ENV"] = os.path.join(_tmp, "none.env")
os.environ["DRAFTS_LIST_FORBIDDEN_RAW"] = os.path.join(HERE, "lists", "forbidden-raw.txt")
# The earlier raw-substring check, kept here for the parity cases.
OLD = re.compile(r"Sleep|t\.Skip|Getenv|os\.Setenv|LookupEnv|Listen|Dial|NewServer|http\.Get|UserHomeDir|AppData|"
                 r"_private|ShowWindow|swShow|SW_SHOW|SetForegroundWindow|SendInput|keybd_event|mouse_event")
# Files the raw-substring check held for a name that only contains a word, and the Go identifier check clears.
FALSE_POSITIVES = (
    "package x\n\ntype row struct{ httpListener bool }\n\nfunc TestA(t *testing.T) { _ = Status(row{}.httpListener) }\n",
    "package x\n\nfunc TestB(t *testing.T) { reDialCount := 0; _ = reDialCount }\n",
    "package x\n\nfunc TestC(t *testing.T) { d := &fakeDialer{}; _ = d }\n",
)
# A fake clock with a Sleep method and a same-file helper named ...Sleep.
FAKE_CLOCK = (
    "package x\n\ntype fakeClock struct{ calls int }\n\n"
    "func (c *fakeClock) Sleep(ctx context.Context, d time.Duration) error {\n\tc.calls++\n\treturn nil\n}\n\n"
    "func helperSleep(c *fakeClock) int { return c.calls }\n\nfunc TestA(t *testing.T) { helperSleep(&fakeClock{}) }\n"
)


def load(path):
    loader = importlib.machinery.SourceFileLoader("grade_under_test", path)
    mod = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(mod)
    return mod


def old_lines(text):
    return [l.strip() for l in text.splitlines() if OLD.search(l)]


def wrap(body):
    return "package x\n\nfunc TestX(t *testing.T) {\n\t" + body + "\n}\n"


# Real uses: held today and still held.
HELD = [
    'ln, err := net.Listen("tcp", "127.0.0.1:0")',
    'ln, _ := net.Listen("tcp", ":0")',
    '_ = http.ListenAndServe(":8080", nil)',
    'c, err := (&net.Dialer{}).DialContext(ctx, "tcp", addr)',
    'c, err := net.DialTimeout("tcp", addr, time.Second)',
    'pc, err := net.ListenPacket("udp", ":0")',
    'time.Sleep(10 * time.Millisecond)',
    't.Skip("flaky")',
    't.Skipf("no %s", x)',
    't.SkipNow()',
    'v := os.Getenv("HOME")',
    'v, ok := os.LookupEnv("HOME")',
    'os.Setenv("X", "y")',
    'r, err := http.Get(u)',
    'h, _ := os.UserHomeDir()',
    'srv := httptest.NewServer(h)',
    'f := l.Listen',
    'f := net.Dial',
    'dial := d.DialContext',
    'var ln net.Listener',
    'cfg := NewServerConfig()',
    'p := "/srv/x/AppData/Local"',
    'k := "key_private"',
    'b, _ := os.ReadFile(filepath.Join(dir, "example_private.go"))',
    'dir := cfg.AppDataPath()',
    '// reads /srv/x/AppData',
    'procSendInput.Call(1, 0, 0)',
    'ShowWindow(h, SW_SHOWNORMAL)',
    'procSetForegroundWindow.Call(h)',
    'ln := startListener(t)',
    'c := testutil.MustDial(t, addr)',
    'defer stopListener ()',
    'go fakeSleep(d)',
    'if tt.Skip { return }',
]

# Held only now: a comment or newline after the dot used to hide the selector from the line regex.
HELD_NEW = [
    't./* hidden */Skip()',
    't.\n\t\tSkip()',
    'os.\n\t\tSetenv("X", "y")',
]

# Not held: names that only hold a word after a prefix, declared names, and words in comments or strings.
CLEAR = [
    'httpListener bool',
    'got := ServiceStatus(tc.httpListener, tc.port)',
    '{httpListener: false, port: 0, want: "service running"},',
    'noListener := "status store is unavailable"',
    'redialCount := 0',
    'var _ = fakeDialer{}',
    'd := &fakeDialer{}',
    'if tc.wantSleep { return }',
    'x := ShowDialog',
    '// net.Listen is never called here',
    '/* time.Sleep(time.Second) */',
    't.Errorf("Dial failed: %v", err)',
    't.Errorf("%s: ServiceStatus(%v) = %q", tc.name, tc.httpListener, got)',
    'msg := `t.Skip and os.Setenv are not used`',
    's := "os.Getenv http.Get UserHomeDir NewServer LookupEnv"',
    'x := "SendInput"',
    '// ShowWindow and SW_SHOW are not called',
    't.Setenv("APP_DATA_DIR", t.TempDir())',
    'r := \'"\'; s := "Listen \\" Dial"; u := `Sleep`',
    # A fake sleeper put in a field.
    'm := &Manager{Sleep: func(ctx context.Context, d time.Duration) error { return nil }}',
    'm := NewManager(Options{Repo: r, Sleep: sleeper.wait, Now: now})',
    'm := NewManager(Options{Sleep : quietSleep})',
    'm.Sleep = func(ctx context.Context, d time.Duration) error { return nil }',
    'o := Options{SleepFor: fakeWait}',
]

CLEAR_TOP = [
    'func TestF03DialRemoteDeadContext(t *testing.T) {}',
    'func (f *fake) startListener(t *testing.T) {}',
    'func newFakeDialer() *fakeDialer { return nil }',
    'type fakeListener struct{ httpListener bool }',
    'func (c *fakeClock) Sleep(ctx context.Context, d time.Duration) error { return nil }',
    'func (d *fakeDialer) DialContext(ctx context.Context, n, a string) (net.Conn, error) { return nil, nil }',
    'func (c *T[K]) Sleep() {}',
    'func helperSleep(t *testing.T) int { return 1 }\nfunc TestA(t *testing.T) { n := helperSleep(t); _ = n }',
    'func waitListen[T any](t *testing.T) {}\nfunc TestA(t *testing.T) { waitListen[int](t) }',
    'func (c *checker) eqSleeps(t *testing.T, n int) {}\nfunc TestA(t *testing.T) { c := &checker{}; c.eqSleeps(t, 0) }',
]

# Held at the top level: a declared name is not held, but its body and other calls are.
HELD_TOP = [
    # The fake-sleeper exemptions keep a real sleep held.
    'func TestA(t *testing.T) { m := &Manager{Sleep: func(ctx context.Context, d time.Duration) error { time.Sleep(d); return nil }} }',
    'func TestA(t *testing.T) { m := &Manager{Sleep: time.Sleep} }',
    'func TestA(t *testing.T) { m.Sleep = time.Sleep }',
    'func TestA(t *testing.T) { if m.Sleep == nil { return } }',
    'func TestA(t *testing.T) { Sleep := 1; _ = Sleep }',
    'func TestA(t *testing.T) {\n\tSleep := fakeWait\n\trun(t)\n}',
    'func (c *checker) eqSleeps(t *testing.T) { time.Sleep(1) }',
    'func TestA(t *testing.T) { other.eqSleeps(t, 0) }',
    'func (c *checker) eqSleeps(t *testing.T) {}\nfunc TestA(t *testing.T) { c.Sleep(1) }',
    'func TestA(t *testing.T) { m := &Manager{Dial: fakeDial} }',
    'func (c *fakeClock) Sleep(d time.Duration) { time.Sleep(d) }',
    'func helperSleep() {}\nfunc TestA(t *testing.T) { srv.helperSleep() }',
    'func TestA(t *testing.T) { c := &fakeClock{}; c.Sleep(1) }',
    'func TestA(t *testing.T) { otherSleep(1) }',
]


def main():
    args = sys.argv[1:]
    grader = os.path.join(HERE, "drafts_grade.py")
    if "--grader" in args:
        grader = os.path.abspath(args[args.index("--grader") + 1])
    fg = load(grader)
    fails, count = [], [0]

    def check(cond, what):
        count[0] += 1
        if not cond:
            fails.append(what)

    for body in HELD:
        text = wrap(body)
        got = fg.forbidden_lines(text)
        check(got, "not held: %r" % body)
        check(old_lines(text), "parity case the old check missed: %r" % body)
    for body in HELD_NEW:
        check(fg.forbidden_lines(wrap(body)), "not held: %r" % body)
    for body in CLEAR:
        got = fg.forbidden_lines(wrap(body))
        check(not got, "held: %r -> %r" % (body, got))
    for top in CLEAR_TOP:
        got = fg.forbidden_lines("package x\n\n" + top + "\n")
        check(not got, "held: %r -> %r" % (top, got))
    for top in HELD_TOP:
        got = fg.forbidden_lines("package x\n\n" + top + "\n")
        check(got, "not held: %r" % top)

    # A fake clock with a Sleep method and same-file helpers named ...Sleep passes; a real time.Sleep added
    # inside one of its helpers is held.
    text = FAKE_CLOCK
    check(old_lines(text), "fake clock: the old check no longer holds it")
    got = fg.forbidden_lines(text)
    check(not got, "fake clock still held: %r" % got)
    planted = text.replace("\tc.calls++\n", "\tc.calls++\n\ttime.Sleep(d)\n", 1)
    check(planted != text and fg.forbidden_lines(planted) == ["time.Sleep(d)"], "fake clock + time.Sleep not held")

    # The reported lines are the raw lines, stripped, strings intact, in order, each once.
    text = wrap('ln, err := net.Listen("tcp", "127.0.0.1:0") // net.Listen\n\ttime.Sleep(1)\n\tx := 1')
    got = fg.forbidden_lines(text)
    check(got == ['ln, err := net.Listen("tcp", "127.0.0.1:0") // net.Listen', 'time.Sleep(1)'], "lines: %r" % got)
    got = fg.forbidden_lines(wrap('t.\n\t\tSkip()'))
    check(got == ["t.", "Skip()"], "split selector lines: %r" % got)
    src = open(grader, encoding="utf-8").read()
    check('bad = forbidden_lines(text)' in src and 'reasons.append("forbidden: " + "; ".join(bad[:3]))' in src,
          "grade_job no longer builds the reason from forbidden_lines")
    check(not hasattr(fg, "FORBIDDEN"), "the old FORBIDDEN regex is still defined")

    # Files held for httpListener and similar names now pass the check (and the old check did hold them).
    for i, text in enumerate(FALSE_POSITIVES):
        check(old_lines(text), "false positive %d: the old check no longer holds it" % i)
        got = fg.forbidden_lines(text)
        check(not got, "false positive %d still held: %r" % (i, got))
        # A real call added to the same file is still held.
        got = fg.forbidden_lines(text + '\nfunc TestBad(t *testing.T) { net.Listen("tcp", ":0") }\n')
        check(got == ['func TestBad(t *testing.T) { net.Listen("tcp", ":0") }'], "%d + net.Listen: %r" % (i, got))

    # The raw-text rule comes from the list: a missing list stops the check.
    real = os.environ["DRAFTS_LIST_FORBIDDEN_RAW"]
    os.environ["DRAFTS_LIST_FORBIDDEN_RAW"] = os.path.join(_tmp, "missing.txt")
    fg._RAW = None  # the compiled rule is cached after the first use
    try:
        fg.forbidden_lines(wrap("x := 1"))
        check(False, "a missing raw-text list did not stop the check")
    except (RuntimeError, OSError):
        check(True, "")
    finally:
        os.environ["DRAFTS_LIST_FORBIDDEN_RAW"] = real
        fg._RAW = None

    for f in fails:
        print("FAIL", f)
    print("%s: %d checks, %d failed" % (os.path.basename(grader), count[0], len(fails)))

    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
