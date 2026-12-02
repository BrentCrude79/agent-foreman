package review

import (
	"strings"
	"testing"
)

// A reviewer with stripPathLines gets a brief without the template lines that
// name a local path; every other reviewer keeps them.
func TestBriefStripsLocalPathLinesOnlyWhenAsked(t *testing.T) {
	tpl := "Rule one: cite the file.\n" +
		"- Secrets: never open anything under `C:\\example\\secrets`.\n" +
		"- Also never `C:/example/keys/*` or `~/.ssh`.\n" +
		"Rule two: cite https://example.com/docs.\n"
	p := &PlanFile{Name: "t", Range: "a..b", Grade: "G1", Writer: "writer-x"}
	stripped := BuildBrief(tpl, p, Reviewer{Name: "rev-c", StripPathLines: true}, "")
	for _, gone := range []string{"Secrets:", "C:/example/keys", "~/.ssh"} {
		if strings.Contains(stripped, gone) {
			t.Errorf("the stripped brief still has %q", gone)
		}
	}
	for _, kept := range []string{"Rule one: cite the file.", "Rule two: cite https://example.com/docs."} {
		if !strings.Contains(stripped, kept) {
			t.Errorf("the stripped brief lost %q", kept)
		}
	}
	if b := BuildBrief(tpl, p, Reviewer{Name: "rev-b"}, ""); !strings.Contains(b, "Secrets:") || !strings.Contains(b, "C:/example/keys") {
		t.Error("a reviewer without stripPathLines lost the path lines")
	}
}

func TestBriefShapeFollowsTheReviewer(t *testing.T) {
	p := &PlanFile{Name: "t", Range: "a..b", Grade: "G1", Writer: "writer-x", Files: []string{"x.go"}}
	b := BuildBrief("T\n", p, Reviewer{Name: "rev-a", Worktree: true, Argv: []string{"x", "{diff}"}, BriefNote: "NOTE TEXT"}, "look at x")
	for _, want := range []string{"Grade: G1 (review brief for t, written by writer-x; reviewer rev-a)", "your checkout is the repository at the Head", "diff file", "NOTE TEXT", "look at x", "- x.go"} {
		if !strings.Contains(b, want) {
			t.Errorf("brief lacks %q:\n%s", want, b)
		}
	}
	b = BuildBrief("T\n", p, Reviewer{Name: "rev-b", Argv: []string{"x"}}, "")
	if !strings.Contains(b, "git diff a..b") || strings.Contains(b, "diff file") || !strings.Contains(b, "none given") {
		t.Errorf("read-only reviewer brief:\n%s", b)
	}
}
