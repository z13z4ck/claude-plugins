#!/usr/bin/env bash
# Self-contained tests for the analysis-advisor hooks.
#
# Every hook is driven the way Claude Code drives it: JSON on stdin, fixture
# transcripts on disk, JSON (or nothing) on stdout. State lives in a throwaway
# ANALYSIS_ADVISOR_HOME; nothing real is touched.
# Run: bash tests/run-tests.sh
set -u

BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"
PLUGIN="$(cd "$BIN/.." && pwd)"
PASS=0
FAIL=0

export ANALYSIS_ADVISOR_HOME
ANALYSIS_ADVISOR_HOME="$(mktemp -d)"
WORK="$(mktemp -d)"
case "$(uname -s)" in
  MINGW* | MSYS*)
    ANALYSIS_ADVISOR_HOME="$(cygpath -m "$ANALYSIS_ADVISOR_HOME")"
    WORK="$(cygpath -m "$WORK")"
    ;;
esac
trap 'rm -rf "$ANALYSIS_ADVISOR_HOME" "$WORK"' EXIT
unset ANALYSIS_ADVISOR_ENFORCE ANALYSIS_ADVISOR_PRODUCT_DIR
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
CWD="$WORK/ws"
mkdir -p "$CWD/products"

new_session() {
  SID="sid-$1"
  T="$WORK/$SID.jsonl"
  : >"$T"
  mkdir -p "$WORK/$SID/subagents"
}
# reviewer_transcript <agent id> <prompt> <model>...  (one assistant row per model)
reviewer_transcript() {
  local aid="$1" prompt="$2" f
  shift 2
  f="$WORK/$SID/subagents/agent-$aid.jsonl"
  printf '{"type":"user","isSidechain":true,"message":{"role":"user","content":"%s"}}\n' "$prompt" >"$f"
  for m in "$@"; do
    printf '{"type":"assistant","isSidechain":true,"message":{"id":"msg-%s","role":"assistant","model":"%s","content":[{"type":"text","text":"MODEL: x"}]}}\n' "$m" "$m" >>"$f"
  done
}

OUT=""
run_hook() {
  # run_hook <subcommand> <extra-json-fields>
  local extra="${2:-}"
  OUT="$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s"%s}' "$SID" "$T" "$CWD" "${extra:+,$extra}" \
    | bash "$BIN/hook.sh" "$1" 2>"$WORK/stderr")"
}
sub_stop() { run_hook subagent-stop "\"hook_event_name\":\"SubagentStop\",\"agent_id\":\"$1\",\"agent_type\":\"${2:-analysis-advisor:reviewer}\",\"stop_hook_active\":false"; }
relay() { run_hook post-tool "\"tool_name\":\"Agent\",\"tool_input\":{\"subagent_type\":\"analysis-advisor:reviewer\",\"prompt\":\"review\"},\"tool_response\":{\"agentId\":\"$1\",\"content\":[{\"type\":\"text\",\"text\":\"VERDICT: sound\"}]}"; }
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
grep -q 'Do NOT pass' "$PLUGIN/commands/cross-check.md" && ! grep -qiE '\b(opus|sonnet|haiku|fable)\b' "$PLUGIN/commands/cross-check.md" \
  && ok "cross-check passes no model and names no fallback" || no "cross-check model/fallback wrong"
[ -z "$(grep -rniE 'defen[cs]e|mili''tary' "$PLUGIN")" ] && ok "no restricted words in the plugin" || no "restricted words found"

# =============================================================================
section "session-start"
new_session ss
run_hook session-start '"source":"startup"'
ctx="$(jget "$OUT" hookSpecificOutput.additionalContext)"
contains "$ctx" "/analysis-advisor:cross-check" && contains "$ctx" "Never pass a model parameter" \
  && contains "$ctx" "contract-restricted" && ok "policy injected" || no "policy missing" "$OUT"

