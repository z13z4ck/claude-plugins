#!/usr/bin/env bash
# threat-crew guard wrapper: the hook protocol around guard.py.
#
#   guard.sh core    PreToolUse, matcher Bash|Monitor|Read|Grep|Glob|Write|Edit|MultiEdit|
#                    NotebookEdit (every session): always asks guard.py
#   guard.sh rest    PreToolUse, every tool: asks guard.py when THREAT_CREW=on or
#                    the payload names a threat-crew agent, else passes at once
#   guard.sh prompt  UserPromptSubmit: guard.py's notice, if any (never blocks)
#
# guard.py prints one line, "PASS" or "DENY <reason>". PASS is exit 0 with no
# output: this hook never emits "allow", so the user's permission rules still
# apply. DENY is exit 2 with the reason on stderr (Claude Code blocks the call
# and shows the reason). No verdict from python3 on PATH (missing, a broken
# pyenv or asdf shim, a crash) is retried once with RETRY_PY; an attempt that
# ran out of time is not. Still no verdict takes the bash-only fallback below,
# which denies whatever it cannot settle. A trap denies on any other way out of
# this script, and hooks.json sets onFailure "block" (Claude Code 2.1.295 or
# later) for what the script cannot handle itself: it does not start, it is
# killed, or it outlives the hook timeout.
#
# Time budget. Every step has a hard limit, and neither guard.py nor the fallback
# is waited for when it outlives its SIGKILL (stuck in the kernel, say):
#   the payload on stdin       5 s   then denied
#   guard.py, first attempt   10 s   its own alarm denies at 6 s; SIGTERM from
#                                    timeout -k at 8 s where timeout(1) exists;
#                                    SIGKILL at 9 s; given up at 10 s
#   guard.py, second attempt  17 s   only after a crash; SIGKILL at 16 s. Longer,
#                                    because Apple's /usr/bin/python3 looks its
#                                    tool up on first use, and a lookup that is
#                                    killed starts over at the next call
#   the bash fallback          4 s   SIGKILL at 3 s; no answer is a denial
# 36 s at worst; hooks.json gives the PreToolUse hooks 50 s. The prompt notice
# makes one attempt: 15 s at worst, of 20.
# Works with bash 3.2 and without timeout(1) (older macOS), and writes no
# temporary file (no mktemp, no here-document), so a full or read-only disk
# does not change a verdict.
set -u
set +o posix # POSIXLY_CORRECT in the environment would turn <( ) into a syntax error

STDIN_LIMIT=5
PY_LIMIT=8
RETRY_LIMIT=15
FB_LIMIT=3
RETRY_PY=/usr/bin/python3
CORE_TOOLS='Bash|Monitor|Read|Grep|Glob|Write|Edit|MultiEdit|NotebookEdit'
FILE_TOOLS='Read|Grep|Glob|Write|Edit|MultiEdit|NotebookEdit'
NL='
'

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

DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
mode="${1:-}"

trim() { # trim <text>: TRIMMED, without the blanks around it
  TRIMMED="${1#"${1%%[![:space:]]*}"}"
  TRIMMED="${TRIMMED%"${TRIMMED##*[![:space:]]}"}"
}
on() { # on <value>: true as tc_common.truthy has it (blanks trimmed, any letter case)
  trim "$1"
  case "$TRIMMED" in 1 | [oO][nN] | [tT][rR][uU][eE] | [yY][eE][sS]) return 0 ;; esac
  return 1
}

