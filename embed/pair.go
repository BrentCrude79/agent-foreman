package embed

import (
	"bufio"
	"bytes"
	"context"
	_ "embed"
	"encoding/base64"
	"fmt"
	"io"
	"math/rand"
	"os/exec"
	"regexp"
	"strings"
	"time"
	"unicode/utf16"
)

//go:embed pair.ps1
var pairScript string

// Pair server ports on the model machine's loopback. The config's embedPort
// and rerankPort keys set them; these are what a pair with no config uses.
// They match pair.ps1's own fallback on purpose, so the script still runs by
// hand with the same ports foreman would have used.
const (
	EmbedPort  = 18181
	RerankPort = 18182
)

// Server sizing for the pair: both servers fit on a 16 GB graphics card with
// room to spare.
const (
	PairCtx = 4096
	PairNp  = 2
	PairUb  = 1024
)

// PairOpts is one model machine's embedding pair: where it is (an ssh alias),
// the ports its two servers listen on there, the two model files they load,
// the llama-server program, the model folder and the file the pair key lives
// in. Zero fields keep this package's defaults (EmbedPort, RerankPort and the
// scripts' own folder and key path); the two model files and the server
// program have no default of their own, so the script starts nothing without
// them.
type PairOpts struct {
	// Host is the ssh alias of the model machine.
	Host string
	// EmbedPort and RerankPort are the ports the two servers listen on
	// remotely (0: EmbedPort and RerankPort).
	EmbedPort  int
	RerankPort int
	// EmbedModelFile and RerankModelFile are the model files the two servers
	// load, by name in the machine's model folder (the config's embedModelFile
	// and rerankModelFile). An unset one makes "start" refuse with a message;
	// "status" and "stop" never need them.
	EmbedModelFile  string
	RerankModelFile string
	// ServerExe is the llama-server program's path on the model host (the
	// config's serverExe). "start" refuses without it.
	ServerExe string
	// ModelRoot is the folder on the model host that holds the models, logs
	// and run files (the config's modelRoot; empty: agent-foreman-models in
	// the user's profile folder).
	ModelRoot string
	// SkipGameCheck turns off the script's Windows Steam running-game check.
	SkipGameCheck bool
	// MaxCardUsedGB is the most graphics memory in use (GB) at which "start"
	// still loads the pair (0: the script's own 12).
	MaxCardUsedGB float64
	// KeyFile is the pair key's file path on that machine (empty: the
	// scripts' own). Only the path is configured, never its contents.
	KeyFile string
}

// ports returns the two remote ports, falling back to this package's defaults.
func (p PairOpts) ports() (int, int) {
	e, r := p.EmbedPort, p.RerankPort
	if e == 0 {
		e = EmbedPort
	}
	if r == 0 {
		r = RerankPort
	}
	return e, r
}

// encodePS builds the -EncodedCommand argument: base64 of UTF-16LE.
func encodePS(script string) string {
	u := utf16.Encode([]rune(script))
	b := make([]byte, 0, len(u)*2)
	for _, r := range u {
		b = append(b, byte(r), byte(r>>8))
	}
	return base64.StdEncoding.EncodeToString(b)
}

// bootstrap reads the real script from stdin, so the command line stays
// short (the real script is longer than a command line may be).
const bootstrap = `$ProgressPreference="SilentlyContinue";$s=[Console]::In.ReadToEnd();Invoke-Expression $s`

// keyScript prints the key as one "KEY <hex>" line and then waits for stdin
// to close, which keeps the ssh forwards alive exactly as long as foreman.
// $KeyFile and $ModelRoot (the config's keyFile and modelRoot, put here by
// PairOpts.Open) override the fallback path, which is the same one pair.ps1
// falls back to.
const keyScript = `$ProgressPreference="SilentlyContinue"
$r=Join-Path $env:USERPROFILE "agent-foreman-models"
if($ModelRoot){$r=$ModelRoot}
$f=Join-Path $r "run\pair-key.txt"
if($KeyFile){$f=$KeyFile}
if(Test-Path $f){[Console]::Out.WriteLine("KEY "+([IO.File]::ReadAllText($f)).Trim())}else{[Console]::Out.WriteLine("NOKEY")}
[Console]::Out.Flush()
[void][Console]::In.ReadToEnd()`

var reMaskIPv4 = regexp.MustCompile(`\b\d{1,3}(?:\.\d{1,3}){3}\b`)

// RunPairScript runs pair.ps1 on the model host in one of its modes (start,
// status, stop) and returns its output with addresses masked. host is the ssh
// alias.
func RunPairScript(ctx context.Context, host, mode string) (string, int, error) {
	return PairOpts{Host: host}.Run(ctx, mode)
}

