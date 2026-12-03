package embed

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"hash/fnv"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"foreman/symbols"
)

const testKey = "k3yK3YTESTKEY0123456789abcdefABCD"

// fake is a loopback embedding + rerank server.
type fake struct {
	srv      *httptest.Server
	calls    int64
	inputs   int64
	mu       sync.Mutex
	texts    []string
	delay    time.Duration
	failWith int    // HTTP status to answer with (0 = work)
	refuse   string // a batch holding a text with this in it is answered 400 (a content refusal)
	// refuseProbe: the build's plain probe text is answered 400 too (a key gone bad part way through)
	refuseProbe bool
}

func bow(s string) []float32 {
	v := make([]float32, 16)
	for _, w := range strings.Fields(strings.ToLower(s)) {
		w = strings.Trim(w, ".,:;(){}\"'`")
		if len(w) < 3 {
			continue
		}
		h := fnv.New32a()
		h.Write([]byte(w))
		v[h.Sum32()%16]++
	}
	return v
}

func newFake(t *testing.T) *fake {
	f := &fake{}
	mux := http.NewServeMux()
	auth := func(w http.ResponseWriter, r *http.Request) bool {
		if r.Header.Get("Authorization") != "Bearer "+testKey {
			http.Error(w, "unauthorized", 401)
			return false
		}
		if f.failWith != 0 {
			// an unfriendly server that echoes the credentials back
			http.Error(w, "boom "+r.Header.Get("Authorization")+" at 192.0.2.3", f.failWith)
			return false
		}
		if f.delay > 0 {
			time.Sleep(f.delay)
		}
		return true
	}
	mux.HandleFunc("/v1/embeddings", func(w http.ResponseWriter, r *http.Request) {
		if !auth(w, r) {
			return
		}
		var in struct {
			Input []string `json:"input"`
		}
		json.NewDecoder(r.Body).Decode(&in)
		for _, s := range in.Input {
			if f.refuse != "" && strings.Contains(s, f.refuse) || f.refuseProbe && s == "probe" {
				http.Error(w, "input refused", 400)
				return
			}
		}
		atomic.AddInt64(&f.calls, 1)
		atomic.AddInt64(&f.inputs, int64(len(in.Input)))
		f.mu.Lock()
		f.texts = append(f.texts, in.Input...)
		f.mu.Unlock()
		type d struct {
			Index     int       `json:"index"`
			Embedding []float32 `json:"embedding"`
		}
		var out struct {
			Data  []d `json:"data"`
			Usage struct {
				P int `json:"prompt_tokens"`
			} `json:"usage"`
		}
		for i, s := range in.Input {
			out.Data = append(out.Data, d{i, bow(s)})
			out.Usage.P += len(strings.Fields(s))
		}
		json.NewEncoder(w).Encode(out)
	})
	mux.HandleFunc("/v1/rerank", func(w http.ResponseWriter, r *http.Request) {
		if !auth(w, r) {
			return
		}
		var in struct {
			Query string   `json:"query"`
			Docs  []string `json:"documents"`
		}
		json.NewDecoder(r.Body).Decode(&in)
		type res struct {
			Index int     `json:"index"`
			Score float64 `json:"relevance_score"`
		}
		var out struct {
			Results []res `json:"results"`
		}
		for i, dtext := range in.Docs {
			n := 0.0
			for _, q := range strings.Fields(strings.ToLower(in.Query)) {
				if len(q) > 3 && strings.Contains(strings.ToLower(dtext), q) {
					n++
				}
			}
			out.Results = append(out.Results, res{i, n})
		}
		json.NewEncoder(w).Encode(out)
	})
	f.srv = httptest.NewServer(mux)
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fake) backend() *Backend {
	return &Backend{EmbedURL: f.srv.URL, RerankURL: f.srv.URL, Key: testKey}
}

func (f *fake) opener() Opener {
	return func(ctx context.Context) (*Backend, error) { return f.backend(), nil }
}

