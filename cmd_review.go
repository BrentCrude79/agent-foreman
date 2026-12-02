package main

import (
	"flag"
	"fmt"
	"io"
	"path/filepath"
	"strings"
	"time"

	"foreman/config"
	"foreman/review"
)

func init() {
	Register(Command{Name: "review", Summary: "plan, launch and triage outside reviews of a commit range, from reviewers and routes in review.json", Run: runReview})
}

const reviewUsage = `usage:
  foreman review plan -name N -range BASE..HEAD -grade GRADE
                      [-writer LABEL] [-focus focus.md] [-repo DIR] [-busy a,b]
  foreman review run -name N [--wait]
  foreman review collect -name N
  foreman review status
GRADE is a name of the routes table in the settings file; -busy treats the
named reviewers as busy for this plan.
settings: -review-config FILE (default ` + review.DefaultSettingsPath + `)
`

func runReview(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprint(stderr, reviewUsage)
		return 2
	}
	sub, rest := args[0], args[1:]
	if sub == "_exec" { // internal: the background process of one reviewer
		return review.ExecMain(rest, stderr)
	}
	fs := flag.NewFlagSet("review "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := fs.String("review-config", review.DefaultSettingsPath, "review settings file")
	fmCfg := config.AddFlag(fs)
	name := fs.String("name", "", "review set name")
	rng := fs.String("range", "", "BASE..HEAD")
	grade := fs.String("grade", "", "a grade name of the routes table")
	writer := fs.String("writer", "", "free-text label of who wrote the change (goes into the briefs)")
	focus := fs.String("focus", "", "focus text file")
	repo := fs.String("repo", "", "repository (default from settings)")
	busy := fs.String("busy", "", "comma-separated reviewers to treat as busy for this plan")
	wait := fs.Bool("wait", false, "run: block until every job ends, then collect")
	if err := fs.Parse(rest); err != nil {
		return 2
	}
	if sub != "plan" && sub != "run" && sub != "collect" && sub != "status" {
		fmt.Fprint(stderr, reviewUsage)
		return 2
	}
	s, err := review.LoadSettings(*cfgPath)
	if err != nil {
		fmt.Fprintf(stderr, "review: %v\n", err)
		return 2
	}
	if sub != "status" && !review.ValidName(*name) {
		fmt.Fprintf(stderr, "review %s: invalid -name %q (lower-case letters, digits and dashes, 2-31 characters)\n", sub, *name)
		return 2
	}
	if sub != "collect" {
		// Each reviewer's slot pool lives in the foreman config's slot folder.
		fc, err := config.Load(*fmCfg)
		if err != nil {
			fmt.Fprintf(stderr, "review: %v\n", err)
			return 2
		}
		s.SlotsDir = filepath.Join(fc.Out, "slots")
	}
	fail := func(err error) int {
		fmt.Fprintf(stderr, "review %s: %v\n", sub, err)
		return 1
	}
	switch sub {
	case "plan":
		if *rng == "" || *grade == "" {
			fmt.Fprint(stderr, reviewUsage)
			return 2
		}
		var forced []string
		for _, n := range strings.Split(*busy, ",") {
			if n = strings.TrimSpace(n); n != "" {
				forced = append(forced, n)
			}
		}
		p, err := review.Plan(s, review.PlanOptions{Name: *name, Range: *rng, Grade: *grade, Writer: *writer, FocusFile: *focus, Repo: *repo, Busy: forced}, time.Now())
		if err != nil {
			return fail(err)
		}
		printPlan(stdout, s, p)
		return 0
	case "run":
		if err := review.Run(s, *cfgPath, *name, *wait, stdout); err != nil {
			return fail(err)
		}
	case "collect":
		if _, err := review.Collect(s, *name, stdout); err != nil {
			return fail(err)
		}
	case "status":
		if err := review.Status(s, stdout); err != nil {
			return fail(err)
		}
	}
	return 0
}

func printPlan(w io.Writer, s review.Settings, p *review.PlanFile) {
	fmt.Fprintf(w, "review %s: %s, grade %s, writer %s\n", p.Name, p.Range, p.Grade, p.Writer)
	fmt.Fprintf(w, "base %s  head %s  (%d changed files)\n", p.Base, p.Head, len(p.Files))
	if len(p.Reviewers) == 0 {
		fmt.Fprintln(w, "reviewers: none")
	}
	for _, r := range p.Reviewers {
		wait := ""
		if r.Waiting {
			wait = " [waiting]"
		}
		fmt.Fprintf(w, "  half %d: %s%s: %s\n          brief %s\n", r.Half, r.Name, wait, r.Reason, r.Brief)
	}
	for _, n := range p.Notes {
		fmt.Fprintf(w, "note: %s\n", n)
	}
	fmt.Fprintf(w, "plan: %s\n", review.Dir(s, p.Name)+"/plan.json")
}
