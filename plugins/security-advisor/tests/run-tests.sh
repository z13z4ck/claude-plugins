#!/usr/bin/env bash
# Self-contained tests for the security-advisor hooks.
#
# Every hook is driven the way Claude Code drives it: JSON on stdin, fixture
# transcripts on disk, JSON (or nothing) on stdout. State lives in a throwaway
# SECURITY_ADVISOR_HOME; nothing real is touched.
# Run: bash tests/run-tests.sh
set -u

BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"
PLUGIN="$(cd "$BIN/.." && pwd)"
PASS=0
FAIL=0

export SECURITY_ADVISOR_HOME
SECURITY_ADVISOR_HOME="$(mktemp -d)"
WORK="$(mktemp -d)"
case "$(uname -s)" in
  MINGW* | MSYS*)
    SECURITY_ADVISOR_HOME="$(cygpath -m "$SECURITY_ADVISOR_HOME")"
    WORK="$(cygpath -m "$WORK")"
    ;;
esac
trap 'rm -rf "$SECURITY_ADVISOR_HOME" "$WORK"' EXIT
unset SECURITY_ADVISOR_ENFORCE CLAUDE_PROJECT_DIR
export SECURITY_ADVISOR_PRODUCT_DIR=products # the fixtures predate the security-reports default
export PYTHONUTF8=1

ok() {
  PASS=$((PASS + 1))
  printf '  PASS %s\n' "$1"
}
no() {
  FAIL=$((FAIL + 1))
  printf '  FAIL %s\n' "$1"
  [ $# -gt 1 ] && printf '       %s\n' "$2"
  return 0
}
section() { printf '\n%s\n' "$1"; }
contains() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }

PY=""
for c in python3 python "py -3"; do
  if $c -c 'import sys; sys.exit(sys.version_info[0] != 3)' >/dev/null 2>&1; then
    PY="$c"
    break
  fi
done
py() {
  # shellcheck disable=SC2086 # $PY may be "py -3"
  $PY "$@" | tr -d '\r'
  return "${PIPESTATUS[0]}"
}
jget() {
  printf '%s' "$1" | py -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for k in sys.argv[1].split("."):
    d = d.get(k) if isinstance(d, dict) else None
    if d is None:
        sys.exit(0)
print(d if not isinstance(d, bool) else str(d).lower())' "$2"
}

# --- fixtures -----------------------------------------------------------------
SID=""
T=""
mkdir -p "$WORK/ws/products"
CWD="$(cd "$WORK/ws" && pwd -P)" # the hooks report realpath'd files (macOS: /var -> /private/var)

new_session() {
  SID="sid-$1"
  T="$WORK/$SID.jsonl"
  : >"$T"
  mkdir -p "$WORK/$SID/subagents"
}
# reviewer_transcript <agent id> <file it Reads, or -> <model>...
# One assistant row per model ("-" = a row with no model); the first one Reads
# the file. Rows are stamped now + START_OFFSET seconds (default 0); with
# NO_TS=1 they carry no timestamp.
reviewer_transcript() {
  local aid="$1" read="$2" f ts first=1 content
  shift 2
  f="$WORK/$SID/subagents/agent-$aid.jsonl"
  ts="$(py -c 'import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=float(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%S.%fZ"))' "${START_OFFSET:-0}")"
  [ "${NO_TS:-0}" = 1 ] && ts=""
  printf '{"type":"user","isSidechain":true,%s"message":{"role":"user","content":"Cross-check the brief."}}\n' "${ts:+\"timestamp\":\"$ts\",}" >"$f"
  for m in "$@"; do
    content='[{"type":"text","text":"MODEL: x"}]'
    if [ "$first" = 1 ] && [ "$read" != "-" ]; then
      content="[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Read\",\"input\":{\"file_path\":\"$read\"}}]"
    fi
    first=0
    if [ "$m" = "-" ]; then
      printf '{"type":"assistant","isSidechain":true,%s"message":{"role":"assistant","content":%s}}\n' "${ts:+\"timestamp\":\"$ts\",}" "$content" >>"$f"
    else
      printf '{"type":"assistant","isSidechain":true,%s"message":{"id":"msg-%s","role":"assistant","model":"%s","content":%s}}\n' "${ts:+\"timestamp\":\"$ts\",}" "$m" "$m" "$content" >>"$f"
    fi
  done
}