// scanner builds a scanner over temp deny lists of our own. The common list
// always holds one word no test text uses, since an empty list is refused.
func scanner(t *testing.T, words ...string) *Scanner {
	dir := t.TempDir()
	a := filepath.Join(dir, "deny.txt")
	b := filepath.Join(dir, "deny-doc.txt")
	os.WriteFile(a, []byte("# comment\nqqunusedword\n"+strings.Join(words, "\n")+"\n"), 0o644)
	os.WriteFile(b, []byte("docword\n"), 0o644)
	s, err := NewScanner(a, b)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// ---- scanner: each secret shape is dropped

func TestScannerDropsEachShape(t *testing.T) {
	s := scanner(t, "zebrafish")
	pem := "-----BEGIN " + "PRIVATE KEY-----\nabc"
	jwt := "eyJhbGciOiJI" + ".eyJzdWIiOiIx" + ".abcDEF_123"
	hex40 := strings.Repeat("a1", 20)
	b64 := "Zm9vYmFyYmF6cXV4" + "QUJDREVGR0hJSktM" + "TU5PUA=="
	cases := map[string]string{
		"pem":    pem,
		"jwt":    "token is " + jwt,
		"quoted": `password = "hunter2xyz"`,
		"hexrun": "commit " + hex40 + " here",
		"b64run": "blob " + b64,
		"email":  "mail alice@example.org now",
		"ipv4":   "host 203.0.113.17 is up",
		"ipv6":   "addr 2001:db8:0:0:0:0:0:1 up",
		"ipv6c":  "addr fe80::1ff:fe23:4567:890a up",
		"prefix": "use ghp_" + strings.Repeat("A1b2", 6),
		"deny":   "a Zebrafish swims",
		"bearer": "Authorization: Bearer " + strings.Repeat("Ab1", 8),
	}
	for name, text := range cases {
		if why := s.Check(text, false); why == "" {
			t.Errorf("%s: not dropped", name)
		}
	}
	if s.Check("docword here", false) != "" {
		t.Error("document-only word dropped from code")
	}
	if s.Check("docword here", true) == "" {
		t.Error("document-only word kept in a document")
	}
}

func TestScannerKeepsCleanChunk(t *testing.T) {
	s := scanner(t, "zebrafish")
	clean := "func Open(ctx context.Context) error {\n\tkeyLength := 32\n\ttokenCount := 3\n\treturn nil\n}\n// see internal/app/notify.go and the Foo-Bar-Baz-Qux path"
	if why := s.Check(clean, false); why != "" {
		t.Errorf("clean chunk dropped: %s", why)
	}
}

func TestScannerFailsClosed(t *testing.T) {
	if _, err := NewScanner(filepath.Join(t.TempDir(), "nope.txt"), filepath.Join(t.TempDir(), "nope2.txt")); err == nil {
		t.Fatal("a missing deny list must be an error")
	}
	if _, err := Build(context.Background(), BuildOptions{}); err == nil {
		t.Fatal("build without a scanner must refuse")
	}
	dir := t.TempDir()
	empty, doc := filepath.Join(dir, "deny.txt"), filepath.Join(dir, "deny-doc.txt")
	os.WriteFile(empty, []byte("# only a comment\n\n"), 0o644)
	os.WriteFile(doc, []byte("docword\n"), 0o644)
	if _, err := NewScanner(empty, doc); err == nil {
		t.Fatal("a deny list with no words must be an error")
	}
}

// Go's \b sees only ASCII word characters: a deny word whose first or last
// letter is not ASCII, or that starts or ends with punctuation, must still be
// caught.
func TestScannerDenyWordsWithNonASCIIOrPunctuationEdges(t *testing.T) {
	s := scanner(t, "café", "Zoë", "Ærø", "東京", "C++", ".acme")
	for _, text := range []string{"visit café today", "ask Zoë now", "ærø harbour", "in 東京 today", "a C++ build", "mail at x.acme now", "CAFÉ open"} {
		if s.Check(text, false) == "" {
			t.Errorf("%q: deny word not caught", text)
		}
	}
	// ASCII edges keep whole-word matching.
	s = scanner(t, "zebrafish")
	if s.Check("zebrafishes", false) != "" || s.Check("a zebrafish.", false) == "" {
		t.Error("an ASCII deny word must still match whole words only")
	}
}

// ---- git fixture

func git(t *testing.T, dir string, args ...string) string {
	c := exec.Command("git", append([]string{"-C", dir, "-c", "user.name=t", "-c", "user.email=t@t.invalid", "-c", "commit.gpgsign=false"}, args...)...)
	out, err := c.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func writeRepoFile(t *testing.T, dir, rel, text string) {
	p := filepath.Join(dir, filepath.FromSlash(rel))
	os.MkdirAll(filepath.Dir(p), 0o755)
	if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

func fixtureRepo(t *testing.T) string {
	dir := t.TempDir()
	git(t, dir, "init", "-q", "-b", "master")
	writeRepoFile(t, dir, "internal/alpha/alpha.go", "package alpha\n\n// Kettle boils the queue worker.\nfunc Kettle() string { return \"boil\" }\n")
	writeRepoFile(t, dir, "internal/beta/beta.go", "package beta\n\n// Ferry opens a ferry to the harbour host.\nfunc Ferry() string { return \"ferry\" }\n")
	writeRepoFile(t, dir, "internal/gamma/gamma.go", "package gamma\n\n// Leaky holds a secret.\nfunc Leaky() string { return \"password = \\\"hunter2xyz\\\"\" }\n")
	writeRepoFile(t, dir, "docs/notes/10-plan.md", "# Plan\n\n## Kettle\n\nThe kettle wakes the harbour host.\n")
	git(t, dir, "add", "-A")
	git(t, dir, "commit", "-q", "-m", "one")
	return dir
}

func build(t *testing.T, repo string, f *fake, prev *Index, sc *Scanner, log *bytes.Buffer) *Index {
	t.Helper()
	o := BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Prev: prev, Client: NewClient(f.backend()), Scanner: sc, Jobs: 2, Batch: 2}
	if log != nil {
		o.Log = log
	}
	idx, err := Build(context.Background(), o)
	if err != nil {
		t.Fatal(err)
	}
	return idx
}

func files(idx *Index) map[string]int {
	m := map[string]int{}
	for _, c := range idx.Chunks {
		m[c.File]++
	}
	return m
}

func TestBuildDropsLeakyChunkAndCounts(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	idx := build(t, repo, f, nil, scanner(t, "zebrafish"), nil)
	got := files(idx)
	if got["internal/gamma/gamma.go"] != 0 {
		t.Errorf("the chunk holding a password reached the index: %v", got)
	}
	if got["internal/alpha/alpha.go"] == 0 || got["docs/notes/10-plan.md"] == 0 {
		t.Errorf("clean files missing: %v", got)
	}
	if n := idx.Meta.Dropped["code"][ReasonNamed]; n == 0 {
		t.Errorf("drop not counted per source: %v", idx.Meta.Dropped)
	}
	for _, s := range f.texts {
		if strings.Contains(s, "hunter2xyz") {
			t.Fatal("a dropped chunk was sent to the server")
		}
	}
}

// ---- atomic swap: save keeps one generation

func TestSaveSwapsAtomicallyAndKeepsOneGeneration(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	sc := scanner(t)
	dir := t.TempDir()
	idx1 := build(t, repo, f, nil, sc, nil)
	p1, err := Save(dir, idx1)
	if err != nil {
		t.Fatal(err)
	}
	// a half-built generation and a failed build leave the old index in place
	os.MkdirAll(filepath.Join(dir, "embed-20990101-000000.tmp-123"), 0o755)
	f.failWith = 500
	if _, err := Build(context.Background(), BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Client: NewClient(f.backend()), Scanner: sc, Full: true}); err == nil {
		t.Fatal("a build against a failing server must fail")
	}
	// a refused key or a rate limit stops the build too; only a content refusal (400, 413, 422) marks chunks bad
	for _, code := range []int{401, 403, 404, 429} {
		f.failWith = code
		if _, err := Build(context.Background(), BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Client: NewClient(f.backend()), Scanner: sc, Full: true}); err == nil {
			t.Fatalf("a build against a server answering %d must fail, not thin the index", code)
		}
	}
	// a server that refuses every text and a plain probe (400) is set up wrong, not reading bad content: the build stops
	f.failWith = 400
	if _, err := Build(context.Background(), BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Client: NewClient(f.backend()), Scanner: sc, Full: true}); err == nil || !strings.Contains(err.Error(), "probe then failed") {
		t.Fatalf("a server refusing every text (400) must stop the build: %v", err)
	}
	f.failWith = 0
	// every text refused for its content (each holds a path's "/") but the probe answered: they are dropped, no error
	f.refuse = "/"
	var warn bytes.Buffer
	empty, err := Build(context.Background(), BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Client: NewClient(f.backend()), Scanner: sc, Full: true, Log: &warn})
	f.refuse = ""
	if err != nil || len(empty.Chunks) != 0 || !strings.Contains(warn.String(), "warning: the server refused") {
		t.Fatalf("every text refused but the probe answered: want every chunk dropped, a warning and no error, got %v; log %q", err, warn.String())
	}
	// one text refused for its content is dropped and the rest are embedded
	f.refuse = "Ferry opens"
	var quiet bytes.Buffer
	thin, err := Build(context.Background(), BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Client: NewClient(f.backend()), Scanner: sc, Full: true, Batch: 2, Jobs: 1, Log: &quiet})
	f.refuse = ""
	if err != nil {
		t.Fatalf("one refused text stopped the build: %v", err)
	}
	if strings.Contains(quiet.String(), "warning: the server refused") {
		t.Fatalf("one refused text of several warned as if most were: %q", quiet.String())
	}
	if got := files(thin); got["internal/beta/beta.go"] != 0 || got["internal/alpha/alpha.go"] == 0 || thin.Meta.Dropped["code"]["embed-failed"] != 1 {
		t.Fatalf("one refused text: want beta dropped (embed-failed 1) and alpha kept, got %v %v", got, thin.Meta.Dropped)
	}
	// some texts refused and the probe refused too (a key gone bad part way through): the build stops, nothing thinned
	f.refuse, f.refuseProbe = "Ferry opens", true
	_, err = Build(context.Background(), BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Client: NewClient(f.backend()), Scanner: sc, Full: true, Batch: 2, Jobs: 1})
	f.refuse, f.refuseProbe = "", false
	if err == nil || !strings.Contains(err.Error(), "probe then failed") {
		t.Fatalf("part of the texts and the probe refused: want the build stopped, got %v", err)
	}
	cur, err := Load(dir)
	if err != nil {
		t.Fatal(err)
	}
	if cur.Dir != p1 || len(cur.Chunks) != len(idx1.Chunks) {
		t.Fatalf("a failed build changed the live index: %s vs %s", cur.Dir, p1)
	}
	idx2 := build(t, repo, f, nil, sc, nil)
	idx2.Meta.Built = idx1.Meta.Built.Add(time.Hour)
	p2, err := Save(dir, idx2)
	if err != nil {
		t.Fatal(err)
	}
	idx3 := build(t, repo, f, nil, sc, nil)
	idx3.Meta.Built = idx1.Meta.Built.Add(2 * time.Hour)
	p3, err := Save(dir, idx3)
	if err != nil {
		t.Fatal(err)
	}
	cur, _ = Load(dir)
	if cur.Dir != p3 {
		t.Fatal("CURRENT does not point at the newest generation")
	}
	if _, err := os.Stat(p2); err != nil {
		t.Error("the previous generation was not kept")
	}
	if _, err := os.Stat(p1); err == nil {
		t.Error("an older generation was not pruned")
	}
}

