package review

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"foreman/internal/lockfile"
	"foreman/internal/pidlive"
	"foreman/slots"
)

// Job states while a job has no result, then its outcome.
const (
	StPlanned = "planned"
	StQueued  = "queued"
	StRunning = "running"

	OutDone     = "done"
	OutFailed   = "failed"
	OutQuota    = "quota hold"
	OutTimedOut = "timed out"
)

// Terminal reports whether a state is an outcome (the job will not change).
func Terminal(state string) bool {
	switch state {
	case StPlanned, StQueued, StRunning:
		return false
	}
	return true
}

// Job is one launched reviewer: a row of jobs.json, and the result file the
// job process writes when it ends.
type Job struct {
	Reviewer string `json:"reviewer"`
	State    string `json:"state"`
	Pid      int    `json:"pid,omitempty"`
	// PidStart is the process start time (pidlive.Stamp): a reused pid is not this job.
	PidStart int64    `json:"pidStart,omitempty"`
	Start    string   `json:"start,omitempty"`
	End      string   `json:"end,omitempty"`
	Reports  []string `json:"reports,omitempty"`
	Log      string   `json:"log,omitempty"`
	Message  string   `json:"message,omitempty"`
	Exit     int      `json:"exit"`
}

// Manifest is jobs.json.
type Manifest struct {
	Name string `json:"name"`
	Jobs []Job  `json:"jobs"`
}

// Hooks the tests replace.
var (
	// SelfCmd builds the command that runs a job in the background: this
	// program's `review _exec ...`.
	SelfCmd = func(args ...string) *exec.Cmd {
		exe, _ := os.Executable()
		return exec.Command(exe, args...)
	}
	// pollEvery overrides Settings.PollSeconds when non-zero.
	pollEvery time.Duration
	// jobTimeout overrides Settings.JobTimeoutMinutes when non-zero.
	jobTimeout time.Duration
)

// ---- manifest and state files ----

func manifestPath(s Settings, name string) string { return filepath.Join(Dir(s, name), "jobs.json") }
func resultPath(s Settings, name, reviewer string) string {
	return filepath.Join(Dir(s, name), "state", reviewer+".json")
}
func reportPath(s Settings, name, reviewer string) string {
	return filepath.Join(Dir(s, name), "reports", reviewer+".md")
}

// LoadManifest reads jobs.json (nil, nil when the set has not been launched).
func LoadManifest(s Settings, name string) (*Manifest, error) {
	b, err := os.ReadFile(manifestPath(s, name))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var m Manifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, err
	}
	return &m, nil
}

// withSetLock runs fn holding the per-set lock file, so every read-modify-write
// of jobs.json (this process, the background _exec processes, status calls) is
// serialised. Only quick local file work happens inside fn.
// setLockWait is how long withSetLock waits for a held set lock; a test of
// many contending writers raises it.
var setLockWait = 30 * time.Second

func withSetLock(s Settings, name string, fn func() error) error {
	lp := filepath.Join(Dir(s, name), "jobs.lock")
	deadline := time.Now().Add(setLockWait)
	for {
		h, err := lockfile.TryAcquire(lp, "review "+name, nil)
		if err != nil {
			return err
		}
		if h != nil {
			defer h.Release()
			return fn()
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the lock of review set %s (%s) stayed held for %s", name, lp, setLockWait)
		}
		time.Sleep(25 * time.Millisecond)
	}
}

// updateManifest loads jobs.json under the set lock, lets fn change it and saves
// it when fn says so. An unreadable manifest is an error, never an empty one.
func updateManifest(s Settings, name string, fn func(m *Manifest) (changed bool, err error)) (*Manifest, error) {
	var out *Manifest
	err := withSetLock(s, name, func() error {
		m, err := LoadManifest(s, name)
		if err != nil || m == nil {
			return err
		}
		changed, ferr := fn(m)
		if changed {
			if err := saveManifest(s, m); err != nil {
				return err
			}
		}
		out = m
		return ferr
	})
	return out, err
}

// hasProcess reports a job that has a process but no outcome yet: running, or
// a job whose process waits for its slot.
func hasProcess(j Job) bool {
	return j.State == StRunning || (j.State == StQueued && j.Pid > 0)
}

