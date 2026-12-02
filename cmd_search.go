package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"sort"
	"strings"
	"time"

	"foreman/config"
	"foreman/embed"
	"foreman/symbols"
)

// Built-in defaults, used when no foreman config was read or it leaves the key
// out; the config's repoRoot, indexDir and notesRoot hold this machine's paths.
const (
	defaultRepo     = "."
	defaultIndexDir = "./.foreman-index"
	defaultNotes    = "./notes"
)

func init() {
	Register(Command{Name: "symbols", Summary: "symbols build: index the committed tree's definitions and callers", Run: runSymbols})
	Register(Command{Name: "search", Summary: "search \"<question>\": where in the code, docs or notes (symbol map + grep)", Run: runSearch})
}

func runSymbols(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 || args[0] != "build" {
		fmt.Fprintln(stderr, "usage: foreman symbols build [-repo DIR] [-rev master] [-out DIR]")
		return 2
	}
	fs := flag.NewFlagSet("symbols build", flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	repo := fs.String("repo", defaultRepo, "repository (read through git only)")
	rev := fs.String("rev", "master", "revision to index")
	out := fs.String("out", defaultIndexDir, "index folder")
	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}
	cfg := foremanConfig(*cfgPath, stderr)
	useConfig(fs, cfg, map[string]string{"repo": cfg.RepoRoot, "out": cfg.IndexDir})
	t0 := time.Now()
	path, idx, err := symbols.Build(context.Background(), symbols.BuildOptions{
		Repo: *repo, Rev: *rev, OutDir: *out,
		TSModule: cfg.TSModule, // the config's tsModule; empty leaves TypeScript out
	})
	if err != nil {
		fmt.Fprintf(stderr, "symbols build: %v\n", err)
		return 1
	}
	for _, n := range idx.Notes {
		fmt.Fprintf(stderr, "note: %s\n", n)
	}
	fmt.Fprintf(stdout, "indexed %s: %d files, %d symbols, %d callee names, %d parse errors in %s -> %s\n",
		idx.Rev12(), len(idx.Files), len(idx.Symbols), len(idx.Callers), idx.ParseErrors, time.Since(t0).Round(time.Millisecond), path)
	return 0
}

func runSearch(args []string, stdout, stderr io.Writer) int {
	if code, ok := runSearchSub(args, stdout, stderr); ok {
		return code
	}
	fs := flag.NewFlagSet("search", flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	repo := fs.String("repo", defaultRepo, "repository (read through git only)")
	rev := fs.String("rev", "master", "revision grep searches")
	idxDir := fs.String("index", defaultIndexDir, "index folder")
	notes := fs.String("notes", defaultNotes, "notes root")
	k := fs.Int("k", 8, "results to print")
	scope := fs.String("scope", "all", "code|docs|notes|all")
	eval := fs.String("eval", "", "run the questions in this file through grep alone and through search")
	noEmbed := fs.Bool("no-embed", false, "skip the embedding search (stage 1 only)")
	merged := fs.Bool("merged", true, "use the merged shortlist (embedding + symbols + grep, one rerank); false = embedding top 50 only")
	codeFirst := fs.Bool("codefirst", false, "order reranked files code first, then tests, then notes (default off: it lost on the fresh question set)")
	host := fs.String("host", defaultModelHost, "ssh alias of the model machine")
	// Flags may follow the question: split them out.
	var flags, rest []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if strings.HasPrefix(a, "-") && len(a) > 1 {
			flags = append(flags, a)
			if !strings.Contains(a, "=") && i+1 < len(args) && a != "-h" {
				flags = append(flags, args[i+1])
				i++
			}
		} else {
			rest = append(rest, a)
		}
	}
	if err := fs.Parse(flags); err != nil {
		return 2
	}
	cfg := foremanConfig(*cfgPath, stderr)
	useConfig(fs, cfg, map[string]string{"repo": cfg.RepoRoot, "index": cfg.IndexDir, "notes": cfg.NotesRoot, "host": cfg.ModelHost})
	switch *scope {
	case "code", "docs", "notes", "all":
	default:
		fmt.Fprintf(stderr, "search: unknown scope %q\n", *scope)
		return 2
	}
	o := symbols.Options{Repo: symbols.Repo{Dir: *repo}, Rev: *rev, IndexDir: *idxDir, K: *k, Scope: *scope, NotesRoot: *notes}
	var took []time.Duration
	if *eval != "" {
		if !*noEmbed {
			if es, why := embedSearcher(cfg, *idxDir, *host); es != nil {
				octx, ocancel := context.WithTimeout(context.Background(), 20*time.Second)
				b, err := es.Open(octx)
				ocancel()
				if err != nil {
					fmt.Fprintf(stderr, "search -eval: no embedding column: %v\n", err)
				} else {
					defer b.Close()
					o.EmbedRank = embed.RankFiles(embed.NewClient(b), es.Index, 50, *codeFirst)
					if idx, _, lerr := symbols.LoadNewest(o.IndexDir); lerr == nil {
						o.Index = idx
					}
					sc := loadScanner(cfg, stderr)
					so := o
					so.K, so.Scope, so.NotesRoot = 300, "code", ""
					stage1 := func(ctx context.Context, q string) []symbols.Result {
						return symbols.Search(ctx, so, q).Results
					}
					o.MergedRank = embed.MergedFiles(embed.NewClient(b), es.Index, *codeFirst, stage1,
						embed.SourceExtra(context.Background(), o.Repo, o.Rev, sc), func(d time.Duration) { took = append(took, d) })
				}
			} else {
				fmt.Fprintf(stderr, "search -eval: no embedding column: %s\n", why)
			}
		}
		if _, err := symbols.Eval(context.Background(), o, *eval, stdout); err != nil {
			fmt.Fprintf(stderr, "search -eval: %v\n", err)
			return 1
		}
		if len(took) > 0 {
			sort.Slice(took, func(i, j int) bool { return took[i] < took[j] })
			fmt.Fprintf(stdout, "merged query time over %d questions: median %s, worst %s\n", len(took), took[len(took)/2].Round(time.Millisecond), took[len(took)-1].Round(time.Millisecond))
		}
		return 0
	}
	if len(rest) == 0 {
		fmt.Fprintln(stderr, "usage: foreman search \"<question>\" [-k 8] [-scope code|docs|notes|all]")
		return 2
	}
	var out symbols.Output
	var es *embed.Searcher
	why := "disabled"
	if !*noEmbed {
		es, why = embedSearcher(cfg, *idxDir, *host)
	}
	if es != nil {
		es.CodeFirst = *codeFirst
		if *merged {
			out = es.SearchMerged(context.Background(), o, strings.Join(rest, " "))
		} else {
			out = es.Search(context.Background(), o, strings.Join(rest, " "))
		}
	} else {
		out = symbols.Search(context.Background(), o, strings.Join(rest, " "))
		if !*noEmbed {
			out.Notes = append([]string{"no embedding index (" + why + "): stage-1 symbol+grep results"}, out.Notes...)
		}
	}
	for _, n := range out.Notes {
		fmt.Fprintf(stdout, "note: %s\n", n)
	}
	for _, r := range out.Results {
		fmt.Fprintln(stdout, r.Format())
	}
	if len(out.Results) == 0 {
		fmt.Fprintln(stdout, "no results")
	}
	return 0
}
