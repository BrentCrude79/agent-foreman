package review

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"foreman/slots"
)

func TestSettingsRejectsUnknownAndMissing(t *testing.T) {
	d := t.TempDir()
	write := func(name, body string) string {
		p := filepath.Join(d, name)
		os.WriteFile(p, []byte(body), 0o644)
		return p
	}
	if _, err := LoadSettings(write("a.json", `{"outRoot":"x","bogus":1}`)); err == nil {
		t.Error("unknown field accepted")
	}
	if _, err := LoadSettings(write("b.json", `{"outRoot":"x"}`)); err == nil || !strings.Contains(err.Error(), "required") {
		t.Errorf("missing fields: %v", err)
	}
	if _, err := LoadSettings(filepath.Join(d, "none.json")); err == nil {
		t.Error("missing file accepted")
	}
	for n, ok := range map[string]bool{"abc": true, "a": false, "A-b": false, "a b": false, "a/../b": false, "set-1": true} {
		if ValidName(n) != ok {
			t.Errorf("ValidName(%q) != %v", n, ok)
		}
	}
}

// loadMutated writes the test settings after mutate to a file and loads them,
// so the refusal is the one a user sees at load.
func loadMutated(t *testing.T, mutate func(s *Settings)) error {
	t.Helper()
	s, _ := testSettings(t, t.TempDir())
	mutate(&s)
	p := filepath.Join(t.TempDir(), "review.json")
	if err := writeJSON(p, s); err != nil {
		t.Fatal(err)
	}
	_, err := LoadSettings(p)
	return err
}

func TestSettingsValidationRefusesAtLoad(t *testing.T) {
	cases := []struct {
		name   string
		mutate func(s *Settings)
		want   string
	}{
		{"unknown reviewer in routes", func(s *Settings) { s.Routes["G1"] = [][]string{{"rev-a"}, {"nobody"}} }, `routes G1: half 2 names the unknown reviewer "nobody"`},
		{"empty argv", func(s *Settings) { s.Reviewers[1].Argv = nil }, "reviewer rev-b: argv is empty"},
		{"empty first argv word", func(s *Settings) { s.Reviewers[1].Argv = []string{""} }, "argv is empty"},
		{"unknown placeholder", func(s *Settings) { s.Reviewers[1].Argv = append(s.Reviewers[1].Argv, "{nothing}") }, "unknown placeholder {nothing}"},
		{"slots below one", func(s *Settings) { s.Reviewers[2].Slots = 0 }, "reviewer rev-c: slots must be at least 1"},
		{"negative slots", func(s *Settings) { s.Reviewers[2].Slots = -3 }, "slots must be at least 1"},
		{"duplicate names", func(s *Settings) { s.Reviewers[2].Name = "rev-b" }, "reviewer rev-b is defined twice"},
		{"empty half", func(s *Settings) { s.Routes["G1"] = [][]string{{}} }, "half 1 lists no reviewer"},
		{"effort placeholder without effort", func(s *Settings) { s.Reviewers[1].Argv = append(s.Reviewers[1].Argv, "{effort}") }, "has no effort"},
		{"file reviewer without {report}", func(s *Settings) { s.Reviewers[1].Argv = []string{"x"} }, "needs {report}"},
		{"bad report mode", func(s *Settings) { s.Reviewers[1].Report = "email" }, "report must be"},
		{"marker without stdout", func(s *Settings) { s.Reviewers[1].ReportMarker = "---" }, "reportMarker only goes with report"},
		{"no reviewers", func(s *Settings) { s.Reviewers = nil }, "reviewers is required"},
		{"no routes", func(s *Settings) { s.Routes = nil }, "routes is required"},
	}
	for _, c := range cases {
		err := loadMutated(t, c.mutate)
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: error %v, want one containing %q", c.name, err, c.want)
		}
	}
	if err := loadMutated(t, func(s *Settings) {}); err != nil {
		t.Errorf("the unmodified settings were refused: %v", err)
	}
}

