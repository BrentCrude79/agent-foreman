package symbols

import (
	"bufio"
	"context"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

// clock is replaced in tests.
var clock = time.Now

// Options configures one search.
type Options struct {
	Repo      Repo
	Rev       string // tree searched by grep; default master
	IndexDir  string
	Index     *Index // preloaded index (skips the load), may be nil
	K         int
	Scope     string // code|docs|notes|all
	NotesRoot string // notes folder to search; "" disables notes
	Timeout   time.Duration
	// SymbolBudget is how long the symbol stage may take before the search
	// falls back to grep alone.
	SymbolBudget time.Duration
	// EmbedRank, when set, adds an embedding column to Eval: the files the
	// embedding search ranks for a question, best first.
	EmbedRank func(ctx context.Context, q string) []string
	// MergedRank adds the merged-shortlist column to Eval.
	MergedRank func(ctx context.Context, q string) []string
}

// Result is one printed hit.
type Result struct {
	File    string
	Line    int
	Symbol  string
	Source  string // "symbol", "unranked grep" or "note"
	Indexed string // rev12 of the index, "none" without one
	Changed bool
	Text    string // note snippet
}

// Output is the results plus the notes to print before them.
type Output struct {
	Results []Result
	Notes   []string
}

// Format renders one result line.
func (r Result) Format() string {
	if r.Source == "note" {
		return fmt.Sprintf("%s:%d  %s  [note]", r.File, r.Line, Scrub(r.Text))
	}
	ch := "no"
	if r.Changed {
		ch = "yes"
	}
	return fmt.Sprintf("%s:%d  %s  [%s]  indexed@%s changed-since-indexed=%s", r.File, r.Line, r.Symbol, r.Source, r.Indexed, ch)
}

var (
	reEmail = regexp.MustCompile(`[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`)
	reIPv4  = regexp.MustCompile(`\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b`)
	reToken = regexp.MustCompile(`\b[A-Za-z0-9_\-+/]{32,}={0,2}`)
)

// Scrub masks emails, IPv4 addresses and long token-like runs in text that
// is printed from notes or grep lines.
func Scrub(s string) string {
	s = reEmail.ReplaceAllString(s, "<email>")
	s = reIPv4.ReplaceAllString(s, "<ip>")
	s = reToken.ReplaceAllString(s, "<token>")
	return s
}

func inScope(scope, p string) bool {
	switch scope {
	case "docs":
		return IsDoc(p)
	case "code":
		return !IsDoc(p)
	case "notes":
		return false
	}
	return true
}

type fileHit struct {
	file   string
	line   int
	symbol string
	score  float64
	more   int
}

// RankSymbols scores every symbol of idx against the terms and returns the
// best symbol of each file, best first. Name matches outrank path matches
// outrank doc-comment matches; caller counts only break ties.
func RankSymbols(idx *Index, terms []string, scope string) []fileHit {
	pathToks := map[string]map[string]bool{}
	best := map[string]*fileHit{}
	count := map[string]int{}
	for _, s := range idx.Symbols {
		if !inScope(scope, s.File) {
			continue
		}
		pt, ok := pathToks[s.File]
		if !ok {
			pt = tokenSet(s.File)
			pathToks[s.File] = pt
		}
		nt := tokenSet(s.Name)
		dt := tokenSet(s.Doc)
		score := 0.0
		for _, t := range terms {
			switch {
			case nt[t]:
				score += 3
			case len(t) >= 4 && containsTok(nt, t):
				score += 1.5
			}
			switch {
			case pt[t]:
				score += 1
			case len(t) >= 4 && containsTok(pt, t):
				score += 0.5
			}
			if dt[t] {
				score += 0.7
			}
		}
		if score == 0 {
			continue
		}
		score += callerBonus(idx, s)
		count[s.File]++
		if b := best[s.File]; b == nil || score > b.score {
			best[s.File] = &fileHit{file: s.File, line: s.Line, symbol: s.Name, score: score}
		}
	}
	out := make([]fileHit, 0, len(best))
	for f, b := range best {
		b.more = count[f] - 1
		out = append(out, *b)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].score != out[j].score {
			return out[i].score > out[j].score
		}
		if out[i].file != out[j].file {
			return out[i].file < out[j].file
		}
		return out[i].line < out[j].line
	})
	return out
}

func containsTok(set map[string]bool, t string) bool {
	for w := range set {
		if strings.Contains(w, t) {
			return true
		}
	}
	return false
}

// callerBonus is a small tie-break from the caller index, below any match.
func callerBonus(idx *Index, s Symbol) float64 {
	name := s.Name
	if i := strings.LastIndex(name, "."); i >= 0 {
		name = name[i+1:]
	}
	n := idx.Callers[name].N
	pkg := filepath.Base(filepath.Dir(s.File))
	n += idx.Callers[pkg+"."+name].N
	if n > 100 {
		n = 100
	}
	return 0.001 * math.Log1p(float64(n))
}

