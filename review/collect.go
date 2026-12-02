package review

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// CollectResult summarises a collect run.
type CollectResult struct {
	Triage   string
	Raw      int
	Merged   int
	BySev    [4]int // index 1..3
	Outcomes map[string]string
}

// Collect parses every finished report of a set, merges duplicates across
// reviewers and writes triage.md.
func Collect(s Settings, name string, out io.Writer) (*CollectResult, error) {
	if !ValidName(name) {
		return nil, fmt.Errorf("name %q must match %s", name, nameRE)
	}
	m, err := Refresh(s, name)
	if err != nil {
		return nil, err
	}
	if m == nil {
		return nil, fmt.Errorf("%s has not been launched (no jobs.json)", name)
	}
	p, err := LoadPlan(s, name)
	if err != nil {
		return nil, err
	}
	var all []Finding
	reports := map[string][]string{}
	texts := map[string]string{}
	parsed := map[string]int{}
	unparsedLines := map[string][]string{}
	for _, j := range m.Jobs {
		var sb strings.Builder
		for _, rp := range j.Reports {
			b, err := os.ReadFile(rp)
			if err != nil {
				continue
			}
			if sb.Len() > 0 {
				sb.WriteString("\n\n")
			}
			sb.Write(b)
			reports[j.Reviewer] = append(reports[j.Reviewer], rp)
		}
		if sb.Len() == 0 {
			continue
		}
		texts[j.Reviewer] = sb.String()
		fs, lost := ParseReport(j.Reviewer, texts[j.Reviewer])
		if len(lost) > 0 {
			unparsedLines[j.Reviewer] = lost
		}
		parsed[j.Reviewer] = len(fs)
		all = append(all, fs...)
	}
	merged := MergeFindings(all)
	res := &CollectResult{Triage: filepath.Join(Dir(s, name), "triage.md"), Raw: len(all), Merged: len(merged), Outcomes: map[string]string{}}
	for _, f := range merged {
		res.BySev[f.Sev]++
	}

	var b strings.Builder
	fmt.Fprintf(&b, "# Review triage: %s\n\n", name)
	fmt.Fprintf(&b, "- Range: `%s` (base %s, head %s)\n- Grade: %s, writer %s\n", p.Range, short(p.Base), short(p.Head), p.Grade, p.Writer)
	fmt.Fprintf(&b, "- Findings: %d merged from %d raw (P1 %d, P2 %d, P3 %d)\n", res.Merged, res.Raw, res.BySev[1], res.BySev[2], res.BySev[3])
	for _, n := range p.Notes {
		fmt.Fprintf(&b, "- Plan note: %s\n", n)
	}
	b.WriteString("\n## Findings\n\n")
	if len(merged) == 0 {
		b.WriteString("No findings parsed.\n")
	} else {
		b.WriteString("| id | sev | file:line | claim | raised by | reports |\n|---|---|---|---|---|---|\n")
		for _, f := range merged {
			sev := fmt.Sprintf("P%d", f.Sev)
			if f.Unverified {
				sev = "UNVERIFIED-" + sev
			}
			var by, links []string
			for _, mem := range f.Members {
				by = append(by, fmt.Sprintf("%s (%s)", mem.Reviewer, mem.Label))
				for _, rp := range reports[mem.Reviewer] {
					links = append(links, fmt.Sprintf("[%s](%s)", mem.Reviewer, filepath.ToSlash(rp)))
					break
				}
			}
			fmt.Fprintf(&b, "| %s | %s | %s | %s | %s | %s |\n", f.ID, sev, cell(f.Where()), cell(f.Claim), cell(strings.Join(by, ", ")), strings.Join(links, " "))
		}
	}
	b.WriteString("\n## Reviewer outcomes\n\n| reviewer | outcome | detail | report |\n|---|---|---|---|\n")
	for _, j := range m.Jobs {
		detail := j.Message
		if !Terminal(j.State) {
			detail = "not finished yet"
		}
		rp := ""
		if len(j.Reports) > 0 {
			rp = fmt.Sprintf("[%s](%s)", j.Reviewer, filepath.ToSlash(j.Reports[0]))
		}
		fmt.Fprintf(&b, "| %s | %s | %s | %s |\n", j.Reviewer, j.State, cell(detail), rp)
		res.Outcomes[j.Reviewer] = j.State
	}
	var raw []string
	for _, j := range m.Jobs {
		if t, ok := texts[j.Reviewer]; ok && parsed[j.Reviewer] == 0 {
			raw = append(raw, fmt.Sprintf("### %s: no finding headings parsed (raw start of the report)\n\n```\n%s\n```\n", j.Reviewer, strings.ReplaceAll(clipBytes(t, 2500), "```", "'''")))
		}
		if lost := unparsedLines[j.Reviewer]; len(lost) > 0 {
			shown := lost
			if len(shown) > 30 {
				shown = append(shown[:30:30], fmt.Sprintf("... and %d more", len(lost)-30))
			}
			raw = append(raw, fmt.Sprintf("### %s: %d line(s) start with a finding label but were not read as findings\n\n```\n%s\n```\n", j.Reviewer, len(lost), strings.ReplaceAll(strings.Join(shown, "\n"), "```", "'''")))
		}
	}
	b.WriteString("\n## Unparsed\n\n")
	if len(raw) == 0 {
		b.WriteString("Nothing.\n")
	} else {
		b.WriteString(strings.Join(raw, "\n"))
	}
	for _, j := range m.Jobs {
		r, ok := s.Reviewer(j.Reviewer)
		if !ok || !r.Worktree || !Terminal(j.State) {
			continue
		}
		wt := worktreePath(s, p, j.Reviewer)
		if _, err := os.Stat(wt); err != nil {
			continue
		}
		var clog strings.Builder
		cleanupWorktree(s, p, j.Reviewer, &clog)
		if _, err := os.Stat(wt); err == nil {
			fmt.Fprintf(&b, "\nCleanup: the review worktree %s of %s could NOT be removed; remove it with git worktree remove.\n", filepath.ToSlash(wt), j.Reviewer)
		} else {
			fmt.Fprintf(&b, "\nCleanup: the review worktree %s of %s was removed.\n", filepath.ToSlash(wt), j.Reviewer)
		}
		if clog.Len() > 0 {
			fmt.Fprintf(&b, "Cleanup problems:\n```\n%s```\n", clog.String())
		}
	}
	if err := os.WriteFile(res.Triage, []byte(b.String()), 0o644); err != nil {
		return nil, err
	}
	var oc []string
	for _, j := range m.Jobs {
		oc = append(oc, j.Reviewer+"="+j.State)
	}
	sort.Strings(oc)
	fmt.Fprintf(out, "triage: %s\nfindings: %d merged from %d raw (P1 %d, P2 %d, P3 %d); outcomes: %s\n",
		res.Triage, res.Merged, res.Raw, res.BySev[1], res.BySev[2], res.BySev[3], strings.Join(oc, ", "))
	return res, nil
}

func short(sha string) string {
	if len(sha) > 9 {
		return sha[:9]
	}
	return sha
}

func cell(s string) string {
	s = strings.ReplaceAll(strings.ReplaceAll(s, "\r", " "), "\n", " ")
	return strings.ReplaceAll(s, "|", "\\|")
}

func clipBytes(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "\n[cut]"
}

// Status prints the jobs of every review set.
func Status(s Settings, out io.Writer) error {
	names, err := setNames(s)
	if err != nil {
		return err
	}
	if len(names) == 0 {
		fmt.Fprintln(out, "no launched review sets")
	}
	for _, n := range names {
		m, err := Refresh(s, n)
		if err != nil {
			return err
		}
		for _, j := range m.Jobs {
			extra := ""
			if hasProcess(j) {
				extra = fmt.Sprintf(" pid %d since %s", j.Pid, j.Start)
			} else if j.Message != "" {
				extra = " - " + j.Message
			}
			fmt.Fprintf(out, "%-24s %-16s %s%s\n", n, j.Reviewer, j.State, extra)
		}
	}
	return nil
}
