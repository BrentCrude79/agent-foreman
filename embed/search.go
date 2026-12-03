package embed

import (
	"context"
	"fmt"
	"os"
	"sort"
	"strings"
	"time"

	"foreman/symbols"
)

// Hit is one reranked chunk.
type Hit struct {
	Chunk Chunk
	Score float64
}

func inScope(scope, kind string) bool {
	switch scope {
	case "code":
		return kind == "code"
	case "docs":
		return kind == "doc"
	case "notes":
		return kind == "note"
	}
	return true
}

type scored struct {
	i int
	s float32
}

// TopChunks embeds the question and returns the fetch best chunk indexes by
// cosine inside the scope, best first.
func TopChunks(ctx context.Context, c *Client, idx *Index, q, scope string, fetch int) ([]int, error) {
	if fetch <= 0 {
		fetch = 50
	}
	vs, _, err := c.Embed(ctx, []string{QueryText(q)})
	if err != nil {
		return nil, err
	}
	qv := vs[0]
	if len(qv) != idx.Meta.Dim {
		return nil, fmt.Errorf("query vector has %d dimensions, the index %d", len(qv), idx.Meta.Dim)
	}
	var all []scored
	dim := idx.Meta.Dim
	for i := range idx.Chunks {
		if !inScope(scope, idx.Chunks[i].Kind) {
			continue
		}
		v := idx.Vectors[i*dim : (i+1)*dim]
		var d float32
		for j := range v {
			d += v[j] * qv[j]
		}
		all = append(all, scored{i, d})
	}
	sort.Slice(all, func(a, b int) bool {
		if all[a].s != all[b].s {
			return all[a].s > all[b].s
		}
		return all[a].i < all[b].i
	})
	if len(all) > fetch {
		all = all[:fetch]
	}
	out := make([]int, len(all))
	for k, s := range all {
		out[k] = s.i
	}
	return out, nil
}

// Rank embeds the question, takes the fetch best chunks by cosine inside the
// scope and reranks them; the result is the reranked chunks, best first.
func Rank(ctx context.Context, c *Client, idx *Index, q, scope string, fetch int) ([]Hit, error) {
	top, err := TopChunks(ctx, c, idx, q, scope, fetch)
	if err != nil || len(top) == 0 {
		return nil, err
	}
	docs := make([]string, len(top))
	for k, i := range top {
		docs[k] = DocText(idx.Chunks[i])
	}
	rr, err := c.Rerank(ctx, q, docs, len(docs))
	if err != nil {
		return nil, err
	}
	out := make([]Hit, 0, len(rr))
	for _, r := range rr {
		out = append(out, Hit{Chunk: idx.Chunks[top[r.Index]], Score: r.Score})
	}
	return out, nil
}

// Files collapses hits to one entry per file, in rank order.
func Files(h []Hit) []Hit {
	seen := map[string]bool{}
	var out []Hit
	for _, x := range h {
		if seen[x.Chunk.File] {
			continue
		}
		seen[x.Chunk.File] = true
		out = append(out, x)
	}
	return out
}

