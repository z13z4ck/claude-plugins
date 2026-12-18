#!/usr/bin/env bash
# threat-crew guard wrapper: the hook protocol around guard.py.
#
#   guard.sh core    PreToolUse, matcher Bash|Read|Grep|Glob|Write|Edit|MultiEdit|NotebookEdit
#                    (every session): always asks guard.py
#   guard.sh rest    PreToolUse, every tool: asks guard.py when THREAT_CREW=on or
#                    the payload names a threat-crew agent, else passes at once
#   guard.sh prompt  UserPromptSubmit: guard.py's notice, if any (never blocks)
#
# guard.py prints one line, "PASS" or "DENY <reason>". PASS is exit 0 with no
# output: this hook never emits "allow", so the user's permission rules still
# apply. DENY is exit 2 with the reason on stderr (Claude Code blocks the call
# and shows the reason). No verdict at all (python3 missing or broken, a crash,
# a kill, a timeout) takes the bash-only fallback below, which denies by
# default. A trap denies on any other way out of this script.
set -u

DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
mode="${1:-}"

deny() {
  trap - EXIT
  printf '[threat-crew guard] %s\n' "$1" >&2
  exit 2
}
pass() {
  trap - EXIT
  exit 0
}
trap 'deny "guard wrapper error: denied (fail closed)"' EXIT

input="$(cat 2>/dev/null)" || input=""

run_py() {
  # -I: no PYTHONPATH, user site or script-directory shadowing of the stdlib.
  local t=""
  command -v timeout >/dev/null 2>&1 && t="timeout 8"
  # shellcheck disable=SC2086 # $t is a command prefix or empty
  printf '%s' "$input" | $t python3 -I "$DIR/guard.py" "$1" 2>/dev/null
}

if [ "$mode" = prompt ]; then
  trap - EXIT
  out="$(run_py prompt)" && [ -n "$out" ] && printf '%s\n' "$out"
  exit 0
fi

lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
active=0
case "$(lc "${THREAT_CREW:-}")" in 1 | on | true | yes) active=1 ;; esac

case "$mode" in
  core) ;;
  rest)
    if [ "$active" = 0 ]; then
      case "$input" in *threat-crew:*) ;; *) pass ;; esac
    fi
    ;;
  *) deny "guard called without a mode" ;;
esac

verdict="$(run_py "$mode")"
case "$verdict" in
  PASS) pass ;;
  "DENY "*) deny "${verdict#DENY }" ;;
esac

# --- fallback: no verdict from guard.py ---------------------------------------
# Text rules only, in the safe direction: anything that might be an analyst
# call, or any call at all in an active session other than a main-session
# Read/Grep/Glob, is denied.
names_store() {
  local t s h f
  t="$(lc "$(printf '%s' "$input" | tr -d '"\\'"'")")"
  h="$(lc "${HOME:-/nonexistent}")"
  for s in "${THREAT_CREW_STORE:-}" "$HOME/threat-crew/samples" \
    "$(cat "${THREAT_CREW_HOME:-$HOME/.claude/threat-crew}/store-path" 2>/dev/null)"; do
    [ -n "$s" ] || continue
    s="$(lc "${s%/}")"
    for f in "$s" "~${s#"$h"}" '$home'"${s#"$h"}" '${home}'"${s#"$h"}"; do
      case "$t" in *"$f"*) return 0 ;; esac
    done
  done
  case "$t" in *threat-crew/samples*) return 0 ;; esac
  return 1
}
only_reads() {
  # true when every tool_name in the payload is Read, Grep or Glob
  local names
  names="$(printf '%s' "$input" | grep -o '"tool_name"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
  [ -n "$names" ] || return 1
  printf '%s\n' "$names" | grep -qvE '^(Read|Grep|Glob)$' && return 1
  return 0
}
names_store && deny "python3 is unavailable, so the guard cannot check this call, and it names the samples store: denied"
if [ "$active" = 1 ]; then
  case "$input" in *'"agent_id"'*) deny "python3 is unavailable, so analyst calls cannot be checked: denied. Stop and report NEEDS-ANSWER." ;; esac
  only_reads && pass
  deny "python3 is unavailable: in a THREAT_CREW=on session only main-session Read, Grep and Glob run until it works again (/threat-crew:health)"
fi
case "$input" in *threat-crew:analyst*) deny "python3 is unavailable, so threat-crew analyst calls cannot be checked: denied" ;; esac
pass