// ---- incremental: deleted and changed chunks are dropped

func TestIncrementalDropsDeletedAndChangedChunks(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	sc := scanner(t)
	idx1 := build(t, repo, f, nil, sc, nil)
	before := atomic.LoadInt64(&f.inputs)
	if files(idx1)["internal/beta/beta.go"] == 0 {
		t.Fatal("fixture: beta missing")
	}
	// delete beta, change alpha, leave the docs alone
	git(t, repo, "rm", "-q", "internal/beta/beta.go")
	writeRepoFile(t, repo, "internal/alpha/alpha.go", "package alpha\n\n// Kettle now boils twice.\nfunc Kettle() string { return \"boil boil\" }\n")
	git(t, repo, "add", "-A")
	git(t, repo, "commit", "-q", "-m", "two")
	f.mu.Lock()
	f.texts = nil
	f.mu.Unlock()
	idx2 := build(t, repo, f, idx1, sc, nil)
	got := files(idx2)
	if got["internal/beta/beta.go"] != 0 {
		t.Error("the deleted file's chunks are still in the index")
	}
	for _, c := range idx2.Chunks {
		if c.File == "internal/alpha/alpha.go" && strings.Contains(c.Text, "return \"boil\"") {
			t.Error("the changed file's old chunk is still in the index")
		}
	}
	if idx2.Meta.Reused == 0 || idx2.Meta.Embedded != 1 {
		t.Errorf("reused %d embedded %d, want the docs and gamma reused and only alpha embedded", idx2.Meta.Reused, idx2.Meta.Embedded)
	}
	for _, s := range f.texts {
		if !strings.HasPrefix(s, "internal/alpha/alpha.go\n") {
			t.Errorf("an unchanged file was embedded again: %.40q", s)
		}
	}
	if atomic.LoadInt64(&f.inputs) == before {
		t.Error("the changed file was not embedded")
	}
	// an index from another deny list is not reused
	idx3 := build(t, repo, f, idx2, scanner(t, "otherword"), nil)
	if idx3.Meta.Reused != 0 {
		t.Error("an index built under another deny list was reused")
	}
}

