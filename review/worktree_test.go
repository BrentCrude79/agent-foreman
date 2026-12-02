package review

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// A worktree reviewer on a range whose head is not the repo HEAD reviews a
// detached worktree at the head; the main checkout is untouched; cleanup
// removes the worktree.
func TestWorktreeAtRangeHeadAndCleanup(t *testing.T) {
	repo, base, head := testRepo(t)
	s, _ := testSettings(t, repo)
	if _, err := Plan(s, PlanOptions{Name: "wt-a", Range: base + ".." + head, Grade: "G1"}, time.Now()); err != nil {
		t.Fatal(err)
	}
	p, _ := LoadPlan(s, "wt-a")
	// The repo moves on after the plan.
	if err := os.WriteFile(filepath.Join(repo, "a.go"), []byte("package a\n\nfunc f() int { return 3 }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := gitOut(repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-am", "three"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(repo, "dirty.txt"), []byte("mine"), 0o644); err != nil {
		t.Fatal(err)
	}

	got, err := reviewRepo(s, p, "rev-a", io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	if got == repo || got != worktreePath(s, p, "rev-a") {
		t.Fatalf("the review repo is %s, want the review worktree %s", got, worktreePath(s, p, "rev-a"))
	}
	if b, _ := os.ReadFile(filepath.Join(got, "a.go")); !strings.Contains(string(b), "return 2") {
		t.Errorf("the review worktree is not at the range head: %s", b)
	}
	if b, _ := os.ReadFile(filepath.Join(repo, "a.go")); !strings.Contains(string(b), "return 3") {
		t.Errorf("the main checkout was touched: %s", b)
	}

	cleanupWorktree(s, p, "rev-a", io.Discard)
	if _, err := os.Stat(got); err == nil {
		t.Error("the review worktree stays")
	}
	if _, err := os.Stat(filepath.Join(repo, "dirty.txt")); err != nil {
		t.Errorf("cleanup touched the main checkout: %v", err)
	}

	// A range whose head is the repo HEAD still gets its own worktree: the
	// main checkout has uncommitted edits (dirty.txt) a reviewer must not see.
	if _, err := Plan(s, PlanOptions{Name: "wt-b", Range: base + "..HEAD", Grade: "G1"}, time.Now()); err != nil {
		t.Fatal(err)
	}
	p2, _ := LoadPlan(s, "wt-b")
	r, err := reviewRepo(s, p2, "rev-a", io.Discard)
	if err != nil || r == repo || r != worktreePath(s, p2, "rev-a") {
		t.Fatalf("head == HEAD must still get a review worktree: %q %v", r, err)
	}
	if _, err := os.Stat(filepath.Join(r, "dirty.txt")); err == nil {
		t.Error("the review worktree holds the main checkout's uncommitted file")
	}
	cleanupWorktree(s, p2, "rev-a", io.Discard)
}
