package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"testing"

	"foreman/config"
	"foreman/embed"
	"foreman/symbols"
)

func resetWiring(t *testing.T) {
	model, corpus := embed.Model, embed.CorpusName
	t.Cleanup(func() {
		embed.Model, embed.CorpusName = model, corpus
		symbols.SetRoots(nil)
		symbols.SetDeny(nil)
		symbols.SetNotesGlobs(nil)
	})
}

func writeJSON(t *testing.T, m map[string]any) string {
	t.Helper()
	b, _ := json.Marshal(m)
	p := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(p, b, 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func baseCfg(t *testing.T) map[string]any {
	dir := t.TempDir()
	return map[string]any{
		"repo": filepath.Join(dir, "repo"), "worktrees": filepath.Join(dir, "wt"), "out": filepath.Join(dir, "out"),
		"hosts": map[string]any{"desktop": map[string]any{"local": true, "slots": map[string]int{"gotest": 1}}},
	}
}

// Every key the config holds for a package reaches that package once the
// config is loaded.
func TestConfigKeysReachTheirPackages(t *testing.T) {
	resetWiring(t)
	notes := t.TempDir()
	for _, f := range []string{"a/x.md", "b/y.md"} {
		p := filepath.Join(notes, f)
		os.MkdirAll(filepath.Dir(p), 0o755)
		os.WriteFile(p, []byte("n"), 0o644)
	}
	m := baseCfg(t)
	m["symbolsRoots"] = []string{"docs/**"}
	m["symbolsDeny"] = []string{"Hidden"}
	m["notesGlobs"] = []string{"a/*.md"}
	m["embedModel"] = "model-x"
	m["corpusName"] = "the corpus"
	c := foremanConfig(writeJSON(t, m), &bytes.Buffer{})
	if c.EmbedModel != "model-x" {
		t.Fatalf("config not loaded: %+v", c)
	}
	if symbols.Allowed("internal/x.go") || !symbols.Allowed("docs/y.md") {
		t.Fatal("symbolsRoots did not reach symbols")
	}
	if symbols.Allowed("docs/hidden/y.md") {
		t.Fatal("symbolsDeny did not reach symbols")
	}
	got := symbols.NoteFiles(notes)
	sort.Strings(got)
	if len(got) != 1 || filepath.Base(got[0]) != "x.md" {
		t.Fatalf("notesGlobs did not reach symbols: %v", got)
	}
	if embed.Model != "model-x" || embed.CorpusName != "the corpus" {
		t.Fatalf("embed model/corpus not set: %q %q", embed.Model, embed.CorpusName)
	}
}

// Unset keys leave the wide defaults and the packages' own names.
func TestUnsetConfigKeysKeepDefaults(t *testing.T) {
	resetWiring(t)
	before, bc := embed.Model, embed.CorpusName
	foremanConfig(writeJSON(t, baseCfg(t)), &bytes.Buffer{})
	if embed.Model != before || embed.CorpusName != bc {
		t.Fatal("unset keys changed the embed names")
	}
	if !symbols.Allowed("internal/x.go") {
		t.Fatal("unset symbolsRoots must keep the wide default")
	}
}

// A config that cannot be read runs on the defaults the config package
// applies to a file, not on an empty Config.
func TestForemanConfigErrorKeepsAppliedDefaults(t *testing.T) {
	resetWiring(t)
	var e bytes.Buffer
	c := foremanConfig(filepath.Join(t.TempDir(), "missing.json"), &e)
	if c.DenywordsPath != "./denywords.txt" || c.DenywordsDocPath != "./denywords-doc.txt" {
		t.Fatalf("deny-word paths %q %q", c.DenywordsPath, c.DenywordsDocPath)
	}
	if e.Len() == 0 {
		t.Fatal("the load error was not noted")
	}
}

func TestPairOfPassesTheModelKeys(t *testing.T) {
	resetWiring(t)
	m := baseCfg(t)
	m["embedModelFile"], m["rerankModelFile"] = "e.gguf", "r.gguf"
	m["serverExe"], m["modelRoot"], m["skipGameCheck"] = "/x/server", "/x/models", true
	m["keyFile"], m["maxCardUsedGB"] = "/x/key", 10.5
	var c *config.Config = foremanConfig(writeJSON(t, m), &bytes.Buffer{})
	p := pairOf(c, "h")
	if p.EmbedModelFile != "e.gguf" || p.RerankModelFile != "r.gguf" || p.ServerExe != "/x/server" ||
		p.ModelRoot != "/x/models" || !p.SkipGameCheck || p.KeyFile != "/x/key" || p.Host != "h" ||
		p.MaxCardUsedGB != 10.5 {
		t.Fatalf("pairOf dropped a key: %+v", p)
	}
}
