// Package config loads and validates foreman's one JSON config. Everything
// deployment-specific lives here, not in code.
package config

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"regexp"
	"sort"
	"strings"
)

// DefaultPath is the config file, looked for in the working folder.
const DefaultPath = "config.json"

// Slot kinds used by the land command.
const (
	KindHeavy  = "heavy"  // a Go build, vet or test run on a remote runner
	KindGoTest = "gotest" // a go test run on the local machine
	KindNode   = "node"   // an npm/node run on the local machine
)

// DefaultWorkerTaskName is the scheduled task's title when the config leaves
// workerTaskName out.
const DefaultWorkerTaskName = "Foreman Worker"

// DefaultRefusePatterns are the lines a remote runner prints when it will not
// take the job, the ones land checks when the config leaves refusePatterns out.
var DefaultRefusePatterns = []string{"refusing", "copy failed", "extract failed",
	"empty snapshot", "bad args", "bad label", "bad dir", "missing "}

// Config is the whole file.
type Config struct {
	// Repo is the main checkout. foreman only reads it (git worktree add,
	// rev-parse, rev-list); it never checks out, resets or commits there.
	Repo string `json:"repo"`
	// Worktrees is the folder holding land-<label> worktrees.
	Worktrees string `json:"worktrees"`
	// Out is foreman's output folder (baselines, verdicts, raw logs).
	Out string `json:"out"`
	// Master is the branch or rev used as the default base.
	Master string `json:"master"`
	// BuildHost is the host (a key of Hosts) used for build and vet.
	BuildHost string `json:"buildHost"`
	// BuildTargets are the package patterns for build and vet.
	BuildTargets []string `json:"buildTargets"`
	// ExcludePattern is a regular expression; packages whose import path
	// matches it are left out of build and vet.
	ExcludePattern string `json:"excludePattern"`
	// Tags are the build-tag variants every Go suite runs under.
	Tags []Tag `json:"tags"`
	// Hosts by name.
	Hosts map[string]Host `json:"hosts"`
	// Suites by name. Go suites and node suites share the map.
	Suites map[string]Suite `json:"suites"`
	// SuiteOrder fixes the order suites are listed in (default: sorted).
	SuiteOrder []string `json:"suiteOrder"`
	// Junctions are directories a node suite needs inside a worktree.
	Junctions map[string]Junction `json:"junctions"`
	// RefusePatterns are the lines a remote runner prints when it will not take
	// the job; land treats such a run as the host's problem, not the tests'.
	// Empty means DefaultRefusePatterns.
	RefusePatterns []string `json:"refusePatterns"`
	// MaxReruns is the most failing tests rerun alone (default 10).
	MaxReruns int `json:"maxReruns"`
	// RerunCount is the -count for a rerun (default 5).
	RerunCount int `json:"rerunCount"`

	// --- the search, symbols and embed commands ---

	// ModelHost is the ssh alias of the machine the embedding pair runs on.
	ModelHost string `json:"modelHost"`
	// RepoRoot is the checkout search and symbols read (read-only).
	RepoRoot string `json:"repoRoot"`
	// IndexDir is the folder the symbol and embedding indexes live in.
	IndexDir string `json:"indexDir"`
	// BenchFile is where "search bench" appends its results (default: bench.md
	// inside IndexDir).
	BenchFile string `json:"benchFile"`
	// TSModule is the path of typescript.js the symbols build uses to index
	// TypeScript files; empty skips TypeScript.
	TSModule string `json:"tsModule"`
	// NotesRoot is the folder of working notes search may read.
	NotesRoot string `json:"notesRoot"`
	// NotesGlobs are the note files under NotesRoot a search or an index may
	// read, relative to it (for example "questions/*.md"). Empty means not
	// set, which is symbols.DefaultNotesGlobs.
	NotesGlobs []string `json:"notesGlobs"`
	// SymbolsRoots are the path patterns the symbols allowlist may index and
	// grep, matched against the repo-relative tree ("internal/**" is
	// everything under internal/, "docs/notes/*.md" one level of markdown).
	// Empty means not set, which is symbols.DefaultRoots: every path the deny
	// list lets through.
	SymbolsRoots []string `json:"symbolsRoots"`
	// SymbolsDeny are the path parts never read whatever else matches. Empty
	// means not set, which is symbols.DefaultDeny.
	SymbolsDeny []string `json:"symbolsDeny"`
	// DenywordsPath is the deny-word list every chunk and note is scanned
	// against; DenywordsDocPath is the extra list for documents and notes.
	// Both are required by the scanner, so both always point at a file.
	DenywordsPath    string `json:"denywordsPath"`
	DenywordsDocPath string `json:"denywordsDocPath"`
	// EmbedPort and RerankPort are the ports the pair servers listen on
	// remotely (0: embed's own defaults).
	EmbedPort  int `json:"embedPort"`
	RerankPort int `json:"rerankPort"`
	// KeyFile is the pair key's file path on ModelHost (empty: the pair
	// scripts' own). Only the path is configured, never its contents.
	KeyFile string `json:"keyFile"`
	// EmbedModel names the embedding model, part of the index identity
	// (empty: embed's own name). CorpusName is the corpus the query
	// instruction talks about (empty: "this codebase").
	EmbedModel string `json:"embedModel"`
	CorpusName string `json:"corpusName"`
	// EmbedModelFile and RerankModelFile are the model files the two pair
	// servers load, by name in the model host's model folder. They have no
	// default: the pair script refuses to start without both.
	EmbedModelFile  string `json:"embedModelFile"`
	RerankModelFile string `json:"rerankModelFile"`
	// ServerExe is the llama-server program's path on ModelHost. It has no
	// default: the pair script refuses to start without it.
	ServerExe string `json:"serverExe"`
	// ModelRoot is the folder on ModelHost that holds the models\, logs\ and
	// run\ folders (default: agent-foreman-models in the user's profile
	// folder; the pair script applies it, so the config leaves it empty).
	ModelRoot string `json:"modelRoot"`
	// SkipGameCheck turns off the pair script's Windows Steam running-game
	// check (default false: "start" refuses while a Steam game runs).
	SkipGameCheck bool `json:"skipGameCheck"`
	// MaxCardUsedGB is the most graphics memory (GB, dedicated use across
	// the model host's cards) that may be in use when "start" runs; above
	// it the pair script refuses (0: the script's own 12).
	MaxCardUsedGB float64 `json:"maxCardUsedGB"`

	// --- the worker command ---

	// WorkerTaskName is the title of the logon task "worker task -print"
	// builds a registration command for (default DefaultWorkerTaskName).
	WorkerTaskName string `json:"workerTaskName"`
}

