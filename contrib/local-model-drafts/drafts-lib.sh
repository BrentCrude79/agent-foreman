#!/usr/bin/env bash
# Per-job steps for the standing queue (drafts-queue.sh sources this file).
# The caller sets: REPO, T (tools dir, bash path), B (briefs dir, Windows path), RUNS (run root, bash path),
# LOGFILE, PY, DRY (0/1), GATE_LOG. In DRY mode nothing touches git, a worktree, a model or the graphics card:
# DRAFTS_RUN replaces run-model-task.ps1, DRAFTS_GRADE replaces drafts_grade.py job (both get the real arguments).

R=$(cygpath -w "$T/run-model-task.ps1" 2>/dev/null || echo "$T/run-model-task.ps1")

fq_log() { echo "$(date '+%m-%d %H:%M') $*" | tee -a "$LOGFILE"; }

# The model's own go and gofmt pass through the safety gate. The runner's own go runs get no module or toolchain
# downloads, no cgo and a dead HTTP proxy. No go.work and no go settings file either, so a file planted above the
# worktree cannot add code the gate never saw; -buildvcs=false: go build never runs git to stamp version control data.
GATEENV=("GOFLAGS=-mod=readonly -buildvcs=false" GOPROXY=off GOTOOLCHAIN=local CGO_ENABLED=0 GOSUMDB=off GOWORK=off GOENV=off
  HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9 NO_PROXY=)
gatedgo() { env ${GATEENV[@]+"${GATEENV[@]}"} go "$@"; }
gatelines() { if [ -f "$GATE_LOG" ]; then wc -l < "$GATE_LOG" | tr -d " "; else echo 0; fi; }

fq_wt_path() { echo "$REPO/.claude/worktrees/cc-fq-$1"; }

