#!/usr/bin/env bash
# List draft results that are due a relay.
#   bash relay-due.sh            list finished results not yet in <queue>/relayed.list
#   bash relay-due.sh mark ID..  record IDs as relayed
# A result is due when the runner logged "result <id> logtriage", logged no continuation for it (a continued draft is
# relayed when its last link lands), and the id is not in relayed.list. Reads the runner logs only.
D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$D/drafts-env.sh" && load_drafts_env "$D"
Q=${DRAFTS_ROOT:-${DRAFTS_HOME:-$HOME/.agent-foreman/drafts}/queue}
L=$Q/relayed.list
touch "$L"
if [ "${1:-}" = mark ]; then
  shift
  for id in "$@"; do grep -qxF -- "$id" "$L" || echo "$id" >> "$L"; done
  exit 0
fi
TMP=$(mktemp) || exit 1
cat "$Q"/queue.log "$Q"/run-*.log 2>/dev/null > "$TMP"
grep -E '^[0-9-]+ [0-9:]+ result [^ ]+ logtriage ' "$TMP" | while read -r d t _ id _; do
  grep -qF "continuation: $id ran out of turns; queued" "$TMP" && continue
  grep -qxF -- "$id" "$L" && continue
  echo "DUE $d $t $id"
done | sort -u
rm -f "$TMP"