// Refresh folds result files and process liveness into jobs.json.
func Refresh(s Settings, name string) (*Manifest, error) {
	if _, err := os.Stat(manifestPath(s, name)); errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	return updateManifest(s, name, func(m *Manifest) (bool, error) {
		changed := false
		for i := range m.Jobs {
			j := &m.Jobs[i]
			if !hasProcess(*j) {
				continue
			}
			if b, err := os.ReadFile(resultPath(s, name, j.Reviewer)); err == nil {
				var res Job
				if json.Unmarshal(b, &res) == nil && res.State != "" {
					res.Pid, res.PidStart = j.Pid, j.PidStart
					if res.Start == "" {
						res.Start = j.Start
					}
					*j = res
					changed = true
					continue
				}
			}
			if !pidlive.Same(j.Pid, j.PidStart) {
				j.State, j.Message, j.End = OutFailed, "the job process ended without writing a result", time.Now().Format(time.RFC3339)
				changed = true
			}
		}
		return changed, nil
	})
}

func saveManifest(s Settings, m *Manifest) error {
	return writeJSON(manifestPath(s, m.Name), m)
}

// setNames lists the review sets that have a jobs.json.
func setNames(s Settings) ([]string, error) {
	ents, err := os.ReadDir(s.OutRoot)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []string
	for _, e := range ents {
		if e.IsDir() {
			if _, err := os.Stat(manifestPath(s, e.Name())); err == nil {
				out = append(out, e.Name())
			}
		}
	}
	sort.Strings(out)
	return out, nil
}

// ---- starting ----

var startMu sync.Mutex

// startJob launches a job's detached process and records its pid and start
// time. It returns false when the job is not in a startable state. The job
// stays queued until its process holds the reviewer's slot and marks itself
// running.
func startJob(s Settings, settingsPath, name, reviewer string) (bool, error) {
	startMu.Lock()
	defer startMu.Unlock()
	started := false
	_, err := updateManifest(s, name, func(m *Manifest) (bool, error) {
		var j *Job
		for i := range m.Jobs {
			if m.Jobs[i].Reviewer == reviewer {
				j = &m.Jobs[i]
			}
		}
		if j == nil || j.Pid > 0 || (j.State != StQueued && j.State != StPlanned) {
			return false, nil
		}
		_ = os.Remove(resultPath(s, name, reviewer))
		cmd := SelfCmd("review", "_exec", "-settings", settingsPath, "-name", name, "-job", reviewer, "-slots", s.SlotsDir)
		cmd.SysProcAttr = detachAttr()
		if err := cmd.Start(); err != nil {
			j.State, j.Message = OutFailed, "could not start: "+err.Error()
			return true, nil
		}
		j.Pid, j.Start = cmd.Process.Pid, time.Now().Format(time.RFC3339)
		j.PidStart, _ = pidlive.Stamp(j.Pid)
		j.State = StQueued
		go func() { _ = cmd.Wait() }()
		started = true
		return true, nil
	})
	return started, err
}

// markRunning is the job process saying it holds its slot and has begun.
func markRunning(s Settings, name, reviewer string) error {
	_, err := updateManifest(s, name, func(m *Manifest) (bool, error) {
		for i := range m.Jobs {
			j := &m.Jobs[i]
			if j.Reviewer == reviewer && j.State == StQueued {
				j.State, j.Start = StRunning, time.Now().Format(time.RFC3339)
				return true, nil
			}
		}
		return false, nil
	})
	return err
}

