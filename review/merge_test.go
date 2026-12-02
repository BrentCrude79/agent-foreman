package review

import "testing"

func f(reviewer string, sev int, label, title, file string, line int) Finding {
	return Finding{Reviewer: reviewer, Sev: sev, Label: label, Title: title, File: file, Line: line, LineEnd: line}
}

func TestMergeSameFileLinesAndTitle(t *testing.T) {
	m := MergeFindings([]Finding{
		f("rev-a", 3, "P3-1", "Cache not reset in the no baseline catch-up corner", "pkg/cache/expiry.go", 128),
		f("rev-c", 2, "P2", "Cache is not reset in the catch-up corner without a baseline", "expiry.go", 135),
	})
	if len(m) != 1 {
		t.Fatalf("got %d merged, want 1: %+v", len(m), m)
	}
	if m[0].Sev != 2 {
		t.Errorf("severity %d, want the highest (2)", m[0].Sev)
	}
	if len(m[0].Reviewers) != 2 || m[0].File != "pkg/cache/expiry.go" {
		t.Errorf("merged row: %+v", m[0])
	}
}

func TestMergeKeepsApart(t *testing.T) {
	cases := []struct {
		name string
		a, b Finding
	}{
		{"different file", f("rev-a", 2, "P2-1", "unlock ends on every pass", "a.go", 100), f("rev-b", 2, "P2-1", "unlock ends on every pass", "b.go", 100)},
		{"lines too far", f("rev-a", 2, "P2-1", "unlock ends on every pass", "a.go", 100), f("rev-b", 2, "P2-1", "unlock ends on every pass", "a.go", 111)},
		{"different title", f("rev-a", 2, "P2-1", "unlock ends on every pass", "a.go", 100), f("rev-b", 2, "P2-1", "marker written after transient error", "a.go", 100)},
		{"same reviewer", f("rev-a", 2, "P2-1", "unlock ends on every pass", "a.go", 100), f("rev-a", 2, "P2-2", "unlock ends on every pass", "a.go", 101)},
	}
	for _, c := range cases {
		if got := MergeFindings([]Finding{c.a, c.b}); len(got) != 2 {
			t.Errorf("%s: merged into %d, want 2", c.name, len(got))
		}
	}
}

func TestMergeLineBoundary(t *testing.T) {
	a := f("rev-a", 2, "P2-1", "unlock ends on every pass", "a.go", 100)
	if got := MergeFindings([]Finding{a, f("rev-b", 2, "P2-1", "unlock ends on every pass", "a.go", 110)}); len(got) != 1 {
		t.Errorf("10 lines apart must merge, got %d", len(got))
	}
	if got := MergeFindings([]Finding{a, f("rev-b", 2, "P2-1", "unlock ends on every pass", "a.go", 111)}); len(got) != 2 {
		t.Errorf("11 lines apart must not merge, got %d", len(got))
	}
}

func TestMergeOrderAndBareName(t *testing.T) {
	m := MergeFindings([]Finding{
		f("rev-a", 3, "P3-1", "stale waiting note on failed pass", "x/report.go", 235),
		f("rev-c", 3, "P3", "waiting note can go stale after a failed pass", "report.go", 230),
		f("rev-b", 1, "P1", "something severe", "z.go", 5),
	})
	if len(m) != 2 {
		t.Fatalf("got %d: %+v", len(m), m)
	}
	if m[0].Sev != 1 || m[0].ID != "F1" || m[1].ID != "F2" {
		t.Errorf("order or ids wrong: %+v", m)
	}
	if m[1].File != "x/report.go" || len(m[1].Reviewers) != 2 {
		t.Errorf("a bare name must merge with the full path: %+v", m[1])
	}
}

// The same base name in two directories, or a finding with no line
// beside one with a line, must not merge.
func TestMergeNeedsFullPathAndKnownLines(t *testing.T) {
	title := "waiting note can go stale after a failed pass"
	cases := []struct {
		name string
		a, b Finding
	}{
		{"same base, other directory", f("rev-a", 2, "P2-1", title, "a/util.go", 10), f("rev-c", 2, "P2-1", title, "b/util.go", 10)},
		{"unknown line vs known line", f("rev-a", 2, "P2-1", title, "a/util.go", 10), f("rev-c", 2, "P2-1", title, "a/util.go", 0)},
	}
	for _, c := range cases {
		if got := MergeFindings([]Finding{c.a, c.b}); len(got) != 2 {
			t.Errorf("%s: merged into %d, want 2", c.name, len(got))
		}
	}
	if got := MergeFindings([]Finding{f("rev-a", 2, "P2-1", title, "a/util.go", 0), f("rev-c", 2, "P2-1", title, "a/util.go", 0)}); len(got) != 1 {
		t.Errorf("two unknown lines in the same path merge, got %d", len(got))
	}
}

func TestMergedWhere(t *testing.T) {
	for _, c := range []struct {
		m    Merged
		want string
	}{
		{Merged{}, "-"},
		{Merged{File: "a.go"}, "a.go"},
		{Merged{File: "a.go", Line: 4}, "a.go:4"},
		{Merged{File: "a.go", Line: 4, LineEnd: 9}, "a.go:4-9"},
	} {
		if got := c.m.Where(); got != c.want {
			t.Errorf("%+v: %q want %q", c.m, got, c.want)
		}
	}
}