# Every git the runner runs has no hooks and no fsmonitor, and none runs in a model worktree until its .git is the
# one-line file git wrote, pointing at that worktree's own folder in the repository.
fq_git() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
fq_wt_git_ok() {  # $1 = worktree path
  local gd want
  { [ -f "$1/.git" ] && [ ! -L "$1/.git" ] && [ "$(wc -l < "$1/.git")" -le 1 ]; } || return 1
  gd=$(head -n 1 "$1/.git" | sed 's/\r$//')
  want=$(fq_git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
  [ -n "$want" ] && [ "$gd" = "gitdir: $want/worktrees/${1##*/}" ]
}

# Remove a job's worktree and its worker branch. Returns 0 only when both are gone; a folder or branch that could not
# be removed is logged and gives a non-zero return. A failed remove is retried once; a dead checkout folder is deleted
# only as a direct child of the worktrees folder (no .. anywhere in the path), followed by git worktree prune.
fq_cleanup_wt() {  # $1 = job id
  [ "$DRY" = 1 ] && return 0
  local W; W=$(fq_wt_path "$1")
  local rc=0 rest
  if ! fq_git -C "$REPO" worktree remove --force "$W" >> "$LOGFILE" 2>&1; then
    if ! fq_git -C "$REPO" worktree remove --force "$W" >> "$LOGFILE" 2>&1; then
      case $W in
        *..*) fq_log "dead checkout folder $W has a .. part; left alone"; rc=1 ;;
        "$REPO"/.claude/worktrees/cc-fq-*)
          rest=${W#"$REPO"/.claude/worktrees/cc-fq-}
          case $rest in
            */*) fq_log "dead checkout folder $W is not a direct child of the worktrees folder; left alone"; rc=1 ;;
            *) if [ -d "$W" ] || [ -L "$W" ]; then
                 if rm -rf "$W" && [ ! -e "$W" ] && [ ! -L "$W" ]; then
                   fq_git -C "$REPO" worktree prune >> "$LOGFILE" 2>&1 || { fq_log "worktree prune failed after removing $W"; rc=1; }
                   fq_log "cleaned dead checkout folder $W"
                 else
                   fq_log "dead checkout folder $W could not be removed"; rc=1
                 fi
               else
                 # nothing on disk (the usual case before a job's first run): only drop a stale entry in git's list
                 fq_git -C "$REPO" worktree prune >> "$LOGFILE" 2>&1 || { fq_log "worktree prune failed for $W"; rc=1; }
               fi ;;
          esac ;;
        *) fq_log "dead checkout folder $W is outside the worktree prefix; left alone"; rc=1 ;;
      esac
    fi
  fi
  # A branch that does not exist is already gone; one that exists and cannot be deleted is a failure.
  if fq_git -C "$REPO" show-ref --verify --quiet "refs/heads/worker/cc-fq-$1" > /dev/null 2>&1; then
    if ! fq_git -C "$REPO" branch -D "worker/cc-fq-$1" >> "$LOGFILE" 2>&1; then
      fq_log "could not remove branch worker/cc-fq-$1"
      rc=1
    fi
  fi
  return $rc
}

# Start one job (blocks until it ends). Output goes to $4 (the job's log). Returns the exit code of the run.
# args: id brief base turns kind logfile
fq_run_job() {
  local id=$1 brief=$2 base=$3 turns=$4 kind=$5 out=$6
  local WT=cc-fq-$id
  local extra=()
  [ "${DRAFTS_WINDOW_OVERRIDE:-0}" = 1 ] && extra+=(-WindowOverride)
  # The text-call rescue is on for test-writing kinds; for hunts only with the flag file.
  case $kind in
    hunt) [ -f "$QROOT/apply-text-calls.on" ] && extra+=(-ApplyTextCalls) ;;
    logtriage) ;;
    *) extra+=(-ApplyTextCalls) ;;
  esac
  if [ -n "${DRAFTS_RUN:-}" ]; then
    # stub: DRAFTS_RUN id brief worktree base turns kind repo  (output to the log, scripted exit code)
    "$DRAFTS_RUN" "$id" "$brief" "$WT" "$base" "$turns" "$kind" "$REPO" > "$out" 2>&1
    return $?
  fi
  [ "$DRY" = 1 ] && { echo "dry run without DRAFTS_RUN" > "$out"; return 1; }
  # REPO_WIN: the job's repository (run_one sets it from the job's repo key).
  powershell.exe -NoProfile -File "$R" -RepoPath "${REPO_WIN:?REPO_WIN is not set}" -BriefFile "$B\\$brief" \
    -Worktree "$WT" -Base "$base" -MaxTurns "$turns" ${extra[@]+"${extra[@]}"} > "$out" 2>&1
}

# Does the job's worktree hold changes? (the turn-limit-with-changes rule)
fq_has_changes() {  # $1 id, $2 job log
  if [ "$DRY" = 1 ]; then grep -a -q 'CHANGES' "$2"; return; fi
  local W; W=$(fq_wt_path "$1")
  # a .git that points elsewhere counts as changes, so the job goes on to the gate, which holds it
  fq_wt_git_ok "$W" || { fq_log "$1: its worktree's .git does not point into the repository; the gate will hold it"; return 0; }
  local _st _rc; _st=$(fq_git -C "$W" status --porcelain -z 2>/dev/null); _rc=$?
  [ "$_rc" -ne 0 ] && return 0   # a failing git status counts as changes (fail closed)
  [ -n "$_st" ]
}

# A hunt's verdict from the run's final message: the lines after the job log's first line that is exactly "---"
# (the whole log when there is none). A line counts when, after leading spaces and markdown marks (backtick code
# fences, > quote, # heading, - list, * and ** bold) are stripped, it starts with FOUND: or NOTHING:, or with a
# label Verdict:, Report: or Result: (optionally bold) followed by FOUND or NOTHING (optionally bold or in
# backticks). Prints the verdict as "FOUND: ..." or "NOTHING: ..."; the LAST verdict line wins. A line that merely
# contains the word is not a verdict. args: log
fq_hunt_verdict() {
  awk '
    function strip(s,   t) {
      t = s
      while (1) {
        sub(/^[ \t]+/, "", t)
        if (t ~ /^>/ )          sub(/^>[ \t]?/, "", t)
        else if (t ~ /^#+[ \t]/) sub(/^#+[ \t]/, "", t)
        else if (t ~ /^[-*][ \t]/) sub(/^[-*][ \t]/, "", t)
        else if (t ~ /^\*\*/)   sub(/^\*\*/, "", t)
        else if (t ~ /^\*/)     sub(/^\*/, "", t)
        else if (t ~ /^`{1,3}/) sub(/^`{1,3}/, "", t)
        else break
      }
      return t
    }
    function rest(s) {
      sub(/^[ \t]+/, "", s)
      if (s ~ /^[:\-]/) sub(/^[:\-][ \t]*/, "", s)
      return s
    }
    { sub(/\r$/, "", $0) }
    !seen && $0 == "---" { seen = 1; last = ""; next }
    {
      t = strip($0)
      if (t ~ /^(FOUND|NOTHING)(\*\*)?:/) {
        match(t, /^(FOUND|NOTHING)(\*\*)?:/)
        word = (index(substr(t, 1, RLENGTH), "FOUND") > 0) ? "FOUND" : "NOTHING"
        r = rest(substr(t, RLENGTH + 1))
        last = (r == "") ? word ":" : word ": " r
      } else if (t ~ /^(Verdict|Report|Result)(\*\*)?:[ \t]*(\*\*)?(`{1,3})?(FOUND|NOTHING)(`{1,3})?(\*\*)?/) {
        match(t, /^(Verdict|Report|Result)(\*\*)?:[ \t]*(\*\*)?(`{1,3})?(FOUND|NOTHING)(`{1,3})?(\*\*)?/)
        word = (index(substr(t, 1, RLENGTH), "FOUND") > 0) ? "FOUND" : "NOTHING"
        r = rest(substr(t, RLENGTH + 1))
        last = (r == "") ? word ":" : word ": " r
      }
    }
    END { if (last != "") print last }
  ' "$1"
}

