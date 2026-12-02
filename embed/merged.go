package embed

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"time"

	"foreman/symbols"
)

// Pool sizes of the merged shortlist: the embedding top 50
// chunks, the stage-1 top 30 symbols and the stage-1 top 30 grep files.
const (
	PoolEmbed   = 50
	PoolSymbols = 30
	PoolGrep    = 30
	// symbolLines is how much source a symbol with no indexed chunk
	// contributes.
	symbolLines = 40
)

// ExtraFunc supplies a chunk for file:line when no indexed chunk covers it.
// It must only return text that passed the scanner.
type ExtraFunc func(file string, line int) (Chunk, bool)

// PoolItem is one candidate for the merged rerank.
type PoolItem struct {
	Chunk Chunk
	Index int // position in the index, -1 for a chunk made from source text
}

func poolKey(it PoolItem) string {
	if it.Index >= 0 {
		return fmt.Sprintf("i%d", it.Index)
	}
	return fmt.Sprintf("x%s:%d", it.Chunk.File, it.Chunk.Line)
}

// covering returns the indexed chunk of file that contains line (the
// narrowest one), or -1.
func covering(byFile map[string][]int, idx *Index, file string, line int) int {
	best, span := -1, 0
	for _, i := range byFile[file] {
		c := idx.Chunks[i]
		if c.Line <= line && line <= c.End {
			if best < 0 || c.End-c.Line < span {
				best, span = i, c.End-c.Line
			}
		}
	}
	return best
}

// bestByTerms returns the indexed chunk of file that matches most of the
// query terms (distinct terms first, then total occurrences, then the
// earliest), or -1 when the file has no indexed chunk.
func bestByTerms(byFile map[string][]int, idx *Index, file string, terms []string) int {
	best, bd, bn := -1, -1, -1
	for _, i := range byFile[file] {
		low := strings.ToLower(idx.Chunks[i].Title + "\n" + idx.Chunks[i].Text)
		d, n := 0, 0
		for _, t := range terms {
			if c := strings.Count(low, strings.ToLower(t)); c > 0 {
				d++
				n += c
			}
		}
		if d > bd || (d == bd && n > bn) {
			best, bd, bn = i, d, n
		}
	}
	return best
}

// BuildPool merges the three candidate sources into one list de-duplicated by
// chunk: the embedding top chunks, the chunks of the first nSym symbol hits
// and the best chunk of each of the first nGrep grep-only files of the
// stage-1 results. A symbol with no indexed chunk contributes its source
// lines through extra, which applies the scanner; with extra nil it
// contributes nothing.
func BuildPool(idx *Index, embedTop []int, stage1 []symbols.Result, terms []string, nSym, nGrep int, extra ExtraFunc) []PoolItem {
	byFile := map[string][]int{}
	for i, c := range idx.Chunks {
		byFile[c.File] = append(byFile[c.File], i)
	}
	seen := map[string]bool{}
	var pool []PoolItem
	add := func(it PoolItem) {
		k := poolKey(it)
		if !seen[k] {
			seen[k] = true
			pool = append(pool, it)
		}
	}
	for _, i := range embedTop {
		add(PoolItem{idx.Chunks[i], i})
	}
	ns, ng := 0, 0
	for _, r := range stage1 {
		switch r.Source {
		case "symbol":
			if ns >= nSym {
				continue
			}
			ns++
			if i := covering(byFile, idx, r.File, r.Line); i >= 0 {
				add(PoolItem{idx.Chunks[i], i})
			} else if extra != nil {
				if c, ok := extra(r.File, r.Line); ok {
					add(PoolItem{c, -1})
				}
			}
		case "unranked grep":
			if ng >= nGrep {
				continue
			}
			ng++
			if i := bestByTerms(byFile, idx, r.File, terms); i >= 0 {
				add(PoolItem{idx.Chunks[i], i})
			}
		}
	}
	return pool
}

// MergedRank reranks the pool for q and returns the hits best first. The
// caller collapses them to files with Files, so a file ranks by its best
// chunk.
func MergedRank(ctx context.Context, c *Client, idx *Index, q, scope string, stage1 []symbols.Result, extra ExtraFunc) ([]Hit, error) {
	top, err := TopChunks(ctx, c, idx, q, scope, PoolEmbed)
	if err != nil {
		return nil, err
	}
	pool := BuildPool(idx, top, stage1, symbols.Terms(q), PoolSymbols, PoolGrep, extra)
	if len(pool) == 0 {
		return nil, nil
	}
	docs := make([]string, len(pool))
	for k, it := range pool {
		docs[k] = DocText(it.Chunk)
	}
	rr, err := c.Rerank(ctx, q, docs, len(docs))
	if err != nil {
		return nil, err
	}
	out := make([]Hit, 0, len(rr))
	for _, r := range rr {
		out = append(out, Hit{Chunk: pool[r.Index].Chunk, Score: r.Score})
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Score > out[j].Score })
	return out, nil
}

// SourceExtra makes an ExtraFunc that reads the committed blob of a file and
// returns symbolLines lines from line on, only when the text passes the
// scanner. A nil scanner returns nothing: unscanned text never leaves this
// machine.
func SourceExtra(ctx context.Context, repo symbols.Repo, rev string, sc *Scanner) ExtraFunc {
	if sc == nil {
		return func(string, int) (Chunk, bool) { return Chunk{}, false }
	}
	if rev == "" {
		rev = "master"
	}
	tree, terr := repo.Tree(ctx, rev)
	return func(file string, line int) (Chunk, bool) {
		h, ok := tree[file]
		if terr != nil || !ok || !symbols.Indexable(file) {
			return Chunk{}, false
		}
		var data []byte
		if err := repo.Blobs(ctx, []string{h}, func(_ string, d []byte) { data = d }); err != nil || data == nil {
			return Chunk{}, false
		}
		return sourceChunk(sc, file, line, data)
	}
}