OUT=""
run_hook() {
  # run_hook <subcommand> <extra-json-fields>
  local extra="${2:-}"
  OUT="$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s"%s}' "$SID" "$T" "$CWD" "${extra:+,$extra}" \
    | bash "$BIN/hook.sh" "$1" 2>"$WORK/stderr")"
}
sub_stop() { run_hook subagent-stop "\"hook_event_name\":\"SubagentStop\",\"agent_id\":\"$1\",\"agent_type\":\"${2:-security-advisor:reviewer}\",\"stop_hook_active\":false"; }
relay() { run_hook post-tool "\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"security-advisor:reviewer\",\"prompt\":\"review\"},\"tool_response\":{\"agentId\":\"$1\",\"content\":[{\"type\":\"text\",\"text\":\"VERDICT: sound\"}]}"; }
write_file() { run_hook post-tool "\"tool_name\":\"${2:-Write}\",\"tool_input\":{\"file_path\":\"$1\",\"content\":\"x\"}"; }
stop() { run_hook stop "\"stop_hook_active\":${1:-false}"; }
held() { [ "$(jget "$OUT" decision)" = "block" ]; }

# =============================================================================
section "static files"
py -m json.tool "$PLUGIN/.claude-plugin/plugin.json" >/dev/null && ok "plugin.json is valid JSON" || no "plugin.json invalid"
py -m json.tool "$PLUGIN/hooks/hooks.json" >/dev/null && ok "hooks.json is valid JSON" || no "hooks.json invalid"
[ -z "$(jget "$(cat "$PLUGIN/.claude-plugin/plugin.json")" hooks)" ] && ok "plugin.json has no hooks key" || no "plugin.json has a hooks key"
grep -qx 'model: claude-mythos-5-2' "$PLUGIN/agents/reviewer.md" && ok "reviewer pins claude-mythos-5-2" || no "model pin missing"
grep -qx 'tools: Read, Grep, Glob' "$PLUGIN/agents/reviewer.md" && ok "reviewer tools are Read, Grep, Glob" || no "tools wrong"
grep -q 'Do NOT pass' "$PLUGIN/commands/review.md" && ! grep -qiE '\b(opus|sonnet|haiku|fable)\b' "$PLUGIN/commands/review.md" \
  && ok "review passes no model and names no fallback" || no "review model/fallback wrong"

# =============================================================================
section "session-start"
new_session ss
run_hook session-start '"source":"startup"'
ctx="$(jget "$OUT" hookSpecificOutput.additionalContext)"
contains "$ctx" "/security-advisor:review" && contains "$ctx" "Never pass a model parameter" \
  && contains "$ctx" "suspected zero-day" && contains "$ctx" "Normal development work is not affected" \
  && ok "policy injected" || no "policy missing" "$OUT"
SECURITY_ADVISOR_PRODUCT_DIR= run_hook session-start '"source":"startup"'
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "default \`security-reports\`" && ok "default report dir is security-reports" || no "default dir" "$OUT"

# =============================================================================
section "subagent-stop: fail-closed model check"
P="$CWD/products/brief.md"
touch "$P"
new_session m1
reviewer_transcript a1 "$P" claude-mythos-5-2
sub_stop a1
contains "$(jget "$OUT" systemMessage)" "reviewer ran claude-mythos-5-2: cross-check confirmed for products/brief.md." && ok "Mythos-only -> confirmed (file shown relative to the cwd)" || no "mythos not confirmed" "$OUT"
[ -z "$(jget "$OUT" decision)" ] && [ -z "$(jget "$OUT" hookSpecificOutput)" ] && ok "never blocks or feeds the reviewer" || no "subagent-stop output wrong" "$OUT"
relay a1
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "cross-check confirmed" && ok "post-tool relays the confirmed line" || no "relay missing" "$OUT"