# Did the run produce a usable result? Prints a short token when yes, nothing when empty.
# args: kind rc log
fq_got() {
  local kind=$1 rc=$2 log=$3
  case $kind in
    hunt) fq_hunt_verdict "$log" ;;
    logtriage)
      # no grading: the run's final text is the report; empty when the run failed or said almost nothing
      if { [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; } && [ "$(wc -c < "$log")" -gt 200 ]; then echo report; fi ;;
    *) [ "$rc" -eq 0 ] && echo ok ;;
  esac
}

# Read-only review collection (CG-9): 0 = collect, 1 = hold. Prints the reason when holding. Only the run's final
# lines count (CR is dropped everywhere first, as fq_hunt_verdict does):
#  - no changes in the worktree;
#  - the exit code is 0 or 3;
#  - the LAST "Outcome:" line is ok or no_changes, both in the whole log and in the part the runner wrote (before the
#    log's first line that is exactly ---), so the model's own text cannot turn an error line into ok;
#  - "API error" on a line the runner wrote (before the first ---) holds; the same words in the model's text do not;
#  - the LAST verdict line (Verdict:, FOUND: or NOTHING:) of the final message (after the first ---, the whole file
#    when there is none) has non-empty text after the colon.
# args: id rc log report
fq_review_ok() {
  local id=$1 rc=$2 log=$3 report=$4
  if fq_has_changes "$id" "$log"; then echo "changes in the worktree"; return 1; fi
  case $rc in 0|3) ;; *) echo "exit code $rc"; return 1 ;; esac
  local o
  for o in "$(tr -d '\r' < "$log" 2>/dev/null | grep -a '^Outcome:' | tail -n 1)" \
           "$(tr -d '\r' < "$log" 2>/dev/null | awk '$0 == "---" { exit } { print }' | grep -a '^Outcome:' | tail -n 1)"; do
    case $o in
      'Outcome: ok'|'Outcome: ok '*|'Outcome: no_changes'|'Outcome: no_changes '*) ;;
      *) echo "no Outcome ok or no_changes line"; return 1 ;;
    esac
  done
  local f
  for f in "$log" "$report"; do
    if tr -d '\r' < "$f" 2>/dev/null | awk '$0 == "---" { exit } { print }' | grep -a -q -i 'API error'; then
      echo "an API error line"; return 1
    fi
  done
  local verdict
  verdict=$(tr -d '\r' < "$report" 2>/dev/null | awk '
    { a[NR] = $0 }
    !s && $0 == "---" { s = NR }
    END {
      have = 0; text = ""
      for (i = s + 1; i <= NR; i++) {
        t = a[i]
        sub(/^[ \t>#*`-]+/, "", t)
        if (match(t, /^(Verdict|FOUND|NOTHING)(\*\*)?:(\*\*)?/)) { text = substr(t, RLENGTH + 1); have = 1 }
      }
      if (!have) { print "none"; exit }
      gsub(/^[ \t*`]+|[ \t*`]+$/, "", text)
      print (text == "" ? "empty" : "ok")
    }')
  [ "$verdict" = ok ] || { echo "no verdict line in the report"; return 1; }
  return 0
}
# Static safety-gate check of the worktree's files before any of its code runs. 0 = fine.
fq_file_gate() {  # $1 id, $2 out file
  [ "$DRY" = 1 ] && { [ -n "${DRAFTS_FGATE_FAIL:-}" ] && { echo "refused (stub)" > "$2"; return 1; }; echo ok > "$2"; return 0; }
  "$PY" -I "$T/drafts_gate.py" check "$(fq_wt_path "$1")" > "$2" 2>&1
}

# Grading, started in the background by the caller (sets GRADER_PID). args: kind id pkg files re baseCover wtpath rundir
# cover and testgap: drafts_grade.py job (one new *_f<tag><NN>_test.go file, coverage gain, 3 stable runs, mutants).
# fixtest: the named test must pass, the package must pass, no *_test.go changed, vet and gofmt clean.
fq_grade_cmd() {
  local kind=$1 id=$2 pkg=$3 files=$4 re=$5 coverjson=$6 W=$7 RD=$8
  if [ -n "${DRAFTS_GRADE:-}" ]; then "$DRAFTS_GRADE" "$RD" "$id" "$pkg" "$files" "$re" "$coverjson" "$W"; return $?; fi
  case $kind in
    cover|testgap)
      "$PY" -I "$T/drafts_grade.py" job "$RD" "$id" "$pkg" "$files" "$re" "$coverjson" "$W" ;;
    fixtest) fq_grade_fixtest "$id" "$pkg" "$re" "$W" "$RD" ;;
  esac
}