// Tag is one build-tag variant. Tags is the -tags value, empty for default.
type Tag struct {
	Name string `json:"name"`
	Tags string `json:"tags"`
	// BuildOnly builds and vets this variant but runs no go suite under it:
	// a variant can be built and vetted without being tested.
	BuildOnly bool `json:"buildOnly"`
}

// Host is a machine jobs run on.
type Host struct {
	// Local runs commands on this machine.
	Local bool `json:"local"`
	// Runner is the command prefix for a remote host. foreman appends
	// <src-dir> <label> --rev <sha> -- <go args...>.
	Runner []string `json:"runner"`
	// Slots are the concurrent-job limits by kind.
	Slots map[string]int `json:"slots"`
}

// Suite is one configured test suite.
type Suite struct {
	// Kind is "go" or "node".
	Kind string `json:"kind"`
	// Packages are the go test package patterns (go suites).
	Packages []string `json:"packages"`
	// Rest marks the one go suite that tests every package no other go suite
	// names (minus excludePattern). It has no packages of its own; they are
	// computed at land time.
	Rest bool `json:"rest"`
	// GoFlags are the go test flags, for example ["-p","2","-count=1","-timeout","60m"].
	// Do not include -json or -tags: foreman adds them.
	GoFlags []string `json:"goFlags"`
	// Timeout is the go test -timeout value, repeated for reruns (go suites).
	Timeout string `json:"timeout"`
	// Hosts are the hosts this suite's runs are spread over (round robin by tag).
	Hosts []string `json:"hosts"`
	// Host is the single host of a node suite.
	Host string `json:"host"`
	// Dir is the node suite's working folder inside the worktree.
	Dir string `json:"dir"`
	// ChangedPrefix limits a node suite to a worktree that changed files under it.
	// "*" means any change at all.
	ChangedPrefix string `json:"changedPrefix"`
	// Junction names the Junctions entry the suite needs.
	Junction string `json:"junction"`
	// Steps are a node suite's commands, run in order inside Dir.
	Steps []Step `json:"steps"`
}

