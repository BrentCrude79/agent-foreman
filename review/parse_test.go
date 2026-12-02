package review

import (
	"os"
	"strings"
	"testing"
)

func readTestdata(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile("testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

type want struct {
	sev   int
	label string
	file  string
	line  int
}

func checkFindings(t *testing.T, got []Finding, ws []want) {
	t.Helper()
	if len(got) != len(ws) {
		for _, g := range got {
			t.Logf("got %s %s %s:%d %q", g.Label, g.Title, g.File, g.Line, g.Title)
		}
		t.Fatalf("got %d findings, want %d", len(got), len(ws))
	}
	for i, w := range ws {
		g := got[i]
		if g.Sev != w.sev || g.Label != w.label || g.File != w.file || g.Line != w.line {
			t.Errorf("finding %d: got sev %d %s %s:%d, want sev %d %s %s:%d (title %q)", i, g.Sev, g.Label, g.File, g.Line, w.sev, w.label, w.file, w.line, g.Title)
		}
		if g.Title == "" {
			t.Errorf("finding %d has no title", i)
		}
	}
}

func TestParseHeadingReport(t *testing.T) {
	got := ParseFindings("rev-a", readTestdata(t, "heading.md"))
	checkFindings(t, got, []want{
		{3, "P3-1", "pkg/cache/expiry.go", 120},
		{3, "P3-2", "pkg/cache/evict.go", 44},
		{3, "P3-3", "web/src/stats.ts", 210},
	})
}

func TestParseHeadingReportLocations(t *testing.T) {
	got := ParseFindings("rev-a", readTestdata(t, "heading.md"))
	for _, g := range got {
		if g.File == "" {
			t.Errorf("%s has no file", g.Label)
		}
	}
}

func TestParseGroupHeadings(t *testing.T) {
	got := ParseFindings("rev-b", readTestdata(t, "groups.md"))
	// "## P1 / None." is a group header with no finding.
	checkFindings(t, got, []want{
		{2, "P2-1", "queue_flush.go", 40},
		{2, "P2-2", "store/compact.go", 88},
		{3, "P3-1", "api/retry.go", 301},
		{3, "P3-2", "", 0},
	})
}

func TestParsePlainFindings(t *testing.T) {
	got := ParseFindings("rev-c", readTestdata(t, "plain.md"))
	checkFindings(t, got, []want{
		{2, "P2", "queue.go", 0},
		{3, "P3", "widget_delete.go", 0},
		{3, "P3", "loadConfig.ts", 0},
	})
}

func TestParseBoldReport(t *testing.T) {
	got := ParseFindings("rev-a", readTestdata(t, "bold.md"))
	checkFindings(t, got, []want{
		{2, "P2-1", "pkg/widget/cache.go", 41},
		{3, "P3-2", "pkg/widget/loader.go", 26},
		{3, "P3-3", "pkg/widget/report.go", 235},
		{3, "P3-4", "pkg/widget/loader.go", 90},
	})
}

func TestParseNoneAndUnverified(t *testing.T) {
	text := "## P1\nNone.\n\n## P2\n- **Race in a.go:10-12.** body line\n- Second one in b.go:5\n\n### UNVERIFIED-P1 - maybe bad (c.go:7)\ntext\n### P3 - none found\n"
	got := ParseFindings("x", text)
	if len(got) != 3 {
		t.Fatalf("got %d: %+v", len(got), got)
	}
	if got[0].Sev != 2 || got[0].File != "a.go" || got[0].Line != 10 || got[0].LineEnd != 12 {
		t.Errorf("bullet one: %+v", got[0])
	}
	if got[1].Sev != 2 || got[1].File != "b.go" || got[1].Line != 5 {
		t.Errorf("bullet two: %+v", got[1])
	}
	if got[2].Sev != 1 || !got[2].Unverified || got[2].File != "c.go" {
		t.Errorf("unverified: %+v", got[2])
	}
}

// A severity heading whose title only names the group ("## P1 findings") is a
// group, not a finding titled "findings".
func TestParseGroupWordHeadings(t *testing.T) {
	text := "## P1 findings\nNone.\n\n## P2 findings\nNone.\n\n## P3 findings\n\n### P3-1 - Real one in a.go:3\nbody\n\n## P2 issues: none\n\n## P1 Findings (none)\n\n## P2 findings\n- A bullet in b.go:9\n"
	got := ParseFindings("x", text)
	checkFindings(t, got, []want{
		{3, "P3-1", "a.go", 3},
		{2, "P2", "b.go", 9},
	})
	// A heading whose title merely starts with a group word is a finding.
	got = ParseFindings("x", "### P2-1 - Findings cache is never cleared (c.go:4)\nbody\n")
	checkFindings(t, got, []want{{2, "P2-1", "c.go", 4}})
}

// A heading that joins severities
// ("## P1 / P2") is one group, and one line saying "none found" for several
// severities is not a finding.
func TestParseJoinedSeverities(t *testing.T) {
	text := "## P1 / P2\nNone.\n\n## P3 findings\n\n### P3-1 - Real one in a.go:3\nbody\n\n## P1, P2 and P3: none\n\n## P1/P2 findings\n- A bullet in b.go:9\n\n**P1: none found. P2: none found.**\n\n### P1 / P2 Race in c.go:4\nbody\n"
	got, lost := ParseReport("x", text)
	checkFindings(t, got, []want{
		{3, "P3-1", "a.go", 3},
		{1, "P1", "b.go", 9},
		{1, "P1", "c.go", 4},
	})
	if len(lost) != 0 {
		t.Fatalf("unparsed lines: %q", lost)
	}
	if got[2].Title != "Race in c.go:4" {
		t.Fatalf("joined heading title %q", got[2].Title)
	}
	// A title that names a severity but also says something is a finding.
	if !isNoneTitle("none found. P2: none found") || isNoneTitle("none found. P2: lock held across a slow call") {
		t.Fatal("isNoneTitle")
	}
}

func TestParseEmpty(t *testing.T) {
	if got := ParseFindings("x", "nothing here\n\n## Verdict\nall fine\n"); len(got) != 0 {
		t.Fatalf("got %+v", got)
	}
}

func TestParseNoTitledFindingKept(t *testing.T) {
	text := "### P2-1 - No lock around queue pop\n`queue/queue.go:10`\n\n### P3-1 - Nothing checks the length\nbody\n\n## P1\n- None.\n"
	got := ParseFindings("x", text)
	checkFindings(t, got, []want{
		{2, "P2-1", "queue/queue.go", 10},
		{3, "P3-1", "", 0},
	})
}

// A line that starts with a numbered finding label but is not a heading
// is reported, not dropped.
func TestParseReportListsLabelLinesItMissed(t *testing.T) {
	text := "### P2-1 - Real one in a.go:3\nbody\n\nP2-2: a finding written as a plain line in b.go:9\n- P1-1 a bulleted one in c.go:4\n\nSee P2-1 above.\n"
	got, lost := ParseReport("x", text)
	if len(got) != 1 || got[0].Label != "P2-1" {
		t.Fatalf("findings: %+v", got)
	}
	if len(lost) != 2 || !strings.HasPrefix(lost[0], "P2-2:") || !strings.HasPrefix(lost[1], "- P1-1") {
		t.Fatalf("unparsed lines: %q", lost)
	}
	// A bullet under a bare severity heading is a finding, not a lost line.
	if g, l := ParseReport("x", "## P2\n- P2-1 in a.go:1\n"); len(g) != 1 || len(l) != 0 {
		t.Fatalf("group bullet: %+v %q", g, l)
	}
}

func TestParseNoneFoundSections(t *testing.T) {
	cases := []struct {
		name string
		text string
		want []want
	}{
		{"none-found-with-bullets", "## P1\nNone found. No path I traced accepts x.\n\n- **Another caller:** only `A` reaches `a.kt:64-70`.\n- **Counter:** both prompts share it (`b.kt:95-106`).\n\n## P2\nNone found.\n\n## P3\n", nil},
		{"none-found-plain", "## P1\nnone found\n## P2\nNone.\n## P3\nNo findings.\n", nil},
		{"none-found-bold-lowercase-bullets", "## P2\n**None found.** Checked:\n- one in `c.go:3`\n- two in `d.go:4`\n", nil},
		{"real-p1-headings", "## P1\n### P1-1 - Broken check\nIn `x.go:10` the check is skipped.\n### P1-2 - Another\nSee `y.go:20`.\n", []want{{1, "P1-1", "x.go", 10}, {1, "P1-2", "y.go", 20}}},
		{"real-bullets", "## P1\n- Missing lock in `q.go:5`\n- Stale read in `r.go:9`\n## P2\nNone found.\n", []want{{1, "P1", "q.go", 5}, {1, "P1", "r.go", 9}}},
		{"mixed", "## P1\nNone found.\n- note `n.go:1`\n## P2\n- Real bug `m.go:2`\n## P3\nNone.\n- aside `o.go:3`\n", []want{{2, "P2", "m.go", 2}}},
		{"none-then-findings-in-next-section", "## P1\nNo findings.\n- hint `h.go:1`\n## P2\n- Real `z.go:7`\n", []want{{2, "P2", "z.go", 7}}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			checkFindings(t, ParseFindings("rev-b", c.text), c.want)
		})
	}
}
