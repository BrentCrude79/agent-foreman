package config

import (
	"strings"
	"testing"
)

const good = `{
 "repo":"/r","worktrees":"/w","out":"/o","buildHost":"host_a",
 "excludePattern":"/tmp$",
 "tags":[{"name":"default","tags":""},{"name":"lab_only","tags":"lab_only"}],
 "hosts":{"host_a":{"runner":["bash","run.sh"],"slots":{"heavy":2}},"host_b":{"local":true,"slots":{"gotest":3,"node":2}}},
 "suites":{
  "alpha":{"packages":["./a/..."],"goFlags":["-count=1"],"timeout":"60m","hosts":["host_a"]},
  "worker":{"kind":"node","host":"host_b","dir":"node","changedPrefix":"node","junction":"j","steps":[{"name":"t","cmd":["npm","test"]}]}
 },
 "junctions":{"j":{"path":"node/node_modules","target":"/real/nm"}}
}`

func TestGoodConfigAndDefaults(t *testing.T) {
	c, err := Parse([]byte(good), "t")
	if err != nil {
		t.Fatal(err)
	}
	if c.Master != "master" || c.MaxReruns != 10 || c.RerunCount != 5 {
		t.Fatalf("defaults %+v", c)
	}
	if got := c.SuiteNames(); len(got) != 2 {
		t.Fatalf("%v", got)
	}
	if c.SlotLimits()["host_a"]["heavy"] != 2 || c.SlotLimits()["host_b"]["gotest"] != 3 {
		t.Fatalf("%v", c.SlotLimits())
	}
}

func TestMissingPathKeysGetNeutralDefaults(t *testing.T) {
	// good names none of the search and embed keys, so every one of them must
	// come out neutral, and the pair ports, key file and model names must stay
	// unset.
	c, err := Parse([]byte(good), "t")
	if err != nil {
		t.Fatal(err)
	}
	if c.ModelHost != "example-host" || c.RepoRoot != "." || c.IndexDir != "./.foreman-index" ||
		c.NotesRoot != "./notes" || c.DenywordsPath != "./denywords.txt" || c.DenywordsDocPath != "./denywords-doc.txt" {
		t.Fatalf("neutral defaults: modelHost=%q repoRoot=%q indexDir=%q notesRoot=%q denywords=%q/%q",
			c.ModelHost, c.RepoRoot, c.IndexDir, c.NotesRoot, c.DenywordsPath, c.DenywordsDocPath)
	}
	if c.EmbedPort != 0 || c.RerankPort != 0 || c.KeyFile != "" {
		t.Fatalf("pair ports and key file must stay unset: %d %d %q", c.EmbedPort, c.RerankPort, c.KeyFile)
	}
	if c.EmbedModel != "" || c.CorpusName != "" || c.EmbedModelFile != "" || c.RerankModelFile != "" {
		t.Fatalf("model names must stay unset: %q %q %q %q",
			c.EmbedModel, c.CorpusName, c.EmbedModelFile, c.RerankModelFile)
	}
}

func TestBenchFileDefaultFollowsIndexDir(t *testing.T) {
	// benchFile unset must land next to the index folder; a set benchFile wins.
	c, err := Parse([]byte(good), "t")
	if err != nil {
		t.Fatal(err)
	}
	if c.IndexDir != "./.foreman-index" || c.BenchFile != "./.foreman-index/bench.md" {
		t.Fatalf("benchFile default: indexDir=%q benchFile=%q", c.IndexDir, c.BenchFile)
	}
	set := strings.Replace(good, `"out":"/o",`, `"out":"/o","benchFile":"./b/bench.md",`, 1)
	c, err = Parse([]byte(set), "t")
	if err != nil {
		t.Fatalf("a set benchFile must load: %v", err)
	}
	if c.BenchFile != "./b/bench.md" {
		t.Fatalf("set benchFile: %q", c.BenchFile)
	}
}

func TestRefusePatternsKey(t *testing.T) {
	// refusePatterns is optional: leaving it out means "not set" (the consumer
	// falls back to config.DefaultRefusePatterns), a set list wins.
	c, err := Parse([]byte(good), "t")
	if err != nil {
		t.Fatal(err)
	}
	if len(c.RefusePatterns) != 0 {
		t.Fatalf("refusePatterns should stay unset: %v", c.RefusePatterns)
	}
	set := strings.Replace(good, `"out":"/o",`, `"out":"/o","refusePatterns":["nope"],`, 1)
	c, err = Parse([]byte(set), "t")
	if err != nil {
		t.Fatalf("a set refusePatterns must load: %v", err)
	}
	if len(c.RefusePatterns) != 1 || c.RefusePatterns[0] != "nope" {
		t.Fatalf("set refusePatterns: %v", c.RefusePatterns)
	}
}