// psQuote returns s as a PowerShell single-quoted string: nothing inside one
// is expanded, and a quote is written twice. PowerShell also reads the four
// typographic single quotes as quotes, so those are doubled too. A line break
// or a NUL is refused: the value goes into a one-line prefix.
func psQuote(s string) (string, error) {
	if strings.ContainsAny(s, "\r\n\x00") {
		return "", fmt.Errorf("a value for the model host contains a line break or a NUL")
	}
	var b strings.Builder
	b.WriteByte('\'')
	for _, r := range s {
		b.WriteRune(r)
		switch r {
		case '\'', '\u2018', '\u2019', '\u201a', '\u201b':
			b.WriteRune(r)
		}
	}
	b.WriteByte('\'')
	return b.String(), nil
}

// psAssign builds "$Name='value'" for each non-empty pair, joined by "; ".
func psAssign(pairs ...[2]string) (string, error) {
	var parts []string
	for _, kv := range pairs {
		if kv[1] == "" {
			continue
		}
		q, err := psQuote(kv[1])
		if err != nil {
			return "", fmt.Errorf("%s: %w", kv[0], err)
		}
		parts = append(parts, "$"+kv[0]+"="+q)
	}
	return strings.Join(parts, "; "), nil
}

// prefix is the line of variables put before pair.ps1: the script gets
// $Mode, the sizing and $EmbedPort and $RerankPort always, and $EmbedModelFile,
// $RerankModelFile, $ServerExe, $ModelRoot, $KeyFile and $SkipGameCheck when
// set. Every text value is a single-quoted PowerShell string, so nothing in a
// path is expanded.
func (p PairOpts) prefix(mode string) (string, error) {
	e, r := p.ports()
	vals, err := psAssign([2]string{"Mode", mode}, [2]string{"EmbedModelFile", p.EmbedModelFile},
		[2]string{"RerankModelFile", p.RerankModelFile}, [2]string{"ServerExe", p.ServerExe},
		[2]string{"ModelRoot", p.ModelRoot}, [2]string{"KeyFile", p.KeyFile})
	if err != nil {
		return "", err
	}
	s := fmt.Sprintf("%s; $PairCtx=%d; $PairNp=%d; $PairUb=%d; $EmbedPort=%d; $RerankPort=%d", vals, PairCtx, PairNp, PairUb, e, r)
	if p.SkipGameCheck {
		s += "; $SkipGameCheck=$true"
	}
	if p.MaxCardUsedGB > 0 {
		s += fmt.Sprintf("; $MaxCardUsedGB=%g", p.MaxCardUsedGB)
	}
	return s + "\n", nil
}