type grepFile struct {
	file     string
	line     int
	text     string
	distinct int
	hits     int
}

func rankGrep(lines []GrepLine, terms []string) []grepFile {
	byFile := map[string]*grepFile{}
	covered := map[string]map[string]bool{}
	bestN := map[string]int{}
	for _, l := range lines {
		low := strings.ToLower(l.Text)
		n := 0
		g := byFile[l.Path]
		if g == nil {
			g = &grepFile{file: l.Path}
			byFile[l.Path] = g
			covered[l.Path] = map[string]bool{}
			bestN[l.Path] = -1
		}
		for _, t := range terms {
			if strings.Contains(low, t) {
				n++
				covered[l.Path][t] = true
			}
		}
		g.hits++
		if n > bestN[l.Path] {
			bestN[l.Path] = n
			g.line, g.text = l.Line, l.Text
		}
	}
	out := make([]grepFile, 0, len(byFile))
	for f, g := range byFile {
		g.distinct = len(covered[f])
		out = append(out, *g)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].distinct != out[j].distinct {
			return out[i].distinct > out[j].distinct
		}
		if out[i].hits != out[j].hits {
			return out[i].hits > out[j].hits
		}
		return out[i].file < out[j].file
	})
	return out
}

// grepTerms picks up to n of the most specific (longest) terms.
func grepTerms(terms []string, n int) []string {
	c := append([]string(nil), terms...)
	sort.SliceStable(c, func(i, j int) bool { return len(c[i]) > len(c[j]) })
	if len(c) > n {
		c = c[:n]
	}
	return c
}

// Search answers one question. It never fails: a missing index, a slow
// symbol stage or a git error becomes a note and a grep-only answer.
func Search(ctx context.Context, o Options, question string) Output {
	if o.K <= 0 {
		o.K = 8
	}
	if o.Scope == "" {
		o.Scope = "all"
	}
	if o.Rev == "" {
		o.Rev = "master"
	}
	if o.Timeout <= 0 {
		o.Timeout = 10 * time.Second
	}
	if o.SymbolBudget <= 0 {
		o.SymbolBudget = o.Timeout / 2
	}
	var out Output
	terms := Terms(question)
	if len(terms) == 0 {
		out.Notes = append(out.Notes, "no search terms left after dropping stopwords")
		return out
	}
	ctx, cancel := context.WithTimeout(ctx, o.Timeout)
	defer cancel()
	start := clock()

	var code []Result
	if o.Scope != "notes" {
		code = searchCode(ctx, o, terms, start, &out)
	}
	if o.Scope == "notes" || o.Scope == "all" {
		if o.NotesRoot == "" {
			if o.Scope == "notes" {
				out.Notes = append(out.Notes, "notes scope: no notes folder configured")
			}
		} else {
			notes := SearchNotes(o.NotesRoot, terms, o.K)
			if o.Scope == "all" {
				reserve := 2
				if len(notes) < reserve {
					reserve = len(notes)
				}
				if len(code) > o.K-reserve {
					code = code[:o.K-reserve]
				}
			}
			code = append(code, notes...)
		}
	}
	if len(code) > o.K {
		code = code[:o.K]
	}
	out.Results = code
	return out
}

func searchCode(ctx context.Context, o Options, terms []string, start time.Time, out *Output) []Result {
	idx := o.Index
	if idx == nil {
		var err error
		idx, _, err = LoadNewest(o.IndexDir)
		if err != nil {
			idx = nil
			out.Notes = append(out.Notes, "symbol index unavailable ("+err.Error()+"): plain grep only, results are unranked")
		}
	}
	var syms []fileHit
	if idx != nil {
		syms = RankSymbols(idx, terms, o.Scope)
		if clock().Sub(start) > o.SymbolBudget || ctx.Err() != nil {
			out.Notes = append(out.Notes, "symbol stage too slow: plain grep only, results are unranked")
			syms = nil
		}
	}
	tree, terr := o.Repo.Tree(ctx, o.Rev)
	if terr != nil {
		out.Notes = append(out.Notes, "cannot read the current tree ("+terr.Error()+"): changed-since-indexed shown as yes")
	}
	rev12 := "none"
	if idx != nil {
		rev12 = idx.Rev12()
	}
	changed := func(f string) bool {
		if idx == nil || tree == nil {
			return true
		}
		return idx.Files[f] != tree[f]
	}
	keep := func(p string) bool { return Indexable(p) && inScope(o.Scope, p) }
	gl, gerr := o.Repo.Grep(ctx, o.Rev, grepTerms(terms, 6), keep, 100000)
	if gerr != nil {
		out.Notes = append(out.Notes, "git grep failed: "+gerr.Error())
	}
	grep := rankGrep(gl, terms)

	inSym := map[string]bool{}
	var symRes []Result
	for _, h := range syms {
		inSym[h.file] = true
		name := h.symbol
		if h.more > 0 {
			name += fmt.Sprintf(" (+%d more)", h.more)
		}
		symRes = append(symRes, Result{File: h.file, Line: h.line, Symbol: name, Source: "symbol", Indexed: rev12, Changed: changed(h.file)})
	}
	var grepRes []Result
	for _, g := range grep {
		if inSym[g.file] {
			continue
		}
		grepRes = append(grepRes, Result{File: g.file, Line: g.line, Symbol: Scrub(strings.TrimSpace(clip(g.text, 80))), Source: "unranked grep", Indexed: rev12, Changed: changed(g.file)})
	}
	return interleave(symRes, grepRes)
}