// ---- search: embed label, grep fallback stays unranked

func TestSearchEmbedLabelAndGrepStaysUnranked(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	idx := build(t, repo, f, nil, scanner(t), nil)
	s := &Searcher{Open: f.opener(), Index: idx, Fetch: 50, Scanner: scanner(t)}
	o := symbols.Options{Repo: symbols.Repo{Dir: repo}, Rev: "master", IndexDir: t.TempDir(), K: 3, Scope: "code"}
	out := s.Search(context.Background(), o, "ferry harbour host")
	if len(out.Results) == 0 || out.Results[0].Source != "embed" || out.Results[0].File != "internal/beta/beta.go" {
		t.Fatalf("results: %+v notes %v", out.Results, out.Notes)
	}
	if !strings.Contains(out.Results[0].Format(), "[embed]") {
		t.Error("result is not labelled embed")
	}
	for _, r := range out.Results {
		if r.Source != "embed" && r.Source != "unranked grep" {
			t.Errorf("unexpected label %q", r.Source)
		}
	}
}

func TestSearchFallsBackAfterBudget(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	idx := build(t, repo, f, nil, scanner(t), nil)
	f.delay = 2 * time.Second
	s := &Searcher{Open: f.opener(), Index: idx, Fetch: 50, Budget: 300 * time.Millisecond, Scanner: scanner(t)}
	o := symbols.Options{Repo: symbols.Repo{Dir: repo}, Rev: "master", IndexDir: t.TempDir(), K: 5, Scope: "code"}
	t0 := time.Now()
	out := s.Search(context.Background(), o, "kettle worker")
	if time.Since(t0) > 5*time.Second {
		t.Fatal("the call did not give up")
	}
	if len(out.Notes) == 0 || !strings.Contains(out.Notes[0], "did not finish") || !strings.Contains(out.Notes[0], "stage-1") {
		t.Fatalf("no fallback note: %v", out.Notes)
	}
	if len(out.Results) == 0 {
		t.Fatal("the fallback printed nothing")
	}
	for _, r := range out.Results {
		if r.Source == "embed" {
			t.Error("a fallback result is labelled embed")
		}
	}
	f.delay = 0
}

