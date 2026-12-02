package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"foreman/config"
	"foreman/embed"
	"foreman/symbols"
)

const (
	// defaultModelHost is the ssh alias used when no foreman config was read;
	// its modelHost key holds the real one.
	defaultModelHost = "example-host"
	// defaultBenchFile is where "search bench" appends its results when no
	// foreman config was read: bench.md next to the index folder. The config's
	// benchFile key holds the real one; it defaults to the same place.
	defaultBenchFile = defaultIndexDir + "/bench.md"
)

// foremanConfig loads the foreman config for the machine-specific defaults of
// the search, symbols and embed commands. A config that cannot be read is not
// an error here: the commands run on config.Defaults() (the defaults the config
// package applies to a file, such as the deny-word list paths), so a grep-only
// search works without any config. The config's model, corpus and allowlist
// keys are applied to their packages here, once, so every command that loads
// the config gets them.
func foremanConfig(path string, stderr io.Writer) *config.Config {
	c, err := config.Load(path)
	if err != nil {
		fmt.Fprintf(stderr, "note: %v; using the commands' built-in defaults\n", err)
		c = config.Defaults()
	}
	applyConfig(c)
	return c
}

// applyConfig sets the package-level settings the config holds: the embedding
// model name, the corpus name, the symbols allowlist and deny list and the
// notes globs. An empty value leaves the package's own default.
func applyConfig(c *config.Config) {
	if c.EmbedModel != "" {
		embed.Model = c.EmbedModel
	}
	if c.CorpusName != "" {
		embed.CorpusName = c.CorpusName
	}
	symbols.SetRoots(c.SymbolsRoots)
	symbols.SetDeny(c.SymbolsDeny)
	symbols.SetNotesGlobs(c.NotesGlobs)
}

// useConfig sets every named flag the command line did not set to the config's
// value for it, so a bare `foreman search "q"` gets this machine's paths and
// model host. An empty config value leaves the flag's built-in default.
func useConfig(fs *flag.FlagSet, c *config.Config, vals map[string]string) {
	set := map[string]bool{}
	fs.Visit(func(f *flag.Flag) { set[f.Name] = true })
	for name, v := range vals {
		if v == "" || set[name] {
			continue
		}
		_ = fs.Set(name, v)
	}
}

// pairOf builds the model pair from the config. host is the ssh alias the
// command line settled on (whose default the config already filled in).
func pairOf(c *config.Config, host string) embed.PairOpts {
	if host == "" {
		host = defaultModelHost
	}
	return embed.PairOpts{
		Host: host, EmbedPort: c.EmbedPort, RerankPort: c.RerankPort, KeyFile: c.KeyFile,
		EmbedModelFile: c.EmbedModelFile, RerankModelFile: c.RerankModelFile,
		ServerExe: c.ServerExe, ModelRoot: c.ModelRoot, SkipGameCheck: c.SkipGameCheck, MaxCardUsedGB: c.MaxCardUsedGB,
	}
}

// runSearchSub handles "search serve|index|bench". ok is false when the
// arguments are an ordinary question.
func runSearchSub(args []string, stdout, stderr io.Writer) (code int, ok bool) {
	if len(args) == 0 {
		return 0, false
	}
	switch args[0] {
	case "serve":
		if len(args) > 2 || (len(args) == 2 && args[1] != "start" && args[1] != "status" && args[1] != "stop") {
			return 0, false
		}
		mode := "status"
		if len(args) == 2 {
			mode = args[1]
		}
		return runServe(mode, stdout, stderr), true
	case "index", "bench":
		for _, a := range args[1:] {
			if !strings.HasPrefix(a, "-") && !isFlagValue(args, a) {
				return 0, false
			}
		}
		if args[0] == "index" {
			return runIndex(args[1:], stdout, stderr), true
		}
		return runBench(args[1:], stdout, stderr), true
	}
	return 0, false
}

func isFlagValue(args []string, a string) bool {
	for i := 1; i < len(args); i++ {
		if args[i] == a && i > 0 && strings.HasPrefix(args[i-1], "-") && !strings.Contains(args[i-1], "=") {
			return true
		}
	}
	return false
}

