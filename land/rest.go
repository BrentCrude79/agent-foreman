package land

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// maxPatternChars is the runner's limit on the joined package list, the
// same one buildTargets uses.
const maxPatternChars = 6000

// restCover is one go suite's package pattern, in module-relative form.
type restCover struct {
	dir       string // "" is the module root
	recursive bool   // ./dir/... (the dir and everything under it)
}

// parseCover reads a go package pattern such as ./a/b/..., ./a/b or ./a/b/.
func parseCover(p string) restCover {
	p = strings.ReplaceAll(p, "\\", "/")
	rec := false
	if p == "..." || strings.HasSuffix(p, "/...") {
		rec = true
		p = strings.TrimSuffix(strings.TrimSuffix(p, "..."), "/")
	}
	p = strings.TrimPrefix(p, "./")
	p = strings.Trim(p, "/")
	if p == "." {
		p = ""
	}
	return restCover{dir: p, recursive: rec}
}

func (c restCover) covers(rel string) bool {
	if rel == c.dir {
		return true
	}
	if !c.recursive {
		return false
	}
	return c.dir == "" || strings.HasPrefix(rel, c.dir+"/")
}

// covered reports whether any pattern covers the module-relative package.
func covered(patterns []string, rel string) bool {
	for _, p := range patterns {
		if parseCover(p).covers(rel) {
			return true
		}
	}
	return false
}

// relPackage strips the module path from an import path; the module's own
// root package is "".
func relPackage(mod, pkg string) string {
	if pkg == mod {
		return ""
	}
	return strings.TrimPrefix(pkg, mod+"/")
}

// restPackages returns the module-relative packages of listed (import
// paths) that neither match exclude nor are covered by another suite's
// patterns, and how many the exclude pattern removed.
func restPackages(mod string, listed []string, exclude *regexp.Regexp, others []string) (rest []string, excluded int) {
	for _, pkg := range listed {
		if exclude != nil && exclude.MatchString(pkg) {
			excluded++
			continue
		}
		rel := relPackage(mod, pkg)
		if covered(others, rel) {
			continue
		}
		rest = append(rest, rel)
	}
	return rest, excluded
}

// compressPatterns turns the rest set into go package patterns. A directory
// whose every listed package (itself included) is in the rest set becomes
// ./dir/...; otherwise its own package (if in the set) is listed as ./dir
// and its child directories are visited. all is every module-relative
// package go list printed, rest the subset to test. The output is sorted.
func compressPatterns(all, rest []string) []string {
	inRest := map[string]bool{}
	for _, r := range rest {
		inRest[r] = true
	}
	var out []string
	var visit func(dir string, pkgs []string)
	visit = func(dir string, pkgs []string) {
		// pkgs: every listed package at dir or below it.
		nRest := 0
		for _, p := range pkgs {
			if inRest[p] {
				nRest++
			}
		}
		if nRest == 0 {
			return
		}
		if nRest == len(pkgs) {
			if dir == "" {
				out = append(out, "./...")
			} else {
				out = append(out, "./"+dir+"/...")
			}
			return
		}
		children := map[string][]string{}
		for _, p := range pkgs {
			if p == dir {
				continue
			}
			sub := strings.TrimPrefix(p, dir)
			sub = strings.TrimPrefix(sub, "/")
			seg := sub
			if i := strings.Index(sub, "/"); i >= 0 {
				seg = sub[:i]
			}
			child := seg
			if dir != "" {
				child = dir + "/" + seg
			}
			children[child] = append(children[child], p)
		}
		if inRest[dir] {
			if dir == "" {
				out = append(out, ".")
			} else {
				out = append(out, "./"+dir)
			}
		}
		for c, ps := range children {
			visit(c, ps)
		}
	}
	visit("", all)
	sort.Strings(out)
	return out
}

// restPatterns is the whole pure computation: the compressed patterns for
// one tag, and the number of packages the exclude pattern removed. It fails
// when the joined list is over the runner's limit; it never drops packages.
func restPatterns(mod string, listed []string, exclude *regexp.Regexp, others []string) (patterns []string, excluded int, err error) {
	rest, excluded := restPackages(mod, listed, exclude, others)
	all := make([]string, len(listed))
	for i, p := range listed {
		all[i] = relPackage(mod, p)
	}
	patterns = compressPatterns(all, rest)
	if n := len(strings.Join(patterns, " ")); n > maxPatternChars {
		return nil, excluded, fmt.Errorf("the rest suite's package list is %d characters after compression, over the runner's %d limit (%d patterns); cover more packages in other suites or raise the limit", n, maxPatternChars, len(patterns))
	}
	return patterns, excluded, nil
}

