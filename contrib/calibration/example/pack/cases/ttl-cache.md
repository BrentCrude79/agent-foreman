# Review case

A small in-memory cache with a time to live for each entry. It arrived in one commit.
Review the file below. The number at the start of each line is its line number.

File: cache/cache.go

```go
 1: package cache
 2:
 3: import (
 4: 	"sync"
 5: 	"time"
 6: )
 7:
 8: type entry struct {
 9: 	value   string
10: 	expires time.Time
11: }
12:
13: // Cache keeps values until their time to live has passed.
14: type Cache struct {
15: 	mu    sync.Mutex
16: 	items map[string]entry
17: }
18:
19: func New() *Cache {
20: 	return &Cache{items: make(map[string]entry)}
21: }
22:
23: // Put stores value under key for ttl.
24: func (c *Cache) Put(key, value string, ttl time.Duration) {
25: 	c.mu.Lock()
26: 	defer c.mu.Unlock()
27: 	c.items[key] = entry{value: value, expires: time.Now().Add(ttl * time.Second)}
28: }
29:
30: // Get returns the value for key, or false when it is missing or has expired.
31: func (c *Cache) Get(key string) (string, bool) {
32: 	c.mu.Lock()
33: 	defer c.mu.Unlock()
34: 	e, ok := c.items[key]
35: 	if !ok || time.Now().After(e.expires) {
36: 		return "", false
37: 	}
38: 	return e.value, true
39: }
```
