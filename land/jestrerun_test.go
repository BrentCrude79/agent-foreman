package land

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"foreman/config"
)

// Jest timeout reruns.

const timeoutMsg = `thrown: \"Exceeded timeout of 5000 ms for a test.\nAdd a timeout value to this test to increase the timeout.\"`

// jestJSON is a jest --json report with the given failing files; each entry is
// "<file under {CWD}>|<failure message>" (several messages per file with ;;).
func jestJSON(failing ...string) string {
	var results []string
	for _, f := range failing {
		name, msgs, _ := strings.Cut(f, "|")
		var as []string
		for _, m := range strings.Split(msgs, ";;") {
			as = append(as, `{"fullName":"screen renders","status":"failed","failureMessages":["`+m+`"]}`)
		}
		as = append(as, `{"fullName":"screen other","status":"passed","failureMessages":[]}`)
		results = append(results, `{"name":"{CWD}/`+name+`","status":"failed","message":"x","assertionResults":[`+strings.Join(as, ",")+`]}`)
	}
	results = append(results, `{"name":"{CWD}/src/fine.test.js","status":"passed","message":"","assertionResults":[{"fullName":"ok","status":"passed","failureMessages":[]}]}`)
	return `{"numFailedTestSuites":` + itoa(len(failing)) + `,"numRuntimeErrorTestSuites":0,"numTotalTestSuites":` + itoa(len(failing)+1) +
		`,"numFailedTests":` + itoa(len(failing)) + `,"numPassedTests":3,"testResults":[` + strings.Join(results, ",") + `]}`
}

func itoa(n int) string { return strconv.Itoa(n) }

const jestPassJSON = `{"numFailedTestSuites":0,"numRuntimeErrorTestSuites":0,"numTotalTestSuites":1,"numFailedTests":0,"numPassedTests":2,"testResults":[]}`

// jestEnv is the standard env with the worker suite as a jest step that reruns
// timeouts, followed by a second step that must still run after a flaky rerun.
func jestEnv(t *testing.T) *env {
	e := newEnv(t)
	s := e.cfg.Suites["worker"]
	bin := s.Steps[0].Cmd[0]
	s.Steps = []config.Step{
		{Name: "jest", Cmd: []string{bin, "-test.run=^TestHelperProcess$", "--", "jesttest"}, RerunTimeouts: true},
		{Name: "after", Cmd: []string{bin, "-test.run=^TestHelperProcess$", "--", "aftertest"}},
	}
	e.cfg.Suites["worker"] = s
	if err := e.cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	return e
}

var afterOK = rule{Match: `^node aftertest`, Out: "after ran\n"}