reviewer_transcript a2 "$P" claude-opus-5-5
sub_stop a2
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: reviewer ran claude-opus-5-5, not Mythos" && ok "Opus -> NOT CROSS-CHECKED" || no "opus accepted" "$OUT"
run_hook post-tool '"tool_name":"Agent","tool_input":{"subagent_type":"security-advisor:reviewer"},"tool_response":[{"type":"text","text":"VERDICT: x\nagentId: a2 (use SendMessage)"}]'
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "NOT CROSS-CHECKED: reviewer ran claude-opus-5-5" && ok "post-tool relays NOT CROSS-CHECKED, matched by agentId in the result text" || no "relay wrong" "$OUT"

reviewer_transcript a3 "$P" claude-mythos-5-2 claude-opus-5-5
sub_stop a3
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: reviewer ran mixed models" && ok "mixed -> NOT CROSS-CHECKED" || no "mixed accepted" "$OUT"

sub_stop a-missing
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: reviewer transcript unreadable" && ok "missing transcript -> NOT CROSS-CHECKED" || no "missing transcript" "$OUT"

reviewer_transcript a4 "$P"
sub_stop a4
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: no model" && ok "no model rows -> NOT CROSS-CHECKED" || no "empty transcript" "$OUT"

reviewer_transcript a6 "$P" claude-mythos-5-2 "<synthetic>"
sub_stop a6
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: the reviewer run ended on an error" && ok "run ending on a synthetic error row -> NOT CROSS-CHECKED" || no "error-ended run confirmed" "$OUT"

reviewer_transcript a7 "$P" claude-mythos-5-2 -
sub_stop a7
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: an assistant row has no model" && ok "a model-less assistant row -> NOT CROSS-CHECKED" || no "model-less row confirmed" "$OUT"

NO_TS=1 reviewer_transcript a8 "$P" claude-mythos-5-2
sub_stop a8
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: no start time" && ok "no timestamp -> NOT CROSS-CHECKED" || no "untimed run confirmed" "$OUT"

reviewer_transcript a9 - claude-mythos-5-2
sub_stop a9
msg="$(jget "$OUT" systemMessage)"
contains "$msg" "model confirmed, but it read no file: NOT CROSS-CHECKED" && ! contains "$msg" "cross-check confirmed" \
  && ok "Mythos run that read no product -> model confirmed, NOT CROSS-CHECKED" || no "no-read run" "$OUT"

reviewer_transcript a10 "$CWD/products/nope.md" claude-mythos-5-2
sub_stop a10
contains "$(jget "$OUT" systemMessage)" "read no file" && ok "a Read of a product file that does not exist does not count" || no "missing-file read counted" "$OUT"
reviewer_transcript a11 "$CWD/products" claude-mythos-5-2
sub_stop a11
contains "$(jget "$OUT" systemMessage)" "read no file" && ok "a Read of the product directory itself does not count" || no "dir read counted" "$OUT"

sub_stop a5 "general-purpose"
[ -z "$OUT" ] && ok "other agent types are ignored" || no "other agent type acted on" "$OUT"

new_session m2
relay never-stopped
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "NOT CROSS-CHECKED: no model verdict was recorded" \
  && ok "post-tool with no recorded verdict -> NOT CROSS-CHECKED" || no "unrecorded verdict" "$OUT"

# =============================================================================
section "stop hold"

new_session s1
write_file "$P"; stop
held && contains "$(jget "$OUT" reason)" "NOT CROSS-CHECKED" && ok "product write then Stop -> held" || no "not held" "$OUT"
stop
! held && ok "held once per write, not again" || no "held twice" "$OUT"

new_session s2
write_file products/brief.md MultiEdit
reviewer_transcript r1 "$P" claude-mythos-5-2; sub_stop r1; stop
! held && ok "product write, confirmed cross-check, Stop -> not held" || no "held after confirmation" "$OUT"
write_file "$P" Edit; stop
held && ok "later product write after a confirmed cross-check -> held again" || no "later write not held" "$OUT"

