package review

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"foreman/slots"
)

func itoa(n int) string { return strconv.Itoa(n) }

// PlanReviewer is one planned review half: the reviewer that takes it, why,
// whether it has to wait for a slot, and the brief written for it.
type PlanReviewer struct {
	Name    string `json:"name"`
	Half    int    `json:"half"`
	Reason  string `json:"reason"`
	Waiting bool   `json:"waiting,omitempty"`
	Brief   string `json:"brief"`
}

// PlanFile is plan.json: everything run needs to launch the set.
type PlanFile struct {
	Name      string         `json:"name"`
	Range     string         `json:"range"`
	Base      string         `json:"base"`
	Head      string         `json:"head"`
	Repo      string         `json:"repo"`
	Grade     string         `json:"grade"`
	Writer    string         `json:"writer"`
	Reviewers []PlanReviewer `json:"reviewers"`
	Notes     []string       `json:"notes,omitempty"`
	Files     []string       `json:"files"`
	DiffPath  string         `json:"diffPath"`
	Created   string         `json:"created"`
}

// PlanOptions are the inputs of `foreman review plan`.
type PlanOptions struct {
	Name, Range, Writer, FocusFile, Repo string
	// Grade is a name of the routes table.
	Grade string
	// Busy names reviewers to treat as busy whatever their state, for this plan.
	Busy []string
}

// Dir is the output folder of a review set.
func Dir(s Settings, name string) string { return filepath.Join(s.OutRoot, name) }

func gitOut(repo string, args ...string) (string, error) {
	cmd := exec.Command("git", append([]string{"-C", repo, "-c", "core.quotepath=off"}, args...)...)
	var out, errb strings.Builder
	cmd.Stdout, cmd.Stderr = &out, &errb
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("git %s: %v: %s", args[0], err, strings.TrimSpace(errb.String()))
	}
	return out.String(), nil
}

// Plan routes a review, writes one brief per planned half, the diff file when
// a chosen reviewer's launch uses {diff}, and plan.json. It launches nothing.
func Plan(s Settings, o PlanOptions, now time.Time) (*PlanFile, error) {
	if !ValidName(o.Name) {
		return nil, fmt.Errorf("name %q must match %s", o.Name, nameRE)
	}
	base, head, ok := strings.Cut(o.Range, "..")
	if !ok || base == "" || head == "" || strings.HasPrefix(head, ".") {
		return nil, fmt.Errorf("range %q must be BASE..HEAD", o.Range)
	}
	repo := o.Repo
	if repo == "" {
		repo = s.DefaultRepo
	}
	writer := o.Writer
	if writer == "" {
		writer = "unspecified"
	}
	forced := map[string]bool{}
	for _, n := range o.Busy {
		if _, ok := s.Reviewer(n); !ok {
			return nil, fmt.Errorf("-busy names the unknown reviewer %q", n)
		}
		forced[n] = true
	}
	dec, err := Route(s, o.Grade, busyFunc(s, forced))
	if err != nil {
		return nil, err
	}
	baseSHA, err := gitOut(repo, "rev-parse", "--verify", base+"^{commit}")
	if err != nil {
		return nil, err
	}
	headSHA, err := gitOut(repo, "rev-parse", "--verify", head+"^{commit}")
	if err != nil {
		return nil, err
	}
	names, err := gitOut(repo, "diff", "--name-only", baseSHA[:len(baseSHA)-1], headSHA[:len(headSHA)-1])
	if err != nil {
		return nil, err
	}
	p := &PlanFile{
		Name: o.Name, Range: o.Range, Base: strings.TrimSpace(baseSHA), Head: strings.TrimSpace(headSHA),
		Repo: repo, Grade: o.Grade, Writer: writer, Notes: dec.Notes,
		Files: nonEmptyLines(names), Created: now.Format(time.RFC3339),
	}
	focus := ""
	if o.FocusFile != "" {
		b, err := os.ReadFile(o.FocusFile)
		if err != nil {
			return nil, err
		}
		focus = strings.TrimSpace(string(b))
	}
	if len(dec.Picks) == 0 {
		return p, writePlan(s, p)
	}
	tpl, err := os.ReadFile(s.Template)
	if err != nil {
		return nil, fmt.Errorf("brief template: %w", err)
	}
	dir := Dir(s, o.Name)
	if err := os.MkdirAll(filepath.Join(dir, "briefs"), 0o755); err != nil {
		return nil, err
	}
	for _, pick := range dec.Picks {
		r, _ := s.Reviewer(pick.Reviewer)
		if r.Uses("diff") {
			diff, err := gitOut(repo, "diff", "-U25", p.Base, p.Head)
			if err != nil {
				return nil, err
			}
			p.DiffPath = filepath.Join(dir, "range.diff")
			if err := os.WriteFile(p.DiffPath, []byte(diff), 0o644); err != nil {
				return nil, err
			}
			break
		}
	}
	for _, pick := range dec.Picks {
		r, _ := s.Reviewer(pick.Reviewer)
		bp := filepath.Join(dir, "briefs", pick.Reviewer+".md")
		if err := os.WriteFile(bp, []byte(BuildBrief(string(tpl), p, r, focus)), 0o644); err != nil {
			return nil, err
		}
		p.Reviewers = append(p.Reviewers, PlanReviewer{Name: pick.Reviewer, Half: pick.Half, Reason: pick.Reason, Waiting: pick.Waiting, Brief: bp})
	}
	return p, writePlan(s, p)
}

