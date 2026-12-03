package embed

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"foreman/symbols"
)

// BuildOptions configures one index build.
type BuildOptions struct {
	Repo      symbols.Repo
	Rev       string
	NotesRoot string // "" leaves the notes out
	Prev      *Index // the index to reuse from (nil, or ignored with Full)
	Full      bool
	Client    *Client
	Scanner   *Scanner
	Jobs      int // concurrent embedding requests
	Batch     int // chunks per request
	Log       io.Writer
	Now       func() time.Time
}

type source struct {
	path string // repo-relative, or the notes file's slash path
	kind string // code | doc | note
	lang string
	hash string
	data []byte
}

func (o *BuildOptions) logf(format string, a ...interface{}) {
	if o.Log != nil {
		fmt.Fprintf(o.Log, format+"\n", a...)
	}
}

func compatible(prev *Index, sc *Scanner) bool {
	return prev != nil && prev.Meta.Version == IndexVersion && prev.Meta.Model == Model &&
		prev.Meta.Chunker == ChunkerVersion && prev.Meta.DenyHash == sc.Hash
}

// cutVerdicts scans each text that was cut by bytes as one piece of text, so
// a secret that straddles a cut is not missed because each half looks clean:
// every piece of a text that trips it is dropped. The map is keyed by piece number; uncut chunks are not in it.
func cutVerdicts(sc *Scanner, chunks []Chunk, doc bool) map[int]string {
	whole := map[int]*strings.Builder{}
	title := map[int]string{}
	for _, c := range chunks {
		if c.piece == 0 {
			continue
		}
		if whole[c.piece] == nil {
			whole[c.piece] = &strings.Builder{}
			title[c.piece] = c.Title
		}
		whole[c.piece].WriteString(c.Text)
	}
	bad := map[int]string{}
	for p, b := range whole {
		if why := sc.Check(title[p]+"\n"+b.String(), doc); why != "" {
			bad[p] = why
		}
	}
	return bad
}

func noteHash(data []byte) string {
	h := sha256.Sum256(data)
	return hex.EncodeToString(h[:])
}

// ChunkSource splits one file by its language.
func ChunkSource(path, kind, lang string, data []byte) []Chunk {
	switch lang {
	case "go":
		return ChunkGo(path, data)
	case "ts", "kotlin":
		return ChunkCurly(path, data)
	}
	return ChunkMarkdown(path, kind, string(data))
}

type fresh struct {
	s      *source
	chunks []Chunk
	info   FileInfo
	start  int // first position in the flat chunk list
}

func (f *fresh) drop(why string) {
	f.info.Dropped++
	if f.info.Reasons == nil {
		f.info.Reasons = map[string]int{}
	}
	f.info.Reasons[why]++
}

