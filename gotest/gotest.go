// Package gotest parses `go test -json` streams, including the chatter a
// remote runner adds around them (trailer lines, ssh noise, plain compiler
// output). It is reusable outside land.
package gotest

import (
	"bufio"
	"encoding/json"
	"io"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Status of a test or package.
type Status string

// Statuses. Incomplete means the stream ended (or the package failed) before
// the test reported a result: a timeout, a panic or a cut connection.
const (
	Pass       Status = "pass"
	Fail       Status = "fail"
	Skip       Status = "skip"
	Incomplete Status = "incomplete"
)

const (
	maxTestOutput = 300 // lines kept per failing test
	maxPkgOutput  = 300 // package-level lines kept
	maxStray      = 200 // non-JSON lines kept
)

// Test is one test (or subtest) across all its runs (-count=N repeats it).
type Test struct {
	Name    string
	Status  Status // fail if any run failed
	Runs    int    // runs that reported a result
	Passes  int
	Fails   int
	Elapsed float64
	Output  []string // output lines, kept for failing or incomplete tests
}

// Package is one package's results.
type Package struct {
	Name      string
	Status    Status
	Elapsed   float64
	Tests     map[string]*Test
	Order     []string // test names in first-seen order
	Output    []string // package-level output lines
	BuildFail bool
	Build     []string // build output (compiler errors)
	NoTests   bool     // "no test files"
}

// Result is a whole parsed stream.
type Result struct {
	Packages map[string]*Package
	Order    []string
	Stray    []string // lines that were not JSON events
	// Runner trailer ("<runner>-gotest: exit=1 seconds=650"), if present.
	HasTrailer     bool
	TrailerExit    int
	TrailerSeconds int
	Events         int
}

var trailerRE = regexp.MustCompile(`^[a-z0-9]+-gotest: exit=(-?\d+) seconds=(\d+)\s*$`)

type event struct {
	Action     string
	Package    string
	Test       string
	Elapsed    float64
	Output     string
	ImportPath string
}

// Parse reads a stream to the end. Lines that are not JSON events are kept
// in Stray (bounded); a malformed JSON line is stray, never an error.
func Parse(r io.Reader) (*Result, error) {
	res := &Result{Packages: map[string]*Package{}}
	br := bufio.NewReaderSize(r, 1<<20)
	running := map[string]map[string]int{} // pkg -> test -> runs started and not yet finished
	for {
		line, err := br.ReadString('\n')
		if len(line) > 0 {
			res.add(strings.TrimRight(line, "\r\n"), running)
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return res, err
		}
	}
	res.finish(running)
	return res, nil
}

func (r *Result) pkg(name string) *Package {
	p := r.Packages[name]
	if p == nil {
		p = &Package{Name: name, Tests: map[string]*Test{}}
		r.Packages[name] = p
		r.Order = append(r.Order, name)
	}
	return p
}

func (r *Result) stray(line string) {
	if m := trailerRE.FindStringSubmatch(line); m != nil {
		r.HasTrailer = true
		r.TrailerExit, _ = strconv.Atoi(m[1])
		r.TrailerSeconds, _ = strconv.Atoi(m[2])
		return
	}
	if strings.TrimSpace(line) == "" {
		return
	}
	if len(r.Stray) < maxStray {
		r.Stray = append(r.Stray, line)
	}
}

func (r *Result) add(line string, running map[string]map[string]int) {
	t := strings.TrimSpace(line)
	if !strings.HasPrefix(t, "{") {
		r.stray(line)
		return
	}
	var ev event
	if err := json.Unmarshal([]byte(t), &ev); err != nil || ev.Action == "" {
		r.stray(line)
		return
	}
	r.Events++
	pkgName := ev.Package
	if pkgName == "" {
		pkgName = ev.ImportPath
	}
	if pkgName == "" {
		return
	}
	p := r.pkg(pkgName)
	switch ev.Action {
	case "build-output":
		p.Build = appendCap(p.Build, strings.TrimRight(ev.Output, "\r\n"), maxPkgOutput)
		return
	case "build-fail":
		p.BuildFail = true
		p.Status = Fail
		return
	}
	if ev.Test == "" {
		switch ev.Action {
		case "output":
			for _, l := range splitLines(ev.Output) {
				if strings.Contains(l, "[no test files]") {
					p.NoTests = true
				}
				if strings.Contains(l, "[build failed]") {
					p.BuildFail = true
				}
				p.Output = appendCap(p.Output, l, maxPkgOutput)
			}
		case "pass", "fail", "skip":
			p.Status = Status(ev.Action)
			p.Elapsed = ev.Elapsed
			if ev.Action == "skip" && p.NoTests {
				p.Status = Skip
			}
		}
		return
	}
	tst := p.Tests[ev.Test]
	if tst == nil {
		tst = &Test{Name: ev.Test}
		p.Tests[ev.Test] = tst
		p.Order = append(p.Order, ev.Test)
	}
	run := running[pkgName]
	if run == nil {
		run = map[string]int{}
		running[pkgName] = run
	}
	switch ev.Action {
	case "run":
		run[ev.Test]++
	case "output":
		for _, l := range splitLines(ev.Output) {
			tst.Output = appendCap(tst.Output, l, maxTestOutput)
		}
	case "pass", "fail", "skip":
		if run[ev.Test] > 0 {
			run[ev.Test]--
		}
		tst.Runs++
		tst.Elapsed = ev.Elapsed
		switch ev.Action {
		case "pass":
			tst.Passes++
		case "fail":
			tst.Fails++
		}
		switch {
		case tst.Fails > 0:
			tst.Status = Fail
		case tst.Passes > 0:
			tst.Status = Pass
		default:
			tst.Status = Skip
		}
		if tst.Status == Pass || tst.Status == Skip {
			// A test that passes needs no output. Keep it if an earlier run failed.
			if tst.Fails == 0 {
				tst.Output = nil
			}
		}
	}
}

// finish marks tests that started and never reported a result.
func (r *Result) finish(running map[string]map[string]int) {
	for _, name := range r.Order {
		p := r.Packages[name]
		for tn, n := range running[name] {
			if n > 0 {
				t := p.Tests[tn]
				if t.Fails == 0 {
					t.Status = Incomplete
				}
			}
		}
		if p.Status == "" {
			p.Status = Incomplete
		}
	}
}

func splitLines(s string) []string {
	s = strings.TrimRight(s, "\r\n")
	if s == "" {
		return nil
	}
	return strings.Split(s, "\n")
}

func appendCap(a []string, s string, max int) []string {
	if len(a) >= max {
		return a
	}
	return append(a, s)
}

// FailedTop returns the sorted top-level names (no "/") of tests that failed
// in this package. A failing subtest always fails its parent, so this finds
// every failure while staying small.
func (p *Package) FailedTop() []string {
	var out []string
	for name, t := range p.Tests {
		if !strings.Contains(name, "/") && t.Status == Fail {
			out = append(out, name)
		}
	}
	sort.Strings(out)
	return out
}

// IncompleteTop returns top-level tests that started and never finished.
func (p *Package) IncompleteTop() []string {
	var out []string
	for name, t := range p.Tests {
		if !strings.Contains(name, "/") && t.Status == Incomplete {
			out = append(out, name)
		}
	}
	sort.Strings(out)
	return out
}

// Failed reports whether the package did not pass: it failed, was cut off, or
// failed to build.
func (p *Package) Failed() bool {
	return p.Status == Fail || p.Status == Incomplete || p.BuildFail
}

// FailedPackages returns the failing packages in stream order.
func (r *Result) FailedPackages() []*Package {
	var out []*Package
	for _, n := range r.Order {
		if p := r.Packages[n]; p.Failed() {
			out = append(out, p)
		}
	}
	return out
}

// Seconds is the run's duration: the runner trailer if present, else the sum
// of package times.
func (r *Result) Seconds() float64 {
	if r.HasTrailer {
		return float64(r.TrailerSeconds)
	}
	var s float64
	for _, p := range r.Packages {
		s += p.Elapsed
	}
	return s
}

// TopLevel returns top-level test name -> status for a package (what a
// baseline stores).
func (p *Package) TopLevel() map[string]Status {
	m := map[string]Status{}
	for name, t := range p.Tests {
		if !strings.Contains(name, "/") {
			m[name] = t.Status
		}
	}
	return m
}

// FailureLines returns up to n of the most informative lines for a failure:
// lines mentioning a failure or panic first, in order, else the last lines.
func FailureLines(lines []string, n int) []string {
	var picked []string
	for _, l := range lines {
		t := strings.TrimSpace(l)
		if t == "" || strings.HasPrefix(t, "=== ") {
			continue
		}
		if strings.Contains(t, "--- FAIL") || strings.HasPrefix(t, "panic:") || strings.Contains(t, "_test.go:") ||
			strings.Contains(t, "test timed out") || strings.Contains(t, "fatal error:") {
			picked = append(picked, t)
			if len(picked) == n {
				return picked
			}
		}
	}
	if len(picked) > 0 {
		return picked
	}
	var tail []string
	for i := len(lines) - 1; i >= 0 && len(tail) < n; i-- {
		t := strings.TrimSpace(lines[i])
		if t == "" || t == "FAIL" || strings.HasPrefix(t, "=== ") {
			continue
		}
		tail = append([]string{t}, tail...)
	}
	return tail
}

// GroupOutput returns the output lines of a top-level test and its subtests,
// failing ones only (plus the parent), in first-seen order.
func (p *Package) GroupOutput(top string) []string {
	var out []string
	for _, name := range p.Order {
		if name != top && !strings.HasPrefix(name, top+"/") {
			continue
		}
		t := p.Tests[name]
		if name == top || t.Status == Fail || t.Status == Incomplete {
			out = append(out, t.Output...)
		}
	}
	return out
}
