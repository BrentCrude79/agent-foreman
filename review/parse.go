package review

import (
	"path"
	"regexp"
	"strconv"
	"strings"
)

// Finding is one finding parsed from one reviewer's report.
type Finding struct {
	Reviewer   string
	Sev        int // 1, 2 or 3
	Unverified bool
	Label      string // "P2-1", as the reviewer numbered it
	Title      string
	Body       string
	File       string // as given (may be a bare name); "" when none found
	Line       int    // 0 when unknown
	LineEnd    int
}

// headRe matches a finding or severity heading: "### P3-1 - title", "## P1",
// "**P2-1 - title.**", "### UNVERIFIED-P2 - title".
var headRe = regexp.MustCompile(`^\s*(#{1,6}\s+|\*\*)\s*(UNVERIFIED-)?P([123])(?:-(\d+))?\b`)

var bulletRe = regexp.MustCompile(`^\s{0,1}(?:[-*]|\d+[.)])\s+(.*)$`)

// noneRe matches a whole title that says there is nothing ("None.", "n/a",
// "none found"). A finding titled "No lock around queue pop" is real.
var noneRe = regexp.MustCompile(`(?i)^\s*(?:none|nothing|n/a|no findings?)(?:\s+found)?\.?\s*$`)

// groupWordRe matches a severity heading's title that only names the group
// ("## P1 findings", "## P2 issues:", "## P1 findings: none"). Such a heading
// is a group, never a finding.
var groupWordRe = regexp.MustCompile(`(?i)^\s*(?:findings?|issues?|items?|problems?)\s*(?:\(\s*(?:none|nothing|0)\s*\)|[:—–-]?\s*(?:none|nothing|n/a)?\.?)\s*$`)

// sevListRe matches the rest of a heading that joins more severities to the
// first ("## P1 / P2", "## P1, P2 and P3 findings"): the heading is one group,
// read as the first severity.
var sevListRe = regexp.MustCompile(`(?i)^\s*(?:(?:[/,&+]|and|or)\s*P[123]\b\s*)+`)

// sevLabelRe matches a severity label inside a title ("P2:", "P3 -").
// noneLeadRe matches a line under a severity heading that opens with "None found",
// "None." or "No findings": the section has no findings, and bullets after it
// are evidence for that claim, not findings.
var noneLeadRe = regexp.MustCompile(`(?i)^\s*\**(?:none|nothing|no findings?)\b`)

var sevLabelRe = regexp.MustCompile(`\bP[123](?:-\d+)?\b\s*[:—–-]?`)

// isNoneTitle reports a title that only says there is nothing, also when it
// says so for several severities at once ("none found. P2: none found").
func isNoneTitle(t string) bool {
	if noneRe.MatchString(t) {
		return true
	}
	parts := strings.FieldsFunc(sevLabelRe.ReplaceAllString(t, "."), func(r rune) bool { return r == '.' || r == ';' || r == ',' })
	seen := false
	for _, part := range parts {
		if strings.TrimSpace(part) == "" {
			continue
		}
		if !noneRe.MatchString(part) {
			return false
		}
		seen = true
	}
	return seen
}

var fileRe = regexp.MustCompile("([A-Za-z0-9_./\\\\-]+\\.(?:go|ts|tsx|kt|js|mjs|ps1|md|json|sql|java|swift|yml|yaml))(?::(\\d+)(?:[-–](\\d+))?)?")

// ParseFindings reads a review report and returns its findings. A bare
// severity heading ("## P1") is a group: "None." under it yields nothing and
// top-level bullets under it are findings of that severity.
func ParseFindings(reviewer, text string) []Finding {
	fs, _ := ParseReport(reviewer, text)
	return fs
}

// labelLineRe matches a line that begins with a numbered finding label in any
// common wrapping ("P2-1: title", "- P1-2 title", "1. **P3-4**") whether or
// not the parser took it as a heading.
var labelLineRe = regexp.MustCompile(`^\s*(?:(?:[-*>]|\d+[.)]|#{1,6})\s+)*\**\s*(?:UNVERIFIED-)?P[123]-\d+\b`)