# --- time limits ----------------------------------------------------------------
watchdog() { # watchdog <seconds> <command...>: stdin from fd 3; SIGKILL for its process group at the limit
  local s="$1" p w rc
  shift
  set -m # each background job gets its own process group
  "$@" <&3 3<&- &
  p=$!
  (
    sleep "$s"
    kill -KILL -- "-$p" || kill -KILL "$p"
  ) </dev/null >/dev/null 2>&1 3<&- &
  w=$!
  set +m
  wait "$p"
  rc=$?
  kill -- "-$w" || kill "$w"
  return "$rc"
}
ask() { # ask <seconds> <command...>: VERDICT is the one line the command prints, else empty
  # Only the pipe is read, with a time limit; the process itself is never waited for.
  local limit="$1" t0="$SECONDS" n=0 line left more=1
  shift
  VERDICT=""
  while [ "$more" = 1 ]; do
    left=$((limit - (SECONDS - t0)))
    [ "$left" -gt 0 ] || break
    line=""
    IFS= read -r -t "$left" line || more=0
    if [ "$more" = 1 ] || [ -n "$line" ]; then
      n=$((n + 1))
      VERDICT="$line"
    fi
  done < <(
    trap - EXIT
    exec </dev/null 2>/dev/null
    "$@"
  )
  if [ "$n" != 1 ] || [ $((SECONDS - t0)) -ge "$limit" ]; then VERDICT=""; fi
}
run_py() { # run_py <interpreter> <seconds> <1: under timeout(1) too, where it exists>
  # -I: no PYTHONPATH, user site or script-directory shadowing of the stdlib.
  local t=""
  [ "$3" = 1 ] && command -v timeout >/dev/null && t="timeout -k 1 $2"
  printf '%s' "$input" | {
    exec 3<&0
    # shellcheck disable=SC2086 # $t is a command prefix or empty
    watchdog $(($2 + 1)) $t "$1" -I "$DIR/guard.py" "$mode"
  }
}
TRIED=""
attempt() { # attempt <interpreter> <seconds> <0|1>: VERDICT from guard.py; false when it ran out of time
  local t0="$SECONDS" took
  ask $(($2 + 2)) run_py "$1" "$2" "$3"
  took=$((SECONDS - t0))
  case "$VERDICT" in PASS | "DENY "*) return 0 ;; esac
  if [ "$took" -lt "$2" ]; then
    TRIED="$TRIED${TRIED:+, }$1 failed after $took s"
    return 0
  fi
  TRIED="$TRIED${TRIED:+, }$1 ran out of time after $took s"
  return 1
}
judge() { # act on VERDICT; returns only when it is not one
  case "$VERDICT" in
    PASS) pass ;;
    "DENY "*) deny "${VERDICT#DENY }" ;;
  esac
}

# --- the payload ------------------------------------------------------------------
[ "$mode" = prompt ] && trap - EXIT
input="$(
  exec 2>/dev/null 3<&0
  watchdog "$STDIN_LIMIT" cat
)" || input=""
if [ "$mode" = prompt ]; then
  attempt python3 "$PY_LIMIT" 1
  [ -n "$VERDICT" ] && printf '%s\n' "$VERDICT"
  exit 0
fi

case "$mode" in core | rest) ;; *) deny "guard called without a mode" ;; esac
case "$input" in
  *[![:space:]]*) ;;
  *) deny "no hook payload arrived on stdin within $STDIN_LIMIT s: denied" ;;
esac
active=0
on "${THREAT_CREW:-}" && active=1
if [ "$mode" = rest ] && [ "$active" = 0 ]; then
  case "$input" in *threat-crew:*) ;; *) pass ;; esac
fi

if attempt python3 "$PY_LIMIT" 1; then
  judge
  # The retry changes the interpreter and leaves timeout(1) out, so neither a
  # broken python3 nor a timeout without -k sends a working python to the fallback.
  [ -x "$RETRY_PY" ] || RETRY_PY=python3
  attempt "$RETRY_PY" "$RETRY_LIMIT" 0
fi
judge