func clip(s string, n int) string {
	if len(s) > n {
		return s[:n]
	}
	return s
}

// interleave puts the first five symbol hits, then alternates a grep-only
// hit with a symbol hit, then whatever is left. The order does not depend
// on k.
func interleave(sym, grep []Result) []Result {
	var out []Result
	i, j := 0, 0
	for ; i < len(sym) && i < 5; i++ {
		out = append(out, sym[i])
	}
	for i < len(sym) || j < len(grep) {
		if j < len(grep) {
			out = append(out, grep[j])
			j++
		}
		if i < len(sym) {
			out = append(out, sym[i])
			i++
		}
	}
	return out
}

// DefaultNotesGlobs are the note files a search or an index may read under a
// notes folder when the config leaves notesGlobs out, relative to it.
var DefaultNotesGlobs = []string{"*.md", "*/*.md", "*/*/*.md"}

// notesGlobs are the patterns in force; SetNotesGlobs replaces them.
var notesGlobs = append([]string(nil), DefaultNotesGlobs...)

// SetNotesGlobs installs the note file patterns from the config's notesGlobs
// key, relative to the notes folder; an empty list means "not set" and falls
// back to DefaultNotesGlobs. Call it once at startup, like SetRoots.
func SetNotesGlobs(g []string) {
	notesGlobs = g
	if len(notesGlobs) == 0 {
		notesGlobs = DefaultNotesGlobs
	}
}

// noteFiles lists the note files under root that the patterns in notesGlobs
// name, refusing names that carry a deny substring.
func noteFiles(root string) []string {
	var files []string
	add := func(pat string) {
		m, _ := filepath.Glob(filepath.Join(root, pat))
		sort.Strings(m)
		files = append(files, m...)
	}
	for _, g := range notesGlobs {
		add(g)
	}
	var ok []string
	for _, f := range files {
		rel, _ := filepath.Rel(root, f)
		low := strings.ToLower(filepath.ToSlash(rel))
		bad := false
		for _, d := range denySubstrings {
			if strings.Contains(low, d) {
				bad = true
			}
		}
		if !bad {
			ok = append(ok, f)
		}
	}
	return ok
}

// SearchNotes does a plain text search of the operator's notes.
func SearchNotes(root string, terms []string, k int) []Result {
	type nf struct {
		file     string
		line     int
		text     string
		distinct int
		hits     int
	}
	var all []nf
	for _, f := range noteFiles(root) {
		fh, err := os.Open(f)
		if err != nil {
			continue
		}
		sc := bufio.NewScanner(fh)
		sc.Buffer(make([]byte, 1<<20), 1<<20)
		cov := map[string]bool{}
		best := nf{file: filepath.ToSlash(f)}
		bestN := 0
		ln := 0
		for sc.Scan() {
			ln++
			low := strings.ToLower(sc.Text())
			n := 0
			for _, t := range terms {
				if strings.Contains(low, t) {
					n++
					cov[t] = true
				}
			}
			if n > 0 {
				best.hits++
				if n > bestN {
					bestN, best.line, best.text = n, ln, strings.TrimSpace(sc.Text())
				}
			}
		}
		fh.Close()
		if best.hits > 0 {
			best.distinct = len(cov)
			best.text = clip(best.text, 100)
			all = append(all, best)
		}
	}
	sort.Slice(all, func(i, j int) bool {
		if all[i].distinct != all[j].distinct {
			return all[i].distinct > all[j].distinct
		}
		if all[i].hits != all[j].hits {
			return all[i].hits > all[j].hits
		}
		return all[i].file < all[j].file
	})
	var out []Result
	for _, n := range all {
		if len(out) >= k {
			break
		}
		out = append(out, Result{File: n.file, Line: n.line, Source: "note", Text: n.text})
	}
	return out
}

// NoteFiles lists the note files under root that a search or an index may
// read (deny substrings already applied).
func NoteFiles(root string) []string { return noteFiles(root) }