func TestPlanWritesBriefsDiffAndPlan(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	focus := filepath.Join(t.TempDir(), "focus.txt")
	os.WriteFile(focus, []byte("check the value compare"), 0o644)
	// rev-b is marked busy, so half 2 goes to rev-c, whose launch uses {diff}.
	p, err := Plan(s, PlanOptions{Name: "plan1", Range: base[:10] + ".." + head[:10], Grade: "G1", Writer: "writer-x", FocusFile: focus, Busy: []string{"rev-b"}}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if p.Base != base || p.Head != head {
		t.Errorf("SHAs not resolved: %s %s", p.Base, p.Head)
	}
	if len(p.Files) != 2 || p.Files[0] != "a.go" || p.Files[1] != "b.go" {
		t.Errorf("files: %v", p.Files)
	}
	if len(p.Reviewers) != 2 || p.Reviewers[0].Name != "rev-a" || p.Reviewers[1].Name != "rev-c" {
		t.Fatalf("reviewers: %+v", p.Reviewers)
	}
	for _, r := range p.Reviewers {
		b, err := os.ReadFile(r.Brief)
		if err != nil {
			t.Fatal(err)
		}
		first := strings.SplitN(string(b), "\n", 2)[0]
		if !strings.HasPrefix(first, "Grade: G1") {
			t.Errorf("%s brief first line %q", r.Name, first)
		}
		for _, want := range []string{"TEMPLATE RULES", "check the value compare", "- a.go", "### P<severity>"} {
			if !strings.Contains(string(b), want) {
				t.Errorf("%s brief lacks %q", r.Name, want)
			}
		}
	}
	d, err := os.ReadFile(p.DiffPath)
	if err != nil || !strings.Contains(string(d), "return 2") {
		t.Errorf("diff: %v %q", err, d)
	}
	if lp, err := LoadPlan(s, "plan1"); err != nil || lp.Head != head {
		t.Errorf("LoadPlan: %v", err)
	}
}

func TestPlanWritesNoDiffWhenNoChosenReviewerUsesIt(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	p, err := Plan(s, PlanOptions{Name: "plan2", Range: base + ".." + head, Grade: "G1"}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if p.DiffPath != "" {
		t.Errorf("diff written although no chosen reviewer uses {diff}: %s", p.DiffPath)
	}
	if p.Writer != "unspecified" {
		t.Errorf("writer label %q", p.Writer)
	}
	if len(p.Reviewers) != 2 || p.Reviewers[0].Name != "rev-a" || p.Reviewers[1].Name != "rev-b" {
		t.Errorf("reviewers: %+v", p.Reviewers)
	}
}

func TestPlanEmptyGradeAndBadInput(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	p, err := Plan(s, PlanOptions{Name: "plan3", Range: base + ".." + head, Grade: "G3"}, time.Now())
	if err != nil || len(p.Reviewers) != 0 || len(p.Notes) == 0 {
		t.Errorf("empty grade: %v %+v", err, p)
	}
	for _, o := range []PlanOptions{
		{Name: "X", Range: base + ".." + head, Grade: "G1"},
		{Name: "okname", Range: base, Grade: "G1"},
		{Name: "okname", Range: base + "..", Grade: "G1"},
		{Name: "okname", Range: "nosuchref.." + head, Grade: "G1"},
		{Name: "okname", Range: base + ".." + head, Grade: "S1"},
		{Name: "okname", Range: base + ".." + head, Grade: ""},
		{Name: "okname", Range: base + ".." + head, Grade: "G1", Busy: []string{"nobody"}},
	} {
		if _, err := Plan(s, o, time.Now()); err == nil {
			t.Errorf("accepted %+v", o)
		}
	}
}

// Busy comes from the hold file, from the slots in use by launched jobs, and
// from a live holder of the reviewer's slot pool.
func TestPlanSeesBusyReviewers(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	rng := base + ".." + head
	names := func(p *PlanFile) string {
		var out []string
		for _, r := range p.Reviewers {
			n := r.Name
			if r.Waiting {
				n += "(waiting)"
			}
			out = append(out, n)
		}
		return strings.Join(out, ",")
	}
	plan := func(name string) *PlanFile {
		t.Helper()
		p, err := Plan(s, PlanOptions{Name: name, Range: rng, Grade: "G1"}, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		return p
	}

	// A hold file: half 2 falls to rev-c.
	holdOn(t, s, "rev-b")
	if got := names(plan("busy-hold")); got != "rev-a,rev-c" {
		t.Errorf("hold file: %q", got)
	}
	os.Remove(mustHold(t, s, "rev-b"))

	// One running job of rev-a (one slot): half 1 is waiting.
	writeTestManifest(t, s, "other", []Job{{Reviewer: "rev-a", State: StRunning, Pid: os.Getpid()}})
	if got := names(plan("busy-slots")); got != "rev-a(waiting),rev-b" {
		t.Errorf("slots full: %q", got)
	}
	// The job is queued with a process: it counts too.
	writeTestManifest(t, s, "other", []Job{{Reviewer: "rev-a", State: StQueued, Pid: os.Getpid()}})
	if got := names(plan("busy-queued")); got != "rev-a(waiting),rev-b" {
		t.Errorf("queued job: %q", got)
	}
	// A finished job does not.
	writeTestManifest(t, s, "other", []Job{{Reviewer: "rev-a", State: OutDone}})
	if got := names(plan("busy-done")); got != "rev-a,rev-b" {
		t.Errorf("finished job: %q", got)
	}
	// An unreadable manifest is never "free".
	os.WriteFile(manifestPath(s, "other"), []byte("{broken"), 0o644)
	if got := names(plan("busy-unreadable")); got != "rev-a(waiting),rev-b(waiting)" {
		t.Errorf("unreadable manifest: %q", got)
	}
	os.RemoveAll(Dir(s, "other"))
	// A live holder of the slot pool, with no manifest at all.
	rel, err := slots.NewFile(s.SlotsDir, map[string]map[string]int{"rev-a": {slotKind: 1}}, "outside", nil).Acquire(context.Background(), "rev-a", slotKind)
	if err != nil {
		t.Fatal(err)
	}
	if got := names(plan("busy-pool")); got != "rev-a(waiting),rev-b" {
		t.Errorf("slot holder: %q", got)
	}
	rel()
	if got := names(plan("busy-released")); got != "rev-a,rev-b" {
		t.Errorf("released slot: %q", got)
	}
}

func mustHold(t *testing.T, s Settings, reviewer string) string {
	t.Helper()
	r, _ := s.Reviewer(reviewer)
	return r.HoldFile
}

// ---- review.example.json ----

// exampleSettings loads the shipped example with its placeholder paths
// replaced by real temp ones.
func exampleSettings(t *testing.T, repo string) Settings {
	t.Helper()
	s, err := LoadSettings("../review.example.json")
	if err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	tpl := filepath.Join(root, "template.md")
	if err := os.WriteFile(tpl, []byte("TEMPLATE RULES\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	s.OutRoot, s.DefaultRepo, s.Template = filepath.Join(root, "out"), repo, tpl
	s.SlotsDir = filepath.Join(root, "slots")
	return s
}

func TestExampleSettingsLoadAndHoldNoInstallPaths(t *testing.T) {
	s, err := LoadSettings("../review.example.json")
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, r := range s.Reviewers {
		names = append(names, r.Name)
	}
	if strings.Join(names, ",") != "claude-api,glm,muse" {
		t.Errorf("example reviewers: %v", names)
	}
	if got := strings.Join(s.Grades(), ","); got != "S1,S1-high,S2,S3" {
		t.Errorf("example grades: %s", got)
	}
	raw, _ := os.ReadFile("../review.example.json")
	for _, bad := range []string{":\\", "C:/", "/home/", "/Users/"} {
		if strings.Contains(string(raw), bad) {
			t.Errorf("the example names an install path (%q)", bad)
		}
	}
}

// The example table reproduces the routing it replaced: which reviewers take
// which half for each grade, with every reviewer free and with glm busy.
func TestExampleRoutingAndPlanShape(t *testing.T) {
	repo, base, head := testRepo(t)
	s := exampleSettings(t, repo)
	rng := base + ".." + head
	plan := func(name, grade string, busy ...string) *PlanFile {
		t.Helper()
		p, err := Plan(s, PlanOptions{Name: name, Range: rng, Grade: grade, Writer: "writer-x", Busy: busy}, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	list := func(p *PlanFile) string {
		var out []string
		for _, r := range p.Reviewers {
			n := r.Name
			if r.Waiting {
				n += "(waiting)"
			}
			out = append(out, n)
		}
		return strings.Join(out, ",")
	}
	cases := []struct {
		grade string
		busy  []string
		want  string
	}{
		{"S1-high", nil, "claude-api,glm,muse"},
		{"S1", nil, "claude-api,glm"},
		{"S2", nil, "claude-api,muse"},
		{"S3", nil, ""},
		{"S1-high", []string{"glm"}, "claude-api,muse"},
		{"S1", []string{"glm"}, "claude-api,muse"},
		{"S2", []string{"muse"}, "claude-api,glm"},
		{"S1", []string{"glm", "muse"}, "claude-api,glm(waiting)"},
		{"S2", []string{"claude-api"}, "claude-api(waiting),muse"},
	}
	for i, c := range cases {
		p := plan("ex-"+itoa(i), c.grade, c.busy...)
		if got := list(p); got != c.want {
			t.Errorf("%s busy %v: %q, want %q", c.grade, c.busy, got, c.want)
		}
	}

	// The plan's shape: one entry per half with name, half, reason and brief;
	// the diff file only when glm (the {diff} reviewer) is in.
	p := plan("ex-shape", "S1-high")
	if len(p.Reviewers) != 3 || p.DiffPath == "" {
		t.Fatalf("plan: %+v", p)
	}
	b, _ := json.Marshal(p)
	var raw map[string]any
	_ = json.Unmarshal(b, &raw)
	for _, k := range []string{"name", "range", "base", "head", "repo", "grade", "writer", "reviewers", "files", "diffPath", "created"} {
		if _, ok := raw[k]; !ok {
			t.Errorf("plan.json lacks %q", k)
		}
	}
	for i, r := range raw["reviewers"].([]any) {
		e := r.(map[string]any)
		for _, k := range []string{"name", "half", "reason", "brief"} {
			if _, ok := e[k]; !ok {
				t.Errorf("reviewer %d lacks %q", i, k)
			}
		}
		if int(e["half"].(float64)) != i+1 {
			t.Errorf("reviewer %d: half %v", i, e["half"])
		}
	}
	// glm is a worktree reviewer: its brief says so; muse's brief drops path lines.
	gb, _ := os.ReadFile(p.Reviewers[1].Brief)
	if !strings.Contains(string(gb), "your checkout is the repository") {
		t.Errorf("glm brief:\n%s", gb)
	}
	if p := plan("ex-nodiff", "S2"); p.DiffPath != "" {
		t.Errorf("S2 plan wrote a diff: %s", p.DiffPath)
	}
}
