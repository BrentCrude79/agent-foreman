package embed

import (
	"context"
	"fmt"
	"sort"
	"sync"
	"time"
)

// BenchResult is one index build's measurement.
type BenchResult struct {
	Chunks       int
	Tokens       int
	EmbedSeconds float64
	TokensPerSec float64
	ChunksPerSec float64
	QueryMS      []int64 // embed query + rerank of the top 50, one entry per run
	RerankMS     []int64 // rerank alone
	Jobs, Batch  int
}

// Median of the query latencies, in ms.
func (b BenchResult) MedianQueryMS() int64 {
	if len(b.QueryMS) == 0 {
		return 0
	}
	c := append([]int64(nil), b.QueryMS...)
	sort.Slice(c, func(i, j int) bool { return c[i] < c[j] })
	return c[len(c)/2]
}

// Bench embeds the sample chunks with jobs workers and then times queries
// (embed the question, rerank 50 chunks). It reads only what it is given.
func Bench(ctx context.Context, c *Client, sample []Chunk, jobs, batch, queries int) (BenchResult, error) {
	r := BenchResult{Chunks: len(sample), Jobs: jobs, Batch: batch}
	if len(sample) == 0 {
		return r, fmt.Errorf("no sample chunks")
	}
	texts := make([]string, len(sample))
	for i := range sample {
		texts[i] = DocText(sample[i])
	}
	var mu sync.Mutex
	var firstErr error
	ch := make(chan []string)
	var wg sync.WaitGroup
	t0 := time.Now()
	for w := 0; w < jobs; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for b := range ch {
				_, tok, _, err := embedSafe(ctx, c, b)
				mu.Lock()
				if err != nil && firstErr == nil {
					firstErr = err
				}
				r.Tokens += tok
				mu.Unlock()
			}
		}()
	}
	for a := 0; a < len(texts); a += batch {
		b := a + batch
		if b > len(texts) {
			b = len(texts)
		}
		ch <- texts[a:b]
	}
	close(ch)
	wg.Wait()
	if firstErr != nil {
		return r, firstErr
	}
	r.EmbedSeconds = time.Since(t0).Seconds()
	r.TokensPerSec = float64(r.Tokens) / r.EmbedSeconds
	r.ChunksPerSec = float64(len(sample)) / r.EmbedSeconds
	docs := texts
	if len(docs) > 50 {
		docs = docs[:50]
	}
	for i := 0; i < queries; i++ {
		q := fmt.Sprintf("where does the code handle case %d of the sign-in flow", i)
		t1 := time.Now()
		if _, _, err := c.Embed(ctx, []string{QueryText(q)}); err != nil {
			return r, err
		}
		t2 := time.Now()
		if _, err := c.Rerank(ctx, q, docs, len(docs)); err != nil {
			return r, err
		}
		r.QueryMS = append(r.QueryMS, time.Since(t1).Milliseconds())
		r.RerankMS = append(r.RerankMS, time.Since(t2).Milliseconds())
	}
	return r, nil
}
