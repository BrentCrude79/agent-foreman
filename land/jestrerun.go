package land

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"foreman/config"
)

// Jest timeout reruns, the same rule as Go. Go tests that fail are rerun alone RerunCount times, and all clean
// passes make them flaky, not NEW. A jest step with RerunTimeouts gets the same
// rule, but only when every failure of the run is a timeout in a test file the
// change does not touch: each such file is rerun alone RerunCount times; all
// clean = flaky, otherwise NEW. Any other failure, a failing file inside the
// diff, or a result land cannot read stays NEW at once, as before.

// jestTimeoutText is how jest reports a test or hook over its time limit.
const jestTimeoutText = "Exceeded timeout of "

// jestReport is the part of jest's --json output land reads.
type jestReport struct {
	NumFailedTestSuites       int              `json:"numFailedTestSuites"`
	NumRuntimeErrorTestSuites int              `json:"numRuntimeErrorTestSuites"`
	NumTotalTestSuites        int              `json:"numTotalTestSuites"`
	NumFailedTests            int              `json:"numFailedTests"`
	NumPassedTests            int              `json:"numPassedTests"`
	TestResults               []jestFileResult `json:"testResults"`
}

type jestFileResult struct {
	Name             string          `json:"name"`
	Status           string          `json:"status"`
	Message          string          `json:"message"`
	TestExecError    json.RawMessage `json:"testExecError"`
	AssertionResults []jestAssertion `json:"assertionResults"`
}

type jestAssertion struct {
	FullName        string   `json:"fullName"`
	Status          string   `json:"status"`
	FailureMessages []string `json:"failureMessages"`
}

func readJestReport(path string) (*jestReport, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var r jestReport
	if err := json.Unmarshal(b, &r); err != nil {
		return nil, err
	}
	return &r, nil
}

// jestTimeoutFile is one failing test file whose every failure is a timeout.
type jestTimeoutFile struct {
	Rel  string // relative to the suite's Dir, forward slashes (the rerun argument)
	Repo string // relative to the worktree root (compared with the diff)
	Line string // the first timeout, for the verdict
}

// jestTimeoutsOnly returns the failing files when every failure in the report
// is a timeout in a file outside the diff, and why not otherwise.
func jestTimeoutsOnly(r *jestReport, wt, dir string, changed []string) ([]jestTimeoutFile, string) {
	if r.NumRuntimeErrorTestSuites > 0 {
		return nil, "a test file did not run"
	}
	inDiff := map[string]bool{}
	for _, c := range changed {
		inDiff[strings.ToLower(filepath.ToSlash(c))] = true
	}
	var out []jestTimeoutFile
	for _, fr := range r.TestResults {
		if fr.Status != "failed" {
			continue
		}
		if len(fr.TestExecError) > 0 && string(fr.TestExecError) != "null" {
			return nil, "a test file did not run"
		}
		first := ""
		failed := 0
		for _, a := range fr.AssertionResults {
			if a.Status != "failed" {
				continue
			}
			failed++
			if len(a.FailureMessages) == 0 {
				return nil, "a failure that is not a timeout"
			}
			for _, m := range a.FailureMessages {
				if !strings.Contains(m, jestTimeoutText) {
					return nil, "a failure that is not a timeout"
				}
			}
			if first == "" {
				first = a.FullName + ": " + firstLineWith(a.FailureMessages[0], jestTimeoutText)
			}
		}
		if failed == 0 {
			return nil, "a test file failed with no failing test"
		}
		repo, err := filepath.Rel(wt, fr.Name)
		if err != nil || repo == ".." || strings.HasPrefix(filepath.ToSlash(repo), "../") {
			return nil, "a failing file outside the worktree"
		}
		repo = filepath.ToSlash(repo)
		if inDiff[strings.ToLower(repo)] {
			return nil, "a timeout in a test file the change touches"
		}
		prefix := strings.TrimSuffix(filepath.ToSlash(dir), "/") + "/"
		if dir == "" || dir == "." {
			prefix = ""
		}
		if !strings.HasPrefix(repo, prefix) {
			return nil, "a failing file outside the suite's folder"
		}
		rel := strings.TrimPrefix(repo, prefix)
		if len(badTestNames([]string{rel})) > 0 {
			return nil, "a failing file name land will not pass to a command"
		}
		out = append(out, jestTimeoutFile{Rel: rel, Repo: repo, Line: trunc(first, 200)})
	}
	if len(out) == 0 {
		return nil, "no failing test in jest's report"
	}
	if r.NumFailedTestSuites != len(out) {
		return nil, "jest's counts do not match its report"
	}
	return out, ""
}

