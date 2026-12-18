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
# and shows the reason). No verdict from python3 on PATH (missing, a broken
# pyenv or asdf shim, a crash, a kill, a timeout) is retried once with
# RETRY_PY; still no verdict takes the bash-only fallback below, which denies
# by default. A trap denies on any other way out of this script. hooks.json
# gives the hook 20 s: two 8 s attempts at most.
set -u

DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
mode="${1:-}"
RETRY_PY=/usr/bin/python3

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

run_py() { # run_py <interpreter> <mode>
  # -I: no PYTHONPATH, user site or script-directory shadowing of the stdlib.
  # 8 s at most: timeout(1) where it exists, else a watchdog kills it.
  local f p w
  if command -v timeout >/dev/null 2>&1; then
    printf '%s' "$input" | timeout 8 "$1" -I "$DIR/guard.py" "$2" 2>/dev/null
    return
  fi
  f="$(mktemp "${TMPDIR:-/tmp}/tc-guard.XXXXXX" 2>/dev/null)" || return 1
  printf '%s' "$input" | "$1" -I "$DIR/guard.py" "$2" >"$f" 2>/dev/null &
  p=$!
  (sleep 8 && kill -KILL "$p") >/dev/null 2>&1 &
  w=$!
  wait "$p" 2>/dev/null
  kill "$w" 2>/dev/null
  cat "$f" 2>/dev/null
  rm -f "$f"
}

if [ "$mode" = prompt ]; then
  trap - EXIT
  out="$(run_py python3 prompt)" && [ -n "$out" ] && printf '%s\n' "$out"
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

for py in python3 "$RETRY_PY"; do
  [ "$py" = python3 ] || [ -x "$py" ] || continue
  verdict="$(run_py "$py" "$mode")"
  case "$verdict" in
    PASS) pass ;;
    "DENY "*) deny "${verdict#DENY }" ;;
  esac
done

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
store_paths() {
  # every store the python guard knows (~ expanded), as written and resolved
  local s
  for s in "${THREAT_CREW_STORE:-}" "$(cat "${THREAT_CREW_HOME:-$HOME/.claude/threat-crew}/store-path" 2>/dev/null)" \
    "$HOME/threat-crew/samples"; do
    [ -n "$s" ] || continue
    case "$s" in "~"*) s="$HOME${s#\~}" ;; esac
    [ "$s" = "$HOME/threat-crew/samples" ] && [ ! -d "$s" ] && continue
    printf '%s\n' "$s"
    [ -d "$s" ] && (cd "$s" 2>/dev/null && pwd -P)
  done
}
search_above_store() {
  # true for a Grep or Glob whose search root (each path, else the cwd)
  # contains a store; an unknown root counts as containing one
  local names roots cwd h r s p pat form real
  names="$(printf '%s' "$input" | grep -o '"tool_name"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
  printf '%s\n' "$names" | grep -qE '^(Grep|Glob)$' || return 1
  cwd="$(printf '%s' "$input" | grep -o '"cwd"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')"
  roots="$(printf '%s' "$input" | grep -o '"path"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
  [ -n "$roots" ] || roots="$cwd"
  # a Glob pattern that is absolute or starts with ~ is a root too: its literal
  # directory prefix ("/" when the first wildcard is in the first segment)
  pat=""
  printf '%s\n' "$names" | grep -qx Glob &&
    pat="$(printf '%s' "$input" | grep -o '"pattern"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/')"
  while IFS= read -r p; do
    case "$p" in
      /* | "~"*)
        p="${p%%[*?[{]*}"
        p="${p%/*}"
        [ -n "$p" ] || p="/"
        roots="$roots
$p"
        ;;
    esac
  done <<PATS
$pat
PATS
  # a value holding a backslash (an escaped quote, say) was not read whole: unknown
  case "$roots$pat$cwd" in *\\*) return 0 ;; esac
  [ -n "$roots" ] || return 0
  h="${HOME:-/nonexistent}"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$r" in
      "~"*) r="$h${r#\~}" ;;
      /*) ;;
      *) r="$cwd/$r" ;;
    esac
    case "/$r/" in */./* | */../*) return 0 ;; esac # a . or .. segment: treat as unknown
    real=""
    [ -d "$r" ] && real="$(cd "$r" 2>/dev/null && pwd -P)"
    for form in "$r" "$real"; do
      [ -n "$form" ] || continue
      form="$(lc "$form" | sed 's#//*#/#g; s#/$##')"
      [ -n "$form" ] || return 0 # the root directory holds every store
      case "$form" in /system | /system/volumes | /system/volumes/data) return 0 ;; esac # the Data-volume alias
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        s="$(lc "$s" | sed 's#//*#/#g; s#/$##')"
        case "$s/" in "$form/"*) return 0 ;; esac
      done <<STORES
$(store_paths)
STORES
    done
  done <<ROOTS
$roots
ROOTS
  return 1
}
names_store && deny "python3 is unavailable, so the guard cannot check this call, and it names the samples store: denied"
search_above_store && deny "python3 is unavailable, and this search is rooted at a directory that contains the samples store: denied"
if [ "$active" = 1 ]; then
  case "$input" in *'"agent_id"'*) deny "python3 is unavailable, so analyst calls cannot be checked: denied. Stop and report NEEDS-ANSWER." ;; esac
  only_reads && pass
  deny "python3 is unavailable: in a THREAT_CREW=on session only main-session Read, Grep and Glob run until it works again (/threat-crew:health)"
fi
case "$input" in *threat-crew:analyst*) deny "python3 is unavailable, so threat-crew analyst calls cannot be checked: denied" ;; esac
pass
