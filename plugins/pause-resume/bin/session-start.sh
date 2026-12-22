#!/usr/bin/env bash
# SessionStart hook — register the session, clean up after dead ones, and hand
# back a resume brief when the previous session in this directory ended while
# paused or was cut off mid-flight.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib.sh
. "$SCRIPT_DIR/lib.sh"

input="$(cat)"
pr_init_dirs

sid="$(printf '%s' "$input" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
cwd="$(printf '%s' "$input" | sed -n 's/.*"cwd"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
src="$(printf '%s' "$input" | sed -n 's/.*"source"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
[ -z "$cwd" ] && cwd="$PWD"
slug="$(pr_slug "$cwd")"

# Drop registry entries and pause flags belonging to sessions that no longer
# exist, so `status` stays truthful and stale flags cannot freeze anyone.
pr_reap_dead_sessions

pr_register_session "$sid" "$cwd" "$(pr_find_claude_pid)"

# Guard against the worst failure mode: a global pause outlives the session it
# was meant for, and every future agent freezes on its first tool call with no
# obvious cause. If nothing is left alive to be paused, the flag has no owner.
recovered_note=""
all_flag="$(pr_flag_path "$PR_ALL_FLAG")"
if [ -f "$all_flag" ]; then
  others=0
  for f in "$PR_SESSIONS"/*.json; do
    [ -e "$f" ] || continue
    [ "$(basename "$f" .json)" = "$sid" ] && continue
    pr_session_is_live "$f" && others=$((others + 1))
  done
  if [ "$others" -eq 0 ]; then
    # The registry says nothing is alive — but the registry can be wrong
    # (wiped state, a claude binary the comm-name walk cannot recognise). A
    # frozen-gate marker with a live pid is direct proof some agent is paused
    # right now; clearing the flag under it would release that gate and run
    # the pending tool call unattended. When in doubt, keep the flag.
    if pr_live_frozen_gate; then
      pr_log "KEPT global pause flag at session start ($sid): a frozen gate is still live despite no registered sessions"
    else
      rm -f "$all_flag" 2>/dev/null
      pr_log "CLEARED orphaned global pause flag at session start ($sid)"
      recovered_note="A global pause flag was left over from a session that is no longer running; it has been cleared automatically so this session will not freeze unexpectedly."
    fi
  fi
fi

# Surface a resume brief only when one was actually left for this directory.
# Injecting on every start would be noise, and noise gets ignored.
# A resumed or compacted conversation already holds its own history, so nothing
# is injected there: a resumed session's own brief is dropped, and any other
# brief stays queued for the next new session.
brief=""
pending="$PR_PENDING/$slug"
cp_path=""
[ -f "$pending" ] && cp_path="$(cat "$pending" 2>/dev/null)"
if [ "$src" = resume ] || [ "$src" = compact ]; then
  case "$src:$cp_path" in
    resume:*"__$sid.md" | resume:*"__$sid.auto.md")
      rm -f "$pending" 2>/dev/null
      pr_log "DROPPED resume brief for slug=$slug: session=$sid was itself resumed"
      ;;
  esac
elif [ -f "$pending" ]; then
  if [ -n "$cp_path" ] && [ -f "$cp_path" ]; then
    brief="$(cat "$cp_path" 2>/dev/null)"
  fi
  rm -f "$pending" 2>/dev/null
  pr_log "DELIVERED resume brief for slug=$slug session=$sid"
fi

if [ -z "$brief" ] && [ -z "$recovered_note" ]; then
  exit 0
fi

context=""
if [ -n "$recovered_note" ]; then
  context="[pause-resume] $recovered_note"
fi
if [ -n "$brief" ]; then
  [ -n "$context" ] && context="$context

"
  context="${context}[pause-resume] The previous session in this directory was paused or interrupted before it finished. A resume brief was saved. Do not act on it unprompted — greet the user, summarise in one or two lines where things stopped, and ask whether to continue.

---
$brief"
fi

# jq does the escaping where installed; otherwise the pure-bash escaper, so
# the brief still arrives on systems without jq (Git Bash on Windows).
if command -v jq >/dev/null 2>&1; then
  jq -n --arg ctx "$context" \
    '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
else
  printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":%s}}\n' \
    "$(pr_json_str "$context")"
fi
exit 0
