package embed

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// IndexVersion is bumped when the stored shape changes.
const IndexVersion = 1

// Model names the embedding model, part of the index identity: the config's
// embedModel key holds the machine's, and this is the neutral default when the
// config leaves it out. It is a variable so a command can set it from the
// config; changing the name makes an existing index incompatible, so the next
// "search index" re-embeds it.
var Model = "qwen3-embedding-0.6b"

// FileInfo is what the index remembers of one source file.
type FileInfo struct {
	Hash    string `json:"hash"` // git blob hash, or sha256 hex of a note file
	Kind    string `json:"kind"` // code | doc | note
	Chunks  int    `json:"chunks"`
	Dropped int    `json:"dropped"`
	// Reasons counts the dropped chunks by rule name (never by text).
	Reasons map[string]int `json:"reasons,omitempty"`
}

// Meta is the index's identity and bookkeeping.
type Meta struct {
	Version  int                       `json:"version"`
	Model    string                    `json:"model"`
	Dim      int                       `json:"dim"`
	Chunker  int                       `json:"chunker"`
	DenyHash string                    `json:"denyHash"`
	Rev      string                    `json:"rev"`
	Commit   string                    `json:"commit"`
	Built    time.Time                 `json:"built"`
	Seconds  float64                   `json:"seconds"`
	Tokens   int                       `json:"tokens"` // prompt tokens embedded by this build
	Chunks   int                       `json:"chunks"`
	Files    map[string]FileInfo       `json:"files"`
	Dropped  map[string]map[string]int `json:"dropped"` // source (code|doc|note) -> reason -> count
	Reused   int                       `json:"reused"`  // files carried over unchanged
	Embedded int                       `json:"embedded"`
}

// Commit12 is the short commit shown in results.
func (m *Meta) Commit12() string {
	if len(m.Commit) > 12 {
		return m.Commit[:12]
	}
	return m.Commit
}

// Index is a loaded index: chunks and their unit vectors, in file order.
type Index struct {
	Meta    Meta
	Chunks  []Chunk
	Vectors []float32 // len(Chunks)*Meta.Dim
	Dir     string
}

// Vec returns chunk i's vector.
func (x *Index) Vec(i int) []float32 { return x.Vectors[i*x.Meta.Dim : (i+1)*x.Meta.Dim] }

const currentFile = "CURRENT-embed"

// Save writes idx into a new generation folder under dir and then points
// CURRENT-embed at it with an atomic rename: a stopped or failed build
// leaves the previous index untouched. Older generations beyond the previous
// one are removed afterwards.
func Save(dir string, idx *Index) (string, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	name := "embed-" + idx.Meta.Built.UTC().Format("20060102-150405")
	if len(idx.Meta.Commit) >= 8 {
		name += "-" + idx.Meta.Commit[:8]
	}
	tmp, err := os.MkdirTemp(dir, name+".tmp-")
	if err != nil {
		return "", err
	}
	ok := false
	defer func() {
		if !ok {
			os.RemoveAll(tmp)
		}
	}()
	idx.Meta.Chunks = len(idx.Chunks)
	if err := writeJSON(filepath.Join(tmp, "meta.json"), idx.Meta); err != nil {
		return "", err
	}
	if err := writeChunks(filepath.Join(tmp, "chunks.jsonl"), idx.Chunks); err != nil {
		return "", err
	}
	if err := writeVectors(filepath.Join(tmp, "vectors.bin"), idx.Vectors); err != nil {
		return "", err
	}
	final := filepath.Join(dir, name)
	if _, err := os.Stat(final); err == nil {
		final += "-b"
	}
	if err := os.Rename(tmp, final); err != nil {
		return "", err
	}
	ok = true
	if err := writeAtomic(filepath.Join(dir, currentFile), []byte(filepath.Base(final)+"\n")); err != nil {
		return "", err
	}
	pruneGenerations(dir, filepath.Base(final))
	return final, nil
}

func pruneGenerations(dir, current string) {
	ents, _ := filepath.Glob(filepath.Join(dir, "embed-*"))
	var gens []string
	for _, e := range ents {
		b := filepath.Base(e)
		if strings.Contains(b, ".tmp-") {
			continue
		}
		if st, err := os.Stat(e); err == nil && st.IsDir() {
			gens = append(gens, b)
		}
	}
	sort.Strings(gens) // names start with a timestamp
	keep := map[string]bool{current: true}
	for i := len(gens) - 1; i >= 0 && len(keep) < 2; i-- {
		keep[gens[i]] = true
	}
	for _, g := range gens {
		if !keep[g] {
			os.RemoveAll(filepath.Join(dir, g))
		}
	}
}

func writeAtomic(path string, data []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	_, werr := f.Write(data)
	if werr == nil {
		werr = f.Sync()
	}
	if cerr := f.Close(); werr == nil {
		werr = cerr
	}
	if werr != nil {
		os.Remove(tmp)
		return werr
	}
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return err
	}
	return nil
}

func writeJSON(path string, v interface{}) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

func writeChunks(path string, cs []Chunk) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	w := bufio.NewWriterSize(f, 1<<20)
	enc := json.NewEncoder(w)
	for i := range cs {
		if err := enc.Encode(&cs[i]); err != nil {
			f.Close()
			return err
		}
	}
	if err := w.Flush(); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

func writeVectors(path string, v []float32) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	w := bufio.NewWriterSize(f, 1<<20)
	var b [4]byte
	for _, x := range v {
		binary.LittleEndian.PutUint32(b[:], math.Float32bits(x))
		if _, err := w.Write(b[:]); err != nil {
			f.Close()
			return err
		}
	}
	if err := w.Flush(); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// Load reads the index CURRENT-embed points at.
func Load(dir string) (*Index, error) {
	cur, err := os.ReadFile(filepath.Join(dir, currentFile))
	if err != nil {
		return nil, fmt.Errorf("no embedding index in %s", dir)
	}
	name := strings.TrimSpace(string(cur))
	if name == "" || strings.ContainsAny(name, `/\`) || strings.Contains(name, "..") {
		return nil, fmt.Errorf("embedding index pointer is bad")
	}
	gen := filepath.Join(dir, name)
	idx := &Index{Dir: gen}
	data, err := os.ReadFile(filepath.Join(gen, "meta.json"))
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(data, &idx.Meta); err != nil {
		return nil, fmt.Errorf("embedding index meta unreadable")
	}
	if idx.Meta.Version != IndexVersion || idx.Meta.Dim <= 0 {
		return nil, fmt.Errorf("embedding index version %d, want %d", idx.Meta.Version, IndexVersion)
	}
	f, err := os.Open(filepath.Join(gen, "chunks.jsonl"))
	if err != nil {
		return nil, err
	}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 8<<20)
	for sc.Scan() {
		var c Chunk
		if err := json.Unmarshal(sc.Bytes(), &c); err != nil {
			f.Close()
			return nil, fmt.Errorf("embedding index chunk unreadable")
		}
		idx.Chunks = append(idx.Chunks, c)
	}
	f.Close()
	if err := sc.Err(); err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(filepath.Join(gen, "vectors.bin"))
	if err != nil {
		return nil, err
	}
	want := len(idx.Chunks) * idx.Meta.Dim * 4
	if len(raw) != want {
		return nil, fmt.Errorf("embedding index vectors have %d bytes, want %d", len(raw), want)
	}
	idx.Vectors = make([]float32, len(raw)/4)
	for i := range idx.Vectors {
		idx.Vectors[i] = math.Float32frombits(binary.LittleEndian.Uint32(raw[i*4:]))
	}
	return idx, nil
}
