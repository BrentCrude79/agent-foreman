package review

import (
	"sort"
	"strings"
)

// Merged is one finding after duplicates across reviewers are merged.
type Merged struct {
	ID         string
	Sev        int // the highest given
	Unverified bool
	File       string
	Line       int
	LineEnd    int
	Claim      string
	Reviewers  []string
	Members    []Finding
}

// Where renders file:line (or file, or "-").
func (m Merged) Where() string {
	if m.File == "" {
		return "-"
	}
	if m.Line == 0 {
		return m.File
	}
	if m.LineEnd > m.Line {
		return m.File + ":" + itoa(m.Line) + "-" + itoa(m.LineEnd)
	}
	return m.File + ":" + itoa(m.Line)
}

const (
	lineSlack     = 10   // same file, lines within +-10
	titleSimilar  = 0.30 // Jaccard similarity of title words
	maxClaimRunes = 180
)

var stopwords = map[string]bool{
	"the": true, "and": true, "for": true, "with": true, "not": true, "only": true, "that": true,
	"this": true, "when": true, "are": true, "was": true, "from": true, "into": true, "can": true,
	"any": true, "all": true, "but": true, "its": true, "has": true, "have": true, "never": true,
	"does": true, "every": true, "may": true, "still": true, "than": true, "then": true,
}

func titleTokens(s string) map[string]bool {
	out := map[string]bool{}
	for _, w := range strings.FieldsFunc(strings.ToLower(s), func(r rune) bool {
		return !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_')
	}) {
		if len(w) >= 3 && !stopwords[w] {
			out[w] = true
		}
	}
	return out
}

func titleSimilarity(a, b string) float64 {
	ta, tb := titleTokens(a), titleTokens(b)
	if len(ta) == 0 || len(tb) == 0 {
		return 0
	}
	inter := 0
	for w := range ta {
		if tb[w] {
			inter++
		}
	}
	return float64(inter) / float64(len(ta)+len(tb)-inter)
}

// samePath: two paths with directories must be the same path (one may be a
// longer form of the other, ending at a "/"); only a bare file name (a
// reviewer who cited just the name) is compared by base name.
func samePath(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	if !strings.Contains(a, "/") || !strings.Contains(b, "/") {
		return baseName(a) == baseName(b)
	}
	return a == b || strings.HasSuffix(a, "/"+b) || strings.HasSuffix(b, "/"+a)
}

// sameFinding is the dedupe rule: the same path, both lines known and within
// +-10 of each other, and similar titles. A finding with no line is never
// merged with one that has a line.
func sameFinding(a, b Finding) bool {
	if !samePath(a.File, b.File) {
		return false
	}
	if a.Line <= 0 || b.Line <= 0 {
		if a.Line != b.Line {
			return false
		}
	} else {
		lo1, hi1 := a.Line, max(a.Line, a.LineEnd)
		lo2, hi2 := b.Line, max(b.Line, b.LineEnd)
		if lo1 > hi2+lineSlack || lo2 > hi1+lineSlack {
			return false
		}
	}
	return titleSimilarity(a.Title, b.Title) >= titleSimilar
}

// MergeFindings merges duplicates across reviewers (two findings of one
// reviewer are never merged) and orders the result by severity, file, line.
func MergeFindings(all []Finding) []Merged {
	var groups []*Merged
	for _, f := range all {
		placed := false
		for _, g := range groups {
			if hasReviewer(g, f.Reviewer) {
				continue
			}
			match := false
			for _, m := range g.Members {
				if sameFinding(m, f) {
					match = true
					break
				}
			}
			if match {
				g.Members = append(g.Members, f)
				placed = true
				break
			}
		}
		if !placed {
			groups = append(groups, &Merged{Members: []Finding{f}})
		}
	}
	out := make([]Merged, 0, len(groups))
	for _, g := range groups {
		out = append(out, finish(g))
	}
	sort.SliceStable(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if a.Sev != b.Sev {
			return a.Sev < b.Sev
		}
		if a.File != b.File {
			return a.File < b.File
		}
		return a.Line < b.Line
	})
	for i := range out {
		out[i].ID = "F" + itoa(i+1)
	}
	return out
}

func hasReviewer(g *Merged, r string) bool {
	for _, m := range g.Members {
		if m.Reviewer == r {
			return true
		}
	}
	return false
}

func finish(g *Merged) Merged {
	m := *g
	m.Sev = 9
	best := g.Members[0]
	for _, f := range g.Members {
		if f.Sev < m.Sev {
			m.Sev = f.Sev
			best = f
		}
		if m.File == "" || (m.Line == 0 && f.Line > 0) {
			m.File, m.Line, m.LineEnd = f.File, f.Line, f.LineEnd
		}
		m.Reviewers = append(m.Reviewers, f.Reviewer)
	}
	m.Unverified = best.Unverified
	m.Claim = clip(best.Title, maxClaimRunes)
	return m
}

func clip(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}
