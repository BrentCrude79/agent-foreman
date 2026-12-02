// Package land is `foreman land`: it lands a finished job's commits in a
// scratch worktree, builds, vets and tests them on the configured hosts,
// separates new failures from ones the base already had, and writes a verdict.
package land

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	"foreman/config"
	"foreman/gotest"
	"foreman/slots"
)

// Land is one configured landing tool.
type Land struct {
	Cfg   *config.Config
	Slots slots.Slots
	Git   Git
	Out   io.Writer
	Ex    *Executor
	Now   func() time.Time
}

// New builds a Land from a validated config.
func New(cfg *config.Config, sl slots.Slots, out io.Writer) *Land {
	return &Land{
		Cfg: cfg, Slots: sl, Git: Git{Repo: cfg.Repo}, Out: out,
		Ex:  &Executor{Cfg: cfg, Slots: sl},
		Now: time.Now,
	}
}

// RunOptions are the `land run` flags.
type RunOptions struct {
	Label  string
	Base   string
	Only   []string
	Keep   bool
	DryRun bool
	Refs   []string
}

var labelOK = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,19}$`)

type goJob struct {
	Suite string
	Tag   config.Tag
	Host  string
	// Pkgs are the computed package patterns of a rest suite (empty for
	// every other suite, which uses its configured packages).
	Pkgs []string
}

func (j goJob) key() string { return SuiteKey(j.Suite, j.Tag.Name) }

type plan struct {
	Label     string
	BaseSHA   string
	Picks     []Pick
	Commits   []string
	Subjects  []string
	Changed   []string
	GoJobs    []goJob
	NodeNames []string
	Skipped   []SuiteOutcome
	DoBuild   bool
	WT        string
	OutDir    string
}

func (l *Land) printf(format string, a ...any) { fmt.Fprintf(l.Out, format, a...) }

func (l *Land) wtPath(name string) string { return filepath.Join(l.Cfg.Worktrees, name) }

// safeWorktree refuses to remove anything that is not a land-* folder
// directly under the configured worktrees folder.
func (l *Land) safeWorktree(wt string) error {
	abs, err := filepath.Abs(wt)
	if err != nil {
		return err
	}
	root, err := filepath.Abs(l.Cfg.Worktrees)
	if err != nil {
		return err
	}
	if !config.SamePath(filepath.Dir(abs), root) || !strings.HasPrefix(filepath.Base(abs), "land-") {
		return fmt.Errorf("refusing to touch %s: not a land-* folder under %s", wt, root)
	}
	return nil
}

// selection returns the go jobs and node suite names a run will use.
func (l *Land) selection(only []string, changed []string) (jobs []goJob, nodes []string, skipped []SuiteOutcome, err error) {
	want := map[string]bool{}
	for _, n := range only {
		if _, ok := l.Cfg.Suites[n]; !ok {
			return nil, nil, nil, fmt.Errorf("-only names unknown suite %q (configured: %s)", n, strings.Join(l.Cfg.SuiteNames(), ","))
		}
		want[n] = true
	}
	k := 0
	for _, name := range l.Cfg.SuiteNames() {
		if len(want) > 0 && !want[name] {
			continue
		}
		s := l.Cfg.Suites[name]
		switch s.Kind {
		case "go":
			for _, t := range l.Cfg.Tags {
				if t.BuildOnly {
					continue // built and vetted only (BuildOnly)
				}
				jobs = append(jobs, goJob{Suite: name, Tag: t, Host: s.Hosts[k%len(s.Hosts)]})
				k++
			}
		case "node":
			if anyUnder(changed, s.ChangedPrefix) {
				nodes = append(nodes, name)
			} else {
				skipped = append(skipped, SuiteOutcome{Suite: name, Host: s.Host, Skipped: "no changes under " + s.ChangedPrefix})
			}
		}
	}
	return
}

func anyUnder(files []string, prefix string) bool {
	if prefix == "*" {
		return len(files) > 0
	}
	prefix = strings.TrimSuffix(prefix, "/") + "/"
	for _, f := range files {
		if strings.HasPrefix(f, prefix) {
			return true
		}
	}
	return false
}

func (l *Land) makePlan(ctx context.Context, label, base string, only []string, refs []string) (*plan, error) {
	if !labelOK.MatchString(label) {
		return nil, fmt.Errorf("-label must match %s", labelOK)
	}
	if base == "" {
		base = l.Cfg.Master
	}
	baseSHA, err := l.Git.Resolve(ctx, base)
	if err != nil {
		return nil, err
	}
	picks, err := PlanPicks(ctx, l.Git, baseSHA, refs)
	if err != nil {
		return nil, err
	}
	p := &plan{Label: label, BaseSHA: baseSHA, Picks: picks, WT: l.wtPath("land-" + label), OutDir: filepath.Join(l.Cfg.Out, "land", label)}
	seen := map[string]bool{}
	for _, pk := range picks {
		for _, c := range pk.Commits {
			p.Commits = append(p.Commits, c)
			p.Subjects = append(p.Subjects, short(c)+" "+l.Git.Subject(ctx, c))
			fs, err := l.Git.CommitFiles(ctx, c)
			if err != nil {
				return nil, err
			}
			for _, f := range fs {
				if !seen[f] {
					seen[f] = true
					p.Changed = append(p.Changed, f)
				}
			}
		}
	}
	sort.Strings(p.Changed)
	p.GoJobs, p.NodeNames, p.Skipped, err = l.selection(only, p.Changed)
	if err != nil {
		return nil, err
	}
	p.DoBuild = len(p.GoJobs) > 0
	for _, j := range p.GoJobs {
		if n := len(l.goLabel(label, j)) + 5; n > 80 {
			return nil, fmt.Errorf("label too long for the runners: %s (%d chars); use a shorter -label", l.goLabel(label, j), n)
		}
	}
	return p, nil
}

func (l *Land) goLabel(label string, j goJob) string {
	return fmt.Sprintf("ln-%s-%s-%s", label, j.Suite, j.Tag.Name)
}

// goArgs builds the go test arguments for a suite x tag.
func (l *Land) goArgs(j goJob) []string {
	s := l.Cfg.Suites[j.Suite]
	args := []string{"test", "-json"}
	if j.Tag.Tags != "" {
		args = append(args, "-tags", j.Tag.Tags)
	}
	args = append(args, s.GoFlags...)
	args = append(args, "-timeout", s.Timeout)
	if s.Rest {
		return append(args, j.Pkgs...)
	}
	return append(args, s.Packages...)
}

func (l *Land) kindFor(host string) string {
	if l.Cfg.Hosts[host].Local {
		return config.KindGoTest
	}
	return config.KindHeavy
}

func (l *Land) printPlan(p *plan, o RunOptions) {
	l.printf("land plan %q (dry run: nothing is created or run)\n", p.Label)
	l.printf("  base: %s  (%s)\n", short(p.BaseSHA), baseName(o.Base, l.Cfg.Master))
	l.printf("  worktree: %s\n  output: %s\n", p.WT, p.OutDir)
	for _, pk := range p.Picks {
		kind := "commit"
		if pk.Branch {
			kind = "branch"
		}
		l.printf("  cherry-pick %s %s: %d commit(s)\n", kind, pk.Ref, len(pk.Commits))
	}
	for _, s := range p.Subjects {
		l.printf("    %s\n", trunc(s, 120))
	}
	l.printf("  changed files: %d\n", len(p.Changed))
	if p.DoBuild {
		host := l.Cfg.BuildHost
		for _, t := range l.Cfg.Tags {
			l.printf("  build+vet tag %s on %s: go build/vet %s (exclude %q)\n", t.Name, host, strings.Join(l.Cfg.BuildTargets, " "), l.Cfg.ExcludePattern)
		}
	} else {
		l.printf("  build+vet: skipped (no go suite selected)\n")
	}
	for _, j := range p.GoJobs {
		l.printf("  suite %s on %s: go %s\n", j.key(), j.Host, strings.Join(l.goArgs(j), " "))
		if l.Cfg.Suites[j.Suite].Rest {
			l.printf("    rest packages (computed, every package no other go suite covers): %d patterns, %d chars joined\n", len(j.Pkgs), len(strings.Join(j.Pkgs, " ")))
		}
	}
	for _, n := range p.NodeNames {
		s := l.Cfg.Suites[n]
		l.printf("  suite %s on %s in %s (junction %s)\n", n, s.Host, s.Dir, s.Junction)
		for _, st := range s.Steps {
			l.printf("    step %s: %s\n", st.Name, strings.Join(st.Cmd, " "))
		}
	}
	for _, s := range p.Skipped {
		l.printf("  suite %s: skipped (%s)\n", s.Suite, s.Skipped)
	}
	l.printf("  reruns: up to %d failing tests, -count=%d each, on the same host and tag\n", l.Cfg.MaxReruns, l.Cfg.RerunCount)
}

func baseName(given, def string) string {
	if given == "" {
		return def
	}
	return given
}

// Run is `foreman land run`. It returns the exit code.
func (l *Land) Run(ctx context.Context, o RunOptions) int {
	p, err := l.makePlan(ctx, o.Label, o.Base, o.Only, o.Refs)
	if err != nil {
		l.printf("land: %v\n", err)
		return ExitUsage
	}
	if o.DryRun {
		return l.dryRun(ctx, p, o)
	}
	if err := l.safeWorktree(p.WT); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	if _, err := os.Lstat(p.WT); err == nil && !l.reclaimLeftover(ctx, p.WT) {
		l.printf("land: %s already exists (an earlier run with -keep, one still running, or one that crashed without leaving its owner file); remove it or pick another -label\n", p.WT)
		return ExitUsage
	}
	if err := os.MkdirAll(filepath.Join(p.OutDir, "raw"), 0o755); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	if err := os.MkdirAll(l.Cfg.Worktrees, 0o755); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	// The owner file lives for the whole run (cleanup included): only a crash
	// leaves it behind, and that is how the next run knows the worktree is a
	// dead run's. It is removed last, after the cleanup deferred below.
	if err := claimOwner(p.WT); err != nil {
		l.printf("land: cannot claim %s: %v\n", ownerPath(p.WT), err)
		if errors.Is(err, errOwnerHeld) {
			return ExitUsage
		}
		return ExitInternal
	}
	added := false
	defer func() {
		// Until this run has made the worktree, the owner file goes (only while
		// it is still this run's: a worktree another run made is not ours to
		// record). After, a worktree that could not be removed keeps its owner
		// file, so the next run retries the safe removal.
		if _, err := os.Lstat(p.WT); !added || err != nil || o.Keep {
			removeOwnerIfOurs(p.WT)
		}
	}()
	if err := l.Git.addWorktree(ctx, p.WT, p.BaseSHA); err != nil {
		l.printf("land: cannot create the worktree: %v\n", err)
		return ExitInternal
	}
	added = true
	var junctions []string
	defer func() {
		if o.Keep {
			l.printf("land: worktree kept at %s", p.WT)
			if len(junctions) > 0 {
				l.printf(" (junctions %s still in place: remove them with `cmd /c rmdir` before deleting the folder)", strings.Join(junctions, ", "))
			}
			l.printf("\n")
			return
		}
		l.cleanup(p.WT, junctions)
	}()

	// a. cherry-pick
	for _, pk := range p.Picks {
		conflicts, err := l.Git.cherryPick(ctx, p.WT, pk.Commits)
		if err != nil {
			l.printf("land: CONFLICT while applying %s onto %s\n", pk.Ref, short(p.BaseSHA))
			if len(conflicts) == 0 {
				l.printf("  (no conflicted files reported) %v\n", err)
			}
			for _, f := range conflicts {
				l.printf("  conflicted: %s\n", f)
			}
			return ExitConflict
		}
	}
	rev, err := l.Git.head(ctx, p.WT)
	if err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}

	if err := l.resolveRest(ctx, p.WT, p.GoJobs); err != nil {
		l.printf("land: %v\n", err)
		return ExitUsage
	}
	v := &Verdict{Label: p.Label, Base: short(p.BaseSHA), Commits: p.Subjects}
	raw := filepath.Join(p.OutDir, "raw")

	// junctions for node suites
	var jerr error
	for _, n := range p.NodeNames {
		s := l.Cfg.Suites[n]
		if s.Junction == "" {
			continue
		}
		j := l.Cfg.Junctions[s.Junction]
		link := filepath.Join(p.WT, filepath.FromSlash(j.Path))
		if _, err := os.Lstat(link); err == nil {
			continue // already linked for another suite
		}
		if err := makeJunction(ctx, link, filepath.FromSlash(j.Target)); err != nil {
			jerr = err
			break
		}
		junctions = append(junctions, link)
	}
	if jerr != nil {
		l.printf("land: %v\n", jerr)
		return ExitInternal
	}

	// b. build and vet
	if p.DoBuild {
		v.Build = l.buildVet(ctx, p, rev, raw)
		for _, b := range v.Build {
			if b.Problem == "" && b.Failed != "" {
				return l.finish(p, v)
			}
		}
		if v.Exit() == ExitHost {
			return l.finish(p, v)
		}
	}

	// c. suites
	var baseline *Baseline
	if len(p.GoJobs) > 0 {
		b, note, err := LoadBaseline(filepath.Join(l.Cfg.Out, "baselines"), p.BaseSHA)
		if err != nil {
			l.printf("land: %v\n", err)
			return ExitInternal
		}
		baseline = b
		switch {
		case b == nil:
			v.BaseNote = "no baseline: every failure is rerun"
		case note != "":
			v.BaseNote = note
			l.printf("%s\n", note)
		}
	}
	results := l.runSuites(ctx, p, rev, raw)

	// d. classify
	var suspects []Finding
	suspectJob := map[string]goJob{}
	for _, r := range results {
		v.Suites = append(v.Suites, r.Outcome)
		v.Findings = append(v.Findings, r.Findings...)
		if r.Parsed != nil && r.Outcome.Problem == "" {
			var sb *SuiteBase
			if baseline != nil {
				sb = baseline.Suites[r.Job.key()]
			}
			known, sus, pk := Triage(r.Job.Suite, r.Job.Tag.Name, r.Job.Host, r.Parsed, sb)
			v.Findings = append(v.Findings, known...)
			v.Findings = append(v.Findings, pk...)
			for _, s := range sus {
				suspects = append(suspects, s)
				suspectJob[s.Suite+"/"+s.Tag] = r.Job
			}
		}
	}
	v.Findings = append(v.Findings, l.rerunAll(ctx, p, rev, raw, suspects, suspectJob)...)
	return l.finish(p, v)
}

// finish writes verdict.md and prints it.
func (l *Land) finish(p *plan, v *Verdict) int {
	text := v.Render()
	path := filepath.Join(p.OutDir, "verdict.md")
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		l.printf("land: cannot write %s: %v\n", path, err)
	}
	l.printf("%s", text)
	l.printf("(verdict: %s, raw logs beside it)\n", path)
	return v.Exit()
}

// cleanup removes junctions first, then the worktree. If a junction cannot
// be removed the worktree is left alone: removing it could follow the link
// into the real node_modules.
func (l *Land) cleanup(wt string, junctions []string) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	if err := l.safeWorktree(wt); err != nil {
		l.printf("land: %v\n", err)
		return
	}
	for _, j := range junctions {
		if err := removeJunction(ctx, j); err != nil {
			l.printf("land: %v; worktree %s left in place\n", err, wt)
			return
		}
	}
	for _, j := range l.Cfg.Junctions { // belt and braces: any configured link left
		link := filepath.Join(wt, filepath.FromSlash(j.Path))
		if fi, err := os.Lstat(link); err == nil && fi.Mode()&os.ModeDir == 0 || err == nil && isReparse(fi) {
			if err := removeJunction(ctx, link); err != nil {
				l.printf("land: %v; worktree %s left in place\n", err, wt)
				return
			}
		}
	}
	if err := l.Git.removeWorktree(ctx, wt); err != nil {
		l.printf("land: cannot remove worktree %s: %v\n", wt, err)
	}
}

func isReparse(fi os.FileInfo) bool {
	return fi.Mode()&os.ModeIrregular != 0 || fi.Mode()&os.ModeSymlink != 0
}

// ---- build and vet ----

func (l *Land) buildVet(ctx context.Context, p *plan, rev, raw string) []BuildOutcome {
	out := make([]BuildOutcome, len(l.Cfg.Tags))
	var wg sync.WaitGroup
	for i, t := range l.Cfg.Tags {
		wg.Add(1)
		go func() {
			defer wg.Done()
			out[i] = l.buildVetTag(ctx, p, t, rev, raw)
		}()
	}
	wg.Wait()
	return out
}

func (l *Land) buildVetTag(ctx context.Context, p *plan, t config.Tag, rev, raw string) BuildOutcome {
	b := BuildOutcome{Tag: t.Name}
	start := l.Now()
	targets, note, err := l.buildTargets(ctx, p.WT, t, raw)
	if err != nil {
		b.Failed, b.Lines = "build", strings.Split(strings.TrimSpace(err.Error()), "\n")
		return b
	}
	if note != "" {
		b.Lines = nil
		l.printf("land: %s\n", note)
	}
	for _, verb := range []string{"build", "vet"} {
		args := []string{verb}
		if t.Tags != "" {
			args = append(args, "-tags", t.Tags)
		}
		args = append(args, targets...)
		res := l.Ex.RunGo(ctx, Call{
			Host: l.Cfg.BuildHost, Kind: config.KindHeavy,
			Label: fmt.Sprintf("ln-%s-%s-%s", p.Label, verb, t.Name),
			Src:   p.WT, Rev: rev, Argv: args,
			Log: filepath.Join(raw, fmt.Sprintf("%s-%s.log", verb, t.Name)),
		})
		b.Seconds = l.Now().Sub(start).Seconds()
		if res.Err != nil {
			b.Problem = fmt.Sprintf("%s: %v", l.Cfg.BuildHost, res.Err)
			return b
		}
		if res.HostProblem != "" {
			b.Problem = res.HostProblem
			return b
		}
		if res.Exit != 0 {
			b.Failed = verb
			b.Lines = compileFailureLines(res.Parsed, filepath.Join(raw, fmt.Sprintf("%s-%s.log", verb, t.Name)))
			return b
		}
		if verb == "build" {
			b.BuildOK = true
		} else {
			b.VetOK = true
		}
	}
	return b
}

// compileFailureLines returns the first compiler lines of a failed go build
// or vet: the non-JSON lines, minus the runner's own chatter.
func compileFailureLines(r *gotest.Result, logPath string) []string {
	var lines []string
	if r != nil {
		for _, l := range r.Stray {
			if t := strings.TrimSpace(l); t != "" && !strings.Contains(t, "gotest:") {
				lines = append(lines, t)
			}
		}
	}
	if len(lines) == 0 {
		lines = []string{"build/vet failed with no compiler output; see " + logPath}
	}
	// compiler diagnostics (file:line:col) before '# package' headers
	var diag []string
	for _, l := range lines {
		if strings.Contains(l, ".go:") {
			diag = append(diag, l)
		}
	}
	if len(diag) > 0 {
		lines = diag
	}
	if len(lines) > 3 {
		lines = lines[:3]
	}
	return lines
}

// buildTargets applies the exclude pattern. A fresh worktree usually has
// nothing to exclude, and then the configured patterns are used unchanged.
func (l *Land) buildTargets(ctx context.Context, wt string, t config.Tag, raw string) ([]string, string, error) {
	if l.Cfg.ExcludePattern == "" {
		return l.Cfg.BuildTargets, "", nil
	}
	re := regexp.MustCompile(l.Cfg.ExcludePattern)
	args := []string{"-C", wt, "list"}
	if t.Tags != "" {
		args = append(args, "-tags", t.Tags)
	}
	args = append(args, l.Cfg.BuildTargets...)
	cmd := exec.CommandContext(ctx, "go", args...)
	var so, se bytes.Buffer
	cmd.Stdout, cmd.Stderr = &so, &se
	if err := cmd.Run(); err != nil {
		_ = os.WriteFile(filepath.Join(raw, "golist-"+t.Name+".log"), append(so.Bytes(), se.Bytes()...), 0o644)
		return nil, "", fmt.Errorf("go list failed: %s", firstLines(strings.TrimSpace(se.String()), 3))
	}
	var keep []string
	excluded := 0
	for _, pkg := range fields(so.String()) {
		if re.MatchString(pkg) {
			excluded++
			continue
		}
		keep = append(keep, pkg)
	}
	if excluded == 0 {
		return l.Cfg.BuildTargets, "", nil
	}
	if n := len(strings.Join(keep, " ")); n > 6000 {
		return l.Cfg.BuildTargets, fmt.Sprintf("tag %s: %d packages match the exclude pattern but the package list is too long for the runner; building %s unexcluded", t.Name, excluded, strings.Join(l.Cfg.BuildTargets, " ")), nil
	}
	return keep, fmt.Sprintf("tag %s: excluded %d package(s) by pattern", t.Name, excluded), nil
}

// ---- suites ----

type suiteResult struct {
	Job      goJob
	Outcome  SuiteOutcome
	Parsed   *gotest.Result
	Findings []Finding // node findings and no-output findings; Triage adds the go ones
}

func (l *Land) runSuites(ctx context.Context, p *plan, rev, raw string) []suiteResult {
	n := len(p.GoJobs) + len(p.NodeNames)
	results := make([]suiteResult, n)
	var wg sync.WaitGroup
	for i, j := range p.GoJobs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			results[i] = l.runGoJob(ctx, p, j, rev, raw)
		}()
	}
	for i, name := range p.NodeNames {
		idx := len(p.GoJobs) + i
		wg.Add(1)
		go func() {
			defer wg.Done()
			results[idx] = l.runNodeSuite(ctx, p, name, raw)
		}()
	}
	wg.Wait()
	out := results
	for _, s := range p.Skipped {
		out = append(out, suiteResult{Outcome: s})
	}
	return out
}

func (l *Land) runGoJob(ctx context.Context, p *plan, j goJob, rev, raw string) suiteResult {
	r := suiteResult{Job: j, Outcome: SuiteOutcome{Suite: j.Suite, Tag: j.Tag.Name, Host: j.Host}}
	res := l.Ex.RunGo(ctx, Call{
		Host: j.Host, Kind: l.kindFor(j.Host), Label: l.goLabel(p.Label, j),
		Src: p.WT, Rev: rev, Argv: l.goArgs(j),
		Log: filepath.Join(raw, fmt.Sprintf("%s-%s.log", j.Suite, j.Tag.Name)),
	})
	switch {
	case res.Err != nil:
		r.Outcome.Problem = fmt.Sprintf("%s: %v", j.Host, res.Err)
		return r
	case res.HostProblem != "":
		r.Outcome.Problem = res.HostProblem
		return r
	}
	r.Parsed = res.Parsed
	if res.Parsed != nil {
		r.Outcome.Seconds = res.Parsed.Seconds()
	}
	failed := res.Parsed != nil && len(res.Parsed.FailedPackages()) > 0
	r.Outcome.OK = res.Exit == 0 && !failed
	if res.Parsed == nil || (res.Parsed.Events == 0 && res.Exit != 0) {
		var lines []string
		if res.Parsed != nil {
			lines = compileFailureLines(res.Parsed, "")
		}
		if len(lines) == 0 {
			lines = []string{fmt.Sprintf("go test exited %d with no output", res.Exit)}
		}
		r.Findings = append(r.Findings, Finding{Suite: j.Suite, Tag: j.Tag.Name, Host: j.Host, Package: true, Class: ClassNew, Pkg: "(go test)", Lines: lines})
		r.Parsed = nil
	} else if res.Exit != 0 && !failed {
		r.Findings = append(r.Findings, Finding{Suite: j.Suite, Tag: j.Tag.Name, Host: j.Host, Package: true, Class: ClassNew, Pkg: "(go test)",
			Lines: []string{fmt.Sprintf("go test exited %d but no package failed; see the raw log", res.Exit)}})
	}
	return r
}

var changedTestSplit = regexp.MustCompile(`\s+`)

func (l *Land) runNodeSuite(ctx context.Context, p *plan, name string, raw string) suiteResult {
	s := l.Cfg.Suites[name]
	r := suiteResult{Outcome: SuiteOutcome{Suite: name, Host: s.Host}}
	start := l.Now()
	ok := true
	ranAny := false
	for _, st := range s.Steps {
		argv := append([]string{}, st.Cmd...)
		report := ""
		if st.RerunTimeouts {
			report = filepath.Join(raw, fmt.Sprintf("%s-%s.json", name, st.Name))
			// An earlier run with this label may have left a report here; one
			// this step's jest did not write must never be read as its own.
			if err := os.Remove(report); err != nil && !errors.Is(err, fs.ErrNotExist) {
				ok, ranAny = false, true
				r.Findings = append(r.Findings, Finding{Suite: name, Host: s.Host, Package: true, Class: ClassNew, Pkg: name + " " + st.Name,
					Lines: []string{fmt.Sprintf("cannot remove the old jest report %s: %v", report, err)}})
				break
			}
			argv = append(argv, jestOutputArgs(report)...)
		}
		if st.AppendChangedTests {
			tests := changedTests(p.Changed, s, st)
			if len(tests) == 0 {
				continue
			}
			if bad := badTestNames(tests); len(bad) > 0 {
				ok, ranAny = false, true
				r.Findings = append(r.Findings, Finding{Suite: name, Host: s.Host, Package: true, Class: ClassNew, Pkg: name + " " + st.Name,
					Lines: []string{fmt.Sprintf("changed test file name %q has characters outside [A-Za-z0-9._/-]; refused, not passed to the test command", bad[0])}})
				break
			}
			argv = append(argv, tests...)
		}
		ranAny = true
		logPath := filepath.Join(raw, fmt.Sprintf("%s-%s.log", name, st.Name))
		res := l.Ex.RunNode(ctx, Call{Host: s.Host, Kind: config.KindNode, Src: p.WT, Dir: s.Dir, Argv: argv, Log: logPath})
		if res.Err != nil || res.Exit != 0 {
			ok = false
			if st.RerunTimeouts && res.Err == nil {
				fs, handled, why := l.rerunJestTimeouts(ctx, p, name, s, st, report, raw)
				if handled {
					r.Findings = append(r.Findings, fs...)
					if anyNew(fs) {
						break
					}
					continue // every timeout passed alone: flaky, as a Go rerun; the later steps still run
				}
				l.printf("  %s %s: no timeout rerun (%s)\n", name, st.Name, why)
			}
			lines := nodeFailureLines(logPath)
			if res.Err != nil {
				lines = []string{res.Err.Error()}
			}
			r.Findings = append(r.Findings, Finding{Suite: name, Host: s.Host, Package: true, Class: ClassNew, Pkg: name + " " + st.Name, Lines: lines})
			break // later steps would only repeat the noise
		}
	}
	r.Outcome.OK = ok
	r.Outcome.Seconds = l.Now().Sub(start).Seconds()
	if !ranAny {
		r.Outcome.Skipped = "no steps applied"
	}
	return r
}

func changedTests(changed []string, s config.Suite, st config.Step) []string {
	re := regexp.MustCompile(st.TestFilePattern)
	prefix := strings.TrimSuffix(s.Dir, "/") + "/"
	var out []string
	for _, f := range changed {
		if strings.HasPrefix(f, prefix) && re.MatchString(f) {
			out = append(out, strings.TrimPrefix(f, prefix))
		}
	}
	return out
}

// nodeFailureLines picks up to 3 lines of a failed npm/tsc/jest log that
// look like the failure, else the last non-empty lines.
func nodeFailureLines(logPath string) []string {
	data, err := os.ReadFile(logPath)
	if err != nil {
		return []string{"no log: " + err.Error()}
	}
	var all, hit []string
	for _, l := range strings.Split(string(data), "\n") {
		t := strings.TrimSpace(strings.TrimRight(l, "\r"))
		if t == "" {
			continue
		}
		all = append(all, t)
		if strings.HasPrefix(t, "not ok") || strings.Contains(t, "error TS") || strings.HasPrefix(t, "FAIL") || strings.Contains(t, "●") ||
			strings.Contains(t, "AssertionError") || strings.HasPrefix(t, "Error:") || strings.Contains(t, "# fail ") {
			hit = append(hit, t)
		}
	}
	pick := hit
	if len(pick) == 0 {
		pick = all
		if len(pick) > 3 {
			pick = pick[len(pick)-3:]
		}
	}
	if len(pick) > 3 {
		pick = pick[:3]
	}
	return pick
}

// ---- reruns ----

func (l *Land) rerunAll(ctx context.Context, p *plan, rev, raw string, suspects []Finding, jobs map[string]goJob) []Finding {
	sort.SliceStable(suspects, func(i, j int) bool {
		a, b := suspects[i], suspects[j]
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
	out := make([]Finding, len(suspects))
	var wg sync.WaitGroup
	for i, f := range suspects {
		if i >= l.Cfg.MaxReruns {
			f.Class = ClassUnchecked
			out[i] = f
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			out[i] = l.rerunOne(ctx, p, rev, raw, f, jobs[f.Suite+"/"+f.Tag], i)
		}()
	}
	wg.Wait()
	return out
}

func (l *Land) rerunOne(ctx context.Context, p *plan, rev, raw string, f Finding, j goJob, idx int) Finding {
	s := l.Cfg.Suites[j.Suite]
	args := []string{"test", "-json", "-count=" + fmt.Sprint(l.Cfg.RerunCount), "-run", "^" + f.Test + "$", "-timeout", s.Timeout}
	if j.Tag.Tags != "" {
		args = append(args, "-tags", j.Tag.Tags)
	}
	args = append(args, f.Pkg)
	res := l.Ex.RunGo(ctx, Call{
		Host: j.Host, Kind: l.kindFor(j.Host), Label: fmt.Sprintf("ln-%s-rr%d", p.Label, idx),
		Src: p.WT, Rev: rev, Argv: args,
		Log: filepath.Join(raw, fmt.Sprintf("rerun-%02d-%s-%s.log", idx, j.Suite, j.Tag.Name)),
	})
	if res.Err != nil || res.HostProblem != "" || res.Parsed == nil {
		f.Rerun = true
		f.Class = ClassNew
		why := res.HostProblem
		if res.Err != nil {
			why = res.Err.Error()
		}
		if why == "" {
			why = "rerun produced no output"
		}
		f.Lines = append([]string{"rerun could not run: " + why}, f.Lines...)
		return f
	}
	return JudgeRerun(f, res.Parsed, l.Cfg.RerunCount)
}

// ---- baseline ----

// Baseline is `foreman land baseline`.
func (l *Land) Baseline(ctx context.Context, rev string) int {
	if rev == "" {
		rev = l.Cfg.Master
	}
	sha, err := l.Git.Resolve(ctx, rev)
	if err != nil {
		l.printf("land: %v\n", err)
		return ExitUsage
	}
	name := "land-base-" + ShortRev(sha)
	wt := l.wtPath(name)
	if err := l.safeWorktree(wt); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	if _, err := os.Lstat(wt); err == nil {
		l.printf("land: %s already exists; remove it first\n", wt)
		return ExitUsage
	}
	p := &plan{Label: "base-" + ShortRev(sha), BaseSHA: sha, WT: wt, OutDir: filepath.Join(l.Cfg.Out, "baseline-runs", ShortRev(sha))}
	p.GoJobs, _, _, err = l.selection(nil, nil)
	if err != nil {
		l.printf("land: %v\n", err)
		return ExitUsage
	}
	if len(p.GoJobs) == 0 {
		l.printf("land: no go suites configured\n")
		return ExitUsage
	}
	if err := os.MkdirAll(filepath.Join(p.OutDir, "raw"), 0o755); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	if err := os.MkdirAll(l.Cfg.Worktrees, 0o755); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	if err := l.Git.addWorktree(ctx, wt, sha); err != nil {
		l.printf("land: cannot create the worktree: %v\n", err)
		return ExitInternal
	}
	defer l.cleanup(wt, nil)
	if err := l.resolveRest(ctx, wt, p.GoJobs); err != nil {
		l.printf("land: %v\n", err)
		return ExitUsage
	}
	results := l.runSuites(ctx, p, sha, filepath.Join(p.OutDir, "raw"))
	b := &Baseline{Rev: sha, Created: l.Now().UTC().Format(time.RFC3339), Suites: map[string]*SuiteBase{}}
	problems := 0
	for _, r := range results {
		o := r.Outcome
		if o.Problem != "" || r.Parsed == nil {
			problems++
			l.printf("baseline: %s on %s did not run: %s\n", SuiteKey(r.Job.Suite, r.Job.Tag.Name), r.Job.Host, o.Problem)
			continue
		}
		b.Suites[r.Job.key()] = NewSuiteBase(r.Job.Host, r.Parsed)
		status := "ok"
		if !o.OK {
			status = "FAIL (recorded as known failures)"
		}
		l.printf("baseline: %s on %s: %s (%s)\n", r.Job.key(), r.Job.Host, status, dur(o.Seconds))
	}
	if problems > 0 {
		l.printf("land: baseline not saved: %d suite(s) did not run (a partial baseline would pass for the whole rev)\n", problems)
		return ExitHost
	}
	path, err := SaveBaseline(filepath.Join(l.Cfg.Out, "baselines"), b)
	if err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	l.printf("baseline saved: %s\n", path)
	return ExitClean
}
