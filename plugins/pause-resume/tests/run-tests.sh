#!/usr/bin/env bash
# Self-contained tests for the pause-resume plugin.
#
# Everything runs against a throwaway CLAUDE_PAUSE_HOME, so this never touches
# real session state. No GNU coreutils assumed (macOS has no `timeout`).
# Run: bash tests/run-tests.sh
set -u

BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"
PASS=0
FAIL=0

export CLAUDE_PAUSE_HOME
CLAUDE_PAUSE_HOME="$(mktemp -d)"
# PATH entries need the colon-free spelling of the same directory.
SHIM_ROOT="$CLAUDE_PAUSE_HOME"
# Git Bash: mktemp hands out MSYS paths (/tmp/...) that native Windows Python
# cannot open. The mixed form (C:/...) works for bash and Python alike.
case "$(uname -s)" in
  MINGW* | MSYS*) CLAUDE_PAUSE_HOME="$(cygpath -m "$CLAUDE_PAUSE_HOME")" ;;
esac
trap 'rm -rf "$CLAUDE_PAUSE_HOME"' EXIT

# Resolve Python exactly as the hooks do (python3, python, py -3 — the first
# that really runs, since Windows' python3 is often the Store stub).
# shellcheck source=../bin/lib.sh
. "$BIN/lib.sh"
PY="$(pr_python)"
export PYTHONUTF8=1
py() {
  if [ -z "$PY" ]; then
    echo "no Python 3 interpreter found" >&2
    return 127
  fi
  # Windows Python writes \r\n even into a pipe; drop the \r so output
  # compares the same as on Linux and macOS. Keep Python's exit status.
  # shellcheck disable=SC2086 # $PY may be "py -3"
  $PY "$@" | tr -d '\r'
  return "${PIPESTATUS[0]}"
}