// otherPatterns are the package patterns of every go suite except the rest one.
func (l *Land) otherPatterns() []string {
	var out []string
	for _, name := range l.Cfg.SuiteNames() {
		s := l.Cfg.Suites[name]
		if s.Kind == "go" && !s.Rest {
			out = append(out, s.Packages...)
		}
	}
	return out
}

// resolveRest computes the package patterns of every rest job in jobs, one
// go list per tag, in worktree wt. It fills jobs[i].Pkgs.
func (l *Land) resolveRest(ctx context.Context, wt string, jobs []goJob) error {
	var re *regexp.Regexp
	if l.Cfg.ExcludePattern != "" {
		re = regexp.MustCompile(l.Cfg.ExcludePattern)
	}
	others := l.otherPatterns()
	mod := ""
	byTag := map[string][]string{}
	for i := range jobs {
		j := &jobs[i]
		if !l.Cfg.Suites[j.Suite].Rest {
			continue
		}
		if pk, ok := byTag[j.Tag.Name]; ok {
			j.Pkgs = pk
			continue
		}
		if mod == "" {
			out, err := goOut(ctx, wt, "list", "-m")
			if err != nil {
				return fmt.Errorf("rest suite: go list -m failed: %v", err)
			}
			mod = strings.TrimSpace(firstLines(out, 1))
			if mod == "" {
				return fmt.Errorf("rest suite: go list -m printed no module path")
			}
		}
		args := []string{"list"}
		if j.Tag.Tags != "" {
			args = append(args, "-tags", j.Tag.Tags)
		}
		args = append(args, "./...")
		out, err := goOut(ctx, wt, args...)
		if err != nil {
			return fmt.Errorf("rest suite: tag %s: go list failed: %v", j.Tag.Name, err)
		}
		pk, _, err := restPatterns(mod, fields(out), re, others)
		if err != nil {
			return fmt.Errorf("rest suite: tag %s: %v", j.Tag.Name, err)
		}
		if len(pk) == 0 {
			return fmt.Errorf("rest suite: tag %s: every package is covered or excluded; remove the rest suite or the overlap", j.Tag.Name)
		}
		byTag[j.Tag.Name] = pk
		j.Pkgs = pk
	}
	return nil
}

// goOut runs go -C wt args... and returns stdout; on failure the error
// carries the first stderr lines.
func goOut(ctx context.Context, wt string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, "go", append([]string{"-C", filepath.ToSlash(wt)}, args...)...)
	var so, se bytes.Buffer
	cmd.Stdout, cmd.Stderr = &so, &se
	if err := cmd.Run(); err != nil {
		return "", fmt.Errorf("%v: %s", err, firstLines(strings.TrimSpace(se.String()), 3))
	}
	return so.String(), nil
}

// dryRun prints the plan. A rest suite's packages come from go list, so
// when one is selected the dry run makes the land worktree, applies the
// picks, computes the patterns, prints them, and removes the worktree.
func (l *Land) dryRun(ctx context.Context, p *plan, o RunOptions) int {
	hasRest := false
	for _, j := range p.GoJobs {
		if l.Cfg.Suites[j.Suite].Rest {
			hasRest = true
		}
	}
	if !hasRest {
		l.printPlan(p, o)
		return ExitClean
	}
	if err := l.safeWorktree(p.WT); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	if _, err := os.Lstat(p.WT); err == nil {
		l.printf("land: %s already exists; the dry run needs a temporary worktree there: remove it or pick another -label\n", p.WT)
		return ExitUsage
	}
	if err := os.MkdirAll(l.Cfg.Worktrees, 0o755); err != nil {
		l.printf("land: %v\n", err)
		return ExitInternal
	}
	if err := l.Git.addWorktree(ctx, p.WT, p.BaseSHA); err != nil {
		l.printf("land: cannot create the temporary worktree: %v\n", err)
		return ExitInternal
	}
	defer l.cleanup(p.WT, nil)
	for _, pk := range p.Picks {
		if conflicts, err := l.Git.cherryPick(ctx, p.WT, pk.Commits); err != nil {
			l.printf("land: CONFLICT while applying %s onto %s (%s)\n", pk.Ref, short(p.BaseSHA), strings.Join(conflicts, ", "))
			return ExitConflict
		}
	}
	if err := l.resolveRest(ctx, p.WT, p.GoJobs); err != nil {
		l.printf("land: %v\n", err)
		return ExitUsage
	}
	l.printPlan(p, o)
	return ExitClean
}