// Run launches the planned reviewers. Every job's process starts at once; each
// then waits for a slot of its reviewer's pool (lock files in the foreman
// config's slot folder, shared with every other foreman process) and runs
// while it holds it. With wait it blocks until every job ends and then
// collects.
func Run(s Settings, settingsPath, name string, wait bool, out io.Writer) error {
	if !ValidName(name) {
		return fmt.Errorf("invalid review name %q", name)
	}
	p, err := LoadPlan(s, name)
	if err != nil {
		return err
	}
	if len(p.Reviewers) == 0 {
		fmt.Fprintln(out, "nothing to launch: the plan has no reviewers")
		return nil
	}
	if s.SlotsDir == "" {
		return errors.New("no slot folder: reviewer jobs need the foreman config's slot folder (use -config)")
	}
	for _, r := range p.Reviewers {
		if _, ok := s.Reviewer(r.Name); !ok {
			return fmt.Errorf("the plan names the reviewer %q, which review.json does not define", r.Name)
		}
	}
	err = withSetLock(s, name, func() error {
		old, err := LoadManifest(s, name)
		if err != nil {
			return err
		}
		if old != nil {
			return fmt.Errorf("%s is already launched (jobs.json exists); use `foreman review status` or `collect`, or plan under a new name", name)
		}
		m := &Manifest{Name: name}
		for _, r := range p.Reviewers {
			m.Jobs = append(m.Jobs, Job{Reviewer: r.Name, State: StQueued,
				Log: filepath.Join(Dir(s, name), "logs", r.Name+".log")})
		}
		return saveManifest(s, m)
	})
	if err != nil {
		return err
	}
	for _, r := range p.Reviewers {
		if _, err := startJob(s, settingsPath, name, r.Name); err != nil {
			return err
		}
	}
	m, err := Refresh(s, name)
	if err != nil {
		return err
	}
	for _, j := range m.Jobs {
		fmt.Fprintf(out, "%-16s %s (pid %d)\n", j.Reviewer, j.State, j.Pid)
	}
	if !wait {
		fmt.Fprintf(out, "launched; `foreman review status` shows progress, `foreman review collect -name %s` merges the reports\n", name)
		return nil
	}
	every := time.Duration(s.PollSeconds) * time.Second
	if pollEvery > 0 {
		every = pollEvery
	}
	for {
		m, err = Refresh(s, name)
		if err != nil {
			return err
		}
		if allTerminal(m) {
			break
		}
		time.Sleep(every)
	}
	_, err = Collect(s, name, out)
	return err
}

func allTerminal(m *Manifest) bool {
	for _, j := range m.Jobs {
		if !Terminal(j.State) {
			return false
		}
	}
	return true
}

// ---- the job process ----

// ExecMain is `foreman review _exec`: it runs one reviewer's launcher, logs
// its output, classifies the outcome and writes the result file.
func ExecMain(args []string, stderr io.Writer) int {
	var settingsPath, name, reviewer, slotsDir string
	for i := 0; i+1 < len(args); i += 2 {
		switch args[i] {
		case "-settings":
			settingsPath = args[i+1]
		case "-name":
			name = args[i+1]
		case "-slots":
			slotsDir = args[i+1]
		case "-job":
			reviewer = args[i+1]
		}
	}
	if !ValidName(name) || (!reviewerNameRE.MatchString(reviewer) || windowsDevice(reviewer)) {
		fmt.Fprintf(stderr, "invalid review name %q or job %q\n", name, reviewer)
		return 1
	}
	s, err := LoadSettings(settingsPath)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	s.SlotsDir = slotsDir
	p, err := LoadPlan(s, name)
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	res, err := execJob(s, p, reviewer, func() {
		if err := markRunning(s, name, reviewer); err != nil {
			fmt.Fprintln(stderr, "could not mark the job running:", err)
		}
	})
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	if err := writeJSON(resultPath(s, name, reviewer), res); err != nil {
		fmt.Fprintln(stderr, err)
		return 1
	}
	return 0
}

// ExecJob runs one reviewer's launcher and returns its result.
func ExecJob(s Settings, p *PlanFile, reviewer string) (*Job, error) {
	return execJob(s, p, reviewer, nil)
}

// slotPoll is how often a waiting job polls its slot; tests shorten it.
var slotPoll = 2 * time.Second

// expandArgv fills the placeholders of a reviewer's argv template. The
// replacement is a single pass: a value that contains braces is not expanded
// again.
func expandArgv(r Reviewer, vals map[string]string) []string {
	var kv []string
	for k, v := range vals {
		kv = append(kv, "{"+k+"}", v)
	}
	rep := strings.NewReplacer(kv...)
	out := make([]string, len(r.Argv))
	for i, a := range r.Argv {
		out[i] = rep.Replace(a)
	}
	return out
}