new_session s3
write_file "$P"; stop true
! held && ok "stop_hook_active -> not held" || no "held despite stop_hook_active" "$OUT"

new_session s4
write_file "$CWD/notes/scratch.md"; stop
! held && ok "write outside the product dir -> not held" || no "held for a non-product file" "$OUT"
write_file "$CWD/products-old/x.md"; stop
! held && ok "a sibling dir sharing the prefix is not the product dir" || no "prefix dir counted" "$OUT"

new_session s5
SECURITY_ADVISOR_ENFORCE=off write_file "$P"
SECURITY_ADVISOR_ENFORCE=off stop
! held && ok "ENFORCE=off -> not held" || no "held despite off" "$OUT"
reviewer_transcript o1 "$P" claude-opus-5-5
SECURITY_ADVISOR_ENFORCE=off sub_stop o1
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED" && ok "ENFORCE=off keeps the model line" || no "model line off" "$OUT"

new_session s6
write_file "$P"
reviewer_transcript a3 "$P" claude-mythos-5-2 claude-opus-5-5; sub_stop a3; stop
held && ok "a NOT CROSS-CHECKED review does not clear the hold" || no "unconfirmed review cleared hold" "$OUT"

new_session s7
write_file "$P"
reviewer_transcript h1 - claude-mythos-5-2; sub_stop h1; stop
held && ok "a health check (reads no product) does not clear the hold" || no "health check cleared hold" "$OUT"

new_session s9
START_OFFSET=-60 reviewer_transcript w1 "$P" claude-mythos-5-2
write_file "$P"
sub_stop w1
contains "$(jget "$OUT" systemMessage)" "model confirmed, but the product files it read were written after the review started: NOT CROSS-CHECKED" \
  && ok "a write made while the review ran -> NOT CROSS-CHECKED line" || no "write during review line" "$OUT"
stop
held && ok "a write made while the review ran is not counted as reviewed" || no "write during review cleared" "$OUT"

new_session s13
START_OFFSET=-60 reviewer_transcript e1 "$P" claude-mythos-5-2
SECURITY_ADVISOR_ENFORCE=off write_file "$P"
SECURITY_ADVISOR_ENFORCE=off sub_stop e1
msg="$(jget "$OUT" systemMessage)"
contains "$msg" "written after the review started: NOT CROSS-CHECKED" && ! contains "$msg" "cross-check confirmed" \
  && ok "ENFORCE=off still tracks writes: a write during the review -> NOT CROSS-CHECKED" || no "off lost write tracking" "$OUT"

A="$CWD/products/a.md"; B="$CWD/products/b.md"; touch "$A" "$B"
new_session s14
write_file "$A"; write_file "$B"
reviewer_transcript pf1 "$A" claude-mythos-5-2; sub_stop pf1
msg="$(jget "$OUT" systemMessage)"
contains "$msg" "cross-check confirmed for products/a.md." && contains "$msg" "Still NOT CROSS-CHECKED: products/b.md." \
  && ! contains "$msg" "$CWD" && ok "the confirm line names, relative to the cwd, the files it covers and those still unconfirmed" || no "per-file line" "$OUT"
stop
reason="$(jget "$OUT" reason)"
held && contains "$reason" "products/b.md" && ! contains "$reason" "products/a.md" && ! contains "$reason" "$CWD" \
  && ok "reviewer read only a.md -> b.md still held, a.md not named" || no "per-file hold" "$OUT"
reviewer_transcript pf2 "$B" claude-mythos-5-2; sub_stop pf2; stop
! held && ok "once b.md is reviewed too, not held" || no "held after both reviewed" "$OUT"
write_file "$A" Edit; stop
reason="$(jget "$OUT" reason)"
held && contains "$reason" "products/a.md" && ! contains "$reason" "products/b.md" \
  && ok "a later write to a.md makes only a.md unconfirmed again" || no "rewrite of a.md" "$OUT"

