// Package review is foreman's review dispatcher: reviewers and routing rules
// are configuration (review.json), one brief is written per review half,
// reviewers are launched in the background under slot limits, and one merged
// triage sheet is written per review set.
package review

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"regexp"
	"sort"
	"strings"
)

// DefaultSettingsPath is the settings file, looked for in the working folder.
const DefaultSettingsPath = "review.json"

// Report modes of a reviewer.
const (
	// ReportFile: the launcher writes the report to the path given as {report}.
	ReportFile = "file"
	// ReportStdout: the report is the launcher's output (the text after the
	// last line equal to reportMarker, when a marker is set).
	ReportStdout = "stdout"
)

// Reviewer is one named reviewer of review.json: how to launch it and how
// many of its jobs may run at once.
//
// Argv is the launch command as an argv template. Placeholders (each a whole
// or partial argument): {brief} the brief file, {repo} the repository (the
// review worktree for a worktree reviewer), {head} and {base} the range's
// commits, {range} BASE..HEAD, {diff} a file with the whole change (written
// when any chosen reviewer uses it), {report} the file the launcher writes its
// report to, {name} the review set's name, a dash and this reviewer's name,
// {effort} and {budget} the strings below, passed through.
type Reviewer struct {
	Name   string   `json:"name"`
	Argv   []string `json:"argv"`
	Effort string   `json:"effort,omitempty"`
	Budget string   `json:"budget,omitempty"`
	// Slots is how many jobs of this reviewer may run at once (1 = one at a time).
	Slots int `json:"slots"`
	// Worktree: the reviewer needs its own checkout of the range's head; foreman
	// makes a detached worktree when the repository's HEAD is another commit.
	Worktree bool `json:"worktree,omitempty"`
	// HoldFile: while this path exists the reviewer is busy (a quota hold).
	HoldFile string `json:"holdFile,omitempty"`
	// Report is ReportFile (the default) or ReportStdout.
	Report string `json:"report,omitempty"`
	// ReportMarker, with ReportStdout: the report is the text after the last
	// output line that is only this marker.
	ReportMarker string `json:"reportMarker,omitempty"`
	// HoldExit and HoldText: a failed launch with one of these exit codes, or
	// with output containing one of these texts, ends as a hold, not a failure.
	HoldExit []int    `json:"holdExit,omitempty"`
	HoldText []string `json:"holdText,omitempty"`
	// OkExit lists exit codes besides 0 that count as a finished review.
	OkExit []int `json:"okExit,omitempty"`
	// StripPathLines drops the template lines that name a local path from this
	// reviewer's brief (for a reviewer that never sees the files).
	StripPathLines bool `json:"stripPathLines,omitempty"`
	// BriefNote is added to this reviewer's brief (how it sees the code).
	BriefNote string `json:"briefNote,omitempty"`
}

// Settings are the paths, limits, reviewers and routes of the review tool.
// They live in their own file because config.json rejects unknown fields.
type Settings struct {
	OutRoot           string `json:"outRoot"`
	DefaultRepo       string `json:"defaultRepo"`
	Template          string `json:"template"`
	JobTimeoutMinutes int    `json:"jobTimeoutMinutes"`
	PollSeconds       int    `json:"pollSeconds"`

	// Reviewers are the named reviewers.
	Reviewers []Reviewer `json:"reviewers"`
	// Routes: grade name -> review halves. Each half is an ordered list of
	// reviewer names; the first one that is not busy takes the half.
	Routes map[string][][]string `json:"routes"`

	// SlotsDir is the foreman config's slot folder; the command fills it from
	// -config (it is not in review.json).
	SlotsDir string `json:"-"`
}

// LoadSettings reads and validates a settings file; unknown fields are errors.
func LoadSettings(path string) (Settings, error) {
	var s Settings
	b, err := os.ReadFile(path)
	if err != nil {
		return s, fmt.Errorf("review settings: %w", err)
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&s); err != nil {
		return s, fmt.Errorf("review settings %s: %w", path, err)
	}
	if err := s.validate(); err != nil {
		return s, fmt.Errorf("review settings %s: %w", path, err)
	}
	return s, nil
}

// placeholders are the names an argv template may use.
var placeholders = map[string]bool{
	"brief": true, "repo": true, "head": true, "base": true, "range": true,
	"diff": true, "report": true, "name": true, "effort": true, "budget": true,
}

var placeholderRE = regexp.MustCompile(`\{([^{}]*)\}`)

var reviewerNameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,30}$`)

// argvPlaceholders returns the placeholder names an argv template uses.
func argvPlaceholders(argv []string) map[string]bool {
	out := map[string]bool{}
	for _, a := range argv {
		for _, m := range placeholderRE.FindAllStringSubmatch(a, -1) {
			out[m[1]] = true
		}
	}
	return out
}

// Uses reports whether the reviewer's argv uses the placeholder.
func (r Reviewer) Uses(placeholder string) bool { return argvPlaceholders(r.Argv)[placeholder] }

func (r Reviewer) validate() error {
	if !reviewerNameRE.MatchString(r.Name) || windowsDevice(r.Name) {
		return fmt.Errorf("reviewer name %q must match %s", r.Name, reviewerNameRE)
	}
	if len(r.Argv) == 0 || r.Argv[0] == "" {
		return fmt.Errorf("reviewer %s: argv is empty", r.Name)
	}
	if r.Slots < 1 {
		return fmt.Errorf("reviewer %s: slots must be at least 1 (got %d)", r.Name, r.Slots)
	}
	used := argvPlaceholders(r.Argv)
	for _, p := range sortedKeys(used) {
		if !placeholders[p] {
			return fmt.Errorf("reviewer %s: argv uses the unknown placeholder {%s}", r.Name, p)
		}
	}
	if used["effort"] && r.Effort == "" {
		return fmt.Errorf("reviewer %s: argv uses {effort} but the reviewer has no effort", r.Name)
	}
	if used["budget"] && r.Budget == "" {
		return fmt.Errorf("reviewer %s: argv uses {budget} but the reviewer has no budget", r.Name)
	}
	switch r.Report {
	case "", ReportFile:
		if !used["report"] {
			return fmt.Errorf("reviewer %s: a reviewer that reports to a file needs {report} in its argv (or set report to %q)", r.Name, ReportStdout)
		}
	case ReportStdout:
	default:
		return fmt.Errorf("reviewer %s: report must be %q or %q (got %q)", r.Name, ReportFile, ReportStdout, r.Report)
	}
	if r.ReportMarker != "" && r.Report != ReportStdout {
		return fmt.Errorf("reviewer %s: reportMarker only goes with report %q", r.Name, ReportStdout)
	}
	return nil
}

func sortedKeys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func (s *Settings) validate() error {
	for name, v := range map[string]string{"outRoot": s.OutRoot, "defaultRepo": s.DefaultRepo, "template": s.Template} {
		if v == "" {
			return errors.New(name + " is required")
		}
	}
	if len(s.Reviewers) == 0 {
		return errors.New("reviewers is required (at least one)")
	}
	seen := map[string]bool{}
	for _, r := range s.Reviewers {
		if err := r.validate(); err != nil {
			return err
		}
		if seen[r.Name] {
			return fmt.Errorf("reviewer %s is defined twice", r.Name)
		}
		seen[r.Name] = true
	}
	if len(s.Routes) == 0 {
		return errors.New("routes is required (at least one grade)")
	}
	for _, grade := range sortedKeys(s.Routes) {
		if strings.TrimSpace(grade) == "" {
			return errors.New("routes: a grade name is empty")
		}
		for i, half := range s.Routes[grade] {
			if len(half) == 0 {
				return fmt.Errorf("routes %s: half %d lists no reviewer", grade, i+1)
			}
			for _, name := range half {
				if !seen[name] {
					return fmt.Errorf("routes %s: half %d names the unknown reviewer %q", grade, i+1, name)
				}
			}
		}
	}
	if s.JobTimeoutMinutes <= 0 {
		s.JobTimeoutMinutes = 150
	}
	if s.PollSeconds <= 0 {
		s.PollSeconds = 20
	}
	return nil
}

// Reviewer returns the named reviewer.
func (s Settings) Reviewer(name string) (Reviewer, bool) {
	for _, r := range s.Reviewers {
		if r.Name == name {
			return r, true
		}
	}
	return Reviewer{}, false
}

// Grades lists the grade names of the routing table, sorted.
func (s Settings) Grades() []string { return sortedKeys(s.Routes) }

var nameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{1,30}$`)

// ValidName reports whether n can name a review set: it becomes part of the
// launchers' own names ({name}), which they restrict.
func ValidName(n string) bool { return nameRE.MatchString(n) && !windowsDevice(n) }

// windowsDevice reports whether n is a Windows reserved device name (con, prn,
// aux, nul, com1-9, lpt1-9): as a file or folder name it opens the device.
func windowsDevice(n string) bool {
	switch n {
	case "con", "prn", "aux", "nul":
		return true
	}
	return len(n) == 4 && (n[:3] == "com" || n[:3] == "lpt") && n[3] >= '1' && n[3] <= '9'
}
