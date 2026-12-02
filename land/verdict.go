package land

import (
	"fmt"
	"sort"
	"strings"
)

// Exit codes of `foreman land run`.
const (
	ExitClean    = 0
	ExitNew      = 1
	ExitBuild    = 2
	ExitConflict = 3
	ExitHost     = 4
	ExitUsage    = 64
	ExitInternal = 70
)

// MaxVerdictLines is the verdict's size limit.
const MaxVerdictLines = 40

// BuildOutcome is one tag's build and vet.
type BuildOutcome struct {
	Tag     string
	BuildOK bool
	VetOK   bool
	Skipped bool
	Seconds float64
	Problem string   // host problem
	Lines   []string // first compiler lines
	Failed  string   // "build" or "vet"
	NotRun  bool
}

// SuiteOutcome is one suite x tag (go) or one node suite (Tag empty).
type SuiteOutcome struct {
	Suite   string
	Tag     string
	Host    string
	OK      bool
	Skipped string // reason, when not run
	Seconds float64
	Problem string // host problem or runner error
	Note    string // for example "baseline from abc123"
}

// Verdict is everything a landing learned.
type Verdict struct {
	Label    string
	Base     string // short sha
	BaseNote string
	Commits  []string // "sha subject"
	Build    []BuildOutcome
	Suites   []SuiteOutcome
	Findings []Finding
	Notes    []string
}

// Exit returns the exit code for a finished verdict (conflicts and build
// failures are decided before suites run). NEW wins over a host problem so
// real failures are never hidden; the problem still shows in the verdict.
func (v *Verdict) Exit() int {
	for _, b := range v.Build {
		if b.Problem != "" {
			return ExitHost
		}
	}
	for _, b := range v.Build {
		if b.Failed != "" {
			return ExitBuild
		}
	}
	for _, f := range v.Findings {
		if f.IsNew() {
			return ExitNew
		}
	}
	for _, s := range v.Suites {
		if s.Problem != "" {
			return ExitHost
		}
	}
	return ExitClean
}

