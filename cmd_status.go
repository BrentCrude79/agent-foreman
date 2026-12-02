package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"sort"
	"strings"
	"time"

	"foreman/config"
	"foreman/worker"
)

func init() {
	Register(Command{Name: "status", Summary: "show the queue, the worker and who holds each machine slot", Run: runStatus})
}

func runStatus(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	asJSON := fs.Bool("json", false, "print JSON")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	cfg, err := config.Load(*cfgPath)
	if err != nil {
		fmt.Fprintf(stderr, "status: %v\n", err)
		return 2
	}
	// Read the folders directly: right even when no worker runs.
	st := worker.BuildStatus(cfg.Out, cfg.SlotLimits())
	if *asJSON {
		b, _ := json.MarshalIndent(st, "", "  ")
		fmt.Fprintln(stdout, string(b))
		return 0
	}
	w := "not running"
	if st.WorkerLive {
		w = fmt.Sprintf("running (pid %d)", st.WorkerPID)
	} else if st.WorkerPID != 0 {
		w = fmt.Sprintf("not running (stale lock of pid %d)", st.WorkerPID)
	}
	fmt.Fprintf(stdout, "worker:  %s\n", w)
	if f, err := worker.ReadStatus(cfg.Out); err == nil {
		fmt.Fprintf(stdout, "status.json last written %s\n", f.Updated.Local().Format(time.DateTime))
	} else if worker.IsNotExist(err) {
		fmt.Fprintln(stdout, "status.json: none yet")
	}
	fmt.Fprintf(stdout, "queue:   %d pending, %d running, %d done, %d failed\n", st.Pending, len(st.Running), st.Done, st.Failed)
	for _, r := range st.Running {
		since := ""
		if r.Started != nil {
			since = " since " + r.Started.Local().Format(time.DateTime)
		}
		fmt.Fprintf(stdout, "  running %s: foreman %s%s\n", r.ID, strings.Join(r.Args, " "), since)
	}
	names := make([]string, 0, len(st.Slots))
	for n := range st.Slots {
		names = append(names, n)
	}
	sort.Strings(names)
	fmt.Fprintln(stdout, "slots:")
	for _, n := range names {
		p := st.Slots[n]
		fmt.Fprintf(stdout, "  %-14s %d/%d held\n", n, len(p.Holders), p.Limit)
		for _, h := range p.Holders {
			stale := ""
			if h.Stale {
				stale = " (STALE: process gone)"
			}
			fmt.Fprintf(stdout, "    slot-%d pid %d %q since %s%s\n", h.Slot, h.PID, h.Label, h.Started.Local().Format(time.DateTime), stale)
		}
	}
	return 0
}