func anyNew(fs []Finding) bool {
	for _, f := range fs {
		if f.IsNew() {
			return true
		}
	}
	return false
}

func firstLineWith(s, sub string) string {
	for _, l := range strings.Split(s, "\n") {
		if strings.Contains(l, sub) {
			return strings.TrimSpace(l)
		}
	}
	return strings.TrimSpace(strings.SplitN(s, "\n", 2)[0])
}

// jestOutputArgs are the arguments that make jest write its report.
func jestOutputArgs(path string) []string {
	return []string{"--json", "--outputFile=" + filepath.ToSlash(path)}
}

// rerunJestTimeouts reruns each timed-out file alone up to RerunCount times.
// handled is false when the run does not qualify (the caller reports it as
// before); then why says what stopped it.
func (l *Land) rerunJestTimeouts(ctx context.Context, p *plan, name string, s config.Suite, st config.Step, report, raw string) (fs []Finding, handled bool, why string) {
	r, err := readJestReport(report)
	if err != nil {
		return nil, false, "no jest report"
	}
	files, why := jestTimeoutsOnly(r, p.WT, s.Dir, p.Changed)
	if files == nil {
		return nil, false, why
	}
	for i, f := range files {
		base := Finding{Suite: name, Host: s.Host, Pkg: name + " " + st.Name, Test: f.Rel, Lines: []string{f.Line}}
		if i >= l.Cfg.MaxReruns {
			base.Class = ClassUnchecked
			fs = append(fs, base)
			continue
		}
		fs = append(fs, l.rerunJestFile(ctx, p, s, st, raw, base, i))
	}
	return fs, true, ""
}

func (l *Land) rerunJestFile(ctx context.Context, p *plan, s config.Suite, st config.Step, raw string, f Finding, idx int) Finding {
	f.Rerun = true
	for k := 1; k <= l.Cfg.RerunCount; k++ {
		stem := fmt.Sprintf("rerun-%02d-%s-%s-%d", idx, f.Suite, st.Name, k)
		out := filepath.Join(raw, stem+".json")
		// A stale report from an earlier run with this label must not pass this
		// rerun: when it cannot be removed, the rerun counts as failed.
		rmErr := os.Remove(out)
		stale := rmErr != nil && !errors.Is(rmErr, fs.ErrNotExist)
		argv := append(append(append([]string{}, st.Cmd...), jestOutputArgs(out)...), "--runTestsByPath", f.Test)
		logPath := filepath.Join(raw, stem+".log")
		res := l.Ex.RunNode(ctx, Call{Host: s.Host, Kind: config.KindNode, Src: p.WT, Dir: s.Dir, Argv: argv, Log: logPath})
		f.Runs = k
		pass := !stale && res.Err == nil && res.Exit == 0
		if pass {
			rr, err := readJestReport(out)
			pass = err == nil && rr.NumTotalTestSuites >= 1 && rr.NumFailedTestSuites == 0 && rr.NumFailedTests == 0 && rr.NumPassedTests > 0
		}
		if !pass {
			f.Class = ClassNew
			lines := nodeFailureLines(logPath)
			if res.Err != nil {
				lines = []string{"rerun could not run: " + res.Err.Error()}
			}
			f.Lines = append([]string{fmt.Sprintf("rerun %d of %d alone failed", k, l.Cfg.RerunCount)}, lines...)
			if len(f.Lines) > 3 {
				f.Lines = f.Lines[:3]
			}
			return f
		}
		f.Passes = k
	}
	f.Class = ClassFlaky
	return f
}
