#!/usr/bin/env bash
# List draft results that are due a relay.
#   bash relay-due.sh            list finished results not yet in <queue>/relayed.list
#   bash relay-due.sh mark ID..  record IDs as relayed
# A result is due when the runner logged a result line for it (any kind: logtriage, hunt, cover, testgap, fixtest,
# tests, draft-commit), logged no continuation for it (a continued draft is relayed when its last link lands), and
# the line is not marked. A mark keys on the whole result line (date, time and id), not the id alone, so a job id
# that runs again later is due again; `mark ID` marks the newest unmarked result line for that id. Old marks
# written as a bare id still count: they mark the newest result line for that id. Reads the runner logs only.
D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$D/drafts-env.sh" && load_drafts_env "$D"
Q=${DRAFTS_ROOT:-${DRAFTS_HOME:-$HOME/.agent-foreman/drafts}/queue}
L=$Q/relayed.list
touch "$L"
TMP=$(mktemp) || exit 1
trap 'rm -f "$TMP"' EXIT
cat "$Q"/queue.log "$Q"/run-*.log 2>/dev/null > "$TMP"
if [ "${1:-}" = mark ]; then
  shift
  for id in "$@"; do
    key=$(awk -v marks="$L" -v id="$id" '
      BEGIN {
        while ((getline line < marks) > 0) {
          nf = split(line, a, " ")
          if (nf >= 3 && a[1] ~ /^[0-9-]+$/ && a[2] ~ /^[0-9:]+$/) full[a[1] " " a[2] " " a[3]] = 1
          else if (nf == 1) bare[a[1]] = 1
        }
      }
      $3 == "result" && $4 == id && $5 ~ /^(logtriage|hunt|cover|testgap|fixtest|tests|draft-commit)$/ { n++; key[n] = $1 " " $2 " " $4 }
      END { for (i = n; i >= 1; i--) { if (key[i] in full) continue; if (bare[id] && i == n) continue; print key[i]; exit } }
    ' "$TMP")
    [ -n "$key" ] && echo "$key" >> "$L"
  done
  exit 0
fi
awk -v marks="$L" '
  BEGIN {
    while ((getline line < marks) > 0) {
      nf = split(line, a, " ")
      if (nf >= 3 && a[1] ~ /^[0-9-]+$/ && a[2] ~ /^[0-9:]+$/) full[a[1] " " a[2] " " a[3]] = 1
      else if (nf == 1) bare[a[1]] = 1
    }
  }
  $3 == "result" && $5 ~ /^(logtriage|hunt|cover|testgap|fixtest|tests|draft-commit)$/ { n++; key[n] = $1 " " $2 " " $4; d[n] = $1; t[n] = $2; id[n] = $4 }
  $3 == "continuation:" && $4 != "" && index($0, "ran out of turns; queued") { cont[$4] = 1 }
  END {
    for (i = n; i >= 1; i--) { if (!(id[i] in newest)) newest[id[i]] = i }
    for (i = 1; i <= n; i++) {
      if (cont[id[i]]) continue
      if (key[i] in full) continue
      if (bare[id[i]] && i == newest[id[i]]) continue
      print "DUE " d[i] " " t[i] " " id[i]
    }
  }
' "$TMP" | sort -u
