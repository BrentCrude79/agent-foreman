package land

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"

	"foreman/config"
	"foreman/gotest"
	"foreman/slots"
)

// Call describes one job on one host.
type Call struct {
	Host string
	Kind string // config.KindHeavy, KindGoTest or KindNode
	// Label names the run for the remote runner's log files ([A-Za-z0-9._-]).
	Label string
	// Src is the worktree; Rev its HEAD commit (remote runners snapshot Rev).
	Src string
	Rev string
	// Argv is the command: go arguments (after "go") for a Go job, a full
	// command for a node job.
	Argv []string
	// Dir is the working folder for a local command, relative to Src.
	Dir string
	// Log is the raw log path (written in full).
	Log string
}

// CallResult is what a job returned.
type CallResult struct {
	Exit int
	Err  error // could not start or wait for the command
	// HostProblem is set when the host itself was the problem (unreachable,
	// refused, copy failed) rather than the tests.
	HostProblem string
	Parsed      *gotest.Result // go jobs only
}

var labelRE = regexp.MustCompile(`^[A-Za-z0-9._-]{1,80}$`)

// Executor runs jobs. Every job takes its host slot through Slots first.
type Executor struct {
	Cfg   *config.Config
	Slots slots.Slots
}

// RunGo runs a go command (args after "go") on call.Host and parses the
// -json stream it wrote.
func (e *Executor) RunGo(ctx context.Context, c Call) CallResult {
	host, ok := e.Cfg.Hosts[c.Host]
	if !ok {
		return CallResult{Err: fmt.Errorf("unknown host %q", c.Host)}
	}
	if !labelRE.MatchString(c.Label) {
		return CallResult{Err: fmt.Errorf("label %q is not [A-Za-z0-9._-]{1,80}", c.Label)}
	}
	release, err := e.Slots.Acquire(ctx, c.Host, c.Kind)
	if err != nil {
		return CallResult{Err: err}
	}
	defer release()

	var argv []string
	dir := ""
	if host.Local {
		argv = append([]string{"go"}, c.Argv...)
		dir = c.Src
	} else {
		argv = append(append([]string{}, host.Runner...), c.Src, c.Label, "--rev", c.Rev, "--")
		// The runner scripts take the go arguments after "--" and supply "go" themselves.
		argv = append(argv, c.Argv...)
	}
	res := runLogged(ctx, dir, argv, c.Log)
	if res.Err == nil || res.Exit != 0 {
		if f, err := os.Open(c.Log); err == nil {
			res.Parsed, _ = gotest.Parse(f)
			f.Close()
		}
	}
	if !host.Local {
		res.HostProblem = hostProblem(c.Host, res, e.Cfg.RefusePatterns)
	}
	return res
}

// RunNode runs a local command in Src/Dir under a node slot.
func (e *Executor) RunNode(ctx context.Context, c Call) CallResult {
	release, err := e.Slots.Acquire(ctx, c.Host, c.Kind)
	if err != nil {
		return CallResult{Err: err}
	}
	defer release()
	return runLogged(ctx, filepath.Join(c.Src, filepath.FromSlash(c.Dir)), c.Argv, c.Log)
}

// RunPlain runs a local command with output to log, with no slot (git-like
// work: go list, junction handling).
func RunPlain(ctx context.Context, dir string, argv []string, log string) CallResult {
	return runLogged(ctx, dir, argv, log)
}

// runLogged runs argv with Dir=dir, copying combined output to the log file.
func runLogged(ctx context.Context, dir string, argv []string, logPath string) CallResult {
	if len(argv) == 0 {
		return CallResult{Err: errors.New("empty command")}
	}
	if err := os.MkdirAll(filepath.Dir(logPath), 0o755); err != nil {
		return CallResult{Err: err}
	}
	f, err := os.Create(logPath)
	if err != nil {
		return CallResult{Err: err}
	}
	defer f.Close()
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	cmd.Dir = dir
	cmd.Stdout = f
	cmd.Stderr = f
	cmd.Stdin = nil
	err = cmd.Run()
	var ee *exec.ExitError
	switch {
	case err == nil:
		return CallResult{Exit: 0}
	case errors.As(err, &ee):
		return CallResult{Exit: ee.ExitCode()}
	default:
		return CallResult{Exit: -1, Err: err}
	}
}

