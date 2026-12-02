package main

import (
	"flag"
	"fmt"
	"io"
	"path/filepath"
	"strings"
	"time"

	"foreman/config"
	"foreman/queue"
)

func init() {
	Register(Command{Name: "queue", Summary: "add, list and cancel queued foreman jobs (run by 'worker')", Run: runQueue})
}

const queueUsage = `usage:
  foreman queue add [-config F] [-id ID] [-note TEXT] -- <foreman subcommand and args>
  foreman queue list [-config F] [-state pending|running|done|failed]
  foreman queue cancel [-config F] ID        (pending jobs only)
`

func queueStore(cfgPath string, stderr io.Writer) (*queue.Store, bool) {
	cfg, err := config.Load(cfgPath)
	if err != nil {
		fmt.Fprintf(stderr, "queue: %v\n", err)
		return nil, false
	}
	return &queue.Store{Root: filepath.Join(cfg.Out, "queue")}, true
}

func runQueue(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprint(stderr, queueUsage)
		return 2
	}
	sub, rest := args[0], args[1:]
	fs := flag.NewFlagSet("queue "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	id := fs.String("id", "", "add: job id (default: time-based)")
	note := fs.String("note", "", "add: a note stored with the job")
	state := fs.String("state", "", "list: one folder only")
	switch sub {
	case "add", "list", "cancel":
	default:
		fmt.Fprint(stderr, queueUsage)
		return 2
	}
	if err := fs.Parse(rest); err != nil {
		return 2
	}
	st, ok := queueStore(*cfgPath, stderr)
	if !ok {
		return 2
	}
	switch sub {
	case "add":
		jobArgs := fs.Args()
		known := func(n string) bool { _, ok := registry[n]; return ok }
		if err := queue.ValidateArgs(jobArgs, known); err != nil {
			fmt.Fprintf(stderr, "queue add: %v\n", err)
			return 2
		}
		j, err := st.Add(queue.Job{ID: *id, Args: jobArgs, Note: *note})
		if err != nil {
			fmt.Fprintf(stderr, "queue add: %v\n", err)
			return 1
		}
		fmt.Fprintf(stdout, "queued %s: foreman %s\n", j.ID, strings.Join(j.Args, " "))
		return 0
	case "cancel":
		if fs.NArg() != 1 {
			fmt.Fprint(stderr, queueUsage)
			return 2
		}
		if err := st.Cancel(fs.Arg(0)); err != nil {
			fmt.Fprintf(stderr, "queue cancel: %v\n", err)
			return 1
		}
		fmt.Fprintf(stdout, "cancelled %s\n", fs.Arg(0))
		return 0
	}
	states := queue.States
	if *state != "" {
		states = []string{*state}
	}
	n := 0
	for _, s := range states {
		jobs, err := st.List(s)
		if err != nil {
			fmt.Fprintf(stderr, "queue list: %v\n", err)
			return 1
		}
		for _, j := range jobs {
			extra := ""
			if j.ExitCode != nil {
				extra = fmt.Sprintf(" exit=%d", *j.ExitCode)
			}
			if j.Note != "" {
				extra += " # " + j.Note
			}
			fmt.Fprintf(stdout, "%-8s %s %s foreman %s%s\n", s, j.Enqueued.Local().Format(time.DateTime), j.ID, strings.Join(j.Args, " "), extra)
			n++
		}
	}
	if n == 0 {
		fmt.Fprintln(stdout, "queue is empty")
	}
	return 0
}