func TestSymbolsAndNotesPatternKeys(t *testing.T) {
	// symbolsRoots, symbolsDeny and notesGlobs are optional like
	// refusePatterns: leaving them out means "not set" (symbols falls back to
	// its own defaults), a set list wins, and a pattern that reaches outside
	// the folder it is read from is refused.
	c, err := Parse([]byte(good), "t")
	if err != nil {
		t.Fatal(err)
	}
	if len(c.SymbolsRoots) != 0 || len(c.SymbolsDeny) != 0 || len(c.NotesGlobs) != 0 {
		t.Fatalf("pattern keys should stay unset: %v %v %v", c.SymbolsRoots, c.SymbolsDeny, c.NotesGlobs)
	}
	set := strings.Replace(good, `"out":"/o",`, `"out":"/o","symbolsRoots":["internal/**"],"symbolsDeny":["_private"],"notesGlobs":["*.md"],`, 1)
	c, err = Parse([]byte(set), "t")
	if err != nil {
		t.Fatalf("set pattern keys must load: %v", err)
	}
	if len(c.SymbolsRoots) != 1 || c.SymbolsRoots[0] != "internal/**" ||
		len(c.SymbolsDeny) != 1 || c.SymbolsDeny[0] != "_private" ||
		len(c.NotesGlobs) != 1 || c.NotesGlobs[0] != "*.md" {
		t.Fatalf("set pattern keys: %v %v %v", c.SymbolsRoots, c.SymbolsDeny, c.NotesGlobs)
	}
	for _, p := range []string{`"symbolsRoots":["../etc"],`, `"notesGlobs":["/abs/*.md"],`, `"symbolsRoots":[""],`} {
		_, perr := Parse([]byte(strings.Replace(good, `"out":"/o",`, `"out":"/o",`+p, 1)), "t")
		if perr == nil || (!strings.Contains(perr.Error(), "symbolsRoots") && !strings.Contains(perr.Error(), "notesGlobs")) {
			t.Errorf("%s should be refused: err %v", p, perr)
		}
	}
}

func TestBadConfigs(t *testing.T) {
	cases := map[string]struct{ from, to, want string }{
		"no repo":           {`"repo":"/r",`, ``, "repo"},
		"build host local":  {`"buildHost":"host_a"`, `"buildHost":"host_b"`, "buildHost"},
		"unknown host":      {`"hosts":["host_a"]`, `"hosts":["nope"]`, "nope"},
		"json flag":         {`"goFlags":["-count=1"]`, `"goFlags":["-json"]`, "-json"},
		"tags flag":         {`"goFlags":["-count=1"]`, `"goFlags":["-tags","x"]`, "-tags"},
		"bad regex":         {`"/tmp$"`, `"(["`, "excludePattern"},
		"junction absolute": {`"path":"node/node_modules"`, `"path":"/abs/nm"`, "relative"},
		"unknown junction":  {`"junction":"j"`, `"junction":"zz"`, "zz"},
		"unknown field":     {`"out":"/o",`, `"out":"/o","bogus":1,`, "bogus"},
		"node on remote":    {`"host":"host_b"`, `"host":"host_a"`, "local"},
		"no slots":          {`"slots":{"heavy":2}`, `"slots":{}`, "slot"},
	}
	for name, c := range cases {
		if !strings.Contains(good, c.from) {
			t.Fatalf("%s: fixture lacks %q", name, c.from)
		}
		_, err := Parse([]byte(strings.Replace(good, c.from, c.to, 1)), "t")
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: err %v, want mention of %q", name, err, c.want)
		}
	}
}

func TestSamePath(t *testing.T) {
	if !SamePath("D:/a/b", `d:\a\b\`) {
		t.Fatal("same path in different spelling")
	}
	if SamePath("D:/a/b", "D:/a/c") {
		t.Fatal("different")
	}
}

func TestRestSuiteRules(t *testing.T) {
	withRest := strings.Replace(good, `"worker":`, `"rest":{"kind":"go","rest":true,"goFlags":["-count=1"],"timeout":"60m","hosts":["host_a"]},"worker":`, 1)
	if _, err := Parse([]byte(withRest), "t"); err != nil {
		t.Fatalf("a rest suite with no packages must load: %v", err)
	}
	cases := map[string]struct{ from, to, want string }{
		"rest with packages": {`"rest":{"kind":"go","rest":true,`, `"rest":{"kind":"go","rest":true,"packages":["./x/..."],`, "no packages"},
		"two rest suites":    {`"alpha":{"packages":["./a/..."],`, `"alpha":{"rest":true,`, "only one"},
		"rest on node":       {`"worker":{"kind":"node",`, `"worker":{"kind":"node","rest":true,`, "go suites only"},
	}
	for name, c := range cases {
		if !strings.Contains(withRest, c.from) {
			t.Fatalf("%s: fixture lacks %q", name, c.from)
		}
		_, err := Parse([]byte(strings.Replace(withRest, c.from, c.to, 1)), "t")
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: err %v, want mention of %q", name, err, c.want)
		}
	}
	// a non-rest go suite without packages is still refused
	if _, err := Parse([]byte(strings.Replace(good, `"packages":["./a/..."],`, ``, 1)), "t"); err == nil || !strings.Contains(err.Error(), "packages are required") {
		t.Errorf("err %v", err)
	}
}

func TestChangedPrefixStarAccepted(t *testing.T) {
	star := strings.Replace(good, `"changedPrefix":"node","junction":"j",`, `"changedPrefix":"*",`, 1)
	star = strings.Replace(star, `,
 "junctions":{"j":{"path":"node/node_modules","target":"/real/nm"}}`, ``, 1)
	if _, err := Parse([]byte(star), "t"); err != nil {
		t.Fatalf("changedPrefix * with no junction: %v", err)
	}
}

func TestDefaultsCarryTheAppliedDefaults(t *testing.T) {
	c := Defaults()
	if c.DenywordsPath != "./denywords.txt" || c.DenywordsDocPath != "./denywords-doc.txt" {
		t.Fatalf("Defaults() deny-word paths = %q, %q", c.DenywordsPath, c.DenywordsDocPath)
	}
}