// hostProblem decides whether a remote runner's failure is the host's: ssh
// could not connect (exit 255), the runner refused, or the snapshot did not
// copy or extract. It returns "" for ordinary test failures, including a go
// exit code of 1 or 2 that produced events. refusePatterns names the lines a
// runner prints when it will not take the job; empty means
// config.DefaultRefusePatterns.
func hostProblem(host string, r CallResult, refusePatterns []string) string {
	if r.Err != nil && r.Exit == -1 {
		return fmt.Sprintf("%s: cannot run the runner: %v", host, r.Err)
	}
	if r.Exit == 255 {
		return fmt.Sprintf("%s: ssh exit 255 (unreachable)", host)
	}
	if r.Parsed == nil {
		return ""
	}
	// A real go run ends with the runner trailer; a runner that stopped
	// early does not, or it printed one of its own refusals. Which refusals
	// those are belongs to the runner, so the config names them
	// (refusePatterns); config.DefaultRefusePatterns when it names none.
	refuse := refusePatterns
	if len(refuse) == 0 {
		refuse = config.DefaultRefusePatterns
	}
	for _, l := range r.Parsed.Stray {
		for _, w := range refuse {
			if strings.Contains(l, w) && !r.Parsed.HasTrailer {
				return fmt.Sprintf("%s: %s", host, strings.TrimSpace(l))
			}
		}
	}
	if r.Exit != 0 && !r.Parsed.HasTrailer && r.Parsed.Events == 0 {
		head := ""
		if len(r.Parsed.Stray) > 0 {
			head = ": " + strings.TrimSpace(r.Parsed.Stray[0])
		}
		return fmt.Sprintf("%s: runner exit %d with no go output%s", host, r.Exit, head)
	}
	return ""
}

// ---- junctions ----

// makeJunction creates link -> target (both absolute): a symbolic link on
// macOS and Linux; on Windows a junction, with PowerShell's
// New-Item -ItemType Junction. It refuses an existing link path.
func makeJunction(ctx context.Context, link, target string) error {
	if _, err := os.Lstat(link); err == nil {
		return fmt.Errorf("junction path %s already exists", link)
	}
	if st, err := os.Stat(target); err != nil || !st.IsDir() {
		return fmt.Errorf("junction target %s is not a directory", target)
	}
	if runtime.GOOS != "windows" {
		if err := os.Symlink(target, link); err != nil {
			return fmt.Errorf("link %s: %w", link, err)
		}
		return nil
	}
	script := "New-Item -ItemType Junction -Path $env:FOREMAN_LINK -Target $env:FOREMAN_TARGET | Out-Null"
	cmd := exec.CommandContext(ctx, "powershell", "-NoProfile", "-NonInteractive", "-Command", script)
	cmd.Env = append(os.Environ(), "FOREMAN_LINK="+filepath.FromSlash(link), "FOREMAN_TARGET="+filepath.FromSlash(target))
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("New-Item Junction %s: %w: %s", link, err, firstLines(strings.TrimSpace(string(out)), 3))
	}
	return nil
}

// removeJunction removes a junction link without touching its target. It
// uses os.Remove, which on Windows deletes the reparse point itself
// (RemoveDirectory) and refuses a non-empty real directory. A path that is not
// there is fine.
func removeJunction(_ context.Context, link string) error {
	link = filepath.FromSlash(link)
	if _, err := os.Lstat(link); err != nil {
		return nil
	}
	if err := os.Remove(link); err != nil {
		return fmt.Errorf("remove junction %s: %w", link, err)
	}
	if _, err := os.Lstat(link); err == nil {
		return fmt.Errorf("junction %s is still there after the remove", link)
	}
	return nil
}