// check refuses settings the model host would misread. The host is an ssh
// argument, so a name starting with "-" would be taken as an ssh option. Each
// path and file name also goes into a Win32 command line inside double
// quotes, so none may hold a double quote or end in a backslash (which would
// escape the closing quote). A model file is a plain name inside models\, so
// it may hold no folder separator, drive colon or dot folder. Values are never
// printed: a host may be an address.
func (p PairOpts) check() error {
	if p.Host == "" || strings.HasPrefix(p.Host, "-") || strings.ContainsAny(p.Host, " \t\r\n\x00") {
		return fmt.Errorf("the model host is not a plain ssh alias (empty, starts with -, or holds a space or control character)")
	}
	for _, kv := range [][2]string{{"serverExe", p.ServerExe}, {"modelRoot", p.ModelRoot}, {"keyFile", p.KeyFile},
		{"embedModelFile", p.EmbedModelFile}, {"rerankModelFile", p.RerankModelFile}} {
		if strings.Contains(kv[1], `"`) || strings.HasSuffix(kv[1], `\`) {
			return fmt.Errorf("%s holds a double quote or ends in a backslash, which would break the server command line", kv[0])
		}
	}
	for _, kv := range [][2]string{{"embedModelFile", p.EmbedModelFile}, {"rerankModelFile", p.RerankModelFile}} {
		if strings.ContainsAny(kv[1], `\/:`) || kv[1] == "." || kv[1] == ".." {
			return fmt.Errorf("%s must be a plain file name in the models folder", kv[0])
		}
	}
	return nil
}

// Run is RunPairScript with the pair's machine-specific settings.
func (p PairOpts) Run(ctx context.Context, mode string) (string, int, error) {
	if err := p.check(); err != nil {
		return "", 1, err
	}
	prefix, err := p.prefix(mode)
	if err != nil {
		return "", 1, err
	}
	c := exec.CommandContext(ctx, "ssh", "-q", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", p.Host,
		"powershell", "-NoProfile", "-NonInteractive", "-EncodedCommand", encodePS(bootstrap))
	c.Stdin = strings.NewReader(prefix + pairScript)
	var out bytes.Buffer
	c.Stdout = &out
	err = c.Run()
	code := 0
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			code = ee.ExitCode()
		} else {
			return "", 1, fmt.Errorf("ssh to the model host failed: %s", Redact(err.Error(), ""))
		}
	}
	var keep []string
	for _, l := range strings.Split(out.String(), "\n") {
		l = strings.TrimRight(l, "\r")
		if l == "" || strings.HasPrefix(l, "#< CLIXML") || strings.HasPrefix(l, "<Objs") {
			continue
		}
		keep = append(keep, reMaskIPv4.ReplaceAllString(l, "x.x.x.x"))
	}
	return strings.Join(keep, "\n"), code, nil
}

// pickPort chooses a loopback port for the forward without opening a socket
// (foreman opens no listener); ssh refuses a taken port (ExitOnForwardFailure)
// and the opener tries again with another.
func pickPort() int { return 41000 + rand.Intn(8000) }

var reKeyLine = regexp.MustCompile(`^KEY ([0-9A-Za-z]{16,128})$`)

// SSHOpener opens the one-group forward: a single ssh process holds
// both loopback forwards and runs a tiny remote command that prints the
// key and then waits on stdin. Closing the Backend, or foreman exiting,
// closes stdin and the group ends. The key is read from the command's
// output into memory; it is never written, logged or put on a command line.
func SSHOpener(host string) Opener {
	return PairOpts{Host: host}.Open()
}

// Open is SSHOpener with the pair's machine-specific settings: the forwards
// point at the config's embedPort and rerankPort and the remote key reader at
// its keyFile and modelRoot, each falling back to this package's own value
// when unset.
func (p PairOpts) Open() Opener {
	return func(ctx context.Context) (*Backend, error) {
		var last error
		for try := 0; try < 4; try++ {
			b, retry, err := openOnce(ctx, p, pickPort(), pickPort())
			if err == nil {
				return b, nil
			}
			last = err
			if !retry || ctx.Err() != nil {
				break
			}
		}
		return nil, last
	}
}

// keyScript returns the remote key reader with $KeyFile and $ModelRoot put in
// front when the pair sets them.
func (p PairOpts) keyScript() (string, error) {
	vals, err := psAssign([2]string{"KeyFile", p.KeyFile}, [2]string{"ModelRoot", p.ModelRoot})
	if err != nil {
		return "", err
	}
	if vals == "" {
		return keyScript, nil
	}
	return vals + "\n" + keyScript, nil
}

func openOnce(ctx context.Context, p PairOpts, lp1, lp2 int) (*Backend, bool, error) {
	{
		if err := p.check(); err != nil {
			return nil, false, err
		}
		embedPort, rerankPort := p.ports()
		script, err := p.keyScript()
		if err != nil {
			return nil, false, err
		}
		fwd := func(lp, rp int) string { return fmt.Sprintf("127.0.0.1:%d:127.0.0.1:%d", lp, rp) }
		c := exec.Command("ssh", "-q", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ExitOnForwardFailure=yes",
			"-o", "ServerAliveInterval=15", "-L", fwd(lp1, embedPort), "-L", fwd(lp2, rerankPort), p.Host,
			"powershell", "-NoProfile", "-NonInteractive", "-EncodedCommand", encodePS(script))
		stdin, err := c.StdinPipe()
		if err != nil {
			return nil, false, err
		}
		stdout, err := c.StdoutPipe()
		if err != nil {
			return nil, false, err
		}
		if err := c.Start(); err != nil {
			return nil, false, fmt.Errorf("cannot start ssh: %s", Redact(err.Error(), ""))
		}
		var closed bool
		closeFn := func() {
			if closed {
				return
			}
			closed = true
			stdin.Close()
			done := make(chan struct{})
			go func() { c.Wait(); close(done) }()
			select {
			case <-done:
			case <-time.After(2 * time.Second):
				_ = c.Process.Kill()
				<-done
			}
		}
		type res struct {
			line string
			err  error
		}
		ch := make(chan res, 1)
		go func() {
			br := bufio.NewReader(io.LimitReader(stdout, 4096))
			for {
				l, err := br.ReadString('\n')
				l = strings.TrimSpace(l)
				if l == "NOKEY" || reKeyLine.MatchString(l) {
					ch <- res{line: l}
					io.Copy(io.Discard, stdout)
					return
				}
				if err != nil {
					ch <- res{err: err}
					return
				}
			}
		}()
		select {
		case r := <-ch:
			if r.err != nil {
				closeFn()
				return nil, true, fmt.Errorf("could not reach the model host over ssh (the forward did not come up)")
			}
			if r.line == "NOKEY" {
				closeFn()
				return nil, false, fmt.Errorf("the model host has no pair key: the servers were never started (foreman search serve start)")
			}
			m := reKeyLine.FindStringSubmatch(r.line)
			return &Backend{
				EmbedURL:  fmt.Sprintf("http://127.0.0.1:%d", lp1),
				RerankURL: fmt.Sprintf("http://127.0.0.1:%d", lp2),
				Key:       m[1],
				close:     closeFn,
			}, false, nil
		case <-ctx.Done():
			closeFn()
			return nil, false, fmt.Errorf("timed out opening the forward to the model host")
		}
	}
}