# fixtest verdict file is <id>.grade.json-like but named .fixgrade.json so drafts_grade.py combine never reads it.
fq_grade_fixtest() {
  local id=$1 pkg=$2 re=$3 W=$4 RD=$5 reasons=() verdict=ACCEPT
  local MD=$W PP="./$pkg/"
  local changed="" _entry _xy _p _o
  local -a _changed=()
  if fq_wt_git_ok "$W"; then
    # git status --porcelain -z: "XY path" entries; a rename or copy is "XY new" then "old" (both are changed paths).
    while IFS= read -r -d '' _entry; do
      _xy=${_entry:0:2}; _p=${_entry:3}
      _changed+=("$_p")
      case $_xy in *R*|*C*) IFS= read -r -d '' _o || break; _changed+=("$_o") ;; esac
    done < <(fq_git -C "$W" status --porcelain -z --untracked-files=all)
    if [ ${#_changed[@]} -gt 0 ]; then changed=$(printf '%s\n' "${_changed[@]}"); else changed=""; fi
    fq_git -C "$W" diff --no-ext-diff --no-textconv > "$RD/$id.patch" 2>&1
    fq_git -C "$W" status --porcelain --untracked-files=all > "$RD/$id.status" 2>&1
    [ -z "$changed" ] && reasons+=("no changes")
  else
    reasons+=("its .git does not point into the repository")
  fi
  for _p in ${_changed[@]+"${_changed[@]}"}; do case $_p in *_test.go) reasons+=("a test file changed (a fix must not touch tests)"); break ;; esac; done
  if [ ${#reasons[@]} -eq 0 ]; then
    "$PY" -I "$T/drafts_gate.py" check "$W" > "$RD/$id.gate2" 2>&1 || reasons+=("safety gate refused")
  fi
  if [ ${#reasons[@]} -eq 0 ]; then
    local fmt="" _go=(); for _p in ${_changed[@]+"${_changed[@]}"}; do case $_p in *.go) [ -f "$W/$_p" ] && _go+=("$W/$_p") ;; esac; done
    if [ ${#_go[@]} -gt 0 ]; then fmt=$(gofmt -l "${_go[@]}" 2>&1); fi
    [ -n "$fmt" ] && reasons+=("gofmt")
  fi
  # After the static checks above (all local), the go steps run on the remote test host through the grader's remote
  # runner (remote_grade.py fixtest; same files) when DRAFTS_REMOTE_HOST is set. Exit 0/10/11/12 is the remote
  # result, 4 means the lock is held (retry later); anything else (host down, a setup failure, a pattern PowerShell would change, a crash) runs the same
  # steps locally below. DRAFTS_GRADE_HOST=local forces local grading.
  local host=local arc=0
  if [ ${#reasons[@]} -eq 0 ] && [ -n "${DRAFTS_REMOTE_HOST:-}" ] && [ "${DRAFTS_GRADE_HOST:-remote}" != local ]; then
    "$PY" -I "$T/remote_grade.py" fixtest "$W" "$id" "$pkg" "$re" "$RD" > "$RD/$id.remotehost" 2>&1 || arc=$?
    case $arc in
      0) host=remote ;;
      10) host=remote; reasons+=("vet") ;;
      11) host=remote; reasons+=("the named test does not pass over 3 runs") ;;
      12) host=remote; reasons+=("the package's tests fail") ;;
      4) host=held ;;  # the shared job.lock is held: retry later, not a local run, not a failure
      *) host="local (remote exit $arc: $(tail -1 "$RD/$id.remotehost" | tr -cd 'A-Za-z0-9 ._:()/=-' | cut -c1-120))" ;;
    esac
  fi
  if [ "$host" = held ]; then
    printf '{"job": "%s", "pkg": "%s", "verdict": "HELD", "reasons": "held: remote host busy", "kind": "fixtest", "host": "held"}\n' \
      "$id" "$pkg" > "$RD/$id.fixgrade.json"
    echo "GRADE $id HELD remote host busy"
    return 4
  fi
  if [ "$host" != remote ]; then
    if [ ${#reasons[@]} -eq 0 ]; then gatedgo -C "$MD" vet "$PP" > "$RD/$id.vet" 2>&1 || reasons+=("vet"); fi
    if [ ${#reasons[@]} -eq 0 ]; then
      gatedgo -C "$MD" test -count=3 -run "$re" "$PP" > "$RD/$id.named" 2>&1 || reasons+=("the named test does not pass over 3 runs")
    fi
    if [ ${#reasons[@]} -eq 0 ]; then
      gatedgo -C "$MD" test -count=1 "$PP" > "$RD/$id.pkgtest" 2>&1 || reasons+=("the package's tests fail")
    fi
  fi
  [ ${#reasons[@]} -gt 0 ] && verdict=HOLD
  printf '{"job": "%s", "pkg": "%s", "verdict": "%s", "reasons": "%s", "kind": "fixtest", "host": "%s"}\n' \
    "$id" "$pkg" "$verdict" "$(IFS=';'; echo "${reasons[*]}")" "$host" > "$RD/$id.fixgrade.json"
  echo "GRADE $id $verdict ${reasons[*]:-}"
  [ "$verdict" = ACCEPT ]
}

# Verdict after grading: prints ACCEPT, HOLD, or HELD (not graded: the remote host was busy). args: kind id RD
fq_verdict() {
  local kind=$1 id=$2 RD=$3 f
  case $kind in fixtest) f=$RD/$id.fixgrade.json ;; *) f=$RD/$id.grade.json ;; esac
  if [ -f "$f" ] && grep -q '"verdict": *"ACCEPT"' "$f"; then echo ACCEPT
  elif [ -f "$f" ] && grep -q '"verdict": *"HELD"' "$f"; then echo HELD
  else echo HOLD; fi
}

# fq_grade_cmd, tried again while the remote host is busy (HELD): DRAFTS_HELD_TRIES tries (default 6),
# DRAFTS_HELD_WAIT seconds apart (default 300). A <id>.nowait file in the run folder ends the waiting (the runner
# is stopping); a grade that is running is never cut off. Same args as fq_grade_cmd.
fq_grade_wait() {
  local tries=${DRAFTS_HELD_TRIES:-6} pause=${DRAFTS_HELD_WAIT:-300} n=1 s rc
  case $tries in ''|*[!0-9]*) tries=6 ;; esac
  case $pause in ''|*[!0-9]*) pause=300 ;; esac
  rm -f "$8/$2.nowait"
  while :; do
    rm -f "$8/$2.grade.json" "$8/$2.fixgrade.json"  # an earlier try's verdict must not stand for this one
    rc=0; fq_grade_cmd "$@" || rc=$?
    [ "$(fq_verdict "$1" "$2" "$8")" = HELD ] || return "$rc"
    [ "$n" -lt "$tries" ] || return 4
    n=$((n + 1)); s=0
    while [ "$s" -lt "$pause" ]; do
      [ -f "$8/$2.nowait" ] && return 4
      sleep 1; s=$((s + 1))
    done
  done
}

# One parse of a file (parse only, never runs it). $1 = file, $2 = 1 for an ES module on stdin, 0 for a classic
# script. NODE_OPTIONS and NODE_PATH are cleared, and the parse has a 30-second limit when timeout is present.
fq_js_parse() {
  if command -v timeout >/dev/null 2>&1; then
    if [ "$2" = 1 ]; then timeout 30 env -u NODE_OPTIONS -u NODE_PATH node --check --input-type=module < "$1"
    else timeout 30 env -u NODE_OPTIONS -u NODE_PATH node --check "$1"; fi
  else
    if [ "$2" = 1 ]; then env -u NODE_OPTIONS -u NODE_PATH node --check --input-type=module < "$1"
    else env -u NODE_OPTIONS -u NODE_PATH node --check "$1"; fi
  fi
}

# JavaScript syntax check (parse only, never runs the file). Each added or changed .js, .cjs or .mjs file in the
# worktree is parsed with node --check; a file fails only when it fails both as a classic script and as an ES
# module (fed on stdin with --input-type=module), so a module file with no package.json type still passes. .ts,
# .tsx and .jsx are not checked. Writes <rundir>/<id>.jscheck: a first line "JS SYNTAX CHECK: ok|FAIL (n of m
# changed JS files do not parse)", then one line per file; the first line is also logged. No node on the machine
# means "JS SYNTAX CHECK: skipped (no node)", never a failure. Returns 0 = ok or skipped, 1 = FAIL. args: id rundir worktree
fq_js_check() {
  local id=$1 RD=$2 W=$3
  local out=$RD/$id.jscheck
  if ! command -v node >/dev/null 2>&1; then
    echo "JS SYNTAX CHECK: skipped (no node)" > "$out"
    fq_log "$id: JS SYNTAX CHECK: skipped (no node)"
    return 0
  fi
  local -a files=()
  local f _entry _xy _p _o
  while IFS= read -r -d '' _entry; do
    _xy=${_entry:0:2}; _p=${_entry:3}
    case $_xy in *R*|*C*) IFS= read -r -d '' _o || break ;; esac   # "XY new" then "old": the new path is the file
    case $_p in *.js|*.cjs|*.mjs) files+=("$_p") ;; esac
  done < <(fq_git -C "$W" status --porcelain -z --untracked-files=all)
  local -a lines=()
  local bad=0 errf
  errf=$(mktemp)
  for f in ${files[@]+"${files[@]}"}; do
    if fq_js_parse "$W/$f" 0 2> "$errf"; then lines+=("ok $f"); continue; fi
    if fq_js_parse "$W/$f" 1 2> "$errf"; then lines+=("ok $f"); continue; fi
    bad=$((bad + 1))
    lines+=("FAIL $f: $(head -n 1 "$errf" | tr -cd 'A-Za-z0-9 ._:()/=-' | cut -c1-120)")
  done
  rm -f "$errf"
  local first
  if [ $bad -eq 0 ]; then first="JS SYNTAX CHECK: ok ($bad of ${#files[@]} changed JS files do not parse)"
  else first="JS SYNTAX CHECK: FAIL ($bad of ${#files[@]} changed JS files do not parse)"; fi
  { echo "$first"; if [ ${#files[@]} -gt 0 ]; then printf '%s\n' "${lines[@]}"; fi; } > "$out"
  fq_log "$id: $first"
  [ $bad -eq 0 ]
}

# Hunt checks: replay a found test on its own base and, when there is one, on the other branch.
# args: id base pkg other tags rundir verdictline
fq_hunt_checks() {
  local id=$1 base=$2 pkg=$3 other=$4 re=$5 RD=$6 got=$7
  local W; W=$(fq_wt_path "$id")
  if [ "${GATE_GAME:-0}" = 1 ]; then { echo "== verdict"; echo "$got"; echo "== deferred: game signal on; replay waits"; } > "$RD/$id.checks"; return 0; fi
  if [ "$DRY" = 1 ]; then { echo "== verdict"; echo "$got"; echo "== (dry run: no replay)"; } > "$RD/$id.checks"; return 0; fi
  if ! fq_wt_git_ok "$W"; then
    { echo "== verdict"; echo "$got"; echo "== its .git does not point into the repository: no replay"; } > "$RD/$id.checks"
    return 0
  fi
  local TAGS=()
  [ "$re" != - ] && TAGS=(-tags "$re")
  local -a _testfiles=()
  local _entry _xy _p _o
  while IFS= read -r -d '' _entry; do
    _xy=${_entry:0:2}; _p=${_entry:3}
    case $_xy in *R*|*C*) IFS= read -r -d '' _o || break ;; esac
    case $_xy in '??'|'A'*) case $_p in *_test.go) _testfiles+=("$_p") ;; esac ;; esac
  done < <(fq_git -C "$W" status --porcelain -z --untracked-files=all)
  {
    echo "== verdict"; echo "$got"
    echo "== status"; fq_git -C "$W" status --short
    local f
    for f in ${_testfiles[@]+"${_testfiles[@]}"}; do
      # Keep the found test: the worktree is removed after the job.
      cp "$W/$f" "$RD/$(basename "$f")" 2>/dev/null && echo "== kept $RD/$(basename "$f")"
      echo "== on its own base ($base): $f"; gatedgo -C "$W" test ${TAGS[@]+"${TAGS[@]}"} "./$pkg/" -run TestHunt -count=1 -v 2>&1 | tail -25
      [ "$other" = - ] && continue
      local C="$REPO/.claude/worktrees/cc-fq-$id-replay"
      fq_git -C "$REPO" worktree add --detach "$C" "$other" > /dev/null 2>&1
      cp "$W/$f" "$C/$f"
      echo "== on the other branch ($other)"; gatedgo -C "$C" test ${TAGS[@]+"${TAGS[@]}"} "./$pkg/" -run TestHunt -count=1 2>&1 | tail -15
      fq_git -C "$REPO" worktree remove --force "$C" > /dev/null 2>&1
    done
  } > "$RD/$id.checks" 2>&1
}

# Lower the priority of a background process (the grader), below normal, so it gives way to the user.
# Children started after this inherit it. Never fatal.
fq_lowprio() {  # $1 = msys pid
  [ "$DRY" = 1 ] && return 0
  local wp
  wp=$(cat "/proc/$1/winpid" 2>/dev/null) || return 0
  case $wp in ''|*[!0-9]*) return 0 ;; esac
  powershell.exe -NoProfile -Command "try { (Get-Process -Id $wp).PriorityClass = 'BelowNormal' } catch {}" > /dev/null 2>&1
  return 0
}