// execJob is ExecJob; onRunning (may be nil) is called once the job holds its
// slot and is about to start its launcher.
func execJob(s Settings, p *PlanFile, reviewer string, onRunning func()) (*Job, error) {
	var pr *PlanReviewer
	for i := range p.Reviewers {
		if p.Reviewers[i].Name == reviewer {
			pr = &p.Reviewers[i]
		}
	}
	if pr == nil {
		return nil, fmt.Errorf("the plan has no %s reviewer", reviewer)
	}
	r, ok := s.Reviewer(reviewer)
	if !ok {
		return nil, fmt.Errorf("review.json defines no reviewer %q", reviewer)
	}
	dir := Dir(s, p.Name)
	for _, d := range []string{"logs", "state", "reports"} {
		if err := os.MkdirAll(filepath.Join(dir, d), 0o755); err != nil {
			return nil, err
		}
	}
	logPath := filepath.Join(dir, "logs", reviewer+".log")
	lf, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return nil, err
	}
	defer lf.Close()
	res := &Job{Reviewer: reviewer, Log: logPath, Start: time.Now().Format(time.RFC3339)}
	// held ends the job as on hold when the reviewer's hold file exists. It
	// runs before the slot wait and again once the slot is held, since a hold
	// can start while the job waits.
	held := func() bool {
		if r.HoldFile == "" {
			return false
		}
		if _, err := os.Stat(r.HoldFile); err != nil {
			return false
		}
		fmt.Fprintln(lf, "the hold file exists: not launching")
		res.End = time.Now().Format(time.RFC3339)
		res.State, res.Message, res.Exit = OutQuota, "hold file present: "+r.HoldFile, -1
		return true
	}
	if held() {
		return res, nil
	}
	// At most Slots jobs of this reviewer at once across every foreman process:
	// a slot of the reviewer's pool, held for this job's whole life (released
	// when this process ends or dies).
	if s.SlotsDir == "" {
		return nil, errors.New("no slot folder for the reviewer job")
	}
	fmt.Fprintf(lf, "waiting for a %s slot\n", reviewer)
	pool := slots.NewFile(s.SlotsDir, r.slotLimits(), "review "+p.Name, lf)
	pool.Poll = slotPoll
	release, err := pool.Acquire(context.Background(), reviewer, slotKind)
	if err != nil {
		return nil, err
	}
	defer release()
	fmt.Fprintf(lf, "holding a %s slot\n", reviewer)
	if held() {
		return res, nil
	}
	repo := p.Repo
	if r.Worktree {
		repo, err = reviewRepo(s, p, reviewer, lf)
		if err != nil {
			return nil, err
		}
	}
	if onRunning != nil {
		onRunning()
	}
	rp := reportPath(s, p.Name, reviewer)
	vals := map[string]string{
		"brief": pr.Brief, "repo": repo, "head": p.Head, "base": p.Base, "range": p.Base + ".." + p.Head,
		"diff": p.DiffPath, "report": rp, "name": p.Name + "-" + reviewer, "effort": r.Effort, "budget": r.Budget,
	}
	if r.Uses("diff") && p.DiffPath == "" {
		return nil, errors.New("the launch uses {diff} but the plan wrote no diff file")
	}
	timeout := time.Duration(s.JobTimeoutMinutes) * time.Minute
	if jobTimeout > 0 {
		timeout = jobTimeout
	}
	argv := expandArgv(r, vals)
	var buf cappedBuf
	fmt.Fprintf(lf, "=== launch: %s\n", filepath.Base(argv[0]))
	code, timedOut := runStep(argv, time.Now().Add(timeout), io.MultiWriter(lf, &buf))
	out := buf.String()
	res.End = time.Now().Format(time.RFC3339)
	res.Exit = code
	res.State, res.Message = Classify(r, code, out, timedOut)
	if res.State == OutDone {
		reps, msg := findReports(r, rp, out)
		res.Reports = reps
		if len(reps) == 0 {
			res.State, res.Message = OutFailed, msg
		}
	}
	return res, nil
}

// runStep runs one command until deadline; it returns the exit code (-1 when
// it could not run) and whether the deadline killed it.
func runStep(argv []string, deadline time.Time, w io.Writer) (int, bool) {
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Stdout, cmd.Stderr = w, w
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(w, "could not start %s: %v\n", argv[0], err)
		return -1, false
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	select {
	case err := <-done:
		return exitCode(err), false
	case <-timer.C:
		_ = cmd.Process.Kill()
		<-done
		return -1, true
	}
}