// Build makes an index of the committed tree at o.Rev plus the notes. Files
// whose hash the previous index already holds are carried over without being
// embedded again; files no longer present, and the old chunks of changed
// files, are not carried. Every chunk passes the scanner before it can
// be sent; a chunk that trips it is dropped and counted.
func Build(ctx context.Context, o BuildOptions) (*Index, error) {
	if o.Scanner == nil {
		return nil, fmt.Errorf("no scanner: the index is never built without the secret gate")
	}
	if o.Jobs <= 0 {
		o.Jobs = 2
	}
	if o.Batch <= 0 {
		o.Batch = 8
	}
	if o.Now == nil {
		o.Now = time.Now
	}
	t0 := o.Now()
	rev := o.Rev
	if rev == "" {
		rev = "master"
	}
	commit, err := o.Repo.Resolve(ctx, rev)
	if err != nil {
		return nil, fmt.Errorf("resolve %s: %v", rev, err)
	}
	tree, err := o.Repo.Tree(ctx, rev)
	if err != nil {
		return nil, fmt.Errorf("list tree: %v", err)
	}
	prev := o.Prev
	if o.Full || !compatible(prev, o.Scanner) {
		if prev != nil && !o.Full {
			o.logf("previous index has another model, chunker, deny list or scan rules: full rebuild")
		}
		prev = nil
	}
	prevChunks := map[string][]int{}
	if prev != nil {
		for i, c := range prev.Chunks {
			prevChunks[c.File] = append(prevChunks[c.File], i)
		}
	}

	var srcs []*source
	var want []string // blob hashes to fetch
	byHash := map[string][]*source{}
	for p, h := range tree {
		if !symbols.Indexable(p) {
			continue
		}
		kind := "code"
		if symbols.IsDoc(p) {
			kind = "doc"
		}
		s := &source{path: p, kind: kind, lang: symbols.Lang(p), hash: h}
		srcs = append(srcs, s)
		if pi, ok := prevFile(prev, p); ok && pi.Hash == h {
			continue
		}
		if _, dup := byHash[h]; !dup {
			want = append(want, h)
		}
		byHash[h] = append(byHash[h], s)
	}
	if err := o.Repo.Blobs(ctx, want, func(h string, data []byte) {
		for _, s := range byHash[h] {
			s.data = data
		}
	}); err != nil {
		return nil, fmt.Errorf("read blobs: %v", err)
	}
	if o.NotesRoot != "" {
		files := symbols.NoteFiles(o.NotesRoot)
		more, _ := filepath.Glob(filepath.Join(o.NotesRoot, "morning*.md"))
		sort.Strings(more)
		files = append(files, more...)
		seen := map[string]bool{}
		for _, f := range files {
			p := filepath.ToSlash(f)
			if seen[p] {
				continue
			}
			seen[p] = true
			data, err := os.ReadFile(f)
			if err != nil {
				continue
			}
			s := &source{path: p, kind: "note", lang: "md", hash: noteHash(data)}
			if pi, ok := prevFile(prev, p); !ok || pi.Hash != s.hash {
				s.data = data
			}
			srcs = append(srcs, s)
		}
	}
	sort.Slice(srcs, func(i, j int) bool { return srcs[i].path < srcs[j].path })

	// chunk and scan what changed
	var news []*fresh
	freshOf := map[string]*fresh{}
	var flat []*Chunk
	for _, s := range srcs {
		if s.data == nil {
			continue
		}
		f := &fresh{s: s, info: FileInfo{Hash: s.hash, Kind: s.kind}, start: len(flat)}
		chunks := ChunkSource(s.path, s.kind, s.lang, s.data)
		cutBad := cutVerdicts(o.Scanner, chunks, s.kind != "code")
		for _, c := range chunks {
			why := cutBad[c.piece]
			if why == "" {
				why = o.Scanner.Check(c.Title+"\n"+c.Text, s.kind != "code")
			}
			if why != "" {
				f.drop(why)
				continue
			}
			c.Kind = s.kind
			f.chunks = append(f.chunks, c)
		}
		for i := range f.chunks {
			flat = append(flat, &f.chunks[i])
		}
		news = append(news, f)
		freshOf[s.path] = f
	}
	o.logf("%d files to embed (%d chunks), %d files reused", len(news), len(flat), len(srcs)-len(news))

	// embed in batches, o.Jobs at a time
	type job struct{ a, b int }
	vecOf := make([][]float32, len(flat))
	failed := make([]bool, len(flat))
	var tokens, done int64
	var firstErr error
	var mu sync.Mutex
	ch := make(chan job)
	var wg sync.WaitGroup
	cctx, cancel := context.WithCancel(ctx)
	defer cancel()
	for w := 0; w < o.Jobs; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := range ch {
				if cctx.Err() != nil {
					continue
				}
				texts := make([]string, 0, j.b-j.a)
				for i := j.a; i < j.b; i++ {
					texts = append(texts, DocText(*flat[i]))
				}
				vs, tok, bad, err := embedSafe(cctx, o.Client, texts)
				if err != nil {
					mu.Lock()
					if firstErr == nil {
						firstErr = err
					}
					mu.Unlock()
					cancel()
					continue
				}
				for k := range vs {
					vecOf[j.a+k] = vs[k]
					failed[j.a+k] = bad[k]
				}
				atomic.AddInt64(&tokens, int64(tok))
				n := atomic.AddInt64(&done, int64(j.b-j.a))
				if (n/int64(o.Batch))%25 == 0 {
					o.logf("embedded %d/%d chunks, %d tokens, %s", n, len(flat), atomic.LoadInt64(&tokens), o.Now().Sub(t0).Round(time.Second))
				}
			}
		}()
	}
	for a := 0; a < len(flat); a += o.Batch {
		b := a + o.Batch
		if b > len(flat) {
			b = len(flat)
		}
		ch <- job{a, b}
	}
	close(ch)
	wg.Wait()
	if firstErr != nil {
		return nil, fmt.Errorf("embedding stopped: %v (no index was written)", firstErr)
	}
	if ctx.Err() != nil {
		return nil, fmt.Errorf("embedding interrupted (no index was written)")
	}
	// When any text was refused, a plain probe tells a server set up wrong (a
	// model name it does not serve, a gateway answering a bad or expired key with
	// 400, part way through the build or from the start) from texts it cannot
	// take: the first stops the build instead of writing a thinned index; the
	// second drops the refused texts.
	refused := 0
	for _, b := range failed {
		if b {
			refused++
		}
	}
	if refused > 0 {
		pctx, pcancel := context.WithTimeout(ctx, 150*time.Second)
		_, _, perr := o.Client.Embed(pctx, []string{"probe"})
		pcancel()
		if ctx.Err() != nil {
			return nil, fmt.Errorf("embedding interrupted (no index was written)")
		}
		if perr != nil {
			return nil, fmt.Errorf("embedding stopped: the server refused %d of %d texts and a plain probe then failed (%v); check its model, route and key (no index was written)", refused, len(flat), perr)
		}
	}
	if refused*2 > len(flat) {
		// most texts refused even cut to 1200 bytes: often a context or batch size set smaller than a chunk
		o.logf("warning: the server refused %d of %d new texts (dropped as embed-failed); check its context and batch size", refused, len(flat))
	}

	// assemble in file order
	idx := &Index{Meta: Meta{
		Version: IndexVersion, Model: Model, Chunker: ChunkerVersion, DenyHash: o.Scanner.Hash,
		Rev: rev, Commit: commit, Files: map[string]FileInfo{},
	}}
	dim := 0
	if prev != nil {
		dim = prev.Meta.Dim
	}
	for _, v := range vecOf {
		if v != nil {
			dim = len(v)
			break
		}
	}
	idx.Meta.Dim = dim
	for _, s := range srcs {
		if f, ok := freshOf[s.path]; ok {
			kept := 0
			for i := range f.chunks {
				p := f.start + i
				if failed[p] || vecOf[p] == nil {
					f.drop("embed-failed")
					continue
				}
				idx.Chunks = append(idx.Chunks, f.chunks[i])
				idx.Vectors = append(idx.Vectors, vecOf[p]...)
				kept++
			}
			f.info.Chunks = kept
			idx.Meta.Files[s.path] = f.info
			idx.Meta.Embedded++
			continue
		}
		pi, _ := prevFile(prev, s.path)
		for _, ci := range prevChunks[s.path] {
			idx.Chunks = append(idx.Chunks, prev.Chunks[ci])
			idx.Vectors = append(idx.Vectors, prev.Vec(ci)...)
		}
		idx.Meta.Files[s.path] = pi
		idx.Meta.Reused++
	}
	if len(idx.Vectors) != len(idx.Chunks)*dim {
		return nil, fmt.Errorf("internal: vector count does not match chunk count")
	}
	idx.Meta.Dropped = map[string]map[string]int{}
	for _, fi := range idx.Meta.Files {
		for r, n := range fi.Reasons {
			if idx.Meta.Dropped[fi.Kind] == nil {
				idx.Meta.Dropped[fi.Kind] = map[string]int{}
			}
			idx.Meta.Dropped[fi.Kind][r] += n
		}
	}
	idx.Meta.Chunks = len(idx.Chunks)
	idx.Meta.Tokens = int(tokens)
	idx.Meta.Built = o.Now()
	idx.Meta.Seconds = idx.Meta.Built.Sub(t0).Seconds()
	return idx, nil
}

