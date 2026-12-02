package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"os/user"
	"path/filepath"
	"strings"

	"foreman/config"
	"foreman/worker"
)

func init() {
	Register(Command{Name: "worker", Summary: "run queued jobs (no listening port); 'worker task -print' shows the logon task command", Run: runWorker})
}

const workerUsage = `usage:
  foreman worker run [-config F] [-once] [-max N]
  foreman worker task -print [-config F]     print the schtasks command; it registers nothing
`

func runWorker(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprint(stderr, workerUsage)
		return 2
	}
	sub, rest := args[0], args[1:]
	fs := flag.NewFlagSet("worker "+sub, flag.ContinueOnError)
	fs.SetOutput(stderr)
	cfgPath := config.AddFlag(fs)
	once := fs.Bool("once", false, "run: drain what is pending and exit")
	maxJobs := fs.Int("max", 2, "run: jobs at the same time")
	printOnly := fs.Bool("print", false, "task: print the command")
	switch sub {
	case "run", "task":
	default:
		fmt.Fprint(stderr, workerUsage)
		return 2
	}
	if err := fs.Parse(rest); err != nil {
		return 2
	}
	cfg, err := config.Load(*cfgPath)
	if err != nil {
		fmt.Fprintf(stderr, "worker: %v\n", err)
		return 2
	}
	if sub == "task" {
		if !*printOnly {
			fmt.Fprintln(stderr, "worker task: only -print is supported; registering the task is the operator's decision")
			return 2
		}
		exe, err := os.Executable()
		if err != nil {
			fmt.Fprintf(stderr, "worker task: %v\n", err)
			return 1
		}
		u, err := user.Current()
		if err != nil {
			fmt.Fprintf(stderr, "worker task: %v\n", err)
			return 1
		}
		cmd, err := TaskCommand(exe, u.Username, *cfgPath, *cfgPath != config.DefaultPath, cfg.WorkerTaskName)
		if err != nil {
			fmt.Fprintf(stderr, "worker task: %v\n", err)
			return 1
		}
		fmt.Fprintln(stdout, cmd)
		return 0
	}
	if *maxJobs < 1 {
		fmt.Fprintln(stderr, "worker: -max must be at least 1")
		return 2
	}
	if err := os.MkdirAll(filepath.Join(cfg.Out, "queue", "logs"), 0o755); err != nil {
		fmt.Fprintf(stderr, "worker: %v\n", err)
		return 1
	}
	// A hidden logon task has no console, so the worker's own log goes to a file too.
	wl, err := os.OpenFile(filepath.Join(cfg.Out, "queue", "logs", "worker.log"), os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o644)
	if err != nil {
		fmt.Fprintf(stderr, "worker: %v\n", err)
		return 1
	}
	defer wl.Close()
	w := worker.New(cfg.Out, cfg.SlotLimits(), io.MultiWriter(stdout, wl))
	w.Max, w.Once = *maxJobs, *once
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	switch err := w.Run(ctx); {
	case err == nil:
		return 0
	case errors.Is(err, worker.ErrBusy):
		fmt.Fprintln(stderr, err)
		return 3
	case errors.Is(err, context.Canceled):
		return 0
	default:
		fmt.Fprintf(stderr, "worker: %v\n", err)
		return 1
	}
}

// TaskCommand returns the schtasks command that would run "foreman worker run"
// at logon, hidden, as the given user, without elevation. It only builds text.
// taskName is the task's title, the config's workerTaskName; leaving it out
// uses config.DefaultWorkerTaskName.
func TaskCommand(exe, username, cfgPath string, withConfig bool, taskName ...string) (string, error) {
	name := config.DefaultWorkerTaskName
	if len(taskName) > 0 && taskName[0] != "" {
		name = taskName[0]
	}
	for _, s := range []string{exe, username, cfgPath, name} {
		if strings.ContainsAny(s, "'\"\r\n") {
			return "", fmt.Errorf("a quote or line break in %q cannot be placed in the task command", s)
		}
	}
	inner := fmt.Sprintf("& '%s' worker run", exe)
	if withConfig {
		inner += fmt.Sprintf(" -config '%s'", cfgPath)
	}
	return fmt.Sprintf(`schtasks /Create /TN "%s" /SC ONLOGON /RU "%s" /IT /RL LIMITED /F /TR "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -Command \"%s\""`,
		name, username, inner), nil
}
