package land

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"foreman/gotest"
)

// Class is how a failing test is judged against the baseline.
type Class string

// The classes. Known: already failing on the base. Flaky: failed here, then
// passed every time alone. New: failed here, not on the base, and failed (or
// could not be shown to pass) alone. Unchecked: new, over the rerun cap.
const (
	ClassKnown     Class = "known"
	ClassFlaky     Class = "flaky"
	ClassNew       Class = "NEW"
	ClassUnchecked Class = "NEW (unchecked)"
)

// Finding is one failing test (or a package failure with no failing test).
type Finding struct {
	Suite   string
	Tag     string
	Host    string
	Pkg     string
	Test    string // empty for a package-level failure
	Class   Class
	Lines   []string // up to 3 failure lines
	Passes  int      // rerun passes
	Runs    int      // rerun runs
	Rerun   bool     // a rerun was attempted
	Package bool     // package-level failure (build, panic, timeout, no test result)
}

// IsNew is true for NEW and NEW (unchecked).
func (f Finding) IsNew() bool { return f.Class == ClassNew || f.Class == ClassUnchecked }

// Baseline is the per-test result of the configured Go suites at one rev.
type Baseline struct {
	Rev     string                `json:"rev"`
	Created string                `json:"created"`
	Suites  map[string]*SuiteBase `json:"suites"` // key "suite/tag"
}

// SuiteBase is one suite x tag.
type SuiteBase struct {
	Host     string              `json:"host"`
	OK       bool                `json:"ok"`
	Seconds  float64             `json:"seconds"`
	Packages map[string]*PkgBase `json:"packages"`
}

// PkgBase is one package: its status and its top-level tests' results.
type PkgBase struct {
	Status string            `json:"status"`
	Tests  map[string]string `json:"tests"`
	// PkgLevel is true when the package had a failure outside any test (a
	// panic, fatal error or timeout in its package-level output).
	PkgLevel bool `json:"pkgLevel,omitempty"`
}

func (p *PkgBase) failing(test string) bool {
	if p == nil {
		return false
	}
	s := p.Tests[test]
	return s == string(gotest.Fail) || s == string(gotest.Incomplete)
}

// packageLevelFailure is true when the package failed with no failing test.
func (p *PkgBase) packageLevelFailure() bool {
	if p == nil || (p.Status != string(gotest.Fail) && p.Status != string(gotest.Incomplete)) {
		return false
	}
	for _, s := range p.Tests {
		if s == string(gotest.Fail) || s == string(gotest.Incomplete) {
			return false
		}
	}
	return true
}

// SuiteKey is the map key for a suite x tag.
func SuiteKey(suite, tag string) string { return suite + "/" + tag }

// NewSuiteBase records a parsed run for a baseline.
func NewSuiteBase(host string, res *gotest.Result) *SuiteBase {
	sb := &SuiteBase{Host: host, OK: len(res.FailedPackages()) == 0, Seconds: res.Seconds(), Packages: map[string]*PkgBase{}}
	for _, name := range res.Order {
		p := res.Packages[name]
		pb := &PkgBase{Status: string(p.Status), Tests: map[string]string{}, PkgLevel: hasPackageLevelFailure(p)}
		if p.BuildFail {
			pb.Status = string(gotest.Fail)
		}
		for t, st := range p.TopLevel() {
			pb.Tests[t] = string(st)
		}
		sb.Packages[name] = pb
	}
	return sb
}

// SaveBaseline writes <dir>/<shortrev>.json.
func SaveBaseline(dir string, b *Baseline) (string, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	data, err := json.MarshalIndent(b, "", " ")
	if err != nil {
		return "", err
	}
	path := filepath.Join(dir, ShortRev(b.Rev)+".json")
	if err := os.WriteFile(path, data, 0o644); err != nil {
		return "", err
	}
	return path, nil
}

// ShortRev is the 10-character prefix baselines are filed under.
func ShortRev(sha string) string {
	if len(sha) > 10 {
		return sha[:10]
	}
	return sha
}

// LoadBaseline returns the baseline for rev (full sha), or, when there is
// none, the newest baseline in dir with its rev as the note. A nil baseline
// with an empty note means the folder has none at all.
func LoadBaseline(dir, rev string) (b *Baseline, note string, err error) {
	read := func(path string) (*Baseline, error) {
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		var bl Baseline
		if err := json.Unmarshal(data, &bl); err != nil {
			return nil, fmt.Errorf("baseline %s: %w", path, err)
		}
		return &bl, nil
	}
	exact := filepath.Join(dir, ShortRev(rev)+".json")
	if _, statErr := os.Stat(exact); statErr == nil {
		b, err := read(exact)
		return b, "", err
	}
	entries, _ := os.ReadDir(dir)
	type cand struct {
		path string
		mod  time.Time
	}
	var cands []cand
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		cands = append(cands, cand{filepath.Join(dir, e.Name()), info.ModTime()})
	}
	if len(cands) == 0 {
		return nil, "", nil
	}
	sort.Slice(cands, func(i, j int) bool { return cands[i].mod.After(cands[j].mod) })
	b, err = read(cands[0].path)
	if err != nil {
		return nil, "", err
	}
	return b, "baseline from " + ShortRev(b.Rev), nil
}