func TestJestTimeoutOutsideDiffPassesAloneIsFlaky(t *testing.T) {
	e := jestEnv(t)
	br := e.branch("cffeat", map[string]string{"cf/src/x.js": "x\n"})
	e.scenario(
		rule{Match: `^node jesttest .*--runTestsByPath src/slow\.test\.js$`, Out: "PASS src/slow.test.js\n", JSON: jestPassJSON},
		rule{Match: `^node jesttest --json --outputFile=`, Out: "FAIL src/slow.test.js\n  ● screen renders\n", Exit: 1, JSON: jestJSON("src/slow.test.js|" + timeoutMsg)},
		afterOK,
	)
	if code := e.run("j1", []string{"worker"}, br); code != ExitClean {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	v := e.verdict("j1")
	if !strings.Contains(v, "src/slow.test.js (5/5)") {
		t.Fatalf("verdict must list the file as flaky, 5 of 5:\n%s", v)
	}
	raw := filepath.Join(e.cfg.Out, "land", "j1", "raw")
	if n := countFiles(t, raw, "rerun-00-worker-jest-"); n != 10 { // 5 logs + 5 reports
		t.Fatalf("want 5 reruns (10 files), found %d", n)
	}
	if !strings.Contains(readAll(t, raw, "worker-after.log"), "after ran") {
		t.Fatal("the step after a flaky jest step did not run")
	}
}

func TestJestRerunThatFailsIsNew(t *testing.T) {
	e := jestEnv(t)
	br := e.branch("cffeat", map[string]string{"cf/src/x.js": "x\n"})
	e.scenario(
		rule{Match: `rerun-00-worker-jest-2\.json --runTestsByPath src/slow\.test\.js$`, Out: "FAIL src/slow.test.js\n  ● screen renders\n", Exit: 1, JSON: jestJSON("src/slow.test.js|" + timeoutMsg)},
		rule{Match: `--runTestsByPath src/slow\.test\.js$`, Out: "PASS\n", JSON: jestPassJSON},
		rule{Match: `^node jesttest --json --outputFile=`, Out: "FAIL src/slow.test.js\n", Exit: 1, JSON: jestJSON("src/slow.test.js|" + timeoutMsg)},
		afterOK,
	)
	if code := e.run("j2", []string{"worker"}, br); code != ExitNew {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	v := e.verdict("j2")
	if !strings.Contains(v, "rerun 2 of 5 alone failed") || !strings.Contains(v, "[1/2 pass alone]") {
		t.Fatalf("verdict must show the second rerun failing:\n%s", v)
	}
	if _, err := os.Stat(filepath.Join(e.cfg.Out, "land", "j2", "raw", "worker-after.log")); err == nil {
		t.Fatal("the step after a NEW jest failure ran")
	}
}

// noRerun runs a first jest run that must not be rerun, and returns the verdict.
func noRerun(t *testing.T, label string, branchFiles map[string]string, first rule, why string) {
	t.Helper()
	e := jestEnv(t)
	br := e.branch("cffeat", branchFiles)
	e.scenario(
		rule{Match: `--runTestsByPath`, Out: "PASS\n", JSON: jestPassJSON}, // must never be used
		first,
		afterOK,
	)
	if code := e.run(label, []string{"worker"}, br); code != ExitNew {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if n := countFiles(t, filepath.Join(e.cfg.Out, "land", label, "raw"), "rerun-"); n != 0 {
		t.Fatalf("a rerun ran (%d files)", n)
	}
	if !strings.Contains(e.out.String(), "no timeout rerun ("+why+")") {
		t.Fatalf("want reason %q:\n%s", why, e.out.String())
	}
	if v := e.verdict(label); strings.Contains(v, "pass alone") {
		t.Fatalf("verdict shows a rerun:\n%s", v)
	}
}

func TestJestTimeoutInDiffIsNotRerun(t *testing.T) {
	noRerun(t, "j3", map[string]string{"cf/src/slow.test.js": "changed\n"},
		rule{Match: `^node jesttest --json`, Out: "FAIL\n", Exit: 1, JSON: jestJSON("src/slow.test.js|" + timeoutMsg)},
		"a timeout in a test file the change touches")
}

func TestJestAssertionFailureIsNotRerun(t *testing.T) {
	noRerun(t, "j4", map[string]string{"cf/src/x.js": "x\n"},
		rule{Match: `^node jesttest --json`, Out: "FAIL\n", Exit: 1, JSON: jestJSON("src/slow.test.js|" + timeoutMsg + ";;expect(received).toBe(expected)")},
		"a failure that is not a timeout")
}

func TestJestNoReportIsNotRerun(t *testing.T) {
	noRerun(t, "j5", map[string]string{"cf/src/x.js": "x\n"},
		rule{Match: `^node jesttest --json`, Out: "FAIL\n", Exit: 1},
		"no jest report")
}

func TestJestSuiteErrorIsNotRerun(t *testing.T) {
	bad := `{"numFailedTestSuites":1,"numRuntimeErrorTestSuites":1,"numTotalTestSuites":1,"numFailedTests":0,"numPassedTests":0,"testResults":[{"name":"{CWD}/src/slow.test.js","status":"failed","message":"Cannot find module","assertionResults":[]}]}`
	noRerun(t, "j6", map[string]string{"cf/src/x.js": "x\n"},
		rule{Match: `^node jesttest --json`, Out: "FAIL\n", Exit: 1, JSON: bad},
		"a test file did not run")
}

func TestJestCountsMismatchIsNotRerun(t *testing.T) {
	// jest exits 1 with one timeout listed but says two files failed (one it did not list)
	j := strings.Replace(jestJSON("src/slow.test.js|"+timeoutMsg), `"numFailedTestSuites":1`, `"numFailedTestSuites":2`, 1)
	noRerun(t, "j7", map[string]string{"cf/src/x.js": "x\n"},
		rule{Match: `^node jesttest --json`, Out: "FAIL\n", Exit: 1, JSON: j},
		"jest's counts do not match its report")
}

func TestJestRerunCap(t *testing.T) {
	e := jestEnv(t)
	e.cfg.MaxReruns = 1
	br := e.branch("cffeat", map[string]string{"cf/src/x.js": "x\n"})
	e.scenario(
		rule{Match: `--runTestsByPath`, Out: "PASS\n", JSON: jestPassJSON},
		rule{Match: `^node jesttest --json`, Out: "FAIL\n", Exit: 1, JSON: jestJSON("src/a.test.js|"+timeoutMsg, "src/b.test.js|"+timeoutMsg)},
		afterOK,
	)
	if code := e.run("j8", []string{"worker"}, br); code != ExitNew {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	v := e.verdict("j8")
	if !strings.Contains(v, "src/a.test.js (5/5)") || !strings.Contains(v, "src/b.test.js") || !strings.Contains(v, "rerun cap reached") {
		t.Fatalf("want a flaky, b unchecked at the cap:\n%s", v)
	}
}

func TestJestRerunConfigNeedsPlainStepName(t *testing.T) {
	e := newEnv(t)
	s := e.cfg.Suites["worker"]
	s.Steps = []config.Step{{Name: "jest run", Cmd: []string{"x"}, RerunTimeouts: true}}
	e.cfg.Suites["worker"] = s
	if err := e.cfg.Validate(); err == nil || !strings.Contains(err.Error(), "rerunTimeouts") {
		t.Fatalf("want a rerunTimeouts name error, got %v", err)
	}
}

func countFiles(t *testing.T, dir, prefix string) int {
	t.Helper()
	ents, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, e := range ents {
		if strings.HasPrefix(e.Name(), prefix) {
			n++
		}
	}
	return n
}

func readAll(t *testing.T, dir, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(dir, name))
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestJestRerunWithoutReportIsNew(t *testing.T) {
	// a rerun that exits 0 but leaves no report (or ran no test) is not a pass
	e := jestEnv(t)
	br := e.branch("cffeat", map[string]string{"cf/src/x.js": "x\n"})
	e.scenario(
		rule{Match: `--runTestsByPath src/slow\.test\.js$`, Out: "No tests found\n"},
		rule{Match: `^node jesttest --json --outputFile=`, Out: "FAIL\n", Exit: 1, JSON: jestJSON("src/slow.test.js|" + timeoutMsg)},
		afterOK,
	)
	if code := e.run("j9", []string{"worker"}, br); code != ExitNew {
		t.Fatalf("exit %d\n%s", code, e.out.String())
	}
	if v := e.verdict("j9"); !strings.Contains(v, "rerun 1 of 5 alone failed") {
		t.Fatalf("verdict:\n%s", v)
	}
}