# --- fallback: no verdict from guard.py -------------------------------------------
# Text and path rules only, in the safe direction: a call that names or reaches
# the store, whose paths cannot be told, or that might be an analyst's is denied,
# and so is any call in an active session other than a main-session Read, Grep or
# Glob under the project directory. All of it runs under one time limit, because
# any path it looks up may be on a file system that hangs.
no() { # no <reason>: the fallback's denial (called in its own process, never in a $(...))
  printf 'DENY guard.py gave no verdict (%s), %s: denied\n' "$TRIED" "$1"
  exit 0
}
field() { # field <key>: each string value of that key in the payload, as escaped in the JSON
  printf '%s' "$input" | grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | sed 's/.*"\([^"]*\)"$/\1/'
}
tilde() { # ~ and ~/... expanded; anything else (~user too) as it is
  case "$1" in "~" | "~/"*) printf '%s' "$HOME${1#?}" ;; *) printf '%s' "$1" ;; esac
}
lower() { # stdin in lower case; on macOS, where paths ignore case, letters beyond ASCII as well
  case "$OSTYPE" in
    darwin*) LC_ALL=en_US.UTF-8 tr '[:upper:]' '[:lower:]' ;;
    *) tr '[:upper:]' '[:lower:]' ;;
  esac
}
canon() { # for comparing: lower case, single slashes, no trailing one, no macOS Data-volume prefix; empty on an error
  local t
  t="$(printf '%s' "$1" | lower)" || return 1
  printf '%s\n' "$t" |
    sed -e 's#//*#/#g' -e 's#^/system/volumes/data/#/#' -e 's#^/system/volumes/data$#/#' -e 's#\(.\)/$#\1#'
}
under() { # under <path> <directory>
  [ "$2" = / ] && return 0
  case "$1/" in "$2/"*) return 0 ;; esac
  return 1
}
physical() { # an absolute path with every symlink resolved (it need not exist); false when it cannot be told
  local p="$1" rest="" t n=0
  case "$p" in /*) ;; *) return 1 ;; esac
  while [ ! -d "$p" ]; do
    while [ "${p%/}" != "$p" ]; do p="${p%/}"; done
    if [ -L "$p" ]; then
      n=$((n + 1))
      [ "$n" -le 40 ] || return 1
      t="$(readlink "$p")" && [ -n "$t" ] || return 1
      case "$t" in /*) p="$t" ;; *) p="${p%/*}/$t" ;; esac
    else
      rest="/${p##*/}$rest"
      p="${p%/*}"
      [ -n "$p" ] || p=/
    fi
  done
  case "$rest/" in */./* | */../*) return 1 ;; esac
  p="$(cd -P "$p" && pwd -P)" && [ -n "$p" ] || return 1
  printf '%s' "${p%/}$rest"
}
add_store() { # add_store <path>: to STORES, as written and resolved
  local s r f
  s="$(tilde "$1")"
  case "$s" in /*) ;; *) no "and a samples store path is not absolute" ;; esac
  r="$(physical "$s")" || no "and a samples store path cannot be resolved"
  for f in "$s" "${r:-/}"; do
    f="$(canon "$f")"
    [ -n "$f" ] || no "and a samples store path cannot be compared"
    STORES="$STORES$f$NL"
  done
}
load_stores() { # STORES: every store guard.py knows, one per line
  local rec d s saved="" unreadable="and the record of samples stores is unreadable"
  rec="$(tilde "${THREAT_CREW_HOME:-~/.claude/threat-crew}")/store-path"
  case "$rec" in /*) ;; *) no "$unreadable" ;; esac
  if [ -e "$rec" ]; then
    saved="$(cat "$rec")" || no "$unreadable"
  else # really absent only when the nearest directory above it can be searched
    d="${rec%/*}"
    while [ ! -e "${d:-/}" ]; do d="${d%/*}"; done
    [ -d "${d:-/}" ] && [ -x "${d:-/}" ] || no "$unreadable"
  fi
  STORES=""
  add_store "${THREAT_CREW_STORE:-~/threat-crew/samples}"
  [ -d "$HOME/threat-crew/samples" ] && add_store "$HOME/threat-crew/samples"
  for s in $saved; do
    trim "$s"
    case "$TRIMMED" in /*) add_store "$TRIMMED" ;; esac
  done
}
names_store() { # the text rule: quotes and backslashes removed, // and /./ collapsed
  local t h s f
  t="$(printf '%s' "$input" | tr -d "\"'\\\\" | sed 's#/\(\.\{0,1\}/\)*#/#g' | lower)" && [ -n "$t" ] || return 0
  h="$(canon "$HOME")"
  for s in $STORES threat-crew/samples; do
    case "$t" in *"$s"*) return 0 ;; esac
    case "$s" in
      "$h"/*)
        f="${s#"$h"}"
        case "$t" in *"~$f"* | *"\$home$f"* | *"\${home}$f"*) return 0 ;; esac
        ;;
    esac
  done
  return 1
}
check_paths() { # check_paths <tool names>: every path a file tool would touch
  local cwd paths pat p real form s search=0 project=""
  cwd="$(field cwd)"
  paths="$(field file_path)$NL$(field notebook_path)$NL$(field path)"
  printf '%s\n' "$1" | grep -qxE 'Grep|Glob' && search=1
  case "$paths" in
    *[!"$NL"]*) ;;
    *)
      [ "$search" = 1 ] && [ -n "$cwd" ] || no "and the payload names no path that can be read"
      paths="$cwd"
      ;;
  esac
  if printf '%s\n' "$1" | grep -qx Glob; then
    # an absolute or ~ pattern is a search root too, up to its first wildcard
    for pat in $(field pattern); do
      case "$pat" in *\\* | *..*) no "and the Glob pattern cannot be checked" ;; esac
      case "$pat" in
        /* | "~"*)
          case "$pat" in
            *[*?[{]*)
              pat="${pat%%[*?[{]*}"
              pat="${pat%/*}"
              ;;
          esac
          paths="$paths$NL${pat:-/}"
          ;;
      esac
    done
  fi
  if [ "$active" = 1 ]; then
    project="$(physical "$(tilde "${CLAUDE_PROJECT_DIR:-}")")" || no "and the project directory is unknown"
  fi
  for p in $paths; do
    # a backslash is a JSON escape: the value was not read as it is, maybe not whole
    case "$p" in *\\*) no "and a path in it is escaped" ;; esac
    p="$(tilde "$p")"
    case "$p" in
      /*) ;;
      "~"*) no "and a path in it cannot be resolved" ;;
      *)
        case "$cwd" in *\\* | *"$NL"*) no "and the working directory cannot be read" ;; /*) ;; *) no "and the working directory is unknown" ;; esac
        p="$cwd/$p"
        ;;
    esac
    case "$p/" in */./* | */../*) no "and a path in it has . or .. segments" ;; esac
    real="$(physical "$p")" || no "and a path in it cannot be resolved"
    for form in "$(canon "$p")" "$(canon "${real:-/}")"; do
      [ -n "$form" ] || no "and a path in it cannot be compared"
      if [ "$search" = 1 ]; then
        # the parents of the Data-volume alias hold every store as well
        case "$form" in /system | /system/volumes) no "and this search contains the samples store" ;; esac
      fi
      for s in $STORES; do
        under "$form" "$s" && no "and the call reaches the samples store"
        [ "$search" = 1 ] && under "$s" "$form" && no "and this search is rooted at a directory that contains the samples store"
      done
    done
    if [ "$active" = 1 ] && ! under "${real:-/}" "${project:-/}"; then
      no "and until it works again a THREAT_CREW=on session reads only under its project directory (/threat-crew:health)"
    fi
  done
}
fallback() { # prints one verdict line, as guard.py does
  local names t IFS="$NL" analyst="so analyst calls cannot be checked (an analyst stops and reports NEEDS-ANSWER)"
  set -f       # paths are split on newlines and never globbed
  LC_ALL=C     # bytes: no tool stops at an invalid character
  export LC_ALL
  for t in cat grep sed tr; do command -v "$t" >/dev/null || no "and the bash fallback needs $t"; done
  case "$input" in "{"*"}" | "{"*"}$NL") ;; *) no "and the payload is not a whole JSON object" ;; esac
  load_stores
  names_store && no "and the call names the samples store"
  names="$(field tool_name)"
  [ -n "$names" ] || no "and the payload names no tool"
  if [ "$mode" = core ]; then
    printf '%s\n' "$names" | grep -qvxE "$CORE_TOOLS" && no "and tool_name is not one this hook checks"
    t="$(printf '%s' "$input" | grep -o '"tool_input"[[:space:]]*:[[:space:]]*[^[:space:]]')"
    [ -n "$t" ] && ! printf '%s\n' "$t" | grep -qv '{$' || no "and tool_input is not an object"
  fi
  case "$input" in *threat-crew:analyst*) no "$analyst" ;; esac
  if [ "$active" = 1 ]; then
    case "$input" in *'"agent_id"'*) no "$analyst" ;; esac
    printf '%s\n' "$names" | grep -qvxE 'Read|Grep|Glob' &&
      no "and until it works again a THREAT_CREW=on session runs only main-session Read, Grep and Glob (/threat-crew:health)"
  fi
  printf '%s\n' "$names" | grep -qxE "$FILE_TOOLS" && check_paths "$names"
  printf 'PASS\n'
}
limited_fallback() {
  exec 3</dev/null
  watchdog "$FB_LIMIT" fallback
}
ask $((FB_LIMIT + 1)) limited_fallback
judge
deny "guard.py gave no verdict ($TRIED), and the bash fallback could not check this call within $FB_LIMIT s: denied"
