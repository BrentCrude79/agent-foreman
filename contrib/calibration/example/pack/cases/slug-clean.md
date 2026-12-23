# Review case

A helper that turns a title into a short name for a web address. It arrived in one commit.
Review the file below. The number at the start of each line is its line number.

File: text/slug.go

```go
 1: package text
 2:
 3: import "strings"
 4:
 5: // Slug turns a title into a lower-case name with dashes.
 6: // A run of other characters becomes one dash, and there is no dash at either end.
 7: func Slug(title string) string {
 8: 	var b strings.Builder
 9: 	dash := false
10: 	for _, r := range strings.ToLower(title) {
11: 		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
12: 			if dash && b.Len() > 0 {
13: 				b.WriteByte('-')
14: 			}
15: 			dash = false
16: 			b.WriteRune(r)
17: 			continue
18: 		}
19: 		dash = true
20: 	}
21: 	return b.String()
22: }
```