func prevFile(prev *Index, p string) (FileInfo, bool) {
	if prev == nil {
		return FileInfo{}, false
	}
	fi, ok := prev.Meta.Files[p]
	return fi, ok
}

// contentRefusal reports whether err is the server refusing the texts
// themselves (400, 413 or 422), which a smaller batch can get past. A refused
// key (401, 403), a missing route (404) or a rate limit (429) is not.
func contentRefusal(err error) bool {
	var code int
	if _, e := fmt.Sscanf(err.Error(), "server answered %d:", &code); e != nil {
		return false
	}
	return code == 400 || code == 413 || code == 422
}

// embedSafe embeds texts; when the server refuses a batch for its content
// (contentRefusal) it splits the batch, and a single text it still refuses is
// cut once and then marked bad. Anything else (unreachable, timeout, a refused
// key, a rate limit, 5xx) is returned as an error so the build stops instead
// of silently thinning the index.
func embedSafe(ctx context.Context, c *Client, texts []string) ([][]float32, int, []bool, error) {
	rctx, cancel := context.WithTimeout(ctx, 150*time.Second)
	vs, tok, err := c.Embed(rctx, texts)
	cancel()
	if err == nil {
		return vs, tok, make([]bool, len(texts)), nil
	}
	if ctx.Err() != nil || !contentRefusal(err) {
		return nil, 0, nil, err
	}
	if len(texts) > 1 {
		m := len(texts) / 2
		v1, t1, b1, e1 := embedSafe(ctx, c, texts[:m])
		if e1 != nil {
			return nil, 0, nil, e1
		}
		v2, t2, b2, e2 := embedSafe(ctx, c, texts[m:])
		if e2 != nil {
			return nil, 0, nil, e2
		}
		return append(v1, v2...), t1 + t2, append(b1, b2...), nil
	}
	t := texts[0]
	if len(t) > 1200 {
		cut := 1200
		for cut > 0 && t[cut]&0xC0 == 0x80 {
			cut--
		}
		return embedSafe(ctx, c, []string{t[:cut]})
	}
	return [][]float32{nil}, 0, []bool{true}, nil
}