new_session s16
write_file "$A"; write_file "$B"; stop
held && ok "a+b unconfirmed -> held" || no "a+b not held" "$OUT"
reviewer_transcript pf4 "$B" claude-mythos-5-2; sub_stop pf4; stop
held && contains "$(jget "$OUT" reason)" "products/a.md" && ok "confirming b alone -> held again for a (once more)" || no "no re-hold for a" "$OUT"
stop
! held && ok "...and not a third time" || no "held a third time" "$OUT"

new_session s15
START_OFFSET=-60 reviewer_transcript pf3 "$A" claude-mythos-5-2
printf '{"type":"assistant","isSidechain":true,"timestamp":"2026-01-01T00:00:00Z","message":{"id":"m2","role":"assistant","model":"claude-mythos-5-2","content":[{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"%s"}}]}}\n' "$B" \
  >>"$WORK/$SID/subagents/agent-pf3.jsonl"
write_file "$B"; sub_stop pf3
msg="$(jget "$OUT" systemMessage)"
contains "$msg" "cross-check confirmed for products/a.md." && contains "$msg" "Written after the review started, so NOT CROSS-CHECKED: products/b.md." \
  && ! contains "$msg" "Still NOT" && ok "of two files read, the one written mid-review is not confirmed, and is listed once" || no "mixed read line" "$OUT"
stop
held && contains "$(jget "$OUT" reason)" "products/b.md" && ok "...and it stays held" || no "mid-review file not held" "$OUT"

new_session s8
SECURITY_ADVISOR_PRODUCT_DIR=out write_file "$CWD/out/a.md"; stop
held && ok "SECURITY_ADVISOR_PRODUCT_DIR is honoured" || no "custom product dir ignored" "$OUT"

new_session s10
mkdir -p "$CWD/sub"
CLAUDE_PROJECT_DIR="$CWD" run_hook post-tool "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$P\"},\"cwd\":\"$CWD/sub\""
run_hook stop "\"stop_hook_active\":false,\"cwd\":\"$CWD/sub\""
held && ok "product dir resolves from CLAUDE_PROJECT_DIR when the cwd is a subdirectory" || no "project dir ignored" "$OUT"
contains "$(jget "$OUT" reason)" "$P" && ok "a product outside the cwd is shown by its absolute path" || no "absolute display" "$OUT"

new_session s17
write_file "$P"
run_hook stop '"stop_hook_active":false,"cwd":42'
held && ok "a malformed cwd in the Stop payload still emits the hold" || no "hold lost on bad cwd" "$OUT"

new_session s12
CLAUDE_PROJECT_DIR="$WORK/elsewhere" write_file "$P"; stop
held && ok "the cwd product dir still counts when CLAUDE_PROJECT_DIR points elsewhere" || no "cwd product dir lost" "$OUT"

new_session s11
ln -s "$CWD" "$WORK/ws-link" 2>/dev/null
if [ -L "$WORK/ws-link" ]; then
  write_file "$WORK/ws-link/products/b.md"
  run_hook stop "\"stop_hook_active\":false,\"cwd\":\"$WORK/ws-link\""
  held && ok "a write through a symlinked path is tracked" || no "symlink path missed" "$OUT"
  contains "$(jget "$OUT" reason)" "products/b.md" && ! contains "$(jget "$OUT" reason)" "ws-link" && ! contains "$(jget "$OUT" reason)" "$CWD" \
    && ok "a symlinked cwd still gets relative names" || no "symlinked cwd display" "$OUT"
else
  printf '  SKIP symlink case (no real symlinks here)\n'
fi

# =============================================================================
section "security routing"
prompt() { run_hook prompt "\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"$1\""; }
SRC="$CWD/auth.py"; touch "$SRC"
new_session r1
prompt "add a pagination helper to the list view"; stop
[ -z "$OUT" ] && ok "a normal development prompt gets no nudge and no hold" || no "normal prompt routed" "$OUT"
for p in "do a security review of the login flow" "is this affected by CVE-2026-1234" "check for a possible zero-day in the parser" \
  "review the auth module for security issues" "analyse this vulnerability" "does the defence mechanism hold" "threat model the upload path"; do
  prompt "$p"
  contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "security-advisor:reviewer" && ok "nudged: $p" || no "not nudged: $p" "$OUT"