func TestSearchWithoutIndexFallsBack(t *testing.T) {
	repo := fixtureRepo(t)
	sc := scanner(t)
	s := &Searcher{Open: func(ctx context.Context) (*Backend, error) { return nil, fmt.Errorf("could not reach the model host") }, Index: &Index{Meta: Meta{DenyHash: sc.Hash}}, Scanner: sc}
	o := symbols.Options{Repo: symbols.Repo{Dir: repo}, Rev: "master", IndexDir: t.TempDir(), K: 5, Scope: "code"}
	out := s.Search(context.Background(), o, "kettle worker")
	if len(out.Notes) == 0 || !strings.Contains(out.Notes[0], "unavailable") {
		t.Fatalf("notes: %v", out.Notes)
	}
}

// Nothing goes to the model host (stored chunks included) without a scanner,
// with deny-word lists other than the index's, or for a question that trips
// the scan; the stage-1 answer is given instead, naming only the reason.
func TestSearchSendsNothingWithoutMatchingListsOrForADeniedQuestion(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	idx := build(t, repo, f, nil, scanner(t), nil)
	o := symbols.Options{Repo: symbols.Repo{Dir: repo}, Rev: "master", IndexDir: t.TempDir(), K: 3, Scope: "code"}
	cases := []struct {
		name, q, note string
		sc            *Scanner
	}{
		{"no scanner", "ferry harbour host", "no deny-word scanner", nil},
		{"lists changed", "ferry harbour host", "scan rules changed since the index was built", scanner(t, "zebrafish")},
		{"question denied", "ferry harbour docword", "the question trips", scanner(t)},
		{"question secret", "ferry harbour at 203.0.113.9", "the question trips", scanner(t)},
	}
	for _, c := range cases {
		for _, merged := range []bool{false, true} {
			opened := false
			s := &Searcher{Open: func(ctx context.Context) (*Backend, error) { opened = true; return f.opener()(ctx) }, Index: idx, Fetch: 50, Scanner: c.sc}
			var out symbols.Output
			if merged {
				out = s.SearchMerged(context.Background(), o, c.q)
			} else {
				out = s.Search(context.Background(), o, c.q)
			}
			if opened {
				t.Errorf("%s (merged %v): the model host was opened", c.name, merged)
			}
			if len(out.Notes) == 0 || !strings.Contains(out.Notes[0], c.note) || !strings.Contains(out.Notes[0], "skipped") {
				t.Errorf("%s (merged %v): notes %v", c.name, merged, out.Notes)
			}
			for _, r := range out.Results {
				if r.Source == "embed" || r.Source == "merged" {
					t.Errorf("%s (merged %v): an embedding result came back", c.name, merged)
				}
			}
		}
	}
	// the matching lists and a clean question do reach the model host
	s := &Searcher{Open: f.opener(), Index: idx, Fetch: 50, Scanner: scanner(t)}
	if out := s.Search(context.Background(), o, "ferry harbour host"); len(out.Results) == 0 || out.Results[0].Source != "embed" {
		t.Fatalf("a clean question with matching lists was not embedded: %v", out.Notes)
	}
}