# =============================================================================
section "subagent-stop: fail-closed model check"
new_session m1
reviewer_transcript a1 "review products/x.md" claude-mythos-5-2 "<synthetic>"
sub_stop a1
contains "$(jget "$OUT" systemMessage)" "reviewer ran claude-mythos-5-2: cross-check confirmed." && ok "Mythos-only -> confirmed" || no "mythos not confirmed" "$OUT"
[ -z "$(jget "$OUT" decision)" ] && [ -z "$(jget "$OUT" hookSpecificOutput)" ] && ok "never blocks or feeds the reviewer" || no "subagent-stop output wrong" "$OUT"
relay a1
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "cross-check confirmed" && ok "post-tool relays the confirmed line" || no "relay missing" "$OUT"

reviewer_transcript a2 "review" claude-opus-5-5
sub_stop a2
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: reviewer ran claude-opus-5-5, not Mythos" && ok "Opus -> NOT CROSS-CHECKED" || no "opus accepted" "$OUT"
relay a2
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "NOT CROSS-CHECKED" && ok "post-tool relays NOT CROSS-CHECKED" || no "relay wrong" "$OUT"

reviewer_transcript a3 "review" claude-mythos-5-2 claude-opus-5-5
sub_stop a3
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: reviewer ran mixed models" && ok "mixed -> NOT CROSS-CHECKED" || no "mixed accepted" "$OUT"

sub_stop a-missing
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: reviewer transcript unreadable" && ok "missing transcript -> NOT CROSS-CHECKED" || no "missing transcript" "$OUT"

reviewer_transcript a4 "review"
sub_stop a4
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED: no model" && ok "no model rows -> NOT CROSS-CHECKED" || no "empty transcript" "$OUT"

sub_stop a5 "general-purpose"
[ -z "$OUT" ] && ok "other agent types are ignored" || no "other agent type acted on" "$OUT"

new_session m2
relay never-stopped
contains "$(jget "$OUT" hookSpecificOutput.additionalContext)" "NOT CROSS-CHECKED: no model verdict was recorded" \
  && ok "post-tool with no recorded verdict -> NOT CROSS-CHECKED" || no "unrecorded verdict" "$OUT"

# =============================================================================
section "stop hold"
P="$CWD/products/brief.md"

new_session s1
write_file "$P"; stop
held && contains "$(jget "$OUT" reason)" "NOT CROSS-CHECKED" && ok "product write then Stop -> held" || no "not held" "$OUT"
stop
! held && ok "held once per write, not again" || no "held twice" "$OUT"

new_session s2
write_file products/brief.md MultiEdit
reviewer_transcript r1 "review products/brief.md" claude-mythos-5-2; sub_stop r1; stop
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
ANALYSIS_ADVISOR_ENFORCE=off write_file "$P"
ANALYSIS_ADVISOR_ENFORCE=off stop
! held && ok "ENFORCE=off -> not held" || no "held despite off" "$OUT"
reviewer_transcript o1 "review" claude-opus-5-5
ANALYSIS_ADVISOR_ENFORCE=off sub_stop o1
contains "$(jget "$OUT" systemMessage)" "NOT CROSS-CHECKED" && ok "ENFORCE=off keeps the model line" || no "model line off" "$OUT"

new_session s6
write_file "$P"
reviewer_transcript a3 "review" claude-mythos-5-2 claude-opus-5-5; sub_stop a3; stop
held && ok "a NOT CROSS-CHECKED review does not clear the hold" || no "unconfirmed review cleared hold" "$OUT"

new_session s7
write_file "$P"
reviewer_transcript h1 "Health check. Do not read any files." claude-mythos-5-2; sub_stop h1; stop
held && ok "a confirmed health check does not count as a cross-check" || no "health check cleared hold" "$OUT"

new_session s8
ANALYSIS_ADVISOR_PRODUCT_DIR=out write_file "$CWD/out/a.md"; stop
held && ok "ANALYSIS_ADVISOR_PRODUCT_DIR is honoured" || no "custom product dir ignored" "$OUT"

# =============================================================================
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
