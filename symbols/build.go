package symbols

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

//go:embed tsindex.js
var tsHelper []byte

// IndexVersion is bumped when the JSON shape changes.
const IndexVersion = 1

// CallerInfo is the caller index entry of one callee name.
type CallerInfo struct {
	N     int      `json:"n"`
	Sites []string `json:"sites,omitempty"` // first few file:line
}

// Index is the symbol map of one committed tree.
type Index struct {
	Version     int                   `json:"version"`
	Rev         string                `json:"rev"`
	Commit      string                `json:"commit"`
	Built       time.Time             `json:"built"`
	Files       map[string]string     `json:"files"` // path -> blob hash
	Symbols     []Symbol              `json:"symbols"`
	Callers     map[string]CallerInfo `json:"callers"`
	ParseErrors int                   `json:"parseErrors"`
	Notes       []string              `json:"notes,omitempty"`
}

// Rev12 is the short commit used in file names and result lines.
func (x *Index) Rev12() string {
	if len(x.Commit) > 12 {
		return x.Commit[:12]
	}
	return x.Commit
}

// BuildOptions configures Build.
type BuildOptions struct {
	Repo   string // repo directory (read through git only)
	Rev    string
	OutDir string
	Now    func() time.Time
	// TSModule is the absolute path of typescript.js; "" skips TypeScript.
	TSModule string
}

func checkRev(rev string) error {
	if rev == "" || strings.HasPrefix(rev, "-") || strings.ContainsAny(rev, " \t\r\n\x00") {
		return fmt.Errorf("bad revision %q", rev)
	}
	return nil
}

// Build reads the committed tree at Rev, indexes the allowlisted files and
// writes symbols-<rev12>.json atomically into OutDir.
func Build(ctx context.Context, o BuildOptions) (string, *Index, error) {
	if err := checkRev(o.Rev); err != nil {
		return "", nil, err
	}
	now := o.Now
	if now == nil {
		now = time.Now
	}
	repo := Repo{Dir: o.Repo}
	commit, err := repo.Resolve(ctx, o.Rev)
	if err != nil {
		return "", nil, err
	}
	tree, err := repo.Tree(ctx, commit)
	if err != nil {
		return "", nil, err
	}
	idx := &Index{Version: IndexVersion, Rev: o.Rev, Commit: commit, Built: now().UTC(), Files: map[string]string{}, Callers: map[string]CallerInfo{}}
	byHash := map[string][]string{}
	var paths []string
	for p, h := range tree {
		if Indexable(p) {
			idx.Files[p] = h
			byHash[h] = append(byHash[h], p)
			paths = append(paths, p)
		}
	}
	sort.Strings(paths)
	var hashes []string
	for h := range byHash {
		hashes = append(hashes, h)
	}
	sort.Strings(hashes)

	type tsFile struct {
		Path    string `json:"path"`
		Content string `json:"content"`
	}
	var tsFiles []tsFile
	var calls []Call
	err = repo.Blobs(ctx, hashes, func(h string, data []byte) {
		for _, p := range byHash[h] {
			switch Lang(p) {
			case "go":
				s, c, perr := ParseGo(p, data)
				if perr != nil {
					idx.ParseErrors++
				}
				idx.Symbols = append(idx.Symbols, s...)
				calls = append(calls, c...)
			case "kotlin":
				idx.Symbols = append(idx.Symbols, ParseKotlin(p, data)...)
			case "md":
				idx.Symbols = append(idx.Symbols, ParseMarkdown(p, data)...)
			case "ts":
				tsFiles = append(tsFiles, tsFile{p, string(data)})
			}
		}
	})
	if err != nil {
		return "", nil, err
	}
	if len(tsFiles) > 0 {
		if o.TSModule == "" {
			idx.Notes = append(idx.Notes, "TypeScript skipped: the config key tsModule (the path of typescript.js) is not set")
		} else if s, c, err := runTS(ctx, o.TSModule, tsFiles); err != nil {
			idx.Notes = append(idx.Notes, "TypeScript skipped: "+err.Error())
		} else {
			idx.Symbols = append(idx.Symbols, s...)
			calls = append(calls, c...)
		}
	}
	sort.SliceStable(idx.Symbols, func(i, j int) bool {
		a, b := idx.Symbols[i], idx.Symbols[j]
		if a.File != b.File {
			return a.File < b.File
		}
		return a.Line < b.Line
	})
	for _, c := range calls {
		ci := idx.Callers[c.Name]
		ci.N++
		if len(ci.Sites) < 5 {
			ci.Sites = append(ci.Sites, fmt.Sprintf("%s:%d", c.File, c.Line))
		}
		idx.Callers[c.Name] = ci
	}
	data, err := json.Marshal(idx)
	if err != nil {
		return "", nil, err
	}
	out := filepath.Join(o.OutDir, "symbols-"+idx.Rev12()+".json")
	if err := WriteAtomic(out, data); err != nil {
		return "", nil, err
	}
	return out, idx, nil
}

func runTS(ctx context.Context, module string, files interface{}) ([]Symbol, []Call, error) {
	if _, err := os.Stat(module); err != nil {
		return nil, nil, fmt.Errorf("typescript module not found")
	}
	dir, err := os.MkdirTemp("", "foreman-ts-")
	if err != nil {
		return nil, nil, err
	}
	defer os.RemoveAll(dir)
	js := filepath.Join(dir, "tsindex.js")
	if err := os.WriteFile(js, tsHelper, 0o600); err != nil {
		return nil, nil, err
	}
	in, err := json.Marshal(map[string]interface{}{"files": files})
	if err != nil {
		return nil, nil, err
	}
	c := exec.CommandContext(ctx, "node", js, module)
	c.Stdin = bytes.NewReader(in)
	var stderr bytes.Buffer
	c.Stderr = &stderr
	out, err := c.Output()
	if err != nil {
		msg := strings.TrimSpace(stderr.String())
		if len(msg) > 200 {
			msg = msg[:200]
		}
		return nil, nil, fmt.Errorf("node: %v %s", err, msg)
	}
	var res struct {
		Symbols []Symbol `json:"symbols"`
		Calls   []Call   `json:"calls"`
	}
	if err := json.Unmarshal(out, &res); err != nil {
		return nil, nil, err
	}
	return res.Symbols, res.Calls, nil
}

// WriteAtomic writes data to a temp file beside path and renames it into
// place: a stopped or failed write never leaves a half-new file.
func WriteAtomic(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), filepath.Base(path)+".tmp-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	_, werr := f.Write(data)
	if werr == nil {
		werr = f.Sync()
	}
	cerr := f.Close()
	if werr == nil {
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

// LoadNewest reads the newest symbols-*.json of dir by modification time.
func LoadNewest(dir string) (*Index, string, error) {
	ents, err := filepath.Glob(filepath.Join(dir, "symbols-*.json"))
	if err != nil || len(ents) == 0 {
		return nil, "", fmt.Errorf("no symbol index in %s", dir)
	}
	var best string
	var bt time.Time
	for _, e := range ents {
		if st, err := os.Stat(e); err == nil && (best == "" || st.ModTime().After(bt)) {
			best, bt = e, st.ModTime()
		}
	}
	data, err := os.ReadFile(best)
	if err != nil {
		return nil, "", err
	}
	var idx Index
	if err := json.Unmarshal(data, &idx); err != nil {
		return nil, "", fmt.Errorf("%s: %v", best, err)
	}
	if idx.Version != IndexVersion {
		return nil, "", fmt.Errorf("%s: index version %d, want %d", best, idx.Version, IndexVersion)
	}
	return &idx, best, nil
}