// ---- the key never leaks

func TestKeyNeverAppears(t *testing.T) {
	repo := fixtureRepo(t)
	f := newFake(t)
	sc := scanner(t)
	var log bytes.Buffer
	dir := t.TempDir()
	idx := build(t, repo, f, nil, sc, &log)
	if _, err := Save(dir, idx); err != nil {
		t.Fatal(err)
	}
	// files of the index
	filepath.Walk(dir, func(p string, info os.FileInfo, err error) error {
		if err == nil && !info.IsDir() {
			data, _ := os.ReadFile(p)
			if bytes.Contains(data, []byte(testKey)) {
				t.Errorf("the key is in %s", filepath.Base(p))
			}
		}
		return nil
	})
	// the build log
	if strings.Contains(log.String(), testKey) {
		t.Error("the key is in the build log")
	}
	// errors from an unfriendly server, and the fallback note
	f.failWith = 500
	c := NewClient(f.backend())
	_, _, err := c.Embed(context.Background(), []string{"x"})
	if err == nil || strings.Contains(err.Error(), testKey) || strings.Contains(err.Error(), "192.0.2.3") {
		t.Errorf("embed error leaks: %v", err)
	}
	_, err = c.Rerank(context.Background(), "q", []string{"d"}, 1)
	if err == nil || strings.Contains(err.Error(), testKey) {
		t.Errorf("rerank error leaks: %v", err)
	}
	s := &Searcher{Open: f.opener(), Index: idx, Fetch: 50, Scanner: sc}
	o := symbols.Options{Repo: symbols.Repo{Dir: repo}, Rev: "master", IndexDir: t.TempDir(), K: 5, Scope: "code"}
	out := s.Search(context.Background(), o, "kettle")
	for _, n := range out.Notes {
		if strings.Contains(n, testKey) || strings.Contains(n, "192.0.2.3") {
			t.Errorf("note leaks: %s", n)
		}
	}
	// a build that dies on the server's answer
	_, err = Build(context.Background(), BuildOptions{Repo: symbols.Repo{Dir: repo}, Rev: "master", Client: NewClient(f.backend()), Scanner: sc})
	if err == nil || strings.Contains(err.Error(), testKey) {
		t.Errorf("build error leaks: %v", err)
	}
	if got := Redact("x "+testKey+" y 192.0.2.1", testKey); strings.Contains(got, testKey) || strings.Contains(got, "192.0.2.1") {
		t.Errorf("Redact left %q", got)
	}
}