func runServe(mode string, stdout, stderr io.Writer) int {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	cfg := foremanConfig(config.DefaultPath, stderr) // "search serve" takes no flags
	p := pairOf(cfg, cfg.ModelHost)
	out, code, err := p.Run(ctx, mode)
	if err != nil {
		fmt.Fprintf(stderr, "search serve %s: %v\n", mode, err)
		return 1
	}
	fmt.Fprintln(stdout, out)
	return code
}

func loadScanner(c *config.Config, stderr io.Writer) *embed.Scanner {
	sc, err := embed.NewScanner(c.DenywordsPath, c.DenywordsDocPath)
	if err != nil {
		fmt.Fprintf(stderr, "search: %v\n", err)
		return nil
	}
	return sc
}

func runIndex(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("search index", flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	repo := fs.String("repo", defaultRepo, "repository (read through git only)")
	rev := fs.String("rev", "master", "revision to index")
	dir := fs.String("index", defaultIndexDir, "index folder")
	notes := fs.String("notes", defaultNotes, "notes root")
	full := fs.Bool("full", false, "re-embed everything")
	jobs := fs.Int("j", 2, "concurrent embedding requests")
	batch := fs.Int("batch", 8, "chunks per request")
	host := fs.String("host", defaultModelHost, "ssh alias of the model machine")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	cfg := foremanConfig(*cfgPath, stderr)
	useConfig(fs, cfg, map[string]string{"repo": cfg.RepoRoot, "index": cfg.IndexDir, "notes": cfg.NotesRoot, "host": cfg.ModelHost})
	sc := loadScanner(cfg, stderr)
	if sc == nil {
		return 1
	}
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	open := pairOf(cfg, *host).Open()
	octx, ocancel := context.WithTimeout(ctx, 20*time.Second)
	b, err := open(octx)
	ocancel()
	if err != nil {
		fmt.Fprintf(stderr, "search index: %v\n", err)
		return 1
	}
	defer b.Close()
	prev, _ := embed.Load(*dir)
	idx, err := embed.Build(ctx, embed.BuildOptions{
		Repo: symbols.Repo{Dir: *repo}, Rev: *rev, NotesRoot: *notes, Prev: prev, Full: *full,
		Client: embed.NewClient(b), Scanner: sc, Jobs: *jobs, Batch: *batch, Log: stderr,
	})
	if err != nil {
		fmt.Fprintf(stderr, "search index: %v\n", err)
		return 1
	}
	path, err := embed.Save(*dir, idx)
	if err != nil {
		fmt.Fprintf(stderr, "search index: %v\n", err)
		return 1
	}
	var size int64
	ents, _ := os.ReadDir(path)
	for _, e := range ents {
		if fi, err := e.Info(); err == nil {
			size += fi.Size()
		}
	}
	m := idx.Meta
	fmt.Fprintf(stdout, "indexed %s: %d chunks from %d files (%d files embedded, %d reused), %d tokens, %.0f s, %.1f MB -> %s\n",
		m.Commit12(), m.Chunks, len(m.Files), m.Embedded, m.Reused, m.Tokens, m.Seconds, float64(size)/1e6, filepath.Base(path))
	var kinds []string
	for k := range m.Dropped {
		kinds = append(kinds, k)
	}
	sort.Strings(kinds)
	for _, k := range kinds {
		var rs []string
		total := 0
		for r, n := range m.Dropped[k] {
			rs = append(rs, fmt.Sprintf("%s %d", r, n))
			total += n
		}
		sort.Strings(rs)
		fmt.Fprintf(stdout, "dropped %-5s %d chunks: %s\n", k, total, strings.Join(rs, ", "))
	}
	return 0
}

func runBench(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("search bench", flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	repo := fs.String("repo", defaultRepo, "repository (read through git only)")
	rev := fs.String("rev", "master", "revision to sample")
	out := fs.String("out", defaultBenchFile, "results file (appended): default bench.md in the index folder, or the config's benchFile")
	n := fs.Int("n", 96, "sample chunks")
	jobs := fs.Int("j", 2, "concurrent embedding requests")
	batch := fs.Int("batch", 8, "chunks per request")
	host := fs.String("host", defaultModelHost, "ssh alias of the model machine")
	label := fs.String("label", "", "text for the heading of this run")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	cfg := foremanConfig(*cfgPath, stderr)
	useConfig(fs, cfg, map[string]string{"repo": cfg.RepoRoot, "host": cfg.ModelHost, "out": cfg.BenchFile})
	p := pairOf(cfg, *host)
	sc := loadScanner(cfg, stderr)
	if sc == nil {
		return 1
	}
	ctx := context.Background()
	status, _, err := p.Run(ctx, "status")
	if err != nil {
		fmt.Fprintf(stderr, "search bench: %v\n", err)
		return 1
	}
	sample, err := benchSample(ctx, symbols.Repo{Dir: *repo}, *rev, sc, *n)
	if err != nil {
		fmt.Fprintf(stderr, "search bench: %v\n", err)
		return 1
	}
	open := p.Open()
	octx, ocancel := context.WithTimeout(ctx, 20*time.Second)
	b, err := open(octx)
	ocancel()
	if err != nil {
		fmt.Fprintf(stderr, "search bench: %v\n", err)
		return 1
	}
	defer b.Close()
	res, err := embed.Bench(ctx, embed.NewClient(b), sample, *jobs, *batch, 5)
	if err != nil {
		fmt.Fprintf(stderr, "search bench: %v\n", err)
		return 1
	}
	after, _, _ := p.Run(ctx, "status")
	var sb strings.Builder
	fmt.Fprintf(&sb, "\n## Run %s %s\n\n", time.Now().Format("2006-01-02 15:04"), *label)
	fmt.Fprintf(&sb, "Settings: -c %d -np %d -ub %d, embed jobs %d, batch %d chunks, %d sample chunks.\n\n", embed.PairCtx, embed.PairNp, embed.PairUb, res.Jobs, res.Batch, res.Chunks)
	fmt.Fprintf(&sb, "- embedding: %d prompt tokens in %.1f s = %.0f tokens/s (%.1f chunks/s)\n", res.Tokens, res.EmbedSeconds, res.TokensPerSec, res.ChunksPerSec)
	fmt.Fprintf(&sb, "- one query (embed + rerank of 50), 5 runs, ms: %v, median %d\n", res.QueryMS, res.MedianQueryMS())
	fmt.Fprintf(&sb, "- rerank alone, ms: %v\n\n", res.RerankMS)
	fmt.Fprintf(&sb, "Model host before the run:\n\n```\n%s\n```\n\nModel host after the run:\n\n```\n%s\n```\n", status, after)
	if err := os.MkdirAll(filepath.Dir(*out), 0o755); err == nil {
		if f, err := os.OpenFile(*out, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644); err == nil {
			f.WriteString(sb.String())
			f.Close()
		}
	}
	fmt.Fprint(stdout, sb.String())
	return 0
}

// benchSample takes chunks from the first Go files of the tree that pass the
// scanner, so the sample looks like real index input.
func benchSample(ctx context.Context, repo symbols.Repo, rev string, sc *embed.Scanner, n int) ([]embed.Chunk, error) {
	tree, err := repo.Tree(ctx, rev)
	if err != nil {
		return nil, err
	}
	var paths []string
	for p := range tree {
		if symbols.Indexable(p) && symbols.Lang(p) == "go" {
			paths = append(paths, p)
		}
	}
	sort.Strings(paths)
	var hashes []string
	for i := 0; i < len(paths) && i < 60; i += 1 {
		hashes = append(hashes, tree[paths[i]])
	}
	nameOf := map[string]string{}
	for _, p := range paths[:len(hashes)] {
		nameOf[tree[p]] = p
	}
	var out []embed.Chunk
	err = repo.Blobs(ctx, hashes, func(h string, data []byte) {
		for _, c := range embed.ChunkGo(nameOf[h], data) {
			if len(out) < n && sc.Check(c.Title+"\n"+c.Text, false) == "" {
				c.Kind = "code"
				out = append(out, c)
			}
		}
	})
	return out, err
}

// embedSearcher loads the embedding index; ok is false when there is none.
func embedSearcher(c *config.Config, dir, host string) (*embed.Searcher, string) {
	idx, err := embed.Load(dir)
	if err != nil {
		return nil, err.Error()
	}
	return &embed.Searcher{Open: pairOf(c, host).Open(), Index: idx, Fetch: 50, Budget: 10 * time.Second, Scanner: loadScanner(c, io.Discard)}, ""
}
