package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"

	"foreman/config"
	"foreman/land"
	"foreman/slots"
)

func init() {
	Register(Command{Name: "land", Summary: "land commits in a scratch worktree, build, vet, test, and write a verdict", Run: runLand})
}

// landUsage is the help text. The -only choices are the config's suite names,
// so the tool does not list one project's suites in its own text.
func landUsage(suiteNames []string) string {
	only := "suite1,suite2"
	if len(suiteNames) > 0 {
		only = strings.Join(suiteNames, ",")
	}
	return `usage:
  foreman land baseline [-config F] [-rev COMMIT]
  foreman land run -label L [-config F] [-base COMMIT] [-only ` + only + `] [-keep] [-dry-run] REF...
exit codes (run): 0 clean, 1 NEW failures, 2 build/vet failed, 3 cherry-pick conflict, 4 host unreachable
`
}

// landSuites names the config's suites for the usage line. A config that cannot
// be read leaves the placeholder: the usage text is never an error.
func landSuites(cfgPath string) []string {
	c, err := config.Load(cfgPath)
	if err != nil {
		return nil
	}
	return c.SuiteNames()
}

type csv []string

func (c *csv) String() string { return strings.Join(*c, ",") }
func (c *csv) Set(s string) error {
	for _, p := range strings.Split(s, ",") {
		if p = strings.TrimSpace(p); p != "" {
			*c = append(*c, p)
		}
	}
	return nil
}

func runLand(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprint(stderr, landUsage(landSuites(config.DefaultPath)))
		return land.ExitUsage
	}
	sub, rest := args[0], args[1:]
	fs := flag.NewFlagSet("land "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	label := fs.String("label", "", "name of this landing (worktree land-<label>)")
	base := fs.String("base", "", "base commit (default: master)")
	rev := fs.String("rev", "", "baseline: commit (default: master)")
	keep := fs.Bool("keep", false, "keep the worktree")
	dry := fs.Bool("dry-run", false, "print the plan and run nothing")
	var only csv
	fs.Var(&only, "only", "comma list of suites")
	if err := fs.Parse(rest); err != nil {
		return land.ExitUsage
	}
	if sub != "run" && sub != "baseline" {
		fmt.Fprint(stderr, landUsage(landSuites(*cfgPath)))
		return land.ExitUsage
	}
	cfg, err := config.Load(*cfgPath)
	if err != nil {
		fmt.Fprintf(stderr, "land: %v\n", err)
		return land.ExitUsage
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	l := land.New(cfg, slots.NewFile(filepath.Join(cfg.Out, "slots"), cfg.SlotLimits(), landLabel(sub, *label), stderr), stdout)
	if sub == "baseline" {
		return l.Baseline(ctx, *rev)
	}
	return l.Run(ctx, land.RunOptions{Label: *label, Base: *base, Only: only, Keep: *keep, DryRun: *dry, Refs: fs.Args()})
}

// landLabel names the holder written into every slot lock this landing takes.
func landLabel(sub, label string) string {
	if label == "" {
		return "land " + sub
	}
	return "land " + sub + " " + label
}