// ---- chunker

func TestChunkers(t *testing.T) {
	var sb strings.Builder
	sb.WriteString("package p\n\n")
	for i := 0; i < 40; i++ {
		fmt.Fprintf(&sb, "// F%d does a thing.\nfunc F%d() int {\n\treturn %d + 1000000000 + 2000000000\n}\n\n", i, i, i)
	}
	cs := ChunkGo("a.go", []byte(sb.String()))
	if len(cs) < 3 {
		t.Fatalf("a long file made %d chunks", len(cs))
	}
	for _, c := range cs {
		if len(c.Text) > maxChunkByte || c.Line < 1 || c.End < c.Line {
			t.Errorf("bad chunk %d-%d (%d bytes)", c.Line, c.End, len(c.Text))
		}
	}
	md := ChunkMarkdown("a.md", "doc", "intro\n\n# One\n\ntext\n\n```\n# not a heading\n```\n\n## Two\n\nmore\n")
	var titles []string
	for _, c := range md {
		titles = append(titles, c.Title)
	}
	if strings.Contains(strings.Join(titles, "|"), "not a heading") {
		t.Errorf("a fenced line became a heading: %v", titles)
	}
	ts := ChunkCurly("a.ts", []byte("import x from 'y'\n\nexport function a() {\n  return 1\n}\n\nexport const b = 2\n"))
	if len(ts) == 0 {
		t.Error("no ts chunks")
	}
}

func TestLongTokenRunRefinement(t *testing.T) {
	s := scanner(t, "zebrafish")
	pass := []string{
		"func TestLongTokenRunA1ExampleSessionAloneIsRefused(t *testing.T) {}",
		"func TestLongTokenRunB3ExampleTargetGetsBackupBeforeRemoval(t *testing.T) {}",
		"name := " + strings.Repeat("snake_case_", 3) + "name_ok_here",
	}
	for _, p := range pass {
		if why := s.Check(p, false); why != "" {
			t.Errorf("name dropped (%s): %.40s", why, p)
		}
	}
	flag := map[string]string{
		"hex40":   "x " + strings.Repeat("a1", 20),
		"b64":     "x " + strings.Repeat("Zm9v", 10) + "+Q==",
		"mixed":   "x aZ3kP9qL0mX7vB2nR8tY4wE6uI1oA5sD",
		"segment": "x some_long_" + "abcdef123456ghijkl_tail_words_more_x",
	}
	for n, p := range flag {
		if s.Check(p, false) != ReasonRun {
			t.Errorf("%s: not flagged as long-token-run", n)
		}
	}
}

func TestNamedSecretCodeVersusDoc(t *testing.T) {
	s := scanner(t, "zebrafish")
	codeFlag := []string{`apiKey = "abcd1234efgh"`, `token: 'abcdefgh'`, "secret := `longliteral`"}
	for _, c := range codeFlag {
		if s.Check(c, false) != ReasonNamed {
			t.Errorf("code literal kept: %s", c)
		}
	}
	codePass := []string{`privateKey := ecdh.GenerateKey(rand.Reader)`, `key: keyFor(x)`, `token = tokenValue1234`, `password = "short"`}
	for _, c := range codePass {
		if why := s.Check(c, false); why != "" {
			t.Errorf("code expression dropped (%s): %s", why, c)
		}
	}
	for _, d := range []string{"export API_KEY=abcd1234efgh", `token: "abcd"`} {
		if s.Check(d, true) != ReasonNamed {
			t.Errorf("doc kept: %s", d)
		}
	}
}

func TestContentRefusalCodes(t *testing.T) {
	// only a refusal of the texts themselves splits a batch; anything else stops the build
	for code, want := range map[int]bool{400: true, 413: true, 422: true, 401: false, 403: false, 404: false, 408: false, 429: false, 500: false, 503: false} {
		if got := contentRefusal(fmt.Errorf("server answered %d: x", code)); got != want {
			t.Errorf("contentRefusal(%d) = %v, want %v", code, got, want)
		}
	}
	if contentRefusal(fmt.Errorf("dial tcp: connection refused")) {
		t.Error("a network error read as a content refusal")
	}
}