func nonEmptyLines(s string) []string {
	var out []string
	for _, l := range strings.Split(s, "\n") {
		if l = strings.TrimSpace(l); l != "" {
			out = append(out, l)
		}
	}
	return out
}

func writePlan(s Settings, p *PlanFile) error {
	dir := Dir(s, p.Name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	return writeJSON(filepath.Join(dir, "plan.json"), p)
}

// LoadPlan reads plan.json of a review set.
func LoadPlan(s Settings, name string) (*PlanFile, error) {
	b, err := os.ReadFile(filepath.Join(Dir(s, name), "plan.json"))
	if err != nil {
		return nil, fmt.Errorf("no plan for %q (run `foreman review plan` first): %w", name, err)
	}
	var p PlanFile
	if err := json.Unmarshal(b, &p); err != nil {
		return nil, err
	}
	return &p, nil
}

func writeJSON(path string, v any) error {
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// ---- busy detection ----

// The slot pool of a reviewer in the foreman config's slot folder: host is
// the reviewer's name, kind is slotKind, the limit is the reviewer's slots.
const slotKind = "review"

func (r Reviewer) slotLimits() map[string]map[string]int {
	return map[string]map[string]int{r.Name: {slotKind: r.Slots}}
}

// busyFunc returns the busy test of Route: "" when the reviewer is free, else
// why it is not. A reviewer is busy when the caller forced it, its holdFile
// exists, or its slots are full. Anything it cannot read counts as busy: a
// reviewer is never "free" on doubt.
func busyFunc(s Settings, forced map[string]bool) func(string) string {
	used, usedErr := inUse(s)
	return func(name string) string {
		if forced[name] {
			return "marked busy for this plan"
		}
		r, ok := s.Reviewer(name)
		if !ok {
			return "unknown reviewer"
		}
		if r.HoldFile != "" {
			if _, err := os.Stat(r.HoldFile); err == nil {
				return "hold file present"
			}
		}
		if usedErr != nil {
			return "job state unreadable: " + usedErr.Error()
		}
		if n := used[name]; n >= r.Slots {
			return fmt.Sprintf("slots full: %d of %d in use", n, r.Slots)
		}
		return ""
	}
}

// inUse counts, per reviewer, the jobs foreman knows that hold or wait for a
// slot (running, or queued with a process), and raises the count to the live
// holders of the reviewer's slot pool, so a job another foreman process
// started counts too.
func inUse(s Settings) (map[string]int, error) {
	used := map[string]int{}
	names, err := setNames(s)
	if err != nil {
		return nil, err
	}
	for _, n := range names {
		m, err := Refresh(s, n)
		if err != nil {
			return nil, fmt.Errorf("review set %s: %w", n, err)
		}
		if m == nil {
			return nil, fmt.Errorf("review set %s: jobs.json vanished", n)
		}
		for _, j := range m.Jobs {
			if hasProcess(j) {
				used[j.Reviewer]++
			}
		}
	}
	if s.SlotsDir != "" {
		for _, r := range s.Reviewers {
			st := slots.Snapshot(s.SlotsDir, r.slotLimits())[r.Name+"/"+slotKind]
			live := 0
			for _, h := range st.Holders {
				if !h.Stale {
					live++
				}
			}
			if live > used[r.Name] {
				used[r.Name] = live
			}
		}
	}
	return used, nil
}
