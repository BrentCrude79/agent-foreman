package land

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestJunctionLeavesTargetAlone(t *testing.T) {
	root := t.TempDir()
	target := filepath.Join(root, "nm")
	if err := os.MkdirAll(target, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(target, "keep.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "link")
	ctx := context.Background()
	if err := makeJunction(ctx, link, target); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(link, "keep.txt")); err != nil {
		t.Fatal("junction does not reach the target")
	}
	if err := makeJunction(ctx, link, target); err == nil {
		t.Fatal("an existing link path must be refused")
	}
	if err := removeJunction(ctx, link); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(link); err == nil {
		t.Fatal("link still there")
	}
	if _, err := os.Stat(filepath.Join(target, "keep.txt")); err != nil {
		t.Fatal("removing the junction deleted the target's files")
	}
	if err := removeJunction(ctx, link); err != nil {
		t.Fatalf("removing a missing link must be fine: %v", err)
	}
}

func TestRemoveJunctionRefusesRealDirectory(t *testing.T) {
	d := filepath.Join(t.TempDir(), "real")
	os.MkdirAll(d, 0o755)
	os.WriteFile(filepath.Join(d, "f"), []byte("x"), 0o644)
	if err := removeJunction(context.Background(), d); err == nil {
		t.Fatal("a non-empty real directory must not be removed")
	}
	if _, err := os.Stat(filepath.Join(d, "f")); err != nil {
		t.Fatal("file lost")
	}
}

func TestVerdictCapAndExit(t *testing.T) {
	v := &Verdict{Label: "x", Base: "abc"}
	for i := 0; i < 8; i++ {
		v.Commits = append(v.Commits, fmt.Sprintf("sha%d subject", i))
	}
	for i := 0; i < 200; i++ {
		v.Findings = append(v.Findings, Finding{Suite: "alpha", Tag: "default", Pkg: "m/internal/p", Test: fmt.Sprintf("TestN%03d", i), Class: ClassNew, Lines: []string{"a", "b", "c"}})
	}
	for i := 0; i < 50; i++ {
		v.Findings = append(v.Findings, Finding{Suite: "other", Pkg: "m/q", Test: fmt.Sprintf("TestK%d", i), Class: ClassKnown})
	}
	out := v.Render()
	if n := strings.Count(out, "\n"); n > MaxVerdictLines {
		t.Fatalf("%d lines", n)
	}
	if !strings.Contains(out, "more NEW") || !strings.Contains(out, "known (50)") {
		t.Fatalf("verdict:\n%s", out)
	}
	if v.Exit() != ExitNew {
		t.Fatal("exit")
	}
	if (&Verdict{Build: []BuildOutcome{{Failed: "vet"}}}).Exit() != ExitBuild {
		t.Fatal("build exit")
	}
	if (&Verdict{Build: []BuildOutcome{{Problem: "buildbox down"}, {Failed: "vet"}}}).Exit() != ExitHost {
		t.Fatal("host exit")
	}
	if (&Verdict{}).Exit() != ExitClean {
		t.Fatal("clean")
	}
}