// ParseReport is ParseFindings plus the lines that start with a numbered
// finding label (P1-3, ...) but were not read as a finding heading, so a
// finding the parser missed is shown to the reader instead of lost.
func ParseReport(reviewer, text string) ([]Finding, []string) {
	var unparsed []string
	text = strings.TrimPrefix(text, string(rune(0xFEFF)))
	lines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	var out []Finding
	var cur *Finding
	var body []string
	group := 0
	groupNone := false
	flush := func() {
		if cur == nil {
			return
		}
		cur.Body = strings.TrimSpace(strings.Join(body, "\n"))
		cur.Title = cleanTitle(cur.Title)
		if cur.Title != "" && !isNoneTitle(cur.Title) {
			cur.File, cur.Line, cur.LineEnd = findLocation(cur.Title, cur.Body)
			cur.Reviewer = reviewer
			out = append(out, *cur)
		}
		cur, body = nil, nil
	}
	for _, ln := range lines {
		if m := headRe.FindStringSubmatchIndex(ln); m != nil {
			flush()
			bold := strings.HasPrefix(strings.TrimSpace(ln), "**")
			sub := headRe.FindStringSubmatch(ln)
			sev, _ := strconv.Atoi(sub[3])
			rest := ln[m[1]:]
			rest = strings.TrimLeft(rest, " \t.:—–-")
			title := rest
			if bold {
				if i := strings.Index(rest, "**"); i >= 0 {
					title = rest[:i]
					if tail := strings.TrimSpace(rest[i+2:]); tail != "" {
						body = append(body, tail)
					}
				}
			}
			if loc := sevListRe.FindStringIndex(title); loc != nil {
				// "## P1 / P2 ...": what follows the joined labels decides.
				title = strings.TrimLeft(title[loc[1]:], " \t.:—–-")
				if t := cleanTitle(title); t == "" || isNoneTitle(t) || groupWordRe.MatchString(t) {
					group, cur = sev, nil
					groupNone = false
					body = nil
					continue
				}
			}
			if strings.TrimSpace(title) == "" || groupWordRe.MatchString(cleanTitle(title)) {
				group, cur = sev, nil
				groupNone = false
				body = nil
				continue
			}
			groupNone = false
			group = 0
			label := "P" + sub[3]
			if sub[4] != "" {
				label += "-" + sub[4]
			}
			cur = &Finding{Sev: sev, Unverified: sub[2] != "", Label: label, Title: title}
			continue
		}
		if strings.HasPrefix(strings.TrimSpace(ln), "#") {
			flush()
			group = 0
			groupNone = false
			continue
		}
		if group > 0 {
			if noneLeadRe.MatchString(ln) {
				groupNone = true
			}
			if b := bulletRe.FindStringSubmatch(ln); b != nil && !groupNone {
				flush()
				cur = &Finding{Sev: group, Label: "P" + strconv.Itoa(group), Title: b[1]}
				continue
			}
		}
		if labelLineRe.MatchString(ln) {
			unparsed = append(unparsed, strings.TrimSpace(ln))
		}
		if cur != nil {
			body = append(body, ln)
		}
	}
	flush()
	return out, unparsed
}

func cleanTitle(t string) string {
	t = strings.TrimSpace(strings.ReplaceAll(t, "**", ""))
	t = strings.Trim(t, " \t*")
	t = strings.TrimRight(t, ".")
	return strings.TrimSpace(t)
}

// findLocation picks the file and line a finding is about: first a match with
// a line number in the title and the first lines of the body, then a bare file
// name there, then the same over the whole body.
func findLocation(title, body string) (string, int, int) {
	bl := strings.Split(body, "\n")
	head := title
	if len(bl) > 4 {
		head += "\n" + strings.Join(bl[:4], "\n")
	} else {
		head += "\n" + body
	}
	for _, scope := range []string{head, title + "\n" + body} {
		ms := fileRe.FindAllStringSubmatch(scope, -1)
		for _, m := range ms {
			if m[2] != "" {
				a, _ := strconv.Atoi(m[2])
				b := a
				if m[3] != "" {
					b, _ = strconv.Atoi(m[3])
				}
				return normPath(m[1]), a, b
			}
		}
		if len(ms) > 0 {
			return normPath(ms[0][1]), 0, 0
		}
	}
	return "", 0, 0
}

func normPath(p string) string {
	return strings.TrimLeft(strings.ReplaceAll(p, "\\", "/"), "./")
}

// baseName is the file's last path element.
func baseName(p string) string { return path.Base(p) }