// Step is one command of a node suite.
type Step struct {
	Name string   `json:"name"`
	Cmd  []string `json:"cmd"`
	// AppendChangedTests appends the changed test files (relative to Dir)
	// matching TestFilePattern to the command; with none, the step is skipped.
	AppendChangedTests bool   `json:"appendChangedTests"`
	TestFilePattern    string `json:"testFilePattern"`
	// RerunTimeouts marks a jest step:
	// land adds --json --outputFile, and when every failure is a timeout in a
	// test file outside the diff, it reruns each such file alone RerunCount
	// times (--runTestsByPath); all clean = flaky, as a Go rerun; else NEW.
	RerunTimeouts bool `json:"rerunTimeouts"`
}

// Junction is a node_modules style directory shared into a worktree.
type Junction struct {
	// Path is relative to the worktree root.
	Path string `json:"path"`
	// Target is the real directory.
	Target string `json:"target"`
}

// Defaults returns the config with every default applied and nothing else
// set. It is what the search, symbols and embed commands run on when the
// config file cannot be read; it is not a valid config for land and worker.
func Defaults() *Config {
	c := &Config{}
	c.applyDefaults()
	return c
}

// Load reads and validates the config at path.
func Load(path string) (*Config, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("config: %w", err)
	}
	return Parse(b, path)
}

