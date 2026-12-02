package symbols

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"io"
	"os/exec"
	"strconv"
	"strings"
)

// Repo is a git repository read through git plumbing only (never the
// working directory, never a write).
type Repo struct{ Dir string }

func (r Repo) cmd(ctx context.Context, args ...string) *exec.Cmd {
	full := append([]string{"-C", r.Dir, "-c", "core.quotepath=off", "--no-pager"}, args...)
	c := exec.CommandContext(ctx, "git", full...)
	c.Env = append(c.Environ(), "GIT_OPTIONAL_LOCKS=0", "GIT_TERMINAL_PROMPT=0")
	return c
}

func (r Repo) run(ctx context.Context, args ...string) ([]byte, error) {
	c := r.cmd(ctx, args...)
	var stderr bytes.Buffer
	c.Stderr = &stderr
	out, err := c.Output()
	if err != nil {
		return nil, fmt.Errorf("git %s: %v: %s", args[0], err, strings.TrimSpace(stderr.String()))
	}
	return out, nil
}

// Resolve returns the full commit id of rev.
func (r Repo) Resolve(ctx context.Context, rev string) (string, error) {
	out, err := r.run(ctx, "rev-parse", "--verify", "--end-of-options", rev+"^{commit}")
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(out)), nil
}

// Tree maps every regular file path of rev to its blob hash.
func (r Repo) Tree(ctx context.Context, rev string) (map[string]string, error) {
	out, err := r.run(ctx, "ls-tree", "-r", "-z", rev)
	if err != nil {
		return nil, err
	}
	m := map[string]string{}
	for _, ent := range bytes.Split(out, []byte{0}) {
		tab := bytes.IndexByte(ent, '\t')
		if tab < 0 {
			continue
		}
		f := strings.Fields(string(ent[:tab]))
		if len(f) != 3 || f[1] != "blob" || f[0] == "120000" {
			continue
		}
		m[string(ent[tab+1:])] = f[2]
	}
	return m, nil
}

// Blobs streams the content of the given blob hashes to fn.
func (r Repo) Blobs(ctx context.Context, hashes []string, fn func(hash string, data []byte)) error {
	if len(hashes) == 0 {
		return nil
	}
	c := r.cmd(ctx, "cat-file", "--batch")
	stdin, err := c.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := c.StdoutPipe()
	if err != nil {
		return err
	}
	if err := c.Start(); err != nil {
		return err
	}
	go func() {
		w := bufio.NewWriter(stdin)
		for _, h := range hashes {
			fmt.Fprintln(w, h)
		}
		w.Flush()
		stdin.Close()
	}()
	br := bufio.NewReaderSize(stdout, 1<<20)
	var rerr error
	for range hashes {
		line, err := br.ReadString('\n')
		if err != nil {
			rerr = err
			break
		}
		f := strings.Fields(line)
		if len(f) != 3 {
			rerr = fmt.Errorf("cat-file: unexpected line %q", strings.TrimSpace(line))
			break
		}
		n, err := strconv.Atoi(f[2])
		if err != nil {
			rerr = err
			break
		}
		buf := make([]byte, n+1)
		if _, err := io.ReadFull(br, buf); err != nil {
			rerr = err
			break
		}
		fn(f[0], buf[:n])
	}
	if rerr != nil {
		_ = c.Process.Kill()
	}
	werr := c.Wait()
	if rerr != nil {
		return rerr
	}
	return werr
}

// GrepLine is one git grep -n hit.
type GrepLine struct {
	Path string
	Line int
	Text string
}

// grepPathspecs turn the allowlist patterns into git pathspecs: the leading
// literal segments of each pattern, so git reads no more of the tree than the
// allowlist can answer for. The keep filter still decides every line. It
// returns nothing when a pattern has no literal prefix to name (the default
// "**" among them), and git then greps the whole tree.
func grepPathspecs() []string {
	var out []string
	seen := map[string]bool{}
	for _, r := range roots {
		var seg []string
		for _, s := range strings.Split(strings.ToLower(r), "/") {
			if s == "" || s == "**" || strings.ContainsAny(s, "*?") {
				break
			}
			seg = append(seg, s)
		}
		if len(seg) == 0 {
			return nil
		}
		if p := strings.Join(seg, "/"); !seen[p] {
			seen[p] = true
			out = append(out, p)
		}
	}
	return out
}

func grepArgs(mode string, rev string, terms []string) []string {
	args := []string{"grep", mode, "-z", "-i", "-I", "-F", "--no-color"}
	for _, t := range terms {
		args = append(args, "-e", t)
	}
	args = append(args, rev)
	if ps := grepPathspecs(); len(ps) > 0 {
		args = append(args, "--")
		args = append(args, ps...)
	}
	return args
}

// Grep runs git grep -n -i over the allowlisted roots at rev and returns the
// hits whose path passes keep. It stops reading after maxLines hits.
func (r Repo) Grep(ctx context.Context, rev string, terms []string, keep func(string) bool, maxLines int) ([]GrepLine, error) {
	if len(terms) == 0 {
		return nil, nil
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	c := r.cmd(ctx, grepArgs("-n", rev, terms)...)
	stdout, err := c.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := c.Start(); err != nil {
		return nil, err
	}
	br := bufio.NewReaderSize(stdout, 1<<20)
	prefix := rev + ":"
	var out []GrepLine
	for len(out) < maxLines {
		p, err := br.ReadString(0)
		if err != nil {
			break
		}
		ln, err := br.ReadString(0)
		if err != nil {
			break
		}
		text, err := br.ReadString('\n')
		if err != nil && text == "" {
			break
		}
		p = strings.TrimSuffix(strings.TrimPrefix(p, prefix), "\x00")
		n, _ := strconv.Atoi(strings.TrimSuffix(ln, "\x00"))
		if keep(p) {
			out = append(out, GrepLine{Path: p, Line: n, Text: strings.TrimRight(text, "\r\n")})
		}
	}
	cancel()
	_ = c.Wait()
	return out, nil
}

// GrepCount runs git grep -c -i and returns matching-line counts per file.
func (r Repo) GrepCount(ctx context.Context, rev string, terms []string, keep func(string) bool) (map[string]int, error) {
	if len(terms) == 0 {
		return map[string]int{}, nil
	}
	c := r.cmd(ctx, grepArgs("-c", rev, terms)...)
	out, err := c.Output()
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok && ee.ExitCode() == 1 {
			return map[string]int{}, nil
		}
		return nil, fmt.Errorf("git grep: %v", err)
	}
	prefix := rev + ":"
	m := map[string]int{}
	for _, rec := range bytes.Split(out, []byte{'\n'}) {
		i := bytes.IndexByte(rec, 0)
		if i < 0 {
			continue
		}
		p := strings.TrimPrefix(string(rec[:i]), prefix)
		n, _ := strconv.Atoi(string(rec[i+1:]))
		if keep(p) {
			m[p] = n
		}
	}
	return m, nil
}