func exitCode(err error) int {
	if err == nil {
		return 0
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode()
	}
	return -1
}

// cappedBuf keeps the last 256 KB of a launcher's output for classification.
type cappedBuf struct{ b []byte }

func (c *cappedBuf) Write(p []byte) (int, error) {
	c.b = append(c.b, p...)
	if len(c.b) > 256<<10 {
		c.b = c.b[len(c.b)-256<<10:]
	}
	return len(p), nil
}
func (c *cappedBuf) String() string { return string(c.b) }

// Classify turns a launcher's exit code and output into an outcome and a
// message, by the reviewer's own settings: a timeout is OutTimedOut; exit 0
// or an okExit code is done; a holdExit code, or output holding a holdText,
// is a hold (OutQuota); anything else is a failure.
func Classify(r Reviewer, code int, out string, timedOut bool) (string, string) {
	if timedOut {
		return OutTimedOut, "killed at the job time limit"
	}
	if code == 0 || hasInt(r.OkExit, code) {
		return OutDone, ""
	}
	if hasInt(r.HoldExit, code) {
		return OutQuota, fmt.Sprintf("exit %d: %s", code, tailLines(out, 2))
	}
	for _, t := range r.HoldText {
		if t != "" && strings.Contains(out, t) {
			return OutQuota, firstLineWith(out, t)
		}
	}
	return OutFailed, fmt.Sprintf("exit %d: %s", code, tailLines(out, 3))
}

func hasInt(list []int, v int) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func firstLineWith(out, sub string) string {
	for _, l := range strings.Split(out, "\n") {
		if strings.Contains(l, sub) {
			return clip(strings.TrimSpace(l), 300)
		}
	}
	return tailLines(out, 2)
}

func tailLines(out string, n int) string {
	var ls []string
	for _, l := range strings.Split(out, "\n") {
		if l = strings.TrimSpace(l); l != "" {
			ls = append(ls, l)
		}
	}
	if len(ls) > n {
		ls = ls[len(ls)-n:]
	}
	return clip(strings.Join(ls, " / "), 400)
}

// findReports locates the report of a finished job. A file reviewer wrote it
// to rp itself; a stdout reviewer's report is its output (the text after the
// last marker line, when the reviewer sets a marker), which is written to rp.
func findReports(r Reviewer, rp, out string) ([]string, string) {
	if r.Report == ReportStdout {
		text, ok := textAfterMarker(out, r.ReportMarker)
		if !ok {
			return nil, fmt.Sprintf("the %s launcher printed no %s line before its report", r.Name, r.ReportMarker)
		}
		if text == "" {
			return nil, fmt.Sprintf("the %s report is empty", r.Name)
		}
		if err := os.WriteFile(rp, []byte(text+"\n"), 0o644); err != nil {
			return nil, err.Error()
		}
		return []string{rp}, ""
	}
	fi, err := os.Stat(rp)
	if err != nil || !fi.Mode().IsRegular() {
		return nil, fmt.Sprintf("the %s launcher wrote no report at %s", r.Name, rp)
	}
	if fi.Size() == 0 {
		return nil, fmt.Sprintf("the %s report is empty: %s", r.Name, rp)
	}
	return []string{rp}, ""
}

// textAfterMarker is the launcher output after its LAST line that is only the
// marker (all of it when the marker is empty). When that text is a JSON object
// with a string "result", the result is the report; otherwise the raw text is.
func textAfterMarker(out, marker string) (string, bool) {
	lines := strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n")
	start := 0
	if marker != "" {
		found := false
		for i := len(lines) - 1; i >= 0; i-- {
			if strings.TrimSpace(lines[i]) == marker {
				start, found = i+1, true
				break
			}
		}
		if !found {
			return "", false
		}
	}
	text := strings.TrimSpace(strings.Join(lines[start:], "\n"))
	var o map[string]json.RawMessage
	if strings.HasPrefix(text, "{") && json.Unmarshal([]byte(text), &o) == nil {
		var res string
		if raw, ok := o["result"]; ok && json.Unmarshal(raw, &res) == nil {
			return strings.TrimSpace(res), true
		}
	}
	return text, true
}