// Triage splits a run's failures against the base's result for the same
// suite x tag (base may be nil: nothing is known then).
//
//   - A failing (or never-finished) top-level test that also fails in the base
//     is known.
//   - One that does not is a suspect, to be rerun alone.
//   - A failed package with no failing test (panic outside a test, timeout
//     before any result, build failure) is NEW unless the base had the same
//     package-level failure.
func Triage(suite, tag, host string, res *gotest.Result, base *SuiteBase) (known, suspects, pkgFail []Finding) {
	for _, p := range res.FailedPackages() {
		var bp *PkgBase
		if base != nil {
			bp = base.Packages[p.Name]
		}
		names := unionSorted(p.FailedTop(), p.IncompleteTop())
		if p.BuildFail || len(names) == 0 {
			f := Finding{Suite: suite, Tag: tag, Host: host, Pkg: p.Name, Package: true, Class: ClassNew, Lines: packageLines(p)}
			if bp.packageLevelFailure() {
				f.Class = ClassKnown
			}
			if f.Class == ClassKnown {
				known = append(known, f)
			} else {
				pkgFail = append(pkgFail, f)
			}
			continue
		}
		for _, n := range names {
			f := Finding{Suite: suite, Tag: tag, Host: host, Pkg: p.Name, Test: n, Lines: gotest.FailureLines(p.GroupOutput(n), 3)}
			if bp.failing(n) {
				f.Class = ClassKnown
				known = append(known, f)
			} else {
				f.Class = ClassNew
				suspects = append(suspects, f)
			}
		}
		// A known failing test does not excuse a package-level failure beside
		// it (TestMain, a panic after the tests): that is new unless the base
		// had one too.
		if hasPackageLevelFailure(p) && !bp.packageLevelFailure() && (bp == nil || !bp.PkgLevel) {
			pkgFail = append(pkgFail, Finding{Suite: suite, Tag: tag, Host: host, Pkg: p.Name, Package: true, Class: ClassNew, Lines: packageLines(p)})
		}
	}
	return
}

func packageLines(p *gotest.Package) []string {
	switch {
	case len(p.Build) > 0:
		return gotest.FailureLines(compilerLines(p.Build), 3)
	case p.BuildFail && len(p.Output) > 0:
		return gotest.FailureLines(p.Output, 3)
	}
	lines := gotest.FailureLines(p.Output, 3)
	if len(lines) == 0 {
		lines = []string{"package " + string(p.Status) + " with no failing test and no output"}
	}
	return lines
}

// compilerLines keeps the lines that look like compiler diagnostics first.
func compilerLines(lines []string) []string {
	var out []string
	for _, l := range lines {
		t := strings.TrimSpace(l)
		if t != "" && !strings.HasPrefix(t, "#") {
			out = append(out, t)
		}
	}
	if len(out) == 0 {
		return lines
	}
	return out
}

func unionSorted(a, b []string) []string {
	set := map[string]bool{}
	for _, s := range a {
		set[s] = true
	}
	for _, s := range b {
		set[s] = true
	}
	out := make([]string, 0, len(set))
	for s := range set {
		out = append(out, s)
	}
	sort.Strings(out)
	return out
}

// JudgeRerun turns a suspect plus its rerun result into flaky or NEW. count
// is the -count the rerun used: the test is flaky only if every one of those
// runs passed.
func JudgeRerun(f Finding, rr *gotest.Result, count int) Finding {
	f.Rerun = true
	p := rr.Packages[f.Pkg]
	if p == nil {
		f.Class = ClassNew
		f.Lines = append([]string{"rerun produced no result for the package"}, strayHead(rr, 2)...)
		return f
	}
	if p.BuildFail {
		f.Class = ClassNew
		f.Lines = append([]string{"rerun failed to build"}, packageLines(p)...)
		return f
	}
	t := p.Tests[f.Test]
	if t == nil {
		f.Class = ClassNew
		f.Lines = append([]string{"rerun did not run the test (renamed, or filtered out)"}, packageLines(p)...)
		return f
	}
	f.Runs, f.Passes = t.Runs, t.Passes
	if t.Fails == 0 && t.Passes >= count && t.Status == gotest.Pass {
		f.Class = ClassFlaky
		return f
	}
	f.Class = ClassNew
	if t.Fails > 0 || t.Status == gotest.Incomplete {
		if lines := gotest.FailureLines(p.GroupOutput(f.Test), 3); len(lines) > 0 {
			f.Lines = lines
		}
	} else {
		f.Lines = []string{fmt.Sprintf("rerun was not %d clean passes (%d pass of %d run)", count, t.Passes, t.Runs)}
	}
	return f
}

func strayHead(rr *gotest.Result, n int) []string {
	if len(rr.Stray) < n {
		n = len(rr.Stray)
	}
	return rr.Stray[:n]
}

// hasPackageLevelFailure reports a panic, fatal error or timeout in a
// package's own output, that is outside every test (a failure inside a test is
// attached to that test).
func hasPackageLevelFailure(p *gotest.Package) bool {
	for _, l := range p.Output {
		t := strings.TrimSpace(l)
		if strings.HasPrefix(t, "panic:") || strings.HasPrefix(t, "fatal error:") || strings.Contains(t, "test timed out after") {
			return true
		}
	}
	return false
}
