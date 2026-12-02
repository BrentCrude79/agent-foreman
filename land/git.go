package land

import (
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"strings"
)

// Git runs git against the main checkout and its worktrees. Every call uses
// `git -C <dir>`; foreman never changes its own working directory and never
// writes to the main checkout's working tree.
type Git struct {
	Repo string
}

// run executes git -C dir args... and returns trimmed stdout. stderr is
// folded into the error.
func (g Git) run(ctx context.Context, dir string, args ...string) (string, error) {
	full := append([]string{"-C", dir}, args...)
	cmd := exec.CommandContext(ctx, "git", full...)
	var out, errb bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errb
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(errb.String())
		if msg == "" {
			msg = strings.TrimSpace(out.String())
		}
		return strings.TrimSpace(out.String()), fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, firstLines(msg, 6))
	}
	return strings.TrimSpace(out.String()), nil
}

// Resolve returns the full commit sha of rev.
func (g Git) Resolve(ctx context.Context, rev string) (string, error) {
	if strings.HasPrefix(rev, "-") {
		return "", fmt.Errorf("rev %q must not start with '-'", rev)
	}
	s, err := g.run(ctx, g.Repo, "rev-parse", "--verify", "--quiet", rev+"^{commit}")
	if err != nil || s == "" {
		return "", fmt.Errorf("cannot resolve %q to a commit", rev)
	}
	return s, nil
}

// IsBranch reports whether ref names a local or remote-tracking branch.
func (g Git) IsBranch(ctx context.Context, ref string) bool {
	for _, p := range []string{"refs/heads/", "refs/remotes/"} {
		if _, err := g.run(ctx, g.Repo, "show-ref", "--verify", "--quiet", p+ref); err == nil {
			return true
		}
	}
	return false
}

// RevList returns the non-merge commits in base..ref, oldest first.
func (g Git) RevList(ctx context.Context, base, ref string) ([]string, error) {
	s, err := g.run(ctx, g.Repo, "rev-list", "--reverse", "--no-merges", base+".."+ref)
	if err != nil {
		return nil, err
	}
	return fields(s), nil
}

// Subject returns a commit's subject line.
func (g Git) Subject(ctx context.Context, sha string) string {
	s, err := g.run(ctx, g.Repo, "log", "-1", "--format=%s", sha)
	if err != nil {
		return "?"
	}
	return s
}

// CommitFiles returns the files a commit changes.
func (g Git) CommitFiles(ctx context.Context, sha string) ([]string, error) {
	s, err := g.run(ctx, g.Repo, "diff-tree", "--no-commit-id", "--name-only", "-r", "-m", "--root", sha)
	if err != nil {
		return nil, err
	}
	return fields(s), nil
}

func fields(s string) []string {
	var out []string
	for _, l := range strings.Split(s, "\n") {
		if l = strings.TrimSpace(l); l != "" {
			out = append(out, l)
		}
	}
	return out
}

func firstLines(s string, n int) string {
	lines := strings.Split(s, "\n")
	if len(lines) > n {
		lines = lines[:n]
	}
	return strings.Join(lines, "\n")
}

// RefResolver is what the cherry-pick planner needs from git.
type RefResolver interface {
	Resolve(ctx context.Context, rev string) (string, error)
	IsBranch(ctx context.Context, ref string) bool
	RevList(ctx context.Context, base, ref string) ([]string, error)
}

// Pick is one ref's commits to cherry-pick, oldest first.
type Pick struct {
	Ref     string
	Branch  bool
	Commits []string
}

// PlanPicks turns refs into ordered commits. A branch means the commits
// base..branch; a commit means itself. A commit that an earlier ref already
// supplies is not repeated. A ref that supplies nothing is an error: it is
// almost certainly already on the base, or a wrong name.
func PlanPicks(ctx context.Context, r RefResolver, base string, refs []string) ([]Pick, error) {
	if len(refs) == 0 {
		return nil, fmt.Errorf("no refs given")
	}
	seen := map[string]bool{}
	var out []Pick
	for _, ref := range refs {
		if strings.HasPrefix(ref, "-") {
			return nil, fmt.Errorf("ref %q must not start with '-'", ref)
		}
		p := Pick{Ref: ref}
		var commits []string
		if r.IsBranch(ctx, ref) {
			p.Branch = true
			cs, err := r.RevList(ctx, base, ref)
			if err != nil {
				return nil, err
			}
			commits = cs
		} else {
			sha, err := r.Resolve(ctx, ref)
			if err != nil {
				return nil, err
			}
			commits = []string{sha}
		}
		for _, c := range commits {
			if !seen[c] {
				seen[c] = true
				p.Commits = append(p.Commits, c)
			}
		}
		if len(p.Commits) == 0 {
			return nil, fmt.Errorf("ref %q adds no commits beyond the base (already on it, or a repeat)", ref)
		}
		out = append(out, p)
	}
	return out, nil
}

// cherryPick applies commits in one worktree. On failure it returns the
// conflicted files (possibly none) after aborting the pick.
func (g Git) cherryPick(ctx context.Context, wt string, commits []string) (conflicts []string, err error) {
	for _, c := range commits {
		if _, e := g.run(ctx, wt, "cherry-pick", c); e != nil {
			files, _ := g.run(ctx, wt, "diff", "--name-only", "--diff-filter=U")
			_, _ = g.run(ctx, wt, "cherry-pick", "--abort")
			return fields(files), fmt.Errorf("cherry-pick %s: %w", short(c), e)
		}
	}
	return nil, nil
}

func (g Git) head(ctx context.Context, wt string) (string, error) {
	return g.run(ctx, wt, "rev-parse", "HEAD")
}

func (g Git) addWorktree(ctx context.Context, wt, base string) error {
	_, err := g.run(ctx, g.Repo, "worktree", "add", "--detach", wt, base)
	return err
}

func (g Git) removeWorktree(ctx context.Context, wt string) error {
	if _, err := g.run(ctx, g.Repo, "worktree", "remove", "--force", wt); err != nil {
		return err
	}
	_, _ = g.run(ctx, g.Repo, "worktree", "prune")
	return nil
}

func short(sha string) string {
	if len(sha) > 9 {
		return sha[:9]
	}
	return sha
}
