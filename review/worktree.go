package review

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// A reviewer with `worktree: true` reads a checkout of the range's head. When
// the repository's HEAD is another commit, foreman makes a detached worktree
// at the range head and passes that as {repo}. The main checkout's working
// tree is never touched.

// worktreePath is the detached review worktree of a set's reviewer. It sits
// beside the set's other files, never inside the repository.
func worktreePath(s Settings, p *PlanFile, reviewer string) string {
	return filepath.Join(Dir(s, p.Name), "worktree-"+reviewer)
}

// reviewRepo returns the {repo} for a worktree reviewer: always a fresh
// detached worktree at the range head, even when the repo HEAD is that head,
// so a reviewer never sees uncommitted edits or gets the main checkout.
func reviewRepo(s Settings, p *PlanFile, reviewer string, log io.Writer) (string, error) {
	cur, err := gitOut(p.Repo, "rev-parse", "HEAD")
	if err != nil {
		return "", fmt.Errorf("cannot read the repo HEAD: %w", err)
	}
	wt := worktreePath(s, p, reviewer)
	if _, err := os.Stat(wt); err == nil {
		// A leftover from an earlier run of the same name.
		cleanupWorktree(s, p, reviewer, log)
	}
	if _, err := gitOut(p.Repo, "worktree", "add", "--detach", wt, p.Head); err != nil {
		return "", fmt.Errorf("cannot make the review worktree %s at %s: %w", wt, short(p.Head), err)
	}
	fmt.Fprintf(log, "review worktree %s at %s (the repo HEAD is %s)\n", wt, short(p.Head), short(strings.TrimSpace(cur)))
	return wt, nil
}

// cleanupWorktree removes the review worktree of a set's reviewer. It does
// nothing when none was made. The only steps are `git worktree remove` and
// `git worktree prune`; nothing is deleted by path.
func cleanupWorktree(s Settings, p *PlanFile, reviewer string, log io.Writer) {
	wt := worktreePath(s, p, reviewer)
	if _, err := os.Stat(wt); err != nil {
		return
	}
	if _, err := gitOut(p.Repo, "worktree", "remove", "--force", wt); err != nil {
		fmt.Fprintf(log, "could not remove %s: %v\n", wt, err)
	}
	_, _ = gitOut(p.Repo, "worktree", "prune")
}