// Parse decodes, defaults and validates config bytes; name is used in errors.
func Parse(b []byte, name string) (*Config, error) {
	var c Config
	dec := json.NewDecoder(strings.NewReader(string(b)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		return nil, fmt.Errorf("config %s: %w", name, err)
	}
	c.applyDefaults()
	if err := c.Validate(); err != nil {
		return nil, fmt.Errorf("config %s: %w", name, err)
	}
	return &c, nil
}

// AddFlag registers -config on fs and returns the pointer to its value.
func AddFlag(fs *flag.FlagSet) *string {
	return fs.String("config", DefaultPath, "path to the foreman config JSON")
}

func (c *Config) applyDefaults() {
	if c.Master == "" {
		c.Master = "master"
	}
	if c.MaxReruns == 0 {
		c.MaxReruns = 10
	}
	if c.RerunCount == 0 {
		c.RerunCount = 5
	}
	if len(c.BuildTargets) == 0 {
		c.BuildTargets = []string{"./..."}
	}
	if len(c.Tags) == 0 {
		c.Tags = []Tag{{Name: "default"}}
	}
	if c.ModelHost == "" {
		c.ModelHost = "example-host"
	}
	if c.RepoRoot == "" {
		c.RepoRoot = "."
	}
	if c.IndexDir == "" {
		c.IndexDir = "./.foreman-index"
	}
	if c.BenchFile == "" {
		c.BenchFile = c.IndexDir + "/bench.md"
	}
	if c.WorkerTaskName == "" {
		c.WorkerTaskName = DefaultWorkerTaskName
	}
	if c.NotesRoot == "" {
		c.NotesRoot = "./notes"
	}
	if c.DenywordsPath == "" {
		c.DenywordsPath = "./denywords.txt"
	}
	if c.DenywordsDocPath == "" {
		c.DenywordsDocPath = "./denywords-doc.txt"
	}
	// KeyFile, TSModule, ModelRoot, the two pair ports and the model, corpus
	// and server keys keep their zero value: empty or 0 means "not set", and
	// the packages' own defaults apply (the pair script keeps no model or
	// program names of its own and refuses to start without them; it applies
	// the model folder default itself). symbolsRoots, symbolsDeny and notesGlobs
	// stay unset the same way: symbols falls back to DefaultRoots, DefaultDeny
	// and DefaultNotesGlobs.
	for n, s := range c.Suites {
		if s.Kind == "" {
			s.Kind = "go"
		}
		c.Suites[n] = s
	}
}

var nameRE = regexp.MustCompile(`^[A-Za-z0-9_]{1,40}$`)
var tagValueRE = regexp.MustCompile(`^[A-Za-z0-9_,]*$`)

// badRelPattern reports a path pattern that names something outside the
// folder it is read from, or nothing at all.
func badRelPattern(p string) bool {
	return p == "" || strings.Contains(p, "..") || strings.Contains(p, ":") ||
		strings.HasPrefix(p, "/") || strings.HasPrefix(p, "\\")
}

// Validate checks the config for the mistakes that would otherwise surface
// as a confusing failure in the middle of a landing.
func (c *Config) Validate() error {
	var errs []error
	bad := func(format string, a ...any) { errs = append(errs, fmt.Errorf(format, a...)) }

	if c.Repo == "" {
		bad("repo is required")
	}
	if c.Worktrees == "" {
		bad("worktrees is required")
	}
	if c.Out == "" {
		bad("out is required")
	}
	if c.Repo != "" && c.Worktrees != "" && SamePath(c.Repo, c.Worktrees) {
		bad("worktrees must not be the repo folder")
	}
	if c.ExcludePattern != "" {
		if _, err := regexp.Compile(c.ExcludePattern); err != nil {
			bad("excludePattern: %v", err)
		}
	}
	if c.MaxReruns < 0 || c.RerunCount < 1 {
		bad("maxReruns must be >= 0 and rerunCount >= 1")
	}
	seenTag := map[string]bool{}
	for _, t := range c.Tags {
		if !nameRE.MatchString(t.Name) {
			bad("tag name %q must match %s", t.Name, nameRE)
		}
		if seenTag[t.Name] {
			bad("duplicate tag name %q", t.Name)
		}
		seenTag[t.Name] = true
		if !tagValueRE.MatchString(t.Tags) {
			bad("tag %q: -tags value %q has characters outside letters, digits, _ and ,", t.Name, t.Tags)
		}
	}
	if len(c.Hosts) == 0 {
		bad("at least one host is required")
	}
	for name, h := range c.Hosts {
		if !nameRE.MatchString(name) {
			bad("host name %q must match %s", name, nameRE)
		}
		if !h.Local && len(h.Runner) == 0 {
			bad("host %s: a remote host needs a runner", name)
		}
		if h.Local && len(h.Runner) > 0 {
			bad("host %s: local and runner are exclusive", name)
		}
		if len(h.Slots) == 0 {
			bad("host %s: slots are required", name)
		}
		for k, n := range h.Slots {
			if n < 1 {
				bad("host %s: slot kind %s needs a limit >= 1", name, k)
			}
		}
	}
	hasGo := false
	for _, s := range c.Suites {
		if s.Kind == "go" {
			hasGo = true
		}
	}
	if c.BuildHost != "" {
		if h, ok := c.Hosts[c.BuildHost]; !ok {
			bad("buildHost %q is not a configured host", c.BuildHost)
		} else if h.Local {
			bad("buildHost %q is local: build and vet run on a remote runner", c.BuildHost)
		} else if h.Slots[KindHeavy] < 1 {
			bad("buildHost %q has no %q slots", c.BuildHost, KindHeavy)
		}
	} else if hasGo {
		bad("buildHost is required when there are go suites")
	}
	for _, n := range c.SuiteOrder {
		if _, ok := c.Suites[n]; !ok {
			bad("suiteOrder names unknown suite %q", n)
		}
	}
	nRest := 0
	for name, s := range c.Suites {
		if !nameRE.MatchString(name) {
			bad("suite name %q must match %s", name, nameRE)
		}
		switch s.Kind {
		case "go":
			if s.Rest {
				if len(s.Packages) > 0 {
					bad("suite %s: a rest suite has no packages of its own (they are computed at land time)", name)
				}
				nRest++
				if nRest > 1 {
					bad("suite %s: only one suite may be rest", name)
				}
			} else if len(s.Packages) == 0 {
				bad("suite %s: packages are required", name)
			}
			if len(s.Hosts) == 0 {
				bad("suite %s: hosts are required", name)
			}
			for _, h := range s.Hosts {
				host, ok := c.Hosts[h]
				if !ok {
					bad("suite %s: unknown host %q", name, h)
					continue
				}
				kind := KindHeavy
				if host.Local {
					kind = KindGoTest
				}
				if host.Slots[kind] < 1 {
					bad("suite %s: host %s has no %q slots", name, h, kind)
				}
			}
			if s.Timeout == "" {
				bad("suite %s: timeout is required", name)
			}
			for _, f := range s.GoFlags {
				if f == "-json" || f == "-tags" || strings.HasPrefix(f, "-tags=") {
					bad("suite %s: goFlags must not contain %s (foreman adds it)", name, f)
				}
			}
		case "node":
			if s.Rest {
				bad("suite %s: rest is for go suites only", name)
			}
			host, ok := c.Hosts[s.Host]
			switch {
			case !ok:
				bad("suite %s: unknown host %q", name, s.Host)
			case !host.Local:
				bad("suite %s: node suites run on a local host", name)
			case host.Slots[KindNode] < 1:
				bad("suite %s: host %s has no %q slots", name, s.Host, KindNode)
			}
			if s.Dir == "" || s.ChangedPrefix == "" {
				bad("suite %s: dir and changedPrefix are required", name)
			}
			if len(s.Steps) == 0 {
				bad("suite %s: steps are required", name)
			}
			for i, st := range s.Steps {
				if len(st.Cmd) == 0 || st.Name == "" {
					bad("suite %s: step %d needs a name and a cmd", name, i)
				}
				if st.AppendChangedTests {
					if _, err := regexp.Compile(st.TestFilePattern); err != nil || st.TestFilePattern == "" {
						bad("suite %s: step %s needs a valid testFilePattern", name, st.Name)
					}
				}
				if st.RerunTimeouts && !nameRE.MatchString(st.Name) {
					bad("suite %s: step %q with rerunTimeouts needs a name matching %s (it names the rerun logs)", name, st.Name, nameRE)
				}
			}
			if s.Junction != "" {
				if _, ok := c.Junctions[s.Junction]; !ok {
					bad("suite %s: unknown junction %q", name, s.Junction)
				}
			}
		default:
			bad("suite %s: kind must be go or node, not %q", name, s.Kind)
		}
	}
	for name, j := range c.Junctions {
		if j.Path == "" || j.Target == "" {
			bad("junction %s: path and target are required", name)
		}
		if strings.Contains(j.Path, "..") || strings.HasPrefix(j.Path, "/") || strings.Contains(j.Path, ":") || strings.HasPrefix(j.Path, "\\") {
			bad("junction %s: path must be relative and stay inside the worktree", name)
		}
	}
	for i, p := range c.SymbolsRoots {
		if badRelPattern(p) {
			bad("symbolsRoots[%d] must be a repo-relative path pattern, got %q", i, p)
		}
	}
	for i, p := range c.NotesGlobs {
		if badRelPattern(p) {
			bad("notesGlobs[%d] must be a relative path pattern under notesRoot, got %q", i, p)
		}
	}
	return errors.Join(errs...)
}

// SuiteNames returns suite names in SuiteOrder, then the rest sorted.
func (c *Config) SuiteNames() []string {
	seen := map[string]bool{}
	var out []string
	for _, n := range c.SuiteOrder {
		if !seen[n] {
			seen[n] = true
			out = append(out, n)
		}
	}
	var rest []string
	for n := range c.Suites {
		if !seen[n] {
			rest = append(rest, n)
		}
	}
	sort.Strings(rest)
	return append(out, rest...)
}

// SlotLimits returns host -> kind -> limit, the shape the slots package takes.
func (c *Config) SlotLimits() map[string]map[string]int {
	out := map[string]map[string]int{}
	for n, h := range c.Hosts {
		m := map[string]int{}
		for k, v := range h.Slots {
			m[k] = v
		}
		out[n] = m
	}
	return out
}

// SamePath compares two paths ignoring slash direction, case and a trailing slash.
func SamePath(a, b string) bool {
	n := func(s string) string {
		s = strings.ReplaceAll(s, "\\", "/")
		s = strings.TrimRight(s, "/")
		return strings.ToLower(s)
	}
	return n(a) == n(b)
}