ok() {
  PASS=$((PASS + 1))
  printf '  \033[32mPASS\033[0m %s\n' "$1"
}
no() {
  FAIL=$((FAIL + 1))
  printf '  \033[31mFAIL\033[0m %s\n' "$1"
  [ $# -gt 1 ] && printf '       \033[90m%s\033[0m\n' "$2"
  return 0
}

hook_input() {
  printf '{"session_id":"%s","transcript_path":"/tmp/x.jsonl","cwd":"%s","hook_event_name":"PreToolUse","tool_name":"%s","tool_input":{"command":"echo hi"}}' \
    "$1" "$2" "${3:-Bash}"
}

# Portable bounded run of the gate. Sets GATE_OUT and GATE_RC; GATE_RC=124
# means it was still blocking when the limit expired (i.e. the pause held).
GATE_OUT=""
GATE_RC=0
gate_bounded() {
  local limit="$1" inp="$2" tmp p waited=0
  tmp="$(mktemp)"
  printf '%s' "$inp" | bash "$BIN/pause-gate.sh" >"$tmp" 2>&1 &
  p=$!
  while kill -0 "$p" 2>/dev/null && [ "$waited" -lt "$limit" ]; do
    sleep 1
    waited=$((waited + 1))
  done
  if kill -0 "$p" 2>/dev/null; then
    kill -9 "$p" 2>/dev/null
    wait "$p" 2>/dev/null
    GATE_RC=124
  else
    wait "$p" 2>/dev/null
    GATE_RC=$?
  fi
  GATE_OUT="$(cat "$tmp")"
  rm -f "$tmp"
}

# Killing gates with -9 in these tests leaves the same stale markers the plugin
# uses to detect a platform-killed hook, so wipe them between sections or later
# assertions inherit the previous section's evidence.
reset_state() {
  rm -rf "$CLAUDE_PAUSE_HOME/frozen" "$CLAUDE_PAUSE_HOME/paused" 2>/dev/null
  mkdir -p "$CLAUDE_PAUSE_HOME/frozen" "$CLAUDE_PAUSE_HOME/paused" 2>/dev/null
}

SID="11111111-2222-3333-4444-555555555555"
OTHER="99999999-8888-7777-6666-555555555555"
CWD="/tmp/pause-resume-test"
SLUG="$(printf '%s' "$CWD" | sed 's/[^a-zA-Z0-9]/-/g')"

echo
echo "== syntax =="
for f in "$BIN"/*.sh "$BIN/agent-pause"; do
  if bash -n "$f" 2>/dev/null; then
    ok "$(basename "$f") parses"
  else
    no "$(basename "$f") parses" "$(bash -n "$f" 2>&1 | head -3)"
  fi
done
if py -m py_compile "$BIN/make-checkpoint.py" 2>/dev/null; then
  ok "make-checkpoint.py compiles"
else
  no "make-checkpoint.py compiles"
fi

echo
echo "== gate fast path (nothing paused) =="
gate_bounded 5 "$(hook_input "$SID" "$CWD")"
[ "$GATE_RC" -eq 0 ] && ok "exits 0 when not paused" || no "exits 0 when not paused" "rc=$GATE_RC"
[ -z "$GATE_OUT" ] && ok "emits nothing when not paused" || no "emits nothing when not paused" "got: $GATE_OUT"

echo
echo "== duration parsing =="
check_dur() {
  local got
  got="$(pr_duration_to_secs "$1" 2>/dev/null)"
  [ "$got" = "$2" ] && ok "'$1' -> $2" || no "'$1' -> $2" "got '$got'"
}
check_dur 90 90
check_dur 90s 90
check_dur 30m 1800
check_dur 2h 7200
check_dur 1d 86400
if pr_duration_to_secs "banana" >/dev/null 2>&1; then no "rejects 'banana'"; else ok "rejects 'banana'"; fi

echo
echo "== connectivity probe uses the right ping flag for this OS =="
# Linux ping treats -t as TTL (dies a few hops out), BSD/macOS as a timeout,
# and Windows ping.exe (all Git Bash has) wants -n/-w and rejects -c.
# Shim out curl/uname/ping so pr_is_online must fall back to ping, and capture
# the flags it actually passes.
SHIM="$SHIM_ROOT/shim-ping"
mkdir -p "$SHIM"
# printf, not echo: sh's echo would swallow ping.exe's leading -n.
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >"%s"\nexit 0\n' "$CLAUDE_PAUSE_HOME/ping-args" >"$SHIM/ping"
printf '#!/bin/sh\necho %s\n' "$(uname -s)" >"$SHIM/uname"
chmod +x "$SHIM/ping" "$SHIM/uname"
(PATH="$SHIM" pr_is_online >/dev/null 2>&1)
ping_args="$(cat "$CLAUDE_PAUSE_HOME/ping-args" 2>/dev/null)"
case "$(uname -s)" in
  Darwin | FreeBSD | OpenBSD | NetBSD) want="-t" ;;
  MINGW* | MSYS*) want="-w" ;;
  *) want="-W" ;;
esac
case " $ping_args " in
  *" $want "*) ok "ping fallback uses $want on $(uname -s)" ;;
  *) no "ping fallback uses $want on $(uname -s)" "got: ping $ping_args" ;;
esac
case "$(uname -s)" in
  MINGW* | MSYS*)
    case " $ping_args " in
      *" -n "*) ok "ping fallback counts with -n for ping.exe" ;;
      *) no "ping fallback counts with -n for ping.exe" "got: ping $ping_args" ;;
    esac ;;
esac

echo
echo "== JSON escaping without jq =="
# Hosts without jq (Git Bash on Windows) build hook output with pr_json_str,
# so it must round-trip anything a deny reason or resume brief can contain.
nasty="$(printf 'back\134slash "quoted" tab\there\nnew line\r\001\037 & \134u0041 caf\303\251 $HOME `x`')"
encoded="$(pr_json_str "$nasty")"
if printf '%s' "$encoded" | NASTY="$nasty" py -c '
import json, os, sys
assert json.loads(sys.stdin.read()) == os.environ["NASTY"]
' 2>/dev/null; then
  ok "pr_json_str round-trips quotes, backslashes and control chars"
else
  no "pr_json_str round-trips quotes, backslashes and control chars" "got: $encoded"
fi
if shopt -q patsub_replacement 2>/dev/null; then
  shopt -s patsub_replacement
  pr_json_str 'x' >/dev/null
  shopt -q patsub_replacement && ok "pr_json_str restores patsub_replacement" ||
    no "pr_json_str restores patsub_replacement"
fi

echo
echo "== pause holds the gate, resume releases it =="
reset_state
bash "$BIN/agent-pause" pause -r "test pause" >/dev/null 2>&1
[ -f "$CLAUDE_PAUSE_HOME/paused/_all" ] && ok "pause writes the global flag" || no "pause writes the global flag"

tmpout="$(mktemp)"
hook_input "$SID" "$CWD" | bash "$BIN/pause-gate.sh" >"$tmpout" 2>&1 &
GATE_PID=$!
sleep 3
if kill -0 "$GATE_PID" 2>/dev/null; then
  ok "gate blocks while paused"
else
  no "gate blocks while paused" "exited early: $(cat "$tmpout")"
fi

[ "$(find "$CLAUDE_PAUSE_HOME/frozen" -type f 2>/dev/null | wc -l | tr -d ' ')" -ge 1 ] &&
  ok "frozen marker written while held" || no "frozen marker written while held"

if bash "$BIN/agent-pause" status 2>/dev/null | grep -q "held at Bash"; then
  ok "status reports which tool the agent is held at"
else
  no "status reports which tool the agent is held at" "$(bash "$BIN/agent-pause" status 2>&1 | head -20)"
fi

bash "$BIN/agent-pause" resume >/dev/null 2>&1
waited=0
while kill -0 "$GATE_PID" 2>/dev/null && [ "$waited" -lt 15 ]; do
  sleep 1
  waited=$((waited + 1))
done
if kill -0 "$GATE_PID" 2>/dev/null; then
  no "resume releases the gate" "still blocked after ${waited}s"
  kill -9 "$GATE_PID" 2>/dev/null
  wait "$GATE_PID" 2>/dev/null
else
  wait "$GATE_PID" 2>/dev/null
  grc=$?
  [ "$grc" -eq 0 ] && ok "resume releases the gate and the tool proceeds" || no "gate exit code after resume" "rc=$grc"
fi
[ -s "$tmpout" ] && no "gate stays silent on a normal resume" "got: $(cat "$tmpout")" || ok "gate stays silent on a normal resume"
[ "$(find "$CLAUDE_PAUSE_HOME/frozen" -type f 2>/dev/null | wc -l | tr -d ' ')" -eq 0 ] &&
  ok "frozen marker cleaned up on release" || no "frozen marker cleaned up on release"
rm -f "$tmpout"

echo
echo "== re-pausing while frozen updates the live gate =="
# pr_write_flag rewrites the flag file in place, so a frozen gate only honours
# a new mode/deadline if it re-reads the flag each pass. Freeze under a manual
# pause, then switch to --until-online with a curl shim that reports online:
# the gate must thaw itself.
reset_state
SHIM_ON="$SHIM_ROOT/shim-online"
mkdir -p "$SHIM_ON"
printf '#!/bin/sh\nexit 0\n' >"$SHIM_ON/curl"
chmod +x "$SHIM_ON/curl"
bash "$BIN/agent-pause" pause -r "manual first" >/dev/null 2>&1
tmpout="$(mktemp)"
hook_input "$SID" "$CWD" | PATH="$SHIM_ON:$PATH" bash "$BIN/pause-gate.sh" >"$tmpout" 2>&1 &
GATE_PID=$!
sleep 3
if kill -0 "$GATE_PID" 2>/dev/null; then
  bash "$BIN/agent-pause" pause --until-online -r "now until-online" >/dev/null 2>&1
  waited=0
  while kill -0 "$GATE_PID" 2>/dev/null && [ "$waited" -lt 15 ]; do
    sleep 1
    waited=$((waited + 1))
  done
  if kill -0 "$GATE_PID" 2>/dev/null; then
    no "gate picks up a mode change while frozen" "still blocked after ${waited}s"
    kill -9 "$GATE_PID" 2>/dev/null
    wait "$GATE_PID" 2>/dev/null
  else
    wait "$GATE_PID" 2>/dev/null
    grc=$?
    [ "$grc" -eq 0 ] && ok "gate picks up --until-online issued mid-freeze and thaws" ||
      no "gate exit code after mid-freeze auto-thaw" "rc=$grc out=$(cat "$tmpout")"
  fi
else
  no "gate picks up a mode change while frozen" "gate exited before the re-pause: $(cat "$tmpout")"
fi
bash "$BIN/agent-pause" resume >/dev/null 2>&1
rm -f "$tmpout"

echo
echo "== deadline expiry blocks the pending tool call =="
reset_state
bash "$BIN/agent-pause" pause -m 1s -r "deadline test" >/dev/null 2>&1
gate_bounded 20 "$(hook_input "$SID" "$CWD")"
[ "$GATE_RC" -eq 0 ] && ok "deadline path exits 0 (a decision, not an error)" || no "deadline path exits 0" "rc=$GATE_RC"
if printf '%s' "$GATE_OUT" | grep -q '"permissionDecision": *"deny"'; then
  ok "deadline denies the pending tool call"
else
  no "deadline denies the pending tool call" "got: $GATE_OUT"
fi
if printf '%s' "$GATE_OUT" | py -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; then
  ok "deny payload is valid JSON"
else
  no "deny payload is valid JSON" "got: $GATE_OUT"
fi
printf '%s' "$GATE_OUT" | grep -qi "do not retry" &&
  ok "deny reason tells the agent not to retry" || no "deny reason tells the agent not to retry"
bash "$BIN/agent-pause" resume >/dev/null 2>&1

echo
echo "== a killed gate fails safe instead of leaking a tool call =="
reset_state
bash "$BIN/agent-pause" pause -r "kill test" >/dev/null 2>&1
hook_input "$SID" "$CWD" | bash "$BIN/pause-gate.sh" >/dev/null 2>&1 &
VICTIM=$!
sleep 2
kill -9 "$VICTIM" 2>/dev/null
wait "$VICTIM" 2>/dev/null
[ "$(find "$CLAUDE_PAUSE_HOME/frozen" -type f 2>/dev/null | wc -l | tr -d ' ')" -ge 1 ] &&
  ok "a SIGKILLed gate leaves evidence behind" || no "a SIGKILLed gate leaves evidence behind"

gate_bounded 10 "$(hook_input "$SID" "$CWD")"
if printf '%s' "$GATE_OUT" | grep -q '"permissionDecision": *"deny"'; then
  ok "the next tool call is denied, not silently allowed"
else
  no "the next tool call is denied after a killed gate" "rc=$GATE_RC out=$GATE_OUT"
fi
printf '%s' "$GATE_OUT" | grep -qi "hook timeout" &&
  ok "deny reason names the likely cause" || no "deny reason names the likely cause"
bash "$BIN/agent-pause" resume >/dev/null 2>&1

echo
echo "== resume clears killed-gate evidence =="
# A stale marker left after resume would falsely deny the first tool call of
# the NEXT pause with a misleading hook-timeout message.
reset_state
bash "$BIN/agent-pause" pause -r "stale marker test" >/dev/null 2>&1
hook_input "$SID" "$CWD" | bash "$BIN/pause-gate.sh" >/dev/null 2>&1 &
VICTIM=$!
sleep 2
kill -9 "$VICTIM" 2>/dev/null
wait "$VICTIM" 2>/dev/null
bash "$BIN/agent-pause" resume >/dev/null 2>&1
[ "$(find "$CLAUDE_PAUSE_HOME/frozen" -type f 2>/dev/null | wc -l | tr -d ' ')" -eq 0 ] &&
  ok "resume removes stale killed-gate markers" || no "resume removes stale killed-gate markers"
bash "$BIN/agent-pause" pause -r "next pause" >/dev/null 2>&1
gate_bounded 5 "$(hook_input "$SID" "$CWD")"
if [ "$GATE_RC" -eq 124 ]; then
  ok "first tool call of the next pause freezes instead of being denied"
else
  no "first tool call of the next pause freezes instead of being denied" "rc=$GATE_RC out=$GATE_OUT"
fi
bash "$BIN/agent-pause" resume >/dev/null 2>&1

echo
echo "== concurrent gates do not mistake each other for corpses =="
reset_state
bash "$BIN/agent-pause" pause -r "parallel test" >/dev/null 2>&1
hook_input "$SID" "$CWD" Read | bash "$BIN/pause-gate.sh" >/dev/null 2>&1 &
P1=$!
sleep 2
gate_bounded 5 "$(hook_input "$SID" "$CWD" Grep)"
if printf '%s' "$GATE_OUT" | grep -q '"permissionDecision"'; then
  no "a second concurrent gate blocks rather than denying" "got: $GATE_OUT"
else
  ok "a second concurrent gate blocks rather than denying"
fi
bash "$BIN/agent-pause" resume >/dev/null 2>&1
sleep 3
kill -9 "$P1" 2>/dev/null
wait "$P1" 2>/dev/null

echo
echo "== a targeted pause leaves other sessions alone =="
reset_state
bash "$BIN/agent-pause" pause -s "$SID" -r "targeted" >/dev/null 2>&1
gate_bounded 5 "$(hook_input "$OTHER" "$CWD")"
if [ "$GATE_RC" -eq 0 ] && [ -z "$GATE_OUT" ]; then
  ok "the untargeted session runs freely"
else
  no "the untargeted session runs freely" "rc=$GATE_RC out=$GATE_OUT"
fi
gate_bounded 5 "$(hook_input "$SID" "$CWD")"
[ "$GATE_RC" -eq 124 ] && ok "the targeted session is held" || no "the targeted session is held" "rc=$GATE_RC out=$GATE_OUT"
bash "$BIN/agent-pause" resume >/dev/null 2>&1
reset_state

echo
echo "== a live frozen gate vetoes orphan cleanup =="
# The registry can lie (wiped state, unrecognisable binary name); a frozen
# gate with a live pid is direct proof of an active pause. Cleanup must not
# release it — that would run the pending tool call unattended.
reset_state
bash "$BIN/agent-pause" pause -r "veto test" >/dev/null 2>&1
hook_input "$SID" "$CWD" | bash "$BIN/pause-gate.sh" >/dev/null 2>&1 &
GATE_PID=$!
sleep 3
rm -f "$CLAUDE_PAUSE_HOME/sessions/"*.json # worst case: registry wiped
veto_input="$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionStart","source":"startup"}' "$OTHER" "$CWD")"
printf '%s' "$veto_input" | bash "$BIN/session-start.sh" >/dev/null 2>&1
if [ -f "$CLAUDE_PAUSE_HOME/paused/_all" ]; then
  ok "global flag survives session-start while a gate is frozen"
else
  no "global flag survives session-start while a gate is frozen"
fi
# Same veto for per-session flags in pr_reap_dead_sessions: a dead-looking
# registry entry must not take its flag down while a gate holds on it.
bash "$BIN/agent-pause" pause -s "$SID" -r "reap veto" >/dev/null 2>&1
cat >"$CLAUDE_PAUSE_HOME/sessions/$SID.json" <<EOF
{"session_id": "$SID", "cwd": "$CWD", "ppid": "999999", "started_epoch": $(date +%s)}
EOF
pr_reap_dead_sessions
if [ -f "$CLAUDE_PAUSE_HOME/paused/$SID" ]; then
  ok "per-session flag survives reaping while its gate is frozen"
else
  no "per-session flag survives reaping while its gate is frozen"
fi
bash "$BIN/agent-pause" resume >/dev/null 2>&1
waited=0
while kill -0 "$GATE_PID" 2>/dev/null && [ "$waited" -lt 10 ]; do
  sleep 1
  waited=$((waited + 1))
done
kill -9 "$GATE_PID" 2>/dev/null
wait "$GATE_PID" 2>/dev/null
reset_state

echo
echo "== targeted resume warns about a global flag =="
reset_state
bash "$BIN/agent-pause" pause -r "global" >/dev/null 2>&1
res_out="$(bash "$BIN/agent-pause" resume -s "$SID" 2>&1)"
printf '%s' "$res_out" | grep -q "GLOBAL" &&
  ok "resume -s surfaces the global flag instead of 'Nothing was paused'" ||
  no "resume -s surfaces the global flag" "got: $res_out"
[ -f "$CLAUDE_PAUSE_HOME/paused/_all" ] &&
  ok "resume -s leaves the global flag in place" || no "resume -s leaves the global flag in place"
bash "$BIN/agent-pause" resume >/dev/null 2>&1

echo
echo "== armed pauses are visible and cancellable =="
reset_state
bash "$BIN/agent-pause" pause -i 1h -r "armed test" >/dev/null 2>&1
if bash "$BIN/agent-pause" status 2>/dev/null | grep -q "fires in"; then
  ok "status shows the armed pause and when it fires"
else
  no "status shows the armed pause" "$(bash "$BIN/agent-pause" status 2>&1 | head -20)"
fi
[ ! -f "$CLAUDE_PAUSE_HOME/paused/_all" ] &&
  ok "armed pause has not fired yet" || no "armed pause has not fired yet"
bash "$BIN/agent-pause" resume >/dev/null 2>&1
armed_left="$(find "$CLAUDE_PAUSE_HOME/armed" -type f 2>/dev/null | wc -l | tr -d ' ')"
[ "$armed_left" -eq 0 ] &&
  ok "resume cancels the armed pause before it fires" ||
  no "resume cancels the armed pause" "$armed_left armed record(s) left"

echo
echo "== session lifecycle hooks =="
se_input="$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionStart","source":"startup"}' "$SID" "$CWD")"
out="$(printf '%s' "$se_input" | bash "$BIN/session-start.sh" 2>&1)"
rc=$?
[ "$rc" -eq 0 ] && ok "session-start exits 0" || no "session-start exits 0" "rc=$rc"
[ -f "$CLAUDE_PAUSE_HOME/sessions/$SID.json" ] && ok "session-start registers the session" || no "session-start registers the session"

bash "$BIN/agent-pause" pause >/dev/null 2>&1
rm -f "$CLAUDE_PAUSE_HOME/sessions/"*.json
out="$(printf '%s' "$se_input" | bash "$BIN/session-start.sh" 2>&1)"
if [ -f "$CLAUDE_PAUSE_HOME/paused/_all" ]; then
  no "an orphaned global flag is cleared at session start"
else
  ok "an orphaned global flag is cleared at session start"
fi
if printf '%s' "$out" | py -c 'import json,sys; d=json.load(sys.stdin); assert d["hookSpecificOutput"]["hookEventName"]=="SessionStart"' 2>/dev/null; then
  ok "session-start emits valid SessionStart JSON"
else
  no "session-start emits valid SessionStart JSON" "got: $out"
fi

echo
echo "== checkpoint rendering =="
FAKE="$CLAUDE_PAUSE_HOME/fake.jsonl"
cat >"$FAKE" <<'EOF'
{"type":"user","sessionId":"abc","cwd":"/tmp/proj","gitBranch":"main","timestamp":"2026-01-01T00:00:00Z","message":{"role":"user","content":"refactor the parser"}}
{"type":"assistant","sessionId":"abc","cwd":"/tmp/proj","timestamp":"2026-01-01T00:01:00Z","message":{"role":"assistant","content":[{"type":"text","text":"Starting on the parser."},{"type":"tool_use","name":"Edit","input":{"file_path":"/tmp/proj/parser.py"}}]}}
{"type":"assistant","sessionId":"abc","cwd":"/tmp/proj","timestamp":"2026-01-01T00:02:00Z","message":{"role":"assistant","content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"tokenizer","status":"completed"},{"content":"parser","status":"in_progress"},{"content":"tests","status":"pending"}]}}]}}
{"type":"user","sessionId":"abc","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}
{"type":"user","sessionId":"abc","message":{"role":"user","content":"<command-name>/goal</command-name><command-args>ship the parser</command-args>"}}
{"type":"user","sessionId":"abc","isSidechain":true,"message":{"role":"user","content":"sidechain subagent prompt must not surface"}}
{ this line is deliberately corrupt
EOF
cp_out="$(py "$BIN/make-checkpoint.py" --transcript "$FAKE" --note "unit test" 2>&1)"
rc=$?
[ "$rc" -eq 0 ] && ok "checkpoint builds despite a truncated final line" || no "checkpoint builds from a transcript" "$cp_out"
printf '%s' "$cp_out" | grep -q "refactor the parser" && ok "captures the user instruction" || no "captures the user instruction"
printf '%s' "$cp_out" | grep -q "parser.py" && ok "captures files touched" || no "captures files touched"
printf '%s' "$cp_out" | grep -q '\[~\] parser' && ok "marks the in-flight task" || no "marks the in-flight task"
printf '%s' "$cp_out" | grep -q '\[x\] tokenizer' && ok "marks completed tasks" || no "marks completed tasks"
printf '%s' "$cp_out" | grep -q "/goal ship the parser" && ok "unwraps slash-command syntax" || no "unwraps slash-command syntax"
printf '%s' "$cp_out" | grep -q "command-name" && no "strips raw command tags" || ok "strips raw command tags"
printf '%s' "$cp_out" | grep -q "sidechain subagent prompt" &&
  no "subagent sidechain turns stay out of the brief" ||
  ok "subagent sidechain turns stay out of the brief"

MANY="$CLAUDE_PAUSE_HOME/many.jsonl"
printf '{"type":"user","message":{"role":"user","content":"tidy the docs"}}\n' >"$MANY"
i=1
while [ "$i" -le 25 ]; do
  printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/tmp/proj/f%s.md"}}]}}\n' "$i" >>"$MANY"
  i=$((i + 1))
done
printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/tmp/proj/f1.md"}}]}}\n' >>"$MANY"
cp_out="$(py "$BIN/make-checkpoint.py" --transcript "$MANY" 2>&1)"
printf '%s' "$cp_out" | sed -n '/^## Files touched/,/^## Recent/p' | grep -q '/tmp/proj/f1\.md' &&
  ok "a file edited again at the end is listed" || no "a file edited again at the end is listed"
printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"TodoWrite","input":{"todos":[{"content":"a","status":"completed"}]}}]}}\n' >"$CLAUDE_PAUSE_HOME/done.jsonl"
py "$BIN/make-checkpoint.py" --transcript "$CLAUDE_PAUSE_HOME/done.jsonl" 2>&1 | grep -q 'Every listed task was done' &&
  ok "a finished task list is not picked up again" || no "a finished task list is not picked up again"
printf '%s' "$cp_out" | grep -q '5 more, used longest ago, not listed' && ok "says how many files it left out" || no "says how many files it left out"
printf '%s' "$cp_out" | grep -q 'first unchecked task' &&
  no "without a task list, does not point at one" ||
  ok "without a task list, does not point at one"

echo
echo "== session-end writes a brief and queues it =="
end_input="$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionEnd","reason":"other","transcript_path":"%s"}' "$SID" "$CWD" "$FAKE")"
printf '%s' "$end_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1
[ -f "$CLAUDE_PAUSE_HOME/checkpoints/${SLUG}__${SID}.md" ] && ok "session-end saves a brief" || no "session-end saves a brief"
[ -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" ] && ok "session-end queues it for the next session" || no "session-end queues it for the next session"

rm -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" "$CLAUDE_PAUSE_HOME/checkpoints/"*.md
clear_input="$(printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionEnd","reason":"clear","transcript_path":"%s"}' "$SID" "$CWD" "$FAKE")"
printf '%s' "$clear_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1
[ -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" ] && no "reason=clear writes no brief" || ok "reason=clear writes no brief"

echo
echo "== the queued brief reaches the next session =="
printf '%s' "$end_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1
start_as() { # start_as <session id> <source>
  printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionStart","source":"%s"}' "$1" "$CWD" "$2" |
    bash "$BIN/session-start.sh" 2>&1
}
out="$(start_as "$SID" compact)"
[ -z "$out" ] && [ -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" ] &&
  ok "compacting keeps the session's own brief queued" || no "compacting keeps the session's own brief queued" "got: $out"
for s in compact resume; do
  out="$(start_as another-session "$s")"
  [ -z "$out" ] && [ -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" ] &&
    ok "source=$s in another session: nothing injected, the brief stays queued" ||
    no "source=$s in another session" "got: $out"
done
out="$(start_as "$SID" resume)"
[ -z "$out" ] && [ ! -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" ] &&
  ok "resuming the same session drops its own brief" || no "resuming the same session" "got: $out"
printf '%s' "$end_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1
out="$(start_as another-session clear)"
printf '%s' "$out" | grep -q 'refactor the parser' && ok "source=clear delivers the brief" || no "source=clear" "got: $out"
printf '%s' "$end_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1
out="$(printf '{"session_id":"another-session","cwd":"%s"}' "$CWD" | bash "$BIN/session-start.sh" 2>&1)"
printf '%s' "$out" | grep -q 'refactor the parser' && ok "a missing source delivers the brief" || no "missing source" "got: $out"
HAND="$CLAUDE_PAUSE_HOME/checkpoints/${SLUG}__${SID}.md"
printf '# My own checkpoint\nintent: keep the API stable\n' >"$HAND"
for i in 1 2; do printf '%s' "$end_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1; done
grep -q 'keep the API stable' "$HAND" && ok "a clean exit keeps a hand-written checkpoint" || no "a clean exit keeps a hand-written checkpoint"
out="$(start_as "$SID" resume)"
[ -z "$out" ] && [ ! -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" ] &&
  ok "...and resuming that session drops the brief beside it" || no "resume with a hand-written checkpoint" "got: $out"
printf '%s' "$end_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1
out="$(start_as another-session startup)"
printf '%s' "$out" | grep -q 'read .*first' && ok "...and the automatic brief points to it" || no "brief points to the checkpoint" "got: $out"
rm -f "$HAND"
printf '%s' "$end_input" | bash "$BIN/session-end.sh" >/dev/null 2>&1
out="$(printf '%s' "$se_input" | bash "$BIN/session-start.sh" 2>&1)"
if printf '%s' "$out" | py -c '
import json,sys
ctx = json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"]
assert "Resume brief" in ctx, "brief body missing"
assert "refactor the parser" in ctx, "instruction missing"
' 2>/dev/null; then
  ok "the brief is injected as SessionStart context"
else
  no "the brief is injected as SessionStart context" "got: $(printf '%s' "$out" | head -c 300)"
fi
[ -f "$CLAUDE_PAUSE_HOME/pending/$SLUG" ] && no "pending marker is consumed once delivered" || ok "pending marker is consumed once delivered"

echo
echo "-------------------------------------------"
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
echo "-------------------------------------------"
[ "$FAIL" -eq 0 ]