done
new_session r2
for p in "fix the cover image" "add a recovery email field" "tidy the devtools config" "discover which tests are slow" "rename the exploitation_rate column" "read the source file"; do
  prompt "$p"
  [ -z "$OUT" ] && ok "not nudged: $p" || no "false nudge: $p" "$OUT"
done
stop
[ -z "$OUT" ] && ok "no pending review after unmatched prompts" || no "false hold" "$OUT"

new_session r3
prompt "do a security review of the login flow"; stop
held && contains "$(jget "$OUT" reason)" "NOT reviewed by Mythos" && ok "a security prompt with no review is held" || no "pending not held" "$OUT"
stop
held && no "pending held twice" "$OUT" || ok "the pending hold fires once"
prompt "now check it for injection vulnerabilities"; stop
held && ok "a new security prompt re-arms the hold" || no "pending not re-armed" "$OUT"

new_session r4
prompt "do a security review of the login flow"
reviewer_transcript c1 "$SRC" claude-opus-5-5; sub_stop c1; stop
held && ok "a non-Mythos review does not settle the pending review" || no "wrong model settled pending" "$OUT"
new_session r5
prompt "do a security review of the login flow"
reviewer_transcript c2 - claude-mythos-5-2; sub_stop c2; stop
held && ok "a Mythos run that read nothing does not settle it" || no "empty run settled pending" "$OUT"
new_session r6
prompt "do a security review of the login flow"
reviewer_transcript c3 "$SRC" claude-mythos-5-2; sub_stop c3
contains "$(jget "$OUT" systemMessage)" "reviewer ran claude-mythos-5-2: security review confirmed (1 file read)." \
  && ok "Mythos review of a source file -> security review confirmed" || no "code review line" "$OUT"
relay c3
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "security review confirmed" && ok "the confirmed code review is relayed" || no "relay" "$OUT"
stop
[ -z "$OUT" ] && ok "a confirmed Mythos review settles the pending review" || no "pending not settled" "$OUT"

new_session r7
prompt "do a security review of the login flow"; write_file "$P"
reviewer_transcript c4 "$SRC" claude-mythos-5-2; sub_stop c4
contains "$(jget "$OUT" systemMessage)" "Report files still NOT CROSS-CHECKED: products/brief.md" && ok "a code review names report files still unreviewed" || no "left list" "$OUT"
stop
held && contains "$(jget "$OUT" reason)" "products/brief.md" && ! contains "$(jget "$OUT" reason)" "NOT reviewed by Mythos" \
  && ok "the report hold stays after the code review settles the prompt" || no "report hold" "$OUT"

new_session r9
for p in "<task-notification><result>SQL injection found in app.py</result></task-notification>" \
  "<agent-message from=\\\"a1\\\">[Subagent hand-back] SQL injection in app.py line 3" \
  "<system-reminder> [SYSTEM NOTIFICATION - NOT USER INPUT] the reviewer found a vulnerability" \
  "<system-reminder>\\nThe session \\\"x\\\" finished: exploit path found"; do
  prompt "$p"
  [ -z "$OUT" ] && ok "a harness notice is not a user prompt: ${p:0:28}" || no "harness notice nudged" "$OUT"
done
stop
[ -z "$OUT" ] && ok "a reviewer report arriving as a notification does not re-arm the hold" || no "notification re-armed hold" "$OUT"
prompt "<system-reminder>\\nYou are in a worktree.\\n</system-reminder>\\ncheck this for vulnerabilities"
contains "$OUT" "security-advisor:reviewer" && ok "a prompt behind an ordinary reminder is still nudged" || no "reminder swallowed prompt" "$OUT"

new_session r8
prompt "do a security review of the login flow"
SECURITY_ADVISOR_ENFORCE=off stop
[ -z "$OUT" ] && ok "ENFORCE=off: no pending hold" || no "off held" "$OUT"
stop true
[ -z "$OUT" ] && ok "stop_hook_active: no pending hold" || no "active held" "$OUT"

# =============================================================================
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
