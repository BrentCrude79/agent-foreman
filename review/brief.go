package review

import (
	"fmt"
	"regexp"
	"strings"
)

const findingFormat = "Findings format (if the brief above asks for another format, this one wins): " +
	"give every finding its own heading `### P<severity>-<n> - <short title>` where P1 is exploitable or data loss, P2 a real bug, P3 hardening or a test gap. " +
	"The first line under the heading names the code as `path/file.go:LINE-LINE` in backticks. Then the failure scenario, how sure you are, and a suggested fix. " +
	"Say plainly when you find nothing at a level. Put a final section `## Three riskiest spots` and one called `## Not checked`."

// BuildBrief is the standing template plus the job: the grade on the first
// line, the range, the changed files, how this reviewer sees the code, and the
// focus text.
func BuildBrief(template string, p *PlanFile, r Reviewer, focus string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "Grade: %s (review brief for %s, written by %s; reviewer %s)\n\n", p.Grade, p.Name, p.Writer, r.Name)
	if r.StripPathLines {
		template = withoutLocalPathLines(template)
	}
	b.WriteString(strings.TrimRight(template, "\n"))
	b.WriteString("\n\n")
	fmt.Fprintf(&b, "Review the change `%s` of the repository. Read-only; no edits, no commits.\n\n", p.Range)
	fmt.Fprintf(&b, "- Grade: %s\n- Writer: %s (you are a different, independent reviewer)\n- Base: %s\n- Head: %s\n\n", p.Grade, p.Writer, p.Base, p.Head)
	fmt.Fprintf(&b, "Changed files (%d):\n", len(p.Files))
	for _, f := range p.Files {
		fmt.Fprintf(&b, "- %s\n", f)
	}
	b.WriteString("\n")
	b.WriteString(seeing(p, r) + "\n\n")
	if r.BriefNote != "" {
		b.WriteString(strings.TrimSpace(r.BriefNote) + "\n\n")
	}
	b.WriteString("Focus:\n")
	if focus == "" {
		b.WriteString("(none given: review the whole change for correctness, security and missing tests)\n")
	} else {
		b.WriteString(focus + "\n")
	}
	b.WriteString("\n" + findingFormat + "\n")
	return b.String()
}

// seeing says how this reviewer sees the code, from how its launch command
// is set up.
func seeing(p *PlanFile, r Reviewer) string {
	var parts []string
	if r.Worktree {
		parts = append(parts, "How you see the code: your checkout is the repository at the Head above (or the repository's HEAD when that is the same commit).")
	} else {
		parts = append(parts, "How you see the code: a read-only checkout; use `git diff "+p.Range+"` to see the change.")
	}
	if r.Uses("diff") {
		parts = append(parts, "The whole change is also in the diff file named in your launch (git diff with 25 lines of context): read it first, then the files it touches and the callers of what changed.")
	}
	return strings.Join(parts, " ")
}

// localPathRE matches a Windows drive path (C:\ or C:/) or a home folder.
var localPathRE = regexp.MustCompile(`(?i)\b[a-z]:[\\/]|\\users\\|/users/|/home/|~[\\/]`)

// withoutLocalPathLines drops the template lines that name a local path, for a
// reviewer that reads only its brief: the file rules in those lines do not
// apply to it, and a prompt scanner may refuse a prompt that names local paths.
func withoutLocalPathLines(template string) string {
	lines := strings.SplitAfter(template, "\n")
	out := lines[:0]
	for _, l := range lines {
		if !localPathRE.MatchString(l) {
			out = append(out, l)
		}
	}
	return strings.Join(out, "")
}
