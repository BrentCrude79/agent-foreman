package embed

import (
	"context"
	"strings"
	"testing"

	"foreman/symbols"
)

// handIndex builds an index over hand-made chunks with the fake's vectors.
func handIndex(chunks []Chunk) *Index {
	idx := &Index{Chunks: chunks, Meta: Meta{Dim: 16, Files: map[string]FileInfo{}}}
	for _, c := range chunks {
		v := bow(DocText(c))
		Normalize(v)
		idx.Vectors = append(idx.Vectors, v...)
	}
	return idx
}

func TestPoolDedupsAcrossSources(t *testing.T) {
	idx := handIndex([]Chunk{
		{File: "a.go", Line: 1, End: 10, Kind: "code", Title: "func A", Text: "alpha one"},
		{File: "a.go", Line: 11, End: 20, Kind: "code", Title: "func B", Text: "alpha two"},
		{File: "b.go", Line: 1, End: 5, Kind: "code", Title: "func C", Text: "gamma beta beta"},
		{File: "b.go", Line: 6, End: 9, Kind: "code", Title: "func D", Text: "delta"},
	})
	s1 := []symbols.Result{
		{File: "a.go", Line: 5, Source: "symbol"},  // inside chunk 0, already from embedding
		{File: "a.go", Line: 15, Source: "symbol"}, // chunk 1
		{File: "b.go", Line: 1, Source: "unranked grep"},
		{File: "a.go", Line: 1, Source: "unranked grep"},
		{File: "zz.go", Line: 1, Source: "unranked grep"}, // no indexed chunk: nothing to add
	}
	pool := BuildPool(idx, []int{0}, s1, []string{"beta", "gamma"}, 30, 30, nil)
	got := map[string]int{}
	for _, it := range pool {
		got[poolKey(it)]++
	}
	for k, n := range got {
		if n != 1 {
			t.Errorf("chunk %s is in the pool %d times", k, n)
		}
	}
	// chunk 0 (embedding + symbol + grep), chunk 1 (symbol), chunk 2 (grep: best by terms)
	if len(pool) != 3 {
		t.Fatalf("pool has %d items, want 3: %v", len(pool), got)
	}
	if pool[2].Index != 2 {
		t.Errorf("the grep file's best chunk is not the one matching most terms: %d", pool[2].Index)
	}
	// the caps count the stage-1 results, 50/30/30 being only defaults
	pool = BuildPool(idx, nil, s1, []string{"beta"}, 1, 0, nil)
	if len(pool) != 1 || pool[0].Index != 0 {
		t.Errorf("symbol cap not applied: %v", pool)
	}
}

