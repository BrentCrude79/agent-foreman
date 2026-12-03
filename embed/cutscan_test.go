package embed

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// longLine puts a 40-character hex run across the 2,800-byte cut at offset
// off of a line, with plain words around it (made-up values only).
func longLine(off int) string {
	fill := strings.Repeat("xy ", (off-2)/3)
	fill += strings.Repeat("q", off-len(fill)-1) + " "
	return fill + strings.Repeat("a1", 20) + " " + strings.Repeat("xy ", 130)
}

// A secret across a byte cut is caught by scanning the uncut text, and every
// piece of that text is dropped.
func TestCutTextIsScannedWhole(t *testing.T) {
	sc := scanner(t)
	chunks := pack("f.go", "code", []string{longLine(maxChunkByte - 20)}, []unit{{0, 1, "t"}})
	if len(chunks) < 2 || chunks[0].piece == 0 || chunks[0].piece != chunks[1].piece {
		t.Fatalf("fixture: want two pieces of one cut text, got %d chunks", len(chunks))
	}
	for i, c := range chunks {
		if why := sc.Check(c.Title+"\n"+c.Text, false); why != "" {
			t.Fatalf("fixture: piece %d alone trips %s, so it proves nothing", i, why)
		}
	}
	if bad := cutVerdicts(sc, chunks, false); bad[chunks[0].piece] != ReasonRun {
		t.Errorf("the uncut text was not flagged: %v", bad)
	}
	if bad := cutVerdicts(sc, ChunkGo("g.go", []byte("package g\n\nfunc F() {}\n")), false); len(bad) != 0 {
		t.Errorf("uncut chunks were judged as cut texts: %v", bad)
	}

	// the build drops every piece of the file's cut text
	repo := fixtureRepo(t)
	src := "package long\n\nvar s = \"" + longLine(maxChunkByte-20-9) + "\"\n"
	pieces := 0
	for _, c := range ChunkSource("internal/long/long.go", "code", "go", []byte(src)) {
		if c.piece != 0 {
			pieces++
			if why := sc.Check(c.Title+"\n"+c.Text, false); why != "" {
				t.Fatalf("fixture: a piece of the Go file alone trips %s", why)
			}
		}
	}
	if pieces < 2 {
		t.Fatalf("fixture: the Go file was not cut (%d pieces)", pieces)
	}
	writeRepoFile(t, repo, "internal/long/long.go", src)
	git(t, repo, "add", "-A")
	git(t, repo, "commit", "-q", "-m", "long")
	idx := build(t, repo, newFake(t), nil, sc, nil)
	for _, c := range idx.Chunks {
		if c.File == "internal/long/long.go" && strings.Contains(c.Text, "xy xy xy") {
			t.Errorf("a piece of the cut text was kept: %.40q", c.Text)
		}
	}
	if idx.Meta.Dropped["code"][ReasonRun] < pieces {
		t.Errorf("dropped %v, want %d %s", idx.Meta.Dropped["code"], pieces, ReasonRun)
	}
	if files(idx)["internal/alpha/alpha.go"] == 0 {
		t.Error("control: an ordinary file was dropped")
	}
}

// The rules version is part of the index
// identity, so an index scanned under older rules is rebuilt in full and
// search sends nothing from it.
func TestRulesVersionIsInTheIndexIdentity(t *testing.T) {
	dir := t.TempDir()
	a, b := filepath.Join(dir, "a.txt"), filepath.Join(dir, "b.txt")
	os.WriteFile(a, []byte("zebrafish\n"), 0o644)
	os.WriteFile(b, []byte("docword\n"), 0o644)
	sc, err := NewScanner(a, b)
	if err != nil {
		t.Fatal(err)
	}
	_, rawA, _ := loadWords(a)
	_, rawB, _ := loadWords(b)
	if sc.Hash != listHash(rawA, rawB, RulesVersion) {
		t.Fatal("the scanner's hash is not the lists plus RulesVersion")
	}
	older := listHash(rawA, rawB, RulesVersion-1)
	if older == sc.Hash {
		t.Fatal("RulesVersion is not in the hash")
	}
	prev := &Index{Meta: Meta{Version: IndexVersion, Model: Model, Chunker: ChunkerVersion, DenyHash: older}}
	if compatible(prev, sc) {
		t.Error("an index scanned under older rules was reused")
	}
	prev.Meta.DenyHash = sc.Hash
	if !compatible(prev, sc) {
		t.Error("control: an index under the same lists and rules was not reused")
	}
	s := &Searcher{Index: &Index{Meta: Meta{DenyHash: older}}, Scanner: sc}
	if why := s.sendCheck("ferry harbour host"); !strings.Contains(why, "scan rules") {
		t.Errorf("search under older rules: want a refusal naming the rules, got %q", why)
	}
}

// The rule patterns are pinned to RulesVersion: change a pattern and this
// fails until RulesVersion is bumped and the new value pinned. (A change to
// Check's own logic needs the same bump; this test cannot see that.)
func TestRulesVersionPinned(t *testing.T) {
	h := sha256.New()
	for _, re := range []*regexp.Regexp{rePEM, reJWT, rePrefix, reNamed, reRun, reEmail, reIPv4, reIPv6} {
		h.Write([]byte(re.String()))
		h.Write([]byte{0})
	}
	got := hex.EncodeToString(h.Sum(nil))[:16]
	pinned := map[int]string{2: "7b25ce468c2c9ebb"}
	if pinned[RulesVersion] != got {
		t.Fatalf("the scan rule patterns are %s, pinned %q for RulesVersion %d: bump RulesVersion and pin the new value", got, pinned[RulesVersion], RulesVersion)
	}
}