func sourceChunk(sc *Scanner, file string, line int, data []byte) (Chunk, bool) {
	lines := strings.Split(string(data), "\n")
	if line < 1 || line > len(lines) {
		return Chunk{}, false
	}
	end := line + symbolLines
	if end > len(lines) {
		end = len(lines)
	}
	text := strings.Join(lines[line-1:end], "\n")
	title := strings.TrimSpace(lines[line-1])
	// A markdown file gets the document rules, as it did when it was indexed:
	// a heading the index dropped for a document word must not come back here.
	if sc.Check(title+"\n"+text, symbols.IsDoc(file)) != "" {
		return Chunk{}, false
	}
	return Chunk{File: file, Line: line, End: end, Kind: "code", Title: title, Text: text}, true
}

// MergedFiles is the eval hook: the files of the merged ranking, best first.
// stage1 supplies the stage-1 results (symbols first-class, grep-only hits
// labelled "unranked grep") for a question.
func MergedFiles(c *Client, idx *Index, codeFirst bool, stage1 func(ctx context.Context, q string) []symbols.Result, extra ExtraFunc, took func(time.Duration)) func(ctx context.Context, q string) []string {
	return func(ctx context.Context, q string) []string {
		t0 := time.Now()
		defer func() {
			if took != nil {
				took(time.Since(t0))
			}
		}()
		h, err := MergedRank(ctx, c, idx, q, "code", stage1(ctx, q), extra)
		if err != nil {
			return nil
		}
		var files []string
		for _, x := range order(Files(h), codeFirst) {
			files = append(files, x.Chunk.File)
		}
		return files
	}
}

// SearchMerged answers one question with the merged shortlist: stage 1 and
// the embedding query run together, their candidates are reranked as one
// pool and the top k files are printed labelled merged, each at its best
// chunk's file:line. When the embedding or rerank server fails, or the
// budget runs out, the stage-1 answer is printed instead with a note, its
// grep-only hits staying "unranked grep".
func (s *Searcher) SearchMerged(ctx context.Context, o symbols.Options, q string) symbols.Output {
	budget := s.Budget
	if budget <= 0 {
		budget = 10 * time.Second
	}
	k := o.K
	if k <= 0 {
		k = 8
	}
	if o.Scope == "" {
		o.Scope = "all"
	}
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	o.Timeout = budget
	so := o
	so.K = 300
	stage1 := symbols.Search(ctx, so, q)
	trim := func(why string) symbols.Output {
		out := stage1
		if len(out.Results) > k {
			out.Results = out.Results[:k]
		}
		out.Notes = append([]string{"merged search " + why + ": stage-1 symbol+grep results below"}, out.Notes...)
		return out
	}
	if s.Index == nil {
		return trim("unavailable (no embedding index)")
	}
	if why := s.sendCheck(q); why != "" {
		return trim("skipped (" + why + ")")
	}
	b, err := s.Open(ctx)
	var hits []Hit
	if err == nil {
		defer b.Close()
		hits, err = MergedRank(ctx, NewClient(b), s.Index, q, o.Scope, stage1.Results, SourceExtra(ctx, o.Repo, o.Rev, s.Scanner))
	}
	if err != nil {
		why := "unavailable (" + Redact(err.Error(), "") + ")"
		if ctx.Err() != nil {
			why = fmt.Sprintf("did not finish in %s", budget.Round(time.Second))
		}
		return trim(why)
	}
	files := order(Files(hits), s.CodeFirst)
	if len(files) > k {
		files = files[:k]
	}
	changed := ChangedFunc(ctx, o.Repo, o.Rev, s.Index)
	var out symbols.Output
	out.Notes = stage1.Notes
	for _, h := range files {
		out.Results = append(out.Results, symbols.Result{
			File: h.Chunk.File, Line: h.Chunk.Line, Symbol: oneLine(h.Chunk.Title), Source: "merged",
			Indexed: s.Index.Meta.Commit12(), Changed: changed(h.Chunk.File),
		})
	}
	return out
}

// Band is the code-first band of a hit: 0 non-test code, 1 test files,
// 2 notes (Markdown, briefs, triage, plans, anything the index holds as a doc
// or note).
func Band(h Hit) int {
	f := strings.ToLower(strings.ReplaceAll(h.Chunk.File, "\x5c", "/"))
	switch {
	case h.Chunk.Kind == "doc" || h.Chunk.Kind == "note" ||
		strings.HasSuffix(f, ".md") || strings.HasSuffix(f, ".markdown") || strings.HasSuffix(f, ".txt"):
		return 2
	case strings.HasSuffix(f, "_test.go") || strings.HasSuffix(f, ".test.ts") || strings.HasSuffix(f, ".test.tsx") ||
		strings.HasPrefix(f, "src/test/") || strings.Contains(f, "/src/test/") ||
		strings.HasPrefix(f, "__tests__/") || strings.Contains(f, "/__tests__/"):
		return 1
	}
	return 0
}

// CodeFirst orders hits in three bands (non-test code, tests, notes), each
// band keeping the order it came in. Nothing is dropped.
func CodeFirst(h []Hit) []Hit {
	out := make([]Hit, 0, len(h))
	for b := 0; b < 3; b++ {
		for _, x := range h {
			if Band(x) == b {
				out = append(out, x)
			}
		}
	}
	return out
}

// order applies the band rule when on, to the one-per-file list.
func order(files []Hit, codeFirst bool) []Hit {
	if codeFirst {
		return CodeFirst(files)
	}
	return files
}