func TestMergedRanksFilesByBestChunk(t *testing.T) {
	f := newFake(t)
	idx := handIndex([]Chunk{
		{File: "x.go", Line: 1, End: 5, Kind: "code", Title: "func X1", Text: "something about boils"},
		{File: "x.go", Line: 30, End: 40, Kind: "code", Title: "func X2", Text: "kettle boils the worker"},
		{File: "y.go", Line: 1, End: 5, Kind: "code", Title: "func Y", Text: "kettle only"},
	})
	hits, err := MergedRank(context.Background(), NewClient(f.backend()), idx, "kettle worker boils", "code", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	files := Files(hits)
	if len(files) != 2 || files[0].Chunk.File != "x.go" || files[1].Chunk.File != "y.go" {
		t.Fatalf("files not ranked by their best chunk: %+v", files)
	}
	if files[0].Chunk.Line != 30 {
		t.Errorf("x.go is shown at line %d, not at its best chunk (30)", files[0].Chunk.Line)
	}
}

func TestPoolScansNonIndexedText(t *testing.T) {
	repo := fixtureRepo(t)
	sr := symbols.Repo{Dir: repo}
	ctx := context.Background()
	sc := scanner(t, "zebrafish")
	extra := SourceExtra(ctx, sr, "master", sc)
	if c, ok := extra("internal/alpha/alpha.go", 4); !ok || !strings.Contains(c.Text, "Kettle") {
		t.Errorf("clean source lines not supplied: %v %+v", ok, c)
	}
	if _, ok := extra("internal/gamma/gamma.go", 4); ok {
		t.Error("source lines holding a password would be sent")
	}
	if _, ok := extra("no/such/file.go", 1); ok {
		t.Error("a file outside the tree supplied text")
	}
	if _, ok := SourceExtra(ctx, sr, "master", nil)("internal/alpha/alpha.go", 4); ok {
		t.Error("without a scanner unscanned text was supplied")
	}
	// through the pool: an unindexed symbol gets its scanned lines, a leaky one nothing
	idx := handIndex([]Chunk{{File: "other.go", Line: 1, End: 2, Kind: "code", Text: "x"}})
	s1 := []symbols.Result{
		{File: "internal/alpha/alpha.go", Line: 4, Source: "symbol"},
		{File: "internal/gamma/gamma.go", Line: 4, Source: "symbol"},
	}
	pool := BuildPool(idx, nil, s1, nil, 30, 30, extra)
	if len(pool) != 1 || pool[0].Index != -1 || pool[0].Chunk.File != "internal/alpha/alpha.go" {
		t.Errorf("pool: %+v", pool)
	}
}

func TestSearchMergedLabelAndFallback(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	idx := build(t, repo, f, nil, scanner(t), nil)
	o := symbols.Options{Repo: symbols.Repo{Dir: repo}, Rev: "master", IndexDir: t.TempDir(), K: 5, Scope: "code"}
	s := &Searcher{Open: f.opener(), Index: idx, Fetch: 50, Scanner: scanner(t)}
	out := s.SearchMerged(context.Background(), o, "kettle worker")
	if len(out.Results) == 0 {
		t.Fatalf("no results: %v", out.Notes)
	}
	for _, r := range out.Results {
		if r.Source != "merged" {
			t.Errorf("result labelled %q, want merged", r.Source)
		}
	}
	// the reranker is down: stage-1 answer with a note, grep-only hits stay unranked
	f.failWith = 500
	out = s.SearchMerged(context.Background(), o, "kettle worker")
	if len(out.Notes) == 0 || !strings.Contains(out.Notes[0], "merged search unavailable") || !strings.Contains(out.Notes[0], "stage-1") {
		t.Fatalf("no fallback note: %v", out.Notes)
	}
	if len(out.Results) == 0 {
		t.Fatal("the fallback printed nothing")
	}
	for _, r := range out.Results {
		if r.Source == "merged" || r.Source == "embed" {
			t.Errorf("fallback result labelled %q", r.Source)
		}
	}
	f.failWith = 0
}

func bandIndex() *Index {
	return handIndex([]Chunk{
		{File: "notes/plan.md", Line: 1, End: 5, Kind: "note", Title: "plan", Text: "kettle worker boils kettle worker boils"},
		{File: "internal/a/a_test.go", Line: 1, End: 5, Kind: "code", Title: "func TestA", Text: "kettle worker boils kettle worker"},
		{File: "app/src/api/a.test.ts", Line: 1, End: 5, Kind: "code", Title: "t", Text: "kettle worker boils kettle"},
		{File: "internal/a/a.go", Line: 1, End: 5, Kind: "code", Title: "func A", Text: "kettle boils"},
		{File: "internal/b/b.go", Line: 1, End: 5, Kind: "code", Title: "func B", Text: "worker boils"},
	})
}

func TestCodeFirstBands(t *testing.T) {
	cases := map[string]int{
		"internal/a/a.go": 0, "app/src/api/a.ts": 0, "app/client/src/main/A.kt": 0,
		"internal/a/a_test.go": 1, "app/src/api/a.test.ts": 1, "app/src/api/a.test.tsx": 1,
		"app/client/src/test/java/A.kt": 1, "app/src/__tests__/a.ts": 1,
		"docs/notes/45.md": 2, "briefs/x.md": 2,
	}
	for f, want := range cases {
		if got := Band(Hit{Chunk: Chunk{File: f, Kind: "code"}}); got != want {
			t.Errorf("%s: band %d, want %d", f, got, want)
		}
	}
	if Band(Hit{Chunk: Chunk{File: "triage", Kind: "note"}}) != 2 {
		t.Error("a note chunk is not in the notes band")
	}
	// stable inside a band, nothing dropped
	in := []Hit{
		{Chunk: Chunk{File: "n1.md", Kind: "note"}}, {Chunk: Chunk{File: "t1_test.go"}}, {Chunk: Chunk{File: "c1.go"}},
		{Chunk: Chunk{File: "c2.go"}}, {Chunk: Chunk{File: "t2_test.go"}}, {Chunk: Chunk{File: "n2.md", Kind: "doc"}},
	}
	var got []string
	for _, h := range CodeFirst(in) {
		got = append(got, h.Chunk.File)
	}
	if strings.Join(got, " ") != "c1.go c2.go t1_test.go t2_test.go n1.md n2.md" {
		t.Errorf("order: %v", got)
	}
}

func TestCodeFirstOrdersSearchAndCanBeSwitchedOff(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	idx := bandIndex()
	idx.Meta.DenyHash = scanner(t).Hash
	o := symbols.Options{Repo: symbols.Repo{Dir: repo}, Rev: "master", IndexDir: t.TempDir(), K: 8, Scope: "all"}
	files := func(s *Searcher) []string {
		out := s.SearchMerged(context.Background(), o, "kettle worker boils")
		var fs []string
		for _, r := range out.Results {
			if r.Source == "merged" {
				fs = append(fs, r.File)
			}
		}
		return fs
	}
	off := files(&Searcher{Open: f.opener(), Index: idx, Fetch: 50, Scanner: scanner(t)})
	ref, _ := MergedRank(context.Background(), NewClient(f.backend()), idx, "kettle worker boils", "all", nil, nil)
	var want []string
	for _, h := range Files(ref) {
		want = append(want, h.Chunk.File)
	}
	if len(off) != 5 || strings.Join(off, " ") != strings.Join(want, " ") || Band(Hit{Chunk: Chunk{File: off[0]}}) == 0 {
		t.Fatalf("pure rerank order not kept with code-first off: %v", off)
	}
	on := files(&Searcher{Open: f.opener(), Index: idx, Fetch: 50, Scanner: scanner(t), CodeFirst: true})
	if len(on) != 5 {
		t.Fatalf("code-first dropped files: %v", on)
	}
	for i, file := range on {
		b := Band(Hit{Chunk: Chunk{File: file, Kind: map[bool]string{true: "note", false: "code"}[strings.HasSuffix(file, ".md")]}})
		if i > 0 {
			prev := on[i-1]
			pb := Band(Hit{Chunk: Chunk{File: prev, Kind: map[bool]string{true: "note", false: "code"}[strings.HasSuffix(prev, ".md")]}})
			if pb > b {
				t.Errorf("a band-%d file %s sits before a band-%d file %s: %v", pb, prev, b, file, on)
			}
		}
	}
	if on[0] == "notes/plan.md" || on[len(on)-1] != "notes/plan.md" {
		t.Errorf("a note outranks code: %v", on)
	}
	// the eval hook honours the switch too
	ev := MergedFiles(NewClient(f.backend()), idx, true, func(context.Context, string) []symbols.Result { return nil }, nil, nil)(context.Background(), "kettle worker boils")
	if len(ev) != 4 || Band(Hit{Chunk: Chunk{File: ev[0]}}) != 0 || Band(Hit{Chunk: Chunk{File: ev[1]}}) != 0 || Band(Hit{Chunk: Chunk{File: ev[3]}}) != 1 {
		t.Errorf("MergedFiles code-first: %v", ev)
	}
	// the fallback is unchanged: reranker down, stage-1 answer, same note, no merged labels
	f.failWith = 500
	out := (&Searcher{Open: f.opener(), Index: idx, Fetch: 50, Scanner: scanner(t), CodeFirst: true}).SearchMerged(context.Background(), o, "kettle worker")
	if len(out.Notes) == 0 || !strings.Contains(out.Notes[0], "merged search unavailable") {
		t.Fatalf("fallback note changed: %v", out.Notes)
	}
	for _, r := range out.Results {
		if r.Source == "merged" {
			t.Errorf("fallback result labelled merged: %+v", r)
		}
	}
}

// A markdown heading the index dropped for a document-only deny word must not
// come back through the source-text path: markdown gets the document rules.
func TestSourceChunkUsesTheDocumentRulesForMarkdown(t *testing.T) {
	sc := scanner(t)
	if _, ok := sourceChunk(sc, "docs/notes/x.md", 1, []byte("# the docword heading\nbody text\n")); ok {
		t.Error("a markdown heading with a document-only deny word was returned")
	}
	if _, ok := sourceChunk(sc, "docs/notes/x.md", 1, []byte("# a clean heading\nbody text\n")); !ok {
		t.Error("a clean markdown heading was refused")
	}
	if _, ok := sourceChunk(sc, "internal/x.go", 1, []byte("// the docword comment\nfunc X() {}\n")); !ok {
		t.Error("code got the document rules")
	}
}