// HostProblems lists the distinct host problems.
func (v *Verdict) HostProblems() []string {
	seen := map[string]bool{}
	var out []string
	add := func(s string) {
		if s != "" && !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	for _, b := range v.Build {
		add(b.Problem)
	}
	for _, s := range v.Suites {
		add(s.Problem)
	}
	return out
}

func dur(sec float64) string {
	s := int(sec + 0.5)
	if s >= 3600 {
		return fmt.Sprintf("%dh%02dm", s/3600, (s%3600)/60)
	}
	if s >= 60 {
		return fmt.Sprintf("%dm%02ds", s/60, s%60)
	}
	return fmt.Sprintf("%ds", s)
}

func trunc(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}

// Render writes the verdict as markdown of at most MaxVerdictLines lines.
// The fixed parts (header, commits, build, suites) come first; what is left
// of the budget goes to NEW details, then flaky, then known.
func (v *Verdict) Render() string {
	var head []string
	title := fmt.Sprintf("# land %s: %s", v.Label, v.status())
	head = append(head, title)
	base := "base " + v.Base
	if v.BaseNote != "" {
		base += " (" + v.BaseNote + ")"
	}
	head = append(head, base)

	// commits: at most 5 lines
	head = append(head, fmt.Sprintf("commits (%d):", len(v.Commits)))
	for i, c := range v.Commits {
		if i == 4 && len(v.Commits) > 5 {
			head = append(head, fmt.Sprintf("  +%d more", len(v.Commits)-4))
			break
		}
		head = append(head, "  "+trunc(c, 110))
	}

	for _, b := range v.Build {
		head = append(head, "build+vet "+b.line())
	}
	for _, s := range v.Suites {
		head = append(head, "suite "+s.line())
	}
	for _, n := range v.Notes {
		head = append(head, trunc(n, 120))
	}
	for _, p := range v.HostProblems() {
		head = append(head, "HOST PROBLEM "+trunc(p, 110))
	}

	var news, flaky, known []Finding
	for _, f := range v.Findings {
		switch {
		case f.IsNew():
			news = append(news, f)
		case f.Class == ClassFlaky:
			flaky = append(flaky, f)
		default:
			known = append(known, f)
		}
	}
	sortFindings(news)
	sortFindings(flaky)
	sortFindings(known)

	// Build-failure compiler lines (a build failure ends the run, so there
	// are few other sections then).
	var body []string
	for _, b := range v.Build {
		for i, l := range b.Lines {
			if i == 3 {
				break
			}
			body = append(body, "  "+trunc(l, 130))
		}
	}

	room := MaxVerdictLines - len(head) - len(body)
	// one summary line each for flaky and known, one header for NEW
	reserve := 0
	if len(flaky) > 0 {
		reserve++
	}
	if len(known) > 0 {
		reserve++
	}
	room -= reserve
	var newLines []string
	if len(news) > 0 {
		newLines = append(newLines, fmt.Sprintf("NEW (%d):", len(news)))
		room--
		if len(news) > room {
			room-- // the "... more NEW" line
		}
		// first pass: one line each while it fits; second: add detail lines.
		perf := make([]int, len(news)) // detail lines granted
		used := 0
		for i := range news {
			if used < room {
				used++
			} else {
				perf[i] = -1
			}
		}
		for round := 1; round <= 3; round++ {
			for i, f := range news {
				if perf[i] < 0 || perf[i] >= round || round > len(f.Lines) {
					continue
				}
				if used < room {
					perf[i]++
					used++
				}
			}
		}
		hidden := 0
		for i, f := range news {
			if perf[i] < 0 {
				hidden++
				continue
			}
			newLines = append(newLines, "  "+f.nameLine())
			for j := 0; j < perf[i] && j < len(f.Lines); j++ {
				newLines = append(newLines, "      "+trunc(f.Lines[j], 130))
			}
		}
		if hidden > 0 {
			newLines = append(newLines, fmt.Sprintf("  ... %d more NEW, see the raw logs", hidden))
		}
	}
	var tail []string
	if len(flaky) > 0 {
		tail = append(tail, "flaky ("+fmt.Sprint(len(flaky))+"): "+joinNames(flaky, 100))
	}
	if len(known) > 0 {
		tail = append(tail, "known ("+fmt.Sprint(len(known))+"): "+joinNames(known, 100))
	}

	lines := append(append(append(head, body...), newLines...), tail...)
	if len(lines) > MaxVerdictLines {
		// a safety net: keep the head, cut the middle
		keep := MaxVerdictLines - 1
		lines = append(lines[:keep], fmt.Sprintf("... %d lines cut", len(lines)-keep))
	}
	return strings.Join(lines, "\n") + "\n"
}

func (v *Verdict) status() string {
	switch v.Exit() {
	case ExitClean:
		return "CLEAN"
	case ExitNew:
		return "NEW FAILURES"
	case ExitBuild:
		return "BUILD/VET FAILED"
	case ExitHost:
		return "HOST PROBLEM"
	case ExitConflict:
		return "CONFLICT"
	}
	return "?"
}

func (b BuildOutcome) line() string {
	switch {
	case b.Skipped:
		return b.Tag + ": skipped"
	case b.Problem != "":
		return b.Tag + ": not run (host problem)"
	case b.NotRun:
		return b.Tag + ": not run"
	case b.Failed != "":
		return fmt.Sprintf("%s: %s FAIL (%s)", b.Tag, b.Failed, dur(b.Seconds))
	}
	return fmt.Sprintf("%s: ok (%s)", b.Tag, dur(b.Seconds))
}

func (s SuiteOutcome) line() string {
	name := s.Suite
	if s.Tag != "" {
		name += "/" + s.Tag
	}
	host := ""
	if s.Host != "" {
		host = " on " + s.Host
	}
	switch {
	case s.Skipped != "":
		return fmt.Sprintf("%s: skipped (%s)", name, s.Skipped)
	case s.Problem != "":
		return fmt.Sprintf("%s%s: NOT RUN (host problem)", name, host)
	}
	status := "FAIL"
	if s.OK {
		status = "ok"
	}
	out := fmt.Sprintf("%s%s: %s (%s)", name, host, status, dur(s.Seconds))
	if s.Note != "" {
		out += " " + s.Note
	}
	return out
}

func (f Finding) nameLine() string {
	where := f.Suite
	if f.Tag != "" {
		where += "/" + f.Tag
	}
	pkg := shortPkg(f.Pkg)
	extra := ""
	if f.Rerun && f.Runs > 0 {
		extra = fmt.Sprintf(" [%d/%d pass alone]", f.Passes, f.Runs)
	}
	if f.Class == ClassUnchecked {
		extra = " [rerun cap reached]"
	}
	if f.Test == "" {
		return fmt.Sprintf("%s: package failure in %s%s", where, pkg, extra)
	}
	return fmt.Sprintf("%s: %s (%s)%s", where, f.Test, pkg, extra)
}

func shortPkg(p string) string {
	if i := strings.Index(p, "/internal/"); i >= 0 {
		return p[i+1:]
	}
	if i := strings.LastIndex(p, "/"); i >= 0 {
		return p[i+1:]
	}
	return p
}

func joinNames(fs []Finding, max int) string {
	var parts []string
	for _, f := range fs {
		n := f.Test
		if n == "" {
			n = "pkg " + shortPkg(f.Pkg)
		}
		if f.Class == ClassFlaky && f.Runs > 0 {
			n += fmt.Sprintf(" (%d/%d)", f.Passes, f.Runs)
		}
		parts = append(parts, n)
	}
	s := strings.Join(parts, ", ")
	if len(s) > max {
		cut := strings.LastIndex(s[:max], ", ")
		if cut < 0 {
			cut = max
		}
		s = s[:cut] + fmt.Sprintf(", +%d more", len(parts)-strings.Count(s[:cut], ", ")-1)
	}
	return s
}

func sortFindings(fs []Finding) {
	sort.SliceStable(fs, func(i, j int) bool {
		a, b := fs[i], fs[j]
		if a.Suite != b.Suite {
			return a.Suite < b.Suite
		}
		if a.Tag != b.Tag {
			return a.Tag < b.Tag
		}
		if a.Pkg != b.Pkg {
			return a.Pkg < b.Pkg
		}
		return a.Test < b.Test
	})
}