// RankFiles is the eval hook: the files of the reranked chunks, best first.
func RankFiles(c *Client, idx *Index, fetch int, codeFirst bool) func(ctx context.Context, q string) []string {
	return func(ctx context.Context, q string) []string {
		h, err := Rank(ctx, c, idx, q, "code", fetch)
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

// ChangedFunc reports whether a file's current content differs from what the
// index holds: the committed blob for repository files, the file's hash for
// notes. It reads one git tree listing and nothing else.
func ChangedFunc(ctx context.Context, repo symbols.Repo, rev string, idx *Index) func(file string) bool {
	if rev == "" {
		rev = "master"
	}
	tree, terr := repo.Tree(ctx, rev)
	return func(file string) bool {
		fi, ok := idx.Meta.Files[file]
		if !ok {
			return true
		}
		if fi.Kind == "note" {
			data, err := os.ReadFile(file)
			return err != nil || noteHash(data) != fi.Hash
		}
		if terr != nil {
			return true
		}
		return tree[file] != fi.Hash
	}
}

// Searcher answers questions from the embedding index and falls back to the
// stage-1 search.
type Searcher struct {
	Open  Opener
	Index *Index
	Fetch int
	// Scanner gates any source text the merged pool sends that the index does
	// not hold; without one such text is never sent.
	Scanner *Scanner
	// CodeFirst orders the reranked files in bands: non-test code, tests, notes.
	CodeFirst bool
	// Budget is the whole-call limit; 10 s when zero.
	Budget time.Duration
}

// sendCheck says why nothing may go to the model host for question q: there is
// no scanner, the deny-word lists or scan rules differ from the ones the
// index was built with (text they now refuse would still be in the stored
// chunks), or the question itself trips the scan. "" means it may be sent.
// Only a rule's name is ever given, never the text that matched.
func (s *Searcher) sendCheck(q string) string {
	switch {
	case s.Scanner == nil:
		return "no deny-word scanner: are both lists readable?"
	case s.Index != nil && s.Index.Meta.DenyHash != s.Scanner.Hash:
		return "the deny-word lists or the scan rules changed since the index was built: run search index"
	}
	if r := s.Scanner.Check(q, true); r != "" {
		return "the question trips the " + r + " rule"
	}
	return ""
}

// Search answers one question. The stage-1 search runs beside the embedding
// one, so a fallback costs nothing extra: when the embedding path fails or
// runs past the budget the stage-1 answer is printed with a note. When it
// works, the answer is the reranked chunks labelled embed, plus up to two
// hits only grep found, labelled unranked grep.
func (s *Searcher) Search(ctx context.Context, o symbols.Options, q string) symbols.Output {
	budget := s.Budget
	if budget <= 0 {
		budget = 10 * time.Second
	}
	if o.K <= 0 {
		o.K = 8
	}
	if o.Scope == "" {
		o.Scope = "all"
	}
	ctx, cancel := context.WithTimeout(ctx, budget)
	defer cancel()
	o.Timeout = budget
	stage1 := make(chan symbols.Output, 1)
	go func() { stage1 <- symbols.Search(ctx, o, q) }()
	if why := s.sendCheck(q); why != "" {
		out := <-stage1
		out.Notes = append([]string{"embedding search skipped (" + why + "): stage-1 symbol+grep results below"}, out.Notes...)
		return out
	}

	hits, err := s.embedPath(ctx, o, q)
	fallback := func(why string) symbols.Output {
		out := <-stage1
		out.Notes = append([]string{"embedding search " + why + ": stage-1 symbol+grep results below"}, out.Notes...)
		return out
	}
	if err != nil {
		why := "unavailable (" + Redact(err.Error(), "") + ")"
		if ctx.Err() != nil {
			why = fmt.Sprintf("did not finish in %s", budget.Round(time.Second))
		}
		return fallback(why)
	}
	var out symbols.Output
	files := order(Files(hits), s.CodeFirst)
	if len(files) > o.K {
		files = files[:o.K]
	}
	changed := ChangedFunc(ctx, o.Repo, o.Rev, s.Index)
	seen := map[string]bool{}
	for _, h := range files {
		seen[h.Chunk.File] = true
		out.Results = append(out.Results, symbols.Result{
			File: h.Chunk.File, Line: h.Chunk.Line, Symbol: oneLine(h.Chunk.Title), Source: "embed",
			Indexed: s.Index.Meta.Commit12(), Changed: changed(h.Chunk.File),
		})
	}
	// grep-only hits from the stage-1 answer
	select {
	case s1 := <-stage1:
		added := 0
		for _, r := range s1.Results {
			if r.Source == "unranked grep" && !seen[r.File] && added < 2 {
				seen[r.File] = true
				out.Results = append(out.Results, r)
				added++
			}
		}
	case <-ctx.Done():
	}
	return out
}

func oneLine(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > 100 {
		s = s[:100]
		for len(s) > 0 && s[len(s)-1]&0xC0 == 0x80 {
			s = s[:len(s)-1]
		}
	}
	return s
}

func (s *Searcher) embedPath(ctx context.Context, o symbols.Options, q string) ([]Hit, error) {
	if s.Index == nil {
		return nil, fmt.Errorf("no embedding index")
	}
	b, err := s.Open(ctx)
	if err != nil {
		return nil, err
	}
	defer b.Close()
	return Rank(ctx, NewClient(b), s.Index, q, o.Scope, s.Fetch)
}
