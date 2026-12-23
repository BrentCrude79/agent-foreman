# Sourced by the bash scripts: reads drafts.env (the file named by DRAFTS_ENV, else the one beside the scripts).
# A setting already in the environment wins over the file, so a test or one-off run can override any key.
# Usage: . drafts-env.sh; load_drafts_env <folder holding drafts.env>
load_drafts_env() {
  local envf=${DRAFTS_ENV:-${1:-.}/drafts.env} saved
  [ -r "$envf" ] || return 0
  saved=$(export -p | grep '^declare -x DRAFTS_' || true)
  . "$envf"
  # export -p prints "declare -x"; inside a function that would make the restored values local, so "export".
  [ -n "$saved" ] && eval "$(sed 's/^declare -x /export /' <<<"$saved")"
  return 0
}

# For the shims, which run on the model's own command line: reads <folder>/drafts.env only and literally (never
# sourced, no $VAR or ~ expansion, nothing from the environment; the shim unsets every DRAFTS_* first). The first
# KEY=VALUE line for each DRAFTS_ key sets a shell variable; a value in matching quotes loses them. A value typed
# with $ or ~ stays as typed, so it is never a usable absolute path here and the shim refuses.
# Usage: . drafts-env.sh; load_drafts_env_literal <folder holding drafts.env>
load_drafts_env_literal() {
  local envf=${1:-.}/drafts.env line k v seen=" "   # seen: a list, since bash 3.2 (macOS) has no associative arrays
  [ -r "$envf" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?(DRAFTS_[A-Za-z0-9_]+)=(.*)$ ]] || continue
    k=${BASH_REMATCH[2]}; v=${BASH_REMATCH[3]}
    case $seen in *" $k "*) continue ;; esac
    seen="$seen$k "
    v=${v%"${v##*[![:space:]]}"}
    if [ ${#v} -ge 2 ] && { [ "${v:0:1}" = '"' ] || [ "${v:0:1}" = "'" ]; } && [ "${v: -1}" = "${v:0:1}" ]; then
      v=${v:1:${#v}-2}
    fi
    printf -v "$k" '%s' "$v"
  done < "$envf"
  return 0
}

# An absolute path as typed: /x, \x, or a drive letter with a slash (C:/x, C:\x).
drafts_abs_path() { case $1 in /*|\\*|[A-Za-z]:/*|[A-Za-z]:\\*) return 0 ;; *) return 1 ;; esac; }
