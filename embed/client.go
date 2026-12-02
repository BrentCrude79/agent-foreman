package embed

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"sort"
	"strings"
)

// Backend is a reachable pair of servers: loopback URLs on this machine (the
// ends of the SSH forward) and the pair's key. The key lives in memory only.
type Backend struct {
	EmbedURL  string
	RerankURL string
	Key       string
	close     func()
}

// Close ends the forward.
func (b *Backend) Close() {
	if b != nil && b.close != nil {
		b.close()
		b.close = nil
	}
}

// Opener makes a Backend (the SSH forward in production, httptest in tests).
type Opener func(ctx context.Context) (*Backend, error)

// Client talks to a Backend.
type Client struct {
	B    *Backend
	HTTP *http.Client
}

// NewClient makes a Client with no overall timeout (callers use contexts).
func NewClient(b *Backend) *Client {
	return &Client{B: b, HTTP: &http.Client{Transport: &http.Transport{DisableKeepAlives: false, MaxIdleConnsPerHost: 4}}}
}

func (c *Client) post(ctx context.Context, url string, in, out interface{}) error {
	body, err := json.Marshal(in)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	if c.B.Key != "" {
		req.Header.Set("Authorization", "Bearer "+c.B.Key)
	}
	resp, err := c.HTTP.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return fmt.Errorf("timed out")
		}
		return fmt.Errorf("server unreachable: %s", Redact(err.Error(), c.B.Key))
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
	if resp.StatusCode != http.StatusOK {
		msg := strings.TrimSpace(string(data))
		if len(msg) > 120 {
			msg = msg[:120]
		}
		return fmt.Errorf("server answered %d: %s", resp.StatusCode, Redact(msg, c.B.Key))
	}
	if err := json.Unmarshal(data, out); err != nil {
		return fmt.Errorf("server answer unreadable")
	}
	return nil
}

// Normalize scales v to unit length in place and reports false for a zero,
// NaN or infinite vector.
func Normalize(v []float32) bool {
	var s float64
	for _, x := range v {
		if math.IsNaN(float64(x)) || math.IsInf(float64(x), 0) {
			return false
		}
		s += float64(x) * float64(x)
	}
	if s == 0 {
		return false
	}
	inv := float32(1 / math.Sqrt(s))
	for i := range v {
		v[i] *= inv
	}
	return true
}

// Embed returns one unit vector per input and the prompt tokens the server
// counted.
func (c *Client) Embed(ctx context.Context, inputs []string) ([][]float32, int, error) {
	var resp struct {
		Data []struct {
			Index     int       `json:"index"`
			Embedding []float32 `json:"embedding"`
		} `json:"data"`
		Usage struct {
			PromptTokens int `json:"prompt_tokens"`
		} `json:"usage"`
	}
	if err := c.post(ctx, c.B.EmbedURL+"/v1/embeddings", map[string]interface{}{"input": inputs, "model": "e"}, &resp); err != nil {
		return nil, 0, err
	}
	if len(resp.Data) != len(inputs) {
		return nil, 0, fmt.Errorf("embed server returned %d vectors for %d inputs", len(resp.Data), len(inputs))
	}
	out := make([][]float32, len(inputs))
	for _, d := range resp.Data {
		if d.Index < 0 || d.Index >= len(inputs) || out[d.Index] != nil {
			return nil, 0, fmt.Errorf("embed server returned a bad index")
		}
		if !Normalize(d.Embedding) {
			return nil, 0, fmt.Errorf("embed server returned an unusable vector")
		}
		out[d.Index] = d.Embedding
	}
	return out, resp.Usage.PromptTokens, nil
}

// RerankHit is one reranked document.
type RerankHit struct {
	Index int     `json:"index"`
	Score float64 `json:"relevance_score"`
}

// Rerank scores the documents against the query and returns the best topN,
// best first.
func (c *Client) Rerank(ctx context.Context, query string, docs []string, topN int) ([]RerankHit, error) {
	var resp struct {
		Results []RerankHit `json:"results"`
	}
	if err := c.post(ctx, c.B.RerankURL+"/v1/rerank", map[string]interface{}{"query": query, "documents": docs, "top_n": topN, "model": "r"}, &resp); err != nil {
		return nil, err
	}
	seen := map[int]bool{}
	for _, r := range resp.Results {
		if r.Index < 0 || r.Index >= len(docs) || seen[r.Index] {
			return nil, fmt.Errorf("rerank server returned a bad index")
		}
		seen[r.Index] = true
	}
	// do not trust the server's order
	sortHits(resp.Results)
	if len(resp.Results) > topN {
		resp.Results = resp.Results[:topN]
	}
	return resp.Results, nil
}

func sortHits(h []RerankHit) {
	sort.SliceStable(h, func(i, j int) bool { return h[i].Score > h[j].Score })
}

// CorpusName is the corpus the query instruction talks about: the config's
// corpusName key holds the deployment's, "this codebase" is the neutral
// default.
var CorpusName = "this codebase"

// QueryInstruction is the embedding model's query form: a one-line task
// instruction. Documents are embedded without one.
func QueryInstruction() string {
	return "Given a question about " + CorpusName + ", its plans or its working notes, retrieve the code or text that answers it"
}

// QueryText wraps a question for embedding.
func QueryText(q string) string {
	return "Instruct: " + QueryInstruction() + "\nQuery: " + q
}

// DocText is what is embedded for a chunk: its place, its title, its text.
func DocText(c Chunk) string {
	return c.File + "\n" + c.Title + "\n\n" + c.Text
}
