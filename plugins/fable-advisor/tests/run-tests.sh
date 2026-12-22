#!/usr/bin/env bash
# Self-contained tests for the fable-advisor enforcement hooks.
#
# Every hook is driven the way Claude Code drives it: JSON on stdin, a JSONL
# transcript on disk, JSON (or nothing) on stdout. Transcripts are synthetic,
# state lives in a throwaway FABLE_ADVISOR_HOME, nothing real is touched.
# Run: bash tests/run-tests.sh
set -u

BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"
PASS=0
FAIL=0

export FABLE_ADVISOR_HOME
FABLE_ADVISOR_HOME="$(mktemp -d)"
WORK="$(mktemp -d)"
# Git Bash: mktemp hands out MSYS paths (/tmp/...) that native Windows Python
# cannot open. The mixed form (C:/...) works for bash and Python alike.
case "$(uname -s)" in
  MINGW* | MSYS*)
    FABLE_ADVISOR_HOME="$(cygpath -m "$FABLE_ADVISOR_HOME")"
    WORK="$(cygpath -m "$WORK")"
    ;;
esac
trap 'rm -rf "$FABLE_ADVISOR_HOME" "$WORK"' EXIT
unset FABLE_ADVISOR_ENFORCE FABLE_ADVISOR_FILE_THRESHOLD FABLE_ADVISOR_PLAN_GATE \
  FABLE_ADVISOR_EDIT_WATCH FABLE_ADVISOR_STOP_AUDIT FABLE_ADVISOR_PROMPT_NUDGE \
  FABLE_ADVISOR_CLAUDE_MD
# SessionStart(startup) writes into the user-level CLAUDE.md under the config
# dir: point it at a throwaway one so no test ever touches the real ~/.claude.
export CLAUDE_CONFIG_DIR="$WORK/claude-config"
mkdir -p "$CLAUDE_CONFIG_DIR"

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
section() { printf '\n%s\n' "$1"; }

# Resolve Python the way the hooks do (python3, python, py -3 — the first that
# really runs, since Windows' python3 is often the Store stub).
PY=""
for c in python3 python "py -3"; do
  if $c -c 'import sys; sys.exit(sys.version_info[0] != 3)' >/dev/null 2>&1; then
    PY="$c"
    break
  fi
done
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

contains() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }

# --- transcript builders ------------------------------------------------------
T=""
SID="11111111-2222-3333-4444-555555555555"
NEXT_ID=0

json_str() { py -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

new_transcript() {
  T="$WORK/$1.jsonl"
  : >"$T"
  SID="sid-$1"
}
CLOCK=1000
t_ts() { CLOCK=$((CLOCK + 1)); printf '2026-09-02T10:%02d:%02dZ' $(( (CLOCK / 60) % 60 )) $(( CLOCK % 60 )); }
t_prompt() { printf '{"type":"user","timestamp":"%s","promptId":"p-%s","message":{"role":"user","content":%s},"userType":"external"}\n' "$(t_ts)" "$CLOCK" "$(json_str "$1")" >>"$T"; }
t_meta() { printf '{"type":"user","isMeta":true,"message":{"role":"user","content":%s}}\n' "$(json_str "$1")" >>"$T"; }
t_tool_use() {
  # t_tool_use <name> <input-json> [id]
  local id="${3:-toolu_$((NEXT_ID += 1))}"
  LAST_ID="$id"
  printf '{"type":"assistant","timestamp":"%s","message":{"role":"assistant","content":[{"type":"tool_use","id":"%s","name":"%s","input":%s}]}}\n' "$(t_ts)" "$id" "$1" "$2" >>"$T"
}
t_tool_result() { printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"%s","content":"ok"}]}}\n' "$1" >>"$T"; }
t_denied_result() {
  # What Claude Code writes back when a PreToolUse hook denies the call: an error
  # tool_result for the same id carrying the hook's reason.
  printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"%s","is_error":true,"content":"PreToolUse:ExitPlanMode hook denied: [fable-advisor] This plan has not been reviewed by the advisor."}]}}\n' "$1" >>"$T"
}
t_mode_entry() { printf '{"type":"permission-mode","permissionMode":"%s","sessionId":"%s"}\n' "$1" "$SID" >>"$T"; }
t_edit() { t_tool_use Edit "{\"file_path\":$(json_str "$1"),\"old_string\":\"a\",\"new_string\":\"b\"}"; }
t_bash() { t_tool_use Bash "{\"command\":$(json_str "$1")}"; }
t_consult() { t_tool_use Agent '{"subagent_type":"fable-advisor:advisor","model":"fable","description":"consult","prompt":"Critique this plan: ..."}'; }
t_health() { t_tool_use Agent '{"subagent_type":"fable-advisor:advisor","model":"fable","description":"health","prompt":"Health check. Do not read any files. Reply ADVISOR OK."}'; }
t_other_agent() { t_tool_use Agent '{"subagent_type":"Explore","description":"x","prompt":"find things"}'; }
t_enter_plan() { t_tool_use EnterPlanMode '{}'; }
t_exit_plan() { t_tool_use ExitPlanMode '{"plan":"..."}' "${1:-}"; }
t_plan_mode_entry() { printf '{"type":"permission-mode","permissionMode":"plan","sessionId":"%s"}\n' "$SID" >>"$T"; }
t_sidechain_edit() { printf '{"type":"assistant","isSidechain":true,"message":{"role":"assistant","content":[{"type":"tool_use","id":"side","name":"Edit","input":{"file_path":%s}}]}}\n' "$(json_str "$1")" >>"$T"; }

# --- hook driver -------------------------------------------------------------
HOOK_OUT=""
HOOK_RC=0
HOOK_CWD="/work/project"
run_hook() {
  # run_hook <subcommand> <extra-json-fields>
  local extra="${2:-}"
  local input
  # cwd is a project-like path, not $WORK: $WORK is under the OS temp dir, and
  # relative Bash writes resolve against cwd, so temp would hide them.
  input="$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s"%s}' "$SID" "$T" "$HOOK_CWD" "${extra:+,$extra}")"
  HOOK_OUT="$(printf '%s' "$input" | bash "$BIN/hook.sh" "$1" 2>"$WORK/stderr")"
  HOOK_RC=$?
}
jget() {
  # jget <json> <dotted.path>  -> prints value or empty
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
context_of() { jget "$1" hookSpecificOutput.additionalContext; }

# =============================================================================
section "session-start"
new_transcript ss1
run_hook session-start '"source":"startup"'
[ "$HOOK_RC" -eq 0 ] && ok "exits 0" || no "exit code $HOOK_RC"
[ "$(jget "$HOOK_OUT" hookSpecificOutput.hookEventName)" = "SessionStart" ] && ok "emits SessionStart hookSpecificOutput" || no "wrong event" "$HOOK_OUT"
ctx="$(context_of "$HOOK_OUT")"
contains "$ctx" "Advisor policy" && ok "injects the advisor policy" || no "policy missing" "$ctx"
contains "$ctx" 'subagent_type "fable-advisor:advisor"' && ok "policy names the dispatch path" || no "dispatch path missing"
contains "$ctx" "more than 3 files" && ok "policy states the file threshold" || no "threshold missing"
contains "$ctx" "word for word" && contains "$ctx" "block quote" && contains "$ctx" "overrides any brevity or output-style instruction" && ok "policy requires a word-for-word block-quote relay (1.11.3)" || no "relay rule missing" "$ctx"
[ "${#ctx}" -lt 9000 ] && ok "policy stays under the hook stdout cap" || no "policy too long" "${#ctx}"
! contains "$ctx" "Session so far" && ok "no tally on a fresh startup" || no "unexpected tally on startup"

new_transcript ss2
t_prompt "do the thing"; t_consult; t_edit a.py; t_edit b.py
run_hook session-start '"source":"compact"'
ctx="$(context_of "$HOOK_OUT")"
contains "$ctx" "1 advisor consultation(s); 2 distinct file(s)" && ok "compact re-injects policy with a usage tally" || no "tally wrong" "$ctx"

FABLE_ADVISOR_ENFORCE=off run_hook session-start '"source":"startup"'
[ -z "$HOOK_OUT" ] && ok "ENFORCE=off is silent" || no "output despite off" "$HOOK_OUT"

FABLE_ADVISOR_FILE_THRESHOLD=6 run_hook session-start '"source":"startup"'
contains "$(context_of "$HOOK_OUT")" "more than 5 files" && ok "threshold override is reflected in the policy" || no "threshold override ignored"
run_hook session-start '"source":"resume"'
ctx="$(context_of "$HOOK_OUT")"
! contains "$ctx" "nudge fires" && contains "$ctx" "edit watch off" && ok "default full mode: the policy claims no edit nudge" || no "policy claims a nudge that is off" "$ctx"
FABLE_ADVISOR_ENFORCE=nudge run_hook session-start '"source":"resume"'
contains "$(context_of "$HOOK_OUT")" "nudge fires" && ok "nudge mode: the policy describes the edit nudge" || no "nudge-mode policy omits the nudge"
FABLE_ADVISOR_EDIT_WATCH=1 run_hook session-start '"source":"resume"'
contains "$(context_of "$HOOK_OUT")" "nudge fires" && ok "EDIT_WATCH=1: the policy describes the edit nudge" || no "EDIT_WATCH=1 policy omits the nudge"
! contains "$ctx" "CONSULT THE ADVISOR" && ! contains "$ctx" "BEFORE:" && ok "policy carries no caps emphasis" || no "caps emphasis left in the policy"
FABLE_ADVISOR_PROMPT_NUDGE=0 run_hook session-start '"source":"resume"'
ctx="$(context_of "$HOOK_OUT")"
contains "$ctx" "nudge fires" && contains "$ctx" "edit watch on at 4 files" && ok "PROMPT_NUDGE=0: the policy describes the edit nudge, on by default" || no "PROMPT_NUDGE=0 policy omits the edit nudge" "$ctx"

# =============================================================================
section "user CLAUDE.md block (SessionStart startup + claude-md command)"
# Each case gets its own config dir and plugin home, so stamps never leak
# between cases.
MDC="" MDD="" MDF="" MDH="" MDOUT=""
md_case() {
  MDC="$WORK/md-$1"
  MDD="$MDC/cfg"
  MDF="$MDD/CLAUDE.md"
  MDH="$MDC/home"
  mkdir -p "$MDD"
}
md_start() { CLAUDE_CONFIG_DIR="$MDD" FABLE_ADVISOR_HOME="$MDH" run_hook session-start "\"source\":\"${1:-startup}\""; }
md_cmd() { MDOUT="$(printf '' | CLAUDE_CONFIG_DIR="$MDD" FABLE_ADVISOR_HOME="$MDH" bash "$BIN/hook.sh" claude-md "$@" 2>&1 | tr -d '\r')"; }
md_count() { grep -c 'fable-advisor:begin' "$MDF" 2>/dev/null || true; }
BEGIN_CUR='<!-- fable-advisor:begin v2 -->'

new_transcript md
md_case first
md_start
ctx="$(context_of "$HOOK_OUT")"
[ -f "$MDF" ] && grep -qF "$BEGIN_CUR" "$MDF" && grep -qF '<!-- fable-advisor:end -->' "$MDF" \
  && ok "first startup creates CLAUDE.md with the v2 block" || no "block not written" "$(cat "$MDF" 2>/dev/null)"
grep -qF "worth its cost" "$MDF" && grep -qF "Routine changes your tests verify" "$MDF" && ok "v2 block words rule 1 like the injected policy" || no "v2 wording" "$(cat "$MDF")"
grep -q "## Advisor policy (fable-advisor)" "$MDF" && grep -q '\[fable-advisor\]' "$MDF" \
  && ok "block has the heading and defers to an injected [fable-advisor] policy" || no "block content wrong" "$(cat "$MDF")"
! grep -qE '[0-9]+ files' "$MDF" && ok "block hardcodes no file threshold" || no "block hardcodes a threshold"
[ -f "$MDH/claude-md.json" ] && grep -q '"version": 2' "$MDH/claude-md.json" \
  && ok "stamp records the block version" || no "stamp missing" "$(cat "$MDH/claude-md.json" 2>/dev/null)"
contains "$ctx" "Advisor policy for this session" && ok "the policy is still injected" || no "policy lost" "$ctx"
contains "$ctx" "when a fresh, file-grounded read is worth its cost" && contains "$ctx" "(rule 3's gates still apply)" \
  && ok "rule 1 says when a consult pays and keeps the gates" || no "rule 1 wording not found" "$ctx"
! grep -q "Consult it before any architectural" "$(dirname "$0")/../agents/advisor.md" && grep -q "worth its cost" "$(dirname "$0")/../agents/advisor.md" \
  && ok "advisor description mirrors rule 1" || no "advisor description still lists mandatory triggers"
contains "$ctx" "$MDF" && contains "$ctx" "next session" && contains "$ctx" "FABLE_ADVISOR_CLAUDE_MD=off" \
  && contains "$ctx" "/fable-advisor:claude-md remove" \
  && ok "first write: context names the file, next-session effect and both opt-outs" || no "notice missing" "$ctx"
cp "$MDF" "$MDC/after-first"
md_start
cmp -s "$MDF" "$MDC/after-first" && ok "second startup leaves the file untouched" || no "second startup changed the file"
! contains "$(context_of "$HOOK_OUT")" "CLAUDE.md" && ok "second startup: no notice" || no "notice repeated" "$(context_of "$HOOK_OUT")"

# The user deletes the block: the stamp remembers, it is not re-added.
printf '# my notes\n' >"$MDF"
md_start
[ "$(md_count)" = "0" ] && [ "$(cat "$MDF")" = "# my notes" ] && ok "block removed by the user is not re-added" || no "block re-added" "$(cat "$MDF")"
! contains "$(context_of "$HOOK_OUT")" "CLAUDE.md" && ok "no notice when respecting a removal" || no "unexpected notice"

# Existing content is preserved byte for byte (unicode, CRLF, trailing spaces)
# and a remove restores the original exactly.
md_case nofinal
printf 'no final newline \xc3\xa9' >"$MDF"
cp "$MDF" "$MDC/orig"
md_start
size=$(wc -c <"$MDC/orig" | tr -d ' ')
head -c "$size" "$MDF" | cmp -s - "$MDC/orig" && [ "$(md_count)" = "1" ] \
  && ok "file without a final newline: kept byte for byte, block appended" || no "no-final-newline content changed" "$(od -c "$MDF" | head -3)"
md_cmd remove
printf '\n' >>"$MDC/orig"
cmp -s "$MDF" "$MDC/orig" && ok "...remove restores it plus a final newline (documented)" || no "no-final-newline remove wrong" "$(od -c "$MDF" | head -3)"
md_case preserve
printf '# Mine \xe2\x80\x94 caf\xc3\xa9\r\nline two  \r\n\r\nlast\r\n' >"$MDF"
cp "$MDF" "$MDC/orig"
md_start
size=$(wc -c <"$MDC/orig" | tr -d ' ')
head -c "$size" "$MDF" | cmp -s - "$MDC/orig" && ok "existing content kept byte for byte, block appended after it" || no "existing content changed"
[ "$(md_count)" = "1" ] && ok "exactly one block" || no "block count $(md_count)"
grep -q "fable-advisor:end -->$(printf '\r')$" "$MDF" && ok "block follows the file's CRLF line endings" || no "line endings mixed" "$(od -c "$MDF" | tail -4)"
md_cmd remove
cmp -s "$MDF" "$MDC/orig" && ok "claude-md remove restores the original file exactly" || no "remove left residue" "$(od -c "$MDF" | tail -3)"
contains "$MDOUT" "Removed" && ok "remove reports what it did" || no "remove output" "$MDOUT"
md_start
[ "$(md_count)" = "0" ] && ok "after remove, startup does not re-add" || no "re-added after remove"

md_case append
printf '# Mine\n\nkeep this\n' >"$MDF"
md_start
py -c '
import sys
t = open(sys.argv[1], encoding="utf-8", newline="").read()
assert t.startswith("# Mine\n\nkeep this\n\n<!-- fable-advisor:begin v2 -->\n"), repr(t[:80])
assert t.endswith("<!-- fable-advisor:end -->\n"), repr(t[-40:])
' "$MDF" && ok "append uses one blank-line separator and ends with a newline" || no "append layout wrong" "$(cat "$MDF")"
md_cmd remove
[ "$(cat "$MDF")" = "$(printf '# Mine\n\nkeep this')" ] && [ "$(tail -c 1 "$MDF" | od -An -c | tr -d ' ')" = '\n' ] \
  && ok "remove drops the blank separator it added" || no "remove layout wrong" "$(od -c "$MDF")"

# An older block version is replaced in place, surrounding content untouched.
md_case upgrade
printf '# Top\n\nbefore\n\n<!-- fable-advisor:begin v0 -->\nold advice\n<!-- fable-advisor:end -->\n\nafter \xc3\xa9\n' >"$MDF"
md_start
py -c '
import sys
t = open(sys.argv[1], encoding="utf-8", newline="").read()
assert t.startswith("# Top\n\nbefore\n\n<!-- fable-advisor:begin v2 -->\n"), repr(t[:60])
assert t.endswith("<!-- fable-advisor:end -->\n\nafter é\n"), repr(t[-60:])
assert "old advice" not in t and t.count("fable-advisor:begin") == 1
' "$MDF" && ok "older block replaced in place, user content around it preserved exactly" || no "upgrade wrong" "$(cat "$MDF")"
contains "$(context_of "$HOOK_OUT")" "Updated" && ok "upgrade announces itself" || no "no upgrade notice" "$(context_of "$HOOK_OUT")"
grep -q '"version": 2' "$MDH/claude-md.json" && ok "upgrade updates the stamp" || no "stamp not updated"

# A current block written elsewhere (no stamp yet): left alone, stamp written.
md_case adopt
printf '%s\nhand-edited\n<!-- fable-advisor:end -->\n' "$BEGIN_CUR" >"$MDF"
cp "$MDF" "$MDC/orig"
md_start
cmp -s "$MDF" "$MDC/orig" && [ -f "$MDH/claude-md.json" ] && ! contains "$(context_of "$HOOK_OUT")" "CLAUDE.md" \
  && ok "current block present without a stamp: untouched, stamp written, no notice" || no "adopt wrong"

# A begin marker without an end marker is never rewritten.
md_case malformed
printf 'x\n%s\nno end\n' "$BEGIN_CUR" >"$MDF"
cp "$MDF" "$MDC/orig"
md_start
cmp -s "$MDF" "$MDC/orig" && ok "unterminated block: file left alone" || no "malformed file rewritten" "$(cat "$MDF")"
md_cmd install
cmp -s "$MDF" "$MDC/orig" && contains "$MDOUT" "no end marker" && ok "unterminated block: install refuses and says why" || no "install rewrote a malformed file" "$MDOUT"
md_cmd status
contains "$MDOUT" "block: malformed" && ok "status reports a malformed block" || no "status missed malformed" "$MDOUT"

# An unreadable stamp may have recorded a removal: never treat it as "no stamp".
md_case corrupt
md_start
md_cmd remove
printf '{"targets": {' >"$MDH/claude-md.json"
md_start
[ "$(md_count)" = "0" ] && ok "corrupt stamp: a removed block is still not re-added" || no "corrupt stamp re-added the block"
grep -q "event=claude-md-stamp-unreadable" "$MDH/events.log" && ok "corrupt stamp is logged" || no "corrupt stamp not logged"
md_cmd install
[ "$(md_count)" = "1" ] && py -c 'import json,sys; json.load(open(sys.argv[1]))' "$MDH/claude-md.json" \
  && ok "install rewrites a corrupt stamp" || no "install with corrupt stamp failed" "$MDOUT"

# Opt-outs and non-startup sources.
md_case optout
FABLE_ADVISOR_CLAUDE_MD=off md_start
[ ! -e "$MDF" ] && [ ! -e "$MDH/claude-md.json" ] && ok "FABLE_ADVISOR_CLAUDE_MD=off writes nothing" || no "written despite opt-out"
contains "$(context_of "$HOOK_OUT")" "Advisor policy" && ok "opt-out still injects the policy" || no "policy lost on opt-out"
FABLE_ADVISOR_ENFORCE=off md_start
[ ! -e "$MDF" ] && ok "FABLE_ADVISOR_ENFORCE=off writes nothing" || no "written with enforcement off"
for src in resume compact clear; do
  md_start "$src"
  [ ! -e "$MDF" ] && ok "source=$src writes nothing" || no "written on $src"
done

md_case nodir
rmdir "$MDD"
md_start
[ ! -e "$MDD" ] && ok "missing config dir: nothing created" || no "config dir created"
contains "$(context_of "$HOOK_OUT")" "Advisor policy" && ok "missing config dir: policy still injected" || no "policy lost"
md_cmd install
[ ! -e "$MDD" ] && contains "$MDOUT" "does not exist" && ok "install never creates the config dir" || no "install created the dir" "$MDOUT"

# The claude-md command.
md_case cmd
md_cmd status
contains "$MDOUT" "$MDF" && contains "$MDOUT" "block: absent" && contains "$MDOUT" "auto-install: on" \
  && ok "status: target path, no block, auto-install on" || no "status wrong" "$MDOUT"
md_cmd
contains "$MDOUT" "block: absent" && ok "no argument means status" || no "default not status" "$MDOUT"
FABLE_ADVISOR_CLAUDE_MD=0 md_cmd status
contains "$MDOUT" "auto-install: off" && ok "status reports the opt-out" || no "opt-out not reported" "$MDOUT"
md_cmd install
[ "$(md_count)" = "1" ] && contains "$MDOUT" "Wrote" && ok "install writes the block" || no "install failed" "$MDOUT"
md_cmd install
[ "$(md_count)" = "1" ] && ok "install is idempotent" || no "install duplicated the block"
md_cmd status
contains "$MDOUT" "block: present (v2, current)" && contains "$MDOUT" "stamp:" && ok "status: block version and stamp" || no "status after install" "$MDOUT"
md_cmd remove
[ "$(md_count)" = "0" ] && ok "remove deletes the block" || no "remove failed"
md_cmd status
contains "$MDOUT" "block: absent" && contains "$MDOUT" "will not re-add" && ok "status explains a removed block stays removed" || no "status after remove" "$MDOUT"
md_cmd install
[ "$(md_count)" = "1" ] && ok "install re-adds a block the user removed" || no "install refused after remove"
md_cmd bogus
contains "$MDOUT" "usage" && ok "unknown action prints usage" || no "bogus action" "$MDOUT"
md_cmd ""
contains "$MDOUT" "block: present" && ok "an empty argument means status" || no "empty arg not status" "$MDOUT"

md_case cmdremove
printf 'mine\n' >"$MDF"
md_cmd remove
[ "$(cat "$MDF")" = "mine" ] && [ -f "$MDH/claude-md.json" ] && ok "remove with no block records the opt-out" || no "remove without block"
md_start
[ "$(md_count)" = "0" ] && ok "...so startup never adds it" || no "added after pre-emptive remove"

# Symlinked CLAUDE.md (dotfiles): the link survives, its target is edited.
# Git Bash's ln -s copies instead of linking, so this case is POSIX-only.
case "$(uname -s)" in
  MINGW* | MSYS*) ;;
  *)
    md_case link
    printf 'dotfile\n' >"$MDC/real.md"
    ln -s "$MDC/real.md" "$MDF"
    md_start
    [ -L "$MDF" ] && grep -qF "$BEGIN_CUR" "$MDC/real.md" && ok "symlinked CLAUDE.md: link kept, target updated" || no "symlink replaced"
    ;;
esac

# Notepad saves UTF-8 with a BOM: kept, never added, and a block right after
# it is still found.
md_case bom
printf '\xef\xbb\xbf# notes\r\nkept\r\n' >"$MDF"
cp "$MDF" "$MDC/orig"
md_start
size=$(wc -c <"$MDC/orig" | tr -d ' ')
head -c "$size" "$MDF" | cmp -s - "$MDC/orig" && [ "$(md_count)" = "1" ] && ok "BOM file: BOM and content kept, block appended" || no "BOM file changed" "$(od -c "$MDF" | head -3)"
md_cmd remove
cmp -s "$MDF" "$MDC/orig" && ok "BOM file: remove restores the original bytes" || no "BOM remove residue" "$(od -c "$MDF" | head -3)"
[ "$(head -c 3 "$MDH/claude-md.json" 2>/dev/null | od -An -tx1 | tr -d ' ')" != "efbbbf" ] && ok "stamp is written without a BOM" || no "stamp has a BOM"
md_case bomtop
printf '\xef\xbb\xbf<!-- fable-advisor:begin v0 -->\nold\n<!-- fable-advisor:end -->\nafter\n' >"$MDF"
md_start
[ "$(head -c 3 "$MDF" | od -An -tx1 | tr -d ' ')" = "efbbbf" ] && [ "$(md_count)" = "1" ] && grep -qF "$BEGIN_CUR" "$MDF" && [ "$(tail -n 1 "$MDF")" = "after" ] \
  && ok "block at the very top after a BOM is found and replaced in place" || no "BOM-top block mishandled" "$(od -c "$MDF" | head -4)"
md_case new
md_start
[ "$(head -c 3 "$MDF" | od -An -tx1 | tr -d ' ')" != "efbbbf" ] && ok "a new CLAUDE.md gets no BOM" || no "BOM added"

# Duplicate blocks (e.g. pasted twice) collapse to one, other content kept.
md_case dup
printf 'top\n\n<!-- fable-advisor:begin v0 -->\na\n<!-- fable-advisor:end -->\n\nmiddle\n\n<!-- fable-advisor:begin v0 -->\nb\n<!-- fable-advisor:end -->\n\nend\n' >"$MDF"
md_start
[ "$(md_count)" = "1" ] && grep -qx middle "$MDF" && grep -qx end "$MDF" && grep -qx top "$MDF" \
  && ok "duplicate blocks collapse to one on refresh" || no "duplicates kept" "$(cat "$MDF")"
md_cmd install
[ "$(md_count)" = "1" ] && ok "install after collapse stays at one block" || no "install duplicated"
printf '\n%s\nx\n<!-- fable-advisor:end -->\n' "$BEGIN_CUR" >>"$MDF"
md_cmd install
[ "$(md_count)" = "1" ] && ok "install collapses a current-version duplicate" || no "install kept duplicate" "$(cat "$MDF")"
md_cmd remove
[ "$(md_count)" = "0" ] && grep -qx middle "$MDF" && ok "remove deletes every block" || no "remove left a block" "$(cat "$MDF")"

# A write that fails (read-only dir here; a locked file on Windows) fails open:
# policy injected, no stamp, so the next startup tries again.
if [ "$(id -u 2>/dev/null)" != "0" ]; then
  case "$(uname -s)" in
    MINGW* | MSYS*) ;;
    *)
      md_case locked
      chmod 555 "$MDD"
      md_start
      chmod 755 "$MDD"
      [ ! -e "$MDF" ] && [ ! -e "$MDH/claude-md.json" ] && contains "$(context_of "$HOOK_OUT")" "Advisor policy" \
        && ok "failed write: policy still injected, no stamp" || no "failed write mishandled" "$HOOK_OUT"
      grep -q "event=claude-md-error" "$MDH/events.log" && ok "failed write is logged" || no "failure not logged"
      md_start
      [ "$(md_count)" = "1" ] && ok "next startup retries and writes the block" || no "no retry after failure"
      ls -a "$MDD" | grep -q '\.tmp' && no "tmp file left behind" || ok "no tmp files left behind"
      ;;
  esac
fi

# Windows details, exercised on any OS by forcing the Windows code path.
py -c '
import sys
sys.path.insert(0, sys.argv[1])
import advisor_hooks as h
assert h._msys_to_win("/c/Users/x/.claude", nt=True) == "C:/Users/x/.claude", h._msys_to_win("/c/Users/x/.claude", nt=True)
assert h._msys_to_win("/d", nt=True) == "D:/"
assert h._msys_to_win("C:/Users/x", nt=True) == "C:/Users/x"
assert h._msys_to_win("/home/x/.claude", nt=True) == "/home/x/.claude"
assert h._msys_to_win("/c/Users/x/.claude", nt=False) == "/c/Users/x/.claude"
n = lambda p: h._norm_path(p, nt=True)
assert n("/c/Users/X/.claude/CLAUDE.md") == n("C:\\Users\\x\\.claude\\CLAUDE.md") == n("c:/users/x/.claude/claude.md")
print("ok")
' "$BIN" | grep -qx ok && ok "MSYS /c/Users/x/.claude maps to C:/Users/x/.claude; stamp paths compare Windows-style" || no "Windows path mapping wrong"
py -c '
import os, sys, tempfile
sys.path.insert(0, sys.argv[1])
import advisor_hooks as h
h.REPLACE_DELAY = 0
real = os.replace
calls = []
def flaky(a, b):
    calls.append(1)
    if len(calls) < 3:
        raise PermissionError("locked")
    real(a, b)
os.replace = flaky
d = tempfile.mkdtemp()
src, dst = os.path.join(d, "s"), os.path.join(d, "t")
open(src, "w").close()
h._replace(src, dst)
assert os.path.exists(dst) and len(calls) == 3
def locked(a, b):
    raise PermissionError("locked")
os.replace = locked
open(src, "w").close()
try:
    h._replace(src, dst)
    raise SystemExit("no error")
except PermissionError:
    pass
print("ok")
' "$BIN" | grep -qx ok && ok "os.replace PermissionError is retried, and re-raised after 3 attempts" || no "replace retry wrong"

# Concurrency: a file that changes between read and replace is re-read and
# the transform re-run; one that never settles raises and stamps nothing.
md_case race
CLAUDE_CONFIG_DIR="$MDD" FABLE_ADVISOR_HOME="$MDH" py -c '
import sys
sys.path.insert(0, sys.argv[1])
import advisor_hooks as h
target = h.claude_md_path()
open(target, "w").write("mine\n")
real_read = h._read_text
n = [0]
def racing_read(path):
    # Another session writes the block between our read and our replace.
    n[0] += 1
    if n[0] == 3:
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(h._with_block("mine\n"))
    return real_read(path)
h._read_text = racing_read
assert h.claude_md_auto("race") is None, "notice despite losing the race"
h._read_text = real_read
t = real_read(target)
assert t.count("fable-advisor:begin") == 1, t
assert h.stamp_entry(target)["action"] == "adopted", h.load_stamp()
print("ok")
' "$BIN" | grep -qx ok && ok "lost race: one block, no notice, stamp adopted" || no "race handling wrong"
md_case churn
CLAUDE_CONFIG_DIR="$MDD" FABLE_ADVISOR_HOME="$MDH" py -c '
import sys
sys.path.insert(0, sys.argv[1])
import advisor_hooks as h
target = h.claude_md_path()
open(target, "w").write("mine\n")
real_read = h._read_text
n = [0]
def churning_read(path):
    n[0] += 1
    with open(path, "a") as f:
        f.write("x%d\n" % n[0])
    return real_read(path)
h._read_text = churning_read
try:
    h.claude_md_auto("churn")
    raise SystemExit("no error")
except OSError:
    pass
h._read_text = real_read
assert "fable-advisor:begin" not in real_read(target)
assert h.stamp_entry(target) is None, h.load_stamp()
print("ok")
' "$BIN" | grep -qx ok && ok "file that never settles: OSError, no block, no stamp" || no "churn handling wrong"
ls -a "$MDD" | grep -q '\.tmp' && no "tmp file left after churn" || ok "no tmp files left after churn"

# The shared session-start runs above wrote into the throwaway config dir only.
grep -qF "$BEGIN_CUR" "$CLAUDE_CONFIG_DIR/CLAUDE.md" && ok "suite-wide startup runs write to the temp CLAUDE_CONFIG_DIR" || no "temp config dir not used"

# =============================================================================
section "prompt nudges"
new_transcript p1
run_hook prompt "\"prompt\":$(json_str "should we use redis or postgres for the queue?")"
[ "$(jget "$HOOK_OUT" hookSpecificOutput.hookEventName)" = "UserPromptSubmit" ] && ok "emits UserPromptSubmit output" || no "wrong event" "$HOOK_OUT"
contains "$(context_of "$HOOK_OUT")" "decision between options" && ok "decision prompt is recognised" || no "decision not recognised"
contains "$(context_of "$HOOK_OUT")" "rule 1 applies" && ok "decision nudge points to rule 1" || no "decision nudge lacks rule 1"
contains "$(context_of "$HOOK_OUT")" "word for word" && ok "decision nudge asks for a word-for-word quote" || no "decision nudge lacks relay rule"

run_hook prompt "\"prompt\":$(json_str "the build still fails with the same error after that change")"
contains "$(context_of "$HOOK_OUT")" "stalled fix" && ok "stalled-fix prompt is recognised" || no "stalled not recognised" "$HOOK_OUT"

t_prompt "the build still fails with the same error after that change"
run_hook prompt "\"prompt\":$(json_str "nope, still broken, same error")"
contains "$(context_of "$HOOK_OUT")" "Second consecutive" && ok "two stalled prompts in a row escalate" || no "no escalation" "$HOOK_OUT"
contains "$(context_of "$HOOK_OUT")" "word for word" && ok "second-stall nudge asks for a word-for-word quote" || no "second-stall nudge lacks relay rule"

run_hook prompt "\"prompt\":$(json_str "review this diff before I merge")"
contains "$(context_of "$HOOK_OUT")" "review or second opinion" && ok "review prompt is recognised" || no "review not recognised"
contains "$(context_of "$HOOK_OUT")" "word for word" && ok "review nudge asks for a word-for-word quote" || no "review nudge lacks relay rule"

run_hook prompt "\"prompt\":$(json_str "refactor the auth module into its own package")"
contains "$(context_of "$HOOK_OUT")" "design or planning" && ok "planning prompt is recognised" || no "plan not recognised"
contains "$(context_of "$HOOK_OUT")" "rule 1 applies" && ok "plan nudge points to rule 1" || no "plan nudge lacks rule 1"
contains "$(context_of "$HOOK_OUT")" "word for word" && ok "plan nudge asks for a word-for-word quote" || no "plan nudge lacks relay rule"

run_hook prompt "\"prompt\":$(json_str "plan how we should restructure the auth module")"
contains "$(context_of "$HOOK_OUT")" "design or planning" && ok "'plan how we should restructure' is a planning prompt" || no "plan control missed" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "can you review this change and give me a second opinion?")"
contains "$(context_of "$HOOK_OUT")" "review or second opinion" && ok "'give me a second opinion' is a review request" || no "review control missed" "$HOOK_OUT"

# 1.10.1: "end to end" describes testing, not planning; "schema" and "extract"
# fire only on change/design and code-refactor phrasing.
run_hook prompt "\"prompt\":$(json_str "Verify the plugin update end to end")"
[ -z "$HOOK_OUT" ] && ok "'verify ... end to end' gets no nudge" || no "end to end still nudges" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "Do this task here: “Verify X end to end”")"
[ -z "$HOOK_OUT" ] && ok "a proposal card 'Verify X end to end' (curly quotes) gets no nudge" || no "proposal card nudged" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "design the ingestion pipeline end to end")"
contains "$(context_of "$HOOK_OUT")" "design or planning" && ok "'design ... end to end' is still a planning prompt" || no "design end to end missed" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "extract the zip and check it")"
[ -z "$HOOK_OUT" ] && ok "'extract the zip' gets no nudge" || no "extract the zip nudged" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "extract the retry logic into its own module")"
contains "$(context_of "$HOOK_OUT")" "design or planning" && ok "'extract ... into its own module' is a planning prompt" || no "extract refactor missed" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "does the schema have a deleted_at column?")"
[ -z "$HOOK_OUT" ] && ok "a question about a schema gets no nudge" || no "schema question nudged" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "change the users schema to add a deleted_at column")"
contains "$(context_of "$HOOK_OUT")" "design or planning" && ok "'change the users schema' is a planning prompt" || no "schema change missed" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "update both schemas")"
contains "$(context_of "$HOOK_OUT")" "design or planning" && ok "'update both schemas' (plural) is a planning prompt" || no "plural schemas missed" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "extract the archive to a temp file")"
[ -z "$HOOK_OUT" ] && ok "'extract the archive to a temp file' gets no nudge" || no "extract to a file nudged" "$HOOK_OUT"

run_hook prompt "\"prompt\":$(json_str "thanks")"
[ -z "$HOOK_OUT" ] && ok "trivial prompt gets no nudge" || no "nudge on trivial prompt" "$HOOK_OUT"

run_hook prompt "\"prompt\":$(json_str "/fable-advisor:health")"
[ -z "$HOOK_OUT" ] && ok "slash commands get no nudge" || no "nudge on slash command"

run_hook prompt "\"prompt\":$(json_str "bump the fable-advisor version to 1.6.0")"
[ -z "$HOOK_OUT" ] && ok "'fable-advisor' in a prompt is not a review request" || no "false review nudge" "$HOOK_OUT"
# 1.11.1: harness wrappers and ordinary wording must not nudge
NL=$'\n'
for t in "<system-reminder>${NL}[SYSTEM NOTIFICATION - NOT USER INPUT]${NL}<task-notification>Advisor review</task-notification></system-reminder>" \
  '<cross-session-message from="local_x">please review</cross-session-message>' \
  'Another Claude session sent a message while you were working: <cross-session-message from="local_x">please review</cross-session-message>' \
  "<system-reminder>${NL}The session \"X\" you started (local_1) finished; please review</system-reminder>" \
  "is it still running or it stuck?" "Yes, add audit logging for user edits" "continue where was left off if it stuck"; do
  run_hook prompt "\"prompt\":$(json_str "$t")"
  [ -z "$HOOK_OUT" ] && ok "no nudge: ${t:0:40}" || no "false nudge: ${t:0:40}" "$HOOK_OUT"
done
for t in "I'm still stuck on this bug" "I'm stuck on the errors" "still failing after the fix" "can you review this PR" "audit this module" "ask the advisor" \
  "<system-reminder>${NL}You are operating in a git worktree.${NL}</system-reminder>${NL}please review my change"; do
  run_hook prompt "\"prompt\":$(json_str "$t")"
  [ -n "$HOOK_OUT" ] && ok "still nudges: ${t:0:40}" || no "missing nudge: ${t:0:40}"
done

run_hook prompt "\"prompt\":$(json_str "ask the advisor whether this is safe")"
contains "$(context_of "$HOOK_OUT")" "review or second opinion" && ok "'ask the advisor' is a review request" || no "explicit advisor request missed"

NOTE="$(printf '<task-notification>\n<task-id>abc</task-id>\n<status>completed</status>\n<summary>Agent "Verification review of the diff" finished</summary>\n</task-notification>')"
run_hook prompt "\"prompt\":$(json_str "$NOTE")"
[ -z "$HOOK_OUT" ] && ok "a background agent's completion notice is not classified as a review request" || no "notification classified" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "[SYSTEM NOTIFICATION - NOT USER INPUT] should we decide which approach")"
[ -z "$HOOK_OUT" ] && ok "harness system notifications are not classified" || no "system notification classified" "$HOOK_OUT"

new_transcript p1b
t_prompt "the build still fails with the same error"
t_prompt "$NOTE"
run_hook prompt "\"prompt\":$(json_str "nope, still broken, same error")"
contains "$(context_of "$HOOK_OUT")" "Second consecutive" && ok "a notification between two stalled reports does not hide the repeat" || no "notification broke stalled escalation" "$HOOK_OUT"

new_transcript p2
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook prompt "\"prompt\":$(json_str "ok carry on")"
contains "$(context_of "$HOOK_OUT")" "4 distinct files have been edited since the last advisor consultation" && ok "pending unreviewed edits are surfaced on the next prompt" || no "pending edits not surfaced" "$HOOK_OUT"
run_hook prompt "\"prompt\":$(json_str "$NOTE")"
[ -z "$HOOK_OUT" ] && ok "a notification gets no nudge even with pending edits (the stop audit covers them)" || no "notification nudged about pending edits" "$HOOK_OUT"

T="$WORK/sess/subagents/agent-x.jsonl"; mkdir -p "$WORK/sess/subagents"; : >"$T"
run_hook prompt "\"prompt\":$(json_str "should we use redis or postgres?")"
[ -z "$HOOK_OUT" ] && ok "subagent transcripts are ignored" || no "nudged inside a subagent"

new_transcript p3
FABLE_ADVISOR_PROMPT_NUDGE=0 run_hook prompt "\"prompt\":$(json_str "should we use redis or postgres?")"
[ -z "$HOOK_OUT" ] && ok "PROMPT_NUDGE=0 disables nudges" || no "nudge despite PROMPT_NUDGE=0"

# =============================================================================
section "plan gate (PreToolUse ExitPlanMode)"
new_transcript g1
t_prompt "plan the migration"; t_enter_plan
run_hook plan-gate '"tool_name":"ExitPlanMode","tool_input":{"plan":"..."}'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "unreviewed plan is denied" || no "not denied" "$HOOK_OUT"
contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "call ExitPlanMode again" && ok "denial explains how to proceed" || no "reason unhelpful"
contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "word for word" && ok "denial asks for a word-for-word quote" || no "denial lacks relay rule"
contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "the advisor's MODEL" && ok "denial says whose lines to quote" || no "denial relay antecedent unclear"

t_consult
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "consultation after EnterPlanMode opens the gate" || no "gate stayed shut" "$HOOK_OUT"

new_transcript gsec
t_prompt "plan the auth hardening"; t_enter_plan
t_tool_use Agent '{"subagent_type":"security-advisor:reviewer","description":"security review","prompt":"Mode: code review. Files: auth.py"}'
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "a security-advisor review counts as the consultation" || no "security review not counted" "$HOOK_OUT"
new_transcript gsec2
t_prompt "plan the auth hardening"; t_enter_plan
t_tool_use Agent '{"subagent_type":"general-purpose","description":"look around","prompt":"find auth code"}'
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "another subagent still does not count" || no "any subagent counted" "$HOOK_OUT"
run_hook session-start '"source":"startup"'
contains "$(context_of "$HOOK_OUT")" "4. Security work: if \`security-advisor:reviewer\` is among your agent types" && ok "policy hands security work to the security reviewer" || no "security hand-over missing" "$HOOK_OUT"
grep -q 'ROUTE: security-advisor:reviewer' "$BIN/../agents/advisor.md" && ok "advisor prompt has the ROUTE line" || no "ROUTE rule missing"

new_transcript g2
t_consult; t_prompt "now plan the migration"; t_enter_plan
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "a consultation before the plan episode does not count" || no "stale consult accepted"

new_transcript g3
t_consult; t_plan_mode_entry
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "shift-tab plan mode (permission-mode entry) starts an episode" || no "permission-mode entry ignored"

new_transcript g4
t_enter_plan; t_health
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "a health check is not a consultation" || no "health check accepted as consult"

new_transcript g5
t_enter_plan; t_exit_plan; t_denied_result "$LAST_ID"; t_exit_plan; t_denied_result "$LAST_ID"
run_hook plan-gate '"tool_name":"ExitPlanMode","tool_use_id":"toolu_current"'
[ -z "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" ] && ok "gate stops denying after two denials (with their error results in the transcript)" || no "gate did not release" "$HOOK_OUT"
contains "$(context_of "$HOOK_OUT")" "released" && ok "release is explained to the model" || no "release unexplained"
! contains "$HOOK_OUT" '"allow"' && ok "release never auto-approves the plan (user keeps the veto)" || no "release auto-approved" "$HOOK_OUT"

new_transcript g6
t_enter_plan; t_exit_plan; t_denied_result "$LAST_ID"; t_exit_plan "toolu_current"
run_hook plan-gate '"tool_name":"ExitPlanMode","tool_use_id":"toolu_current"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "the in-flight ExitPlanMode is not counted as a prior denial" || no "current attempt miscounted"

new_transcript g6b
t_enter_plan; t_exit_plan; t_denied_result "$LAST_ID"; t_consult
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "a denied attempt does not end the episode: consulting after it opens the gate" || no "denial result ended the episode" "$HOOK_OUT"

new_transcript g6c
t_plan_mode_entry; t_prompt "plan the migration"; t_consult; t_prompt "looks good, exit plan mode"; t_plan_mode_entry
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "per-prompt permission-mode rows do not restart the episode" || no "per-prompt plan row invalidated the consult" "$HOOK_OUT"

new_transcript g6d
t_mode_entry default; t_plan_mode_entry; t_consult; t_mode_entry acceptEdits; t_plan_mode_entry
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "leaving and re-entering plan mode starts a new episode" || no "re-entry did not start an episode"

new_transcript g6e
t_mode_entry default; t_mode_entry plan; t_mode_entry plan; t_consult; t_mode_entry plan
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "only the switch into plan mode marks the episode start" || no "repeated plan rows re-marked" "$HOOK_OUT"

new_transcript g7
t_enter_plan; t_consult; t_exit_plan; t_tool_result "$LAST_ID"; t_prompt "new plan please"; t_enter_plan
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "a new planning episode needs its own consultation" || no "previous episode's consult reused"

new_transcript g8
t_enter_plan
FABLE_ADVISOR_ENFORCE=nudge run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" ] && contains "$(context_of "$HOOK_OUT")" "not been reviewed" && ok "ENFORCE=nudge only adds context" || no "nudge mode denied or was silent" "$HOOK_OUT"
FABLE_ADVISOR_PLAN_GATE=0 run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "PLAN_GATE=0 disables the gate" || no "gate ran despite PLAN_GATE=0"

# =============================================================================
section "edit watch (PostToolUse)"
# 1.15.0: in full mode with the stop audit on the main-session nudge is off by
# default; these cases test the nudge itself, so they opt in.
export FABLE_ADVISOR_EDIT_WATCH=1
new_transcript e1
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"c.py"}'
[ -z "$HOOK_OUT" ] && ok "3 files: no nudge" || no "nudged early" "$HOOK_OUT"
t_edit d.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.hookEventName)" = "PostToolUse" ] && contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "4th distinct file triggers the nudge" || no "no nudge at 4" "$HOOK_OUT"
contains "$(context_of "$HOOK_OUT")" "word for word" && ok "edit-watch nudge asks for a word-for-word quote" || no "edit-watch nudge lacks relay rule"
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ -z "$HOOK_OUT" ] && ok "same threshold does not nudge twice" || no "duplicate nudge" "$HOOK_OUT"
t_edit e.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"e.py"}'
[ -z "$HOOK_OUT" ] && ok "5th file: quiet until the next multiple" || no "nudged at 5"
t_edit f.py; t_edit g.py; t_edit h.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"h.py"}'
contains "$(context_of "$HOOK_OUT")" "8 distinct files" && ok "8th file nudges again" || no "no nudge at 8" "$HOOK_OUT"
t_consult; t_edit i.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"i.py"}'
[ -z "$HOOK_OUT" ] && ok "a consultation resets the count" || no "count not reset" "$HOOK_OUT"
t_edit j.py; t_edit k.py; t_edit l.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"l.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "count climbs again after the reset" || no "no nudge after reset" "$HOOK_OUT"

new_transcript e2
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch '"tool_name":"Write","tool_input":{"file_path":"d.py","content":"x"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "the in-flight file counts even before it is in the transcript" || no "in-flight file ignored"

new_transcript e3
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str "cat > src/d.py <<'EOF'
print(1)
EOF")}"
contains "$(context_of "$HOOK_OUT")" "src/d.py" && ok "a Bash heredoc write counts as an edit" || no "heredoc write ignored" "$HOOK_OUT"
new_transcript e4
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str "ls -la && git status >/dev/null 2>&1; echo \">=1\"")}"
[ -z "$HOOK_OUT" ] && ok "a Bash command that writes nothing is not an edit" || no "false positive on read-only Bash" "$HOOK_OUT"
t_bash "sed -i '' 's/a/b/' src/x.json"
run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str "sed -i '' 's/a/b/' src/x.json")}"
contains "$(context_of "$HOOK_OUT")" "src/x.json" && ok "sed -i counts as an edit" || no "sed -i ignored" "$HOOK_OUT"

new_transcript e4b
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str "sed -i 's/a/b/g' d.py")}"
ctx="$(context_of "$HOOK_OUT")"
contains "$ctx" "d.py" && ! contains "$ctx" "s/a/b/g" && ok "sed script with flags is not mistaken for a file" || no "sed script counted as a file" "$ctx"
for cmd in 'grep ">" d.py' 'git commit -m "a -> b"' 'python3 -c "print(1 > 0)"' 'echo "x >= 1" | tee /dev/null'; do
  new_transcript "e4c$RANDOM"
  t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
  run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str "$cmd")}"
  [ -z "$HOOK_OUT" ] && ok "no phantom file from: $cmd" || no "phantom file from: $cmd" "$HOOK_OUT"
done
new_transcript e4d
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str "cat <<'EOF' > d.py
x > y
EOF")}"
contains "$(context_of "$HOOK_OUT")" "d.py" && ok "heredoc with the redirect on the << line counts" || no "same-line heredoc redirect missed" "$HOOK_OUT"

# cd: relative targets resolve against a cd to a known dir; after a cd we
# cannot resolve ($VAR, -) they are skipped rather than guessed.
bw() { py -c 'import sys; sys.path.insert(0, sys.argv[1]); import advisor_hooks as h; print(" ".join(h.bash_write_targets(sys.argv[2])))' "$BIN" "$1"; }
[ -z "$(bw 'cd $R && cat > tests/t.py')" ] && ok "cd \$VAR: relative writes after it are not counted" || no "cd \$VAR relative write counted" "$(bw 'cd $R && cat > tests/t.py')"
[ -z "$(bw 'cd /private/tmp/x && echo a > f.txt')" ] && ok "cd into a temp dir: relative writes there are not project edits" || no "temp-dir relative write counted"
[ "$(bw 'cd /work/proj && echo a > f.txt')" = "/work/proj/f.txt" ] && ok "cd to an absolute dir: relative writes resolve against it" || no "cd abs resolution wrong" "$(bw 'cd /work/proj && echo a > f.txt')"
[ "$(bw 'cd sub && echo a > f.txt')" = "sub/f.txt" ] && ok "relative cd from the session dir keeps project-relative paths" || no "relative cd wrong" "$(bw 'cd sub && echo a > f.txt')"
[ "$(bw '(cd /tmp/a && echo > z) ; echo > y')" = "y" ] && ok "a cd inside ( ... ) ends with the subshell" || no "subshell cd leaked" "$(bw '(cd /tmp/a && echo > z) ; echo > y')"
# Pure path classification, nothing is written: the default config dir is safe here.
[ -z "$(CLAUDE_CONFIG_DIR='' bw 'cd ~/.claude/plans && cat > p.md')" ] && ok "cd into Claude's plans dir: relative writes are not project edits" || no "plans-dir write counted" "$(CLAUDE_CONFIG_DIR='' bw 'cd ~/.claude/plans && cat > p.md')"
[ "$(bw 'cat > f && cd $R && cat > g')" = "f" ] && ok "writes before an unresolvable cd still count" || no "pre-cd write lost" "$(bw 'cat > f && cd $R && cat > g')"
[ -z "$(bw 'if true; then cd $R; cat > g; fi')" ] && ok "cd after 'then' is recognised" || no "cd after then missed" "$(bw 'if true; then cd $R; cat > g; fi')"
[ "$(bw 'cd ./ && echo > ./f')" = "f" ] && ok "joined paths are normalised (./f == f)" || no "join not normalised" "$(bw 'cd ./ && echo > ./f')"
bwc() { py -c 'import sys; sys.path.insert(0, sys.argv[1]); import advisor_hooks as h; print(" ".join(h.bash_write_targets(sys.argv[2], sys.argv[3])))' "$BIN" "$1" "$2"; }
[ "$(bwc "sed -i '' s/a/b/ assets/x.svg" /work/repo)" = "/work/repo/assets/x.svg" ] && ok "with the command's cwd, relative targets come back absolute (dedupes with Edit/Write paths)" || no "cwd not applied" "$(bwc "sed -i '' s/a/b/ assets/x.svg" /work/repo)"
[ -z "$(bwc 'echo > f' /private/tmp/scratch)" ] && ok "a relative write in a temp cwd is not a project edit" || no "temp cwd write counted"
new_transcript e4f
t_prompt "go"; t_edit "$HOOK_CWD/a.py"; t_edit "$HOOK_CWD/b.py"; t_edit "$HOOK_CWD/x.svg"
run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str "sed -i '' s/a/b/ x.svg")}"
[ -z "$HOOK_OUT" ] && ok "the same file via Write (absolute) and sed (relative) counts once" || no "relative/absolute duplicate counted" "$HOOK_OUT"
[ -z "$(bwc "$(printf 'mkdir -p /tmp/scratch\ncd /tmp/scratch\necho x > f')" /work/project)" ] && ok "a cd on its own line is followed (multi-line scripts)" || no "multi-line cd missed" "$(bwc "$(printf 'mkdir -p /tmp/scratch\ncd /tmp/scratch\necho x > f')" /work/project)"
[ "$(bwc "$(printf 'echo a > f\ncd $R\necho > g')" /work/project)" = "/work/project/f" ] && ok "multi-line: writes before an unresolvable cd count, after it do not" || no "multi-line cd \$R wrong" "$(bwc "$(printf 'echo a > f\ncd $R\necho > g')" /work/project)"
[ "$(bwc "$(printf 'git commit -m "a\nb" && echo > f')" /work/project)" = "/work/project/f" ] && ok "a newline inside quotes is not a command break" || no "quoted newline broke parsing" "$(bwc "$(printf 'git commit -m "a\nb" && echo > f')" /work/project)"
[ "$(bw 'echo cd > out.txt')" = "out.txt" ] && ok "'cd' as an argument is not a directory change" || no "cd argument misparsed"
new_transcript e4e
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_str 'R=/private/tmp/scratch; cd $R && cat > tests/test_calc.py <<EOF
x
EOF')}"
[ -z "$HOOK_OUT" ] && ok "the live false positive (cd \$R && cat > tests/...) no longer nudges" || no "cd \$R write still counted" "$HOOK_OUT"

new_transcript e5
t_prompt "go"; t_edit a.py; t_sidechain_edit s1.py; t_sidechain_edit s2.py; t_sidechain_edit s3.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"b.py"}'
[ -z "$HOOK_OUT" ] && ok "sidechain (subagent) edits in the main transcript are not counted" || no "sidechain edits counted"
T="$WORK/sess/subagents/agent-y.jsonl"; : >"$T"
t_edit a.py; t_edit b.py; t_edit c.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ -z "$HOOK_OUT" ] && ok "subagent transcript path is ignored" || no "nudged inside subagent"

new_transcript e5b
t_prompt "go"
for f in a.py b.py c.py; do run_hook edit-watch "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$f\"}"; done
[ -z "$HOOK_OUT" ] && ok "lagging transcript: three edits seen only by the hook stay quiet" || no "nudged early on lag" "$HOOK_OUT"
run_hook edit-watch '"tool_name":"Write","tool_input":{"file_path":"d.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "lagging transcript: the hook's own memory of earlier edits still triggers the 4th" || no "lag hid the edits" "$HOOK_OUT"
t_consult
run_hook edit-watch '"tool_name":"Write","tool_input":{"file_path":"e.py"}'
[ -z "$HOOK_OUT" ] && ok "a consultation resets the hook's memory too" || no "memory survived the consult" "$HOOK_OUT"

new_transcript e5c
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
# 1.10.2: writes inside a .git directory (the verify log and review diff
# feature-crew workers keep in their git dir, git internals) are not project
# edits; .gitignore, .github/ and a foo.git/ directory are.
gitdir_cases="$(py - "$BIN" <<'PYEOF'
import sys
sys.path.insert(0, sys.argv[1])
import advisor_hooks as h
cases = [
    ("/repo/.git/worktrees/agent-1/crew-verify.log", False),
    ("/repo/.git/worktrees/agent-1/crew-review.diff", False),
    (".git/config", False),
    ("sub/.git/hooks/pre-commit", False),
    ("/repo/src/app.py", True),
    ("/repo/.gitignore", True),
    (".github/workflows/ci.yml", True),
    ("/srv/foo.git/README.md", True),
    ("/repo/.git", True),
    ("/repo/.git/../src/a.py", True),
    ("C:\\repo\\.git\\worktrees\\a1\\crew-verify.log", False),
    ("C:\\repo\\src\\.gitignore", True),
]
bad = ["%s -> %s" % (p, h.counts_as_edit(p)) for p, want in cases if h.counts_as_edit(p) != want]
# Windows-normalised forms (MSYS path, upper-case .GIT): in a git dir or not.
bad += ["nt %s" % p for p, want in [("/c/repo/.git/x.log", True), ("C:\\Repo\\.GIT\\x.log", True), ("/c/repo/.gitignore", False)]
        if h._in_git_dir(h._norm_path(p, nt=True)) != want]
print("ok" if not bad else "; ".join(bad))
PYEOF
)"
[ "$gitdir_cases" = "ok" ] && ok "counts_as_edit: .git/ paths excluded; .gitignore, .github/, foo.git/ still counted" || no "counts_as_edit .git handling" "$gitdir_cases"
[ -z "$(bw 'bash tests/run.sh >> /repo/.git/worktrees/a1/crew-verify.log 2>&1')" ] && ok "a Bash append to crew-verify.log in the git dir is not an edit" || no "verify log counted as an edit" "$(bw 'bash tests/run.sh >> /repo/.git/worktrees/a1/crew-verify.log 2>&1')"
[ "$(bw 'echo x > .gitignore')" = ".gitignore" ] && ok "a Bash write to .gitignore still counts" || no ".gitignore not counted" "$(bw 'echo x > .gitignore')"
[ -z "$(bw 'cd .git && echo x > config')" ] && ok "a write after cd .git is not an edit" || no "cd .git write counted" "$(bw 'cd .git && echo x > config')"
# Git dirs with no `.git` segment (bare repo, repo.git/worktrees/<id>,
# --separate-git-dir): counts_as_edit asks git for the session repo's git dir
# and common dir, once per process, failing open when git can't answer.
if command -v git >/dev/null 2>&1; then
  SEP="$WORK/sepgit"
  rm -rf "$SEP"; mkdir -p "$SEP"
  git init -q --separate-git-dir="$SEP/store.gitdir" "$SEP/proj" >/dev/null 2>&1
  # bare clone with a worktree checked out inside it
  git init -q "$SEP/seed" >/dev/null 2>&1
  git -C "$SEP/seed" -c user.name=t -c user.email=t@t commit -q --allow-empty -m s >/dev/null 2>&1
  git clone -q --bare "$SEP/seed" "$SEP/proj.git" >/dev/null 2>&1
  git -C "$SEP/proj.git" worktree add -q "$SEP/proj.git/main" >/dev/null 2>&1
  sg="$(py - "$BIN" "$SEP" <<'PYEOF'
import os, sys
sys.path.insert(0, sys.argv[1])
import advisor_hooks as h
sep = sys.argv[2]
out = []
h._SESSION_CWD = os.path.join(sep, "proj"); h._GIT_DIRS = None; h._IN_GIT_DIR_MEMO.clear()
dirs = h._session_git_dirs()
out.append("dirs=%d" % len(dirs))
out.append("in=%s" % h._in_session_git_dir(os.path.join(sep, "store.gitdir", "crew-verify.log")))
out.append("out=%s" % h._in_session_git_dir(os.path.join(sep, "proj", "src", "a.py")))
out.append("sibling=%s" % h._in_session_git_dir(os.path.join(sep, "store.gitdirx", "a.py")))
h._SESSION_CWD = os.path.join(sep, "nowhere-not-a-repo"); h._GIT_DIRS = None
out.append("norepo=%s" % (h._session_git_dirs() == ()))
# Bare clone with a worktree inside it: the common dir contains the work
# tree, so it is dropped; the git dir of the worktree still excludes.
bare = os.path.join(sep, "proj.git")
h._SESSION_CWD = os.path.join(bare, "main"); h._GIT_DIRS = None; h._IN_GIT_DIR_MEMO.clear()
out.append("nested_src=%s" % h._in_session_git_dir(os.path.join(bare, "main", "src", "a.py")))
out.append("nested_log=%s" % h._in_session_git_dir(os.path.join(bare, "worktrees", "main", "crew-verify.log")))
h._SESSION_CWD = bare; h._GIT_DIRS = None; h._IN_GIT_DIR_MEMO.clear()
out.append("bareroot=%s" % (h._session_git_dirs() == ()))
# counts_as_edit wiring, on a path outside every temp prefix
srv = os.path.abspath(os.sep + "srv")
h._SESSION_CWD = os.path.join(srv, "x"); h._IN_GIT_DIR_MEMO.clear()
h._GIT_DIRS = (h._norm_path(os.path.join(srv, "repo.git")).replace("\\", "/"),)
out.append("bare=%s" % h.counts_as_edit(os.path.join(srv, "repo.git", "worktrees", "w1", "crew-verify.log")))
out.append("work=%s" % h.counts_as_edit(os.path.join(srv, "wt", "src", "app.py")))
h._GIT_DIRS = (); h._IN_GIT_DIR_MEMO.clear()
out.append("open=%s" % h.counts_as_edit(os.path.join(srv, "repo.git", "worktrees", "w1", "crew-verify.log")))
print(" ".join(out))
PYEOF
)"
  [ "$sg" = "dirs=1 in=True out=False sibling=False norepo=True nested_src=False nested_log=True bareroot=True bare=False work=True open=True" ] \
    && ok "session git dir without a .git segment is excluded; a worktree inside a bare clone still counts; no repo or bare root fails open" \
    || no "session git dir exclusion" "$sg"
else
  ok "session git dir exclusion: git not installed, skipped"
fi
t_edit "$CLAUDE_CONFIG_DIR/plans/some-plan.md"; t_edit "$CLAUDE_CONFIG_DIR/projects/-x/memory/note.md"; t_edit "/tmp/scratch.txt"
run_hook edit-watch "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$CLAUDE_CONFIG_DIR/plans/other-plan.md\"}"
[ -z "$HOOK_OUT" ] && ok "plan files, memory notes and temp paths are not project edits" || no "non-project paths counted" "$HOOK_OUT"
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "stop audit ignores them too" || no "stop audit counted non-project paths" "$HOOK_OUT"

new_transcript e6
t_prompt "go"; t_edit a.py
FABLE_ADVISOR_FILE_THRESHOLD=2 run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"b.py"}'
contains "$(context_of "$HOOK_OUT")" "threshold 2" && ok "FILE_THRESHOLD override is honoured" || no "threshold override ignored" "$HOOK_OUT"
new_transcript e7
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
FABLE_ADVISOR_EDIT_WATCH=0 run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ -z "$HOOK_OUT" ] && ok "EDIT_WATCH=0 disables the nudge" || no "nudge despite EDIT_WATCH=0"
unset FABLE_ADVISOR_EDIT_WATCH

# 1.15.0 defaults: the nudge is on only where the stop audit does not cover it.
new_transcript e8
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ -z "$HOOK_OUT" ] && ok "default full mode: no main-session edit nudge" || no "nudged by default in full mode" "$HOOK_OUT"
run_hook stop-audit '"stop_hook_active":false'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "default full mode: the stop audit still holds the 4-file turn with no consult" || no "4-file turn not held with the nudge off" "$HOOK_OUT"
new_transcript e9
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
FABLE_ADVISOR_ENFORCE=nudge run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "nudge mode still nudges by default" || no "no nudge in nudge mode" "$HOOK_OUT"
new_transcript e10
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
FABLE_ADVISOR_STOP_AUDIT=0 run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "stop audit off: the nudge stays on by default" || no "no nudge with the stop audit off" "$HOOK_OUT"
# With prompt nudges off nothing else flags edits spread over turns, so the nudge stays on.
new_transcript e10b
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
FABLE_ADVISOR_PROMPT_NUDGE=0 run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "prompt nudges off: the edit nudge stays on by default" || no "no edit nudge with prompt nudges off" "$HOOK_OUT"
# The tally (turn edits for the stop audit, 'seen' for a lagging transcript and
# the worker hold) is kept whatever the nudge setting. Transcript lags: only
# the hook saw these writes.
new_transcript e11
t_prompt "implement"
for f in a.py b.py c.py d.py; do FABLE_ADVISOR_EDIT_WATCH=0 run_hook edit-watch "\"tool_name\":\"Write\",\"prompt_id\":\"turn-e11\",\"tool_input\":{\"file_path\":\"$f\"}"; done
[ -z "$HOOK_OUT" ] && ok "EDIT_WATCH=0: no nudge" || no "nudge despite EDIT_WATCH=0" "$HOOK_OUT"
seen="$(py -c 'import sys; sys.path.insert(0, sys.argv[1]); import advisor_hooks as h; print(len((h.load_state(sys.argv[2]).get("edit_watch") or {}).get("seen") or []))' "$BIN" "$SID")"
[ "$seen" = "4" ] && ok "EDIT_WATCH=0: the hook still records the files it saw" || no "seen list not kept with the nudge off" "$seen"
FABLE_ADVISOR_EDIT_WATCH=0 run_hook stop-audit '"stop_hook_active":false,"prompt_id":"turn-e11"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "EDIT_WATCH=0: the stop audit still holds the turn from the recorded tally" || no "tally lost with the nudge off" "$HOOK_OUT"

# =============================================================================
section "stop audit (Stop)"
new_transcript s1
t_prompt "implement the feature"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook stop-audit '"stop_hook_active":false'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "a 4-file turn with no consultation is held" || no "not held" "$HOOK_OUT"
contains "$(jget "$HOOK_OUT" reason)" "verification review" && ok "hold asks for a verification review" || no "reason unhelpful"
contains "$(jget "$HOOK_OUT" reason)" "word for word" && ok "hold asks for a word-for-word quote" || no "hold lacks relay rule"
contains "$(jget "$HOOK_OUT" reason)" "a.py, b.py, c.py, d.py" && ok "hold lists the files" || no "files missing from reason"
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "the same turn is never held twice" || no "held twice" "$HOOK_OUT"

new_transcript s2
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook stop-audit '"stop_hook_active":true'
[ -z "$HOOK_OUT" ] && ok "stop_hook_active short-circuits (loop guard)" || no "blocked despite stop_hook_active"

new_transcript s3
t_prompt "implement"; t_consult; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "a consultation in the turn satisfies the audit" || no "held despite consult" "$HOOK_OUT"

new_transcript s4
t_prompt "plan it"; t_consult; t_prompt "go ahead"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook stop-audit '"stop_hook_active":false'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "a consultation in an earlier turn does not cover this turn's edits" || no "previous-turn consult reused"

new_transcript s5
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "3 files: not held" || no "held under threshold"

new_transcript s6
t_prompt "first"; t_edit a.py; t_edit b.py; t_edit c.py; t_prompt "second"; t_edit d.py
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "edits from earlier turns are not counted" || no "earlier turns counted"

new_transcript s7
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py; t_meta "[hook feedback] keep going"
run_hook stop-audit '"stop_hook_active":false'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "system-injected (isMeta) messages do not start a new turn" || no "isMeta reset the turn"

new_transcript s8
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py; t_edit a.py; t_edit b.py
run_hook stop-audit '"stop_hook_active":false'
contains "$(jget "$HOOK_OUT" reason)" "edited 4 files" && ok "repeat edits of the same file count once" || no "duplicates counted" "$HOOK_OUT"

new_transcript s9
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
FABLE_ADVISOR_ENFORCE=nudge run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "ENFORCE=nudge never holds a turn" || no "held in nudge mode"
FABLE_ADVISOR_STOP_AUDIT=0 run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "STOP_AUDIT=0 disables the hold" || no "held despite STOP_AUDIT=0"
T="$WORK/sess/subagents/agent-z.jsonl"; : >"$T"
t_prompt "x"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "subagent transcripts are never held" || no "held a subagent"

# =============================================================================
section "consultations recorded by the PostToolUse hook (transcript lag)"
new_transcript r1
t_prompt "plan it"; t_enter_plan
run_hook post-tool '"tool_name":"Agent","tool_use_id":"toolu_adv1","tool_input":{"subagent_type":"fable-advisor:advisor","model":"fable","prompt":"Critique this plan","description":"consult"}'
[ -z "$HOOK_OUT" ] && ok "recording a consultation is silent" || no "recorder produced output" "$HOOK_OUT"
grep -q "event=consult-recorded" "$FABLE_ADVISOR_HOME/events.log" && ok "the consultation is logged" || no "consult not logged"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "plan gate accepts a recorded consultation the transcript does not show yet" || no "gate ignored recorded consult" "$HOOK_OUT"

new_transcript r2
t_prompt "plan it"; t_enter_plan
printf '{"last_consult_ts": 1, "consults": 1}' >"$FABLE_ADVISOR_HOME/state/$SID.json"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "a recorded consultation older than the episode does not count" || no "stale recorded consult accepted"

new_transcript r3
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook post-tool '"tool_name":"Agent","tool_use_id":"toolu_adv2","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"verify","description":"review"}'
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "stop audit accepts a recorded consultation the transcript does not show yet" || no "stop audit ignored recorded consult" "$HOOK_OUT"

new_transcript r4
t_prompt "implement"
run_hook post-tool '"tool_name":"Agent","tool_use_id":"toolu_health","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"Health check. Do not read any files.","description":"health"}'
[ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ] && ok "a health check is not recorded as a consultation" || no "health check recorded"
run_hook post-tool '"tool_name":"Agent","tool_use_id":"toolu_other","tool_input":{"subagent_type":"Explore","prompt":"find","description":"x"}'
[ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ] && ok "other subagents are not recorded" || no "other agent recorded"

new_transcript r5
export FABLE_ADVISOR_EDIT_WATCH=1  # r5 tests the nudge
t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py
run_hook post-tool '"tool_name":"Edit","tool_input":{"file_path":"c.py"}'
run_hook post-tool '"tool_name":"Agent","tool_use_id":"toolu_adv3","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review","description":"r"}'
run_hook post-tool '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ -z "$HOOK_OUT" ] && ok "a recorded consultation resets the edit tally before the transcript shows it" || no "tally not reset by recorded consult" "$HOOK_OUT"
t_tool_use Agent '{"subagent_type":"fable-advisor:advisor","prompt":"review","description":"r"}' "toolu_adv3"
t_edit d.py; t_edit e.py; t_edit f.py
run_hook post-tool '"tool_name":"Edit","tool_input":{"file_path":"f.py"}'
[ -z "$HOOK_OUT" ] && ok "once the transcript shows the dispatch, edits before it (a,b,c) stay excluded" || no "old edits re-counted" "$HOOK_OUT"
t_edit g.py
run_hook post-tool '"tool_name":"Edit","tool_input":{"file_path":"g.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "edits after the recorded dispatch count (d,e,f,g)" || no "post-consult edits not counted" "$HOOK_OUT"
unset FABLE_ADVISOR_EDIT_WATCH

new_transcript r6
t_prompt "implement"
for f in a.py b.py c.py d.py; do run_hook post-tool "\"tool_name\":\"Write\",\"prompt_id\":\"turn-1\",\"tool_input\":{\"file_path\":\"$f\"}"; done
run_hook stop-audit '"stop_hook_active":false,"prompt_id":"turn-1"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "stop audit counts this turn's edits from state when the transcript lags" || no "lagging turn edits missed" "$HOOK_OUT"
new_transcript r7
t_prompt "implement"
for f in a.py b.py c.py d.py; do run_hook post-tool "\"tool_name\":\"Write\",\"prompt_id\":\"turn-1\",\"tool_input\":{\"file_path\":\"$f\"}"; done
run_hook stop-audit '"stop_hook_active":false,"prompt_id":"turn-2"'
[ -z "$HOOK_OUT" ] && ok "state edits from another turn are not counted" || no "other turn's edits counted"

# =============================================================================
section "status"
new_transcript st1
t_prompt "plan"; t_health; t_consult; t_prompt "go"; t_edit a.py; t_bash "cat > b.md <<EOF
x
EOF"
run_hook stop-audit '"stop_hook_active":false' # populates nothing (2 files) but exercises the log path
run_hook status ''
contains "$HOOK_OUT" "advisor consultations: 1" && ok "counts consultations" || no "consult count wrong" "$HOOK_OUT"
contains "$HOOK_OUT" "health checks (not counted as consultations): 1" && ok "reports health checks separately" || no "health checks missing"
contains "$HOOK_OUT" "user turns: 2, turns with a consultation: 1" && ok "reports turns with a consultation" || no "turn stats wrong" "$HOOK_OUT"
contains "$HOOK_OUT" "since last consultation: 2 (a.py, b.md)" && ok "counts Edit and Bash writes since the last consultation" || no "pending files wrong" "$HOOK_OUT"
contains "$HOOK_OUT" "enforcement: full" && ok "reports the enforcement mode" || no "mode missing"
contains "$HOOK_OUT" "edit watch off" && ok "status: edit watch off by default in full mode" || no "status edit watch wrong" "$HOOK_OUT"
contains "$(FABLE_ADVISOR_ENFORCE=nudge py "$BIN/advisor_hooks.py" status </dev/null)" "edit watch on at 4 files" && ok "status: edit watch on in nudge mode" || no "status edit watch wrong in nudge mode"
contains "$(FABLE_ADVISOR_PROMPT_NUDGE=0 py "$BIN/advisor_hooks.py" status </dev/null)" "edit watch on at 4 files" && ok "status: edit watch on with prompt nudges off" || no "status edit watch wrong with prompt nudges off"

# =============================================================================
section "git-ignored files do not count (1.15.0)"
if command -v git >/dev/null 2>&1; then
GI="$WORK/gi"; mkdir -p "$GI/.scratch/wt" "$WORK/norepo"
git -C "$GI" init -q
printf '.scratch/\n*.log\n' >"$GI/.gitignore"
: >"$GI/keep.log"; git -C "$GI" add -f keep.log
git -C "$GI/.scratch/wt" init -q
dg() { py -c 'import sys; sys.path.insert(0, sys.argv[1]); import advisor_hooks as h; print(" ".join(h._drop_gitignored(sys.argv[2:], "dg")))' "$BIN" "$@"; }
[ "$(dg "$GI/a.py" "$GI/.scratch/n.md" "$GI/debug.log")" = "$GI/a.py" ] && ok "ignored files (an ignored dir, a pattern) do not count" || no "ignored files counted" "$(dg "$GI/a.py" "$GI/.scratch/n.md" "$GI/debug.log")"
[ "$(dg "$GI/keep.log")" = "$GI/keep.log" ] && ok "a tracked file that matches an ignore pattern still counts" || no "tracked ignored-pattern file dropped"
[ "$(dg "$GI/.scratch/wt/x.py")" = "$GI/.scratch/wt/x.py" ] && ok "a file in a nested worktree under an ignored dir still counts" || no "nested worktree file dropped"
nokey="$(py -c 'import sys, os; sys.path.insert(0, sys.argv[1]); import advisor_hooks as h; h._drop_gitignored([sys.argv[2]], ""); print(os.path.exists(h._state_path("unknown.gitignored")))' "$BIN" "$GI/.scratch/k.md")"
[ "$nokey" = "True" ] && ok "no session id: the answers go to the reaped unknown state, not a hidden file" || no "answers for an empty key went elsewhere" "$nokey"
[ "$(dg "$WORK/norepo/a.py" "$WORK/missing/b.py" c.py)" = "$WORK/norepo/a.py $WORK/missing/b.py c.py" ] && ok "outside a repo, in a missing dir or relative, files count" || no "files dropped without a repo" "$(dg "$WORK/norepo/a.py" "$WORK/missing/b.py" c.py)"
# The hooks skip temp paths ($WORK is one), so drive them in-process with that skip lifted.
gi_hook() {
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s"%s}' "$SID" "$T" "$GI" "${2:+,$2}" | py -c 'import sys, json; sys.path.insert(0, sys.argv[1]); import advisor_hooks as h; h._SKIP_WRITE_PREFIXES = ("/dev/",); h.tempfile.gettempdir = lambda: "/nonexistent"; getattr(h, sys.argv[2])(json.load(sys.stdin))' "$BIN" "$1"
}
new_transcript gi1
t_prompt "implement"; for f in a.py b.py c.py d.py .scratch/n.md; do t_edit "$GI/$f"; done
out="$(gi_hook stop_audit '"stop_hook_active":false')"
r="$(jget "$out" reason)"
[ "$(jget "$out" decision)" = "block" ] && contains "$r" "edited 4 files" && ! contains "$r" "n.md" && ok "4 real files plus 1 ignored: held, listing the 4" || no "ignored file in the hold" "$out"
s="$(gi_hook status)"
contains "$s" "since last consultation: 4 (" && ! contains "$s" "n.md" && contains "$s" "1 git-ignored" && ok "status counts the files the hold counts and says how many were ignored" || no "status counts ignored files" "$s"
contains "$s" "the next prompt will be flagged" && ! contains "$(FABLE_ADVISOR_PROMPT_NUDGE=0 gi_hook status)" "the next prompt will be flagged" \
  && ok "status promises a flagged prompt only with prompt nudges on" || no "status promises a prompt nudge that is off" "$(FABLE_ADVISOR_PROMPT_NUDGE=0 gi_hook status)"
contains "$s" "held once at its end" && ! contains "$(FABLE_ADVISOR_STOP_AUDIT=0 gi_hook status)" "held once at its end" && ! contains "$(FABLE_ADVISOR_ENFORCE=nudge gi_hook status)" "held once at its end" \
  && ok "status promises a hold only where the stop audit holds" || no "status promises a hold that is off" "$(FABLE_ADVISOR_STOP_AUDIT=0 gi_hook status)"
new_transcript gi1b
t_prompt "implement"; for f in a.py b.py .scratch/n.md; do t_edit "$GI/$f"; done
ctx="$(context_of "$(gi_hook session_start '"source":"compact"')")"; s="$(gi_hook status)"
contains "$ctx" "2 distinct file(s) edited" && contains "$s" "since last consultation: 2 (" && contains "$s" "1 git-ignored" \
  && ok "below the threshold the compact tally and status agree (2 counted, 1 ignored)" || no "compact tally and status disagree" "$ctx // $s"
new_transcript gi2
t_prompt "take notes"; for f in 1 2 3 4 5; do t_edit "$GI/.scratch/n$f.md"; done
[ -z "$(gi_hook stop_audit '"stop_hook_active":false')" ] && ok "a notes-only turn in an ignored dir is not held" || no "notes-only turn held"
[ -z "$(gi_hook prompt '"prompt":"carry on with the notes"')" ] && ok "next prompt: no pending-edits line for ignored files" || no "pending-edits line counts ignored files" "$(gi_hook prompt '"prompt":"carry on with the notes"')"
ctx="$(context_of "$(gi_hook session_start '"source":"compact"')")"
contains "$ctx" "0 distinct file(s) edited" && ! contains "$ctx" "over the threshold" && ok "compact tally: a notes-only stretch advises no consult" || no "compact tally counts ignored files" "$ctx"
new_transcript gi3
t_prompt "go"; for f in a.py b.py c.py; do t_edit "$GI/$f"; done
[ -z "$(FABLE_ADVISOR_EDIT_WATCH=1 gi_hook edit_watch "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$GI/.scratch/n.md\"}")" ] && ok "edit watch: an ignored 4th file does not nudge" || no "nudged on an ignored file"
contains "$(FABLE_ADVISOR_EDIT_WATCH=1 gi_hook edit_watch "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$GI/d.py\"}")" "4 distinct files" && ok "edit watch: a real 4th file still nudges" || no "real 4th file did not nudge"
# A git on PATH that logs its calls; SLOW_GIT=<s> makes check-ignore hang. Not on
# Windows, where Python does not run a shell-script git.
case "$(uname -s)" in MINGW* | MSYS*) SHIM="" ;; *) SHIM="$WORK/gitshim" ;; esac
if [ -n "$SHIM" ]; then
  mkdir -p "$SHIM"; GITLOG="$WORK/git-calls.log"
  cat >"$SHIM/git" <<EOF
#!/bin/sh
echo "\$*" >>"$GITLOG"
case "\$*" in *check-ignore*) [ -n "\${SLOW_GIT:-}" ] && exec sleep "\$SLOW_GIT" ;; esac
exec "$(command -v git)" "\$@"
EOF
  chmod +x "$SHIM/git"
  ci_calls() { grep -c check-ignore "$GITLOG" 2>/dev/null; }
  new_transcript gi4
  t_prompt "implement"; for f in a.py b.py c.py d.py .scratch/n.md; do t_edit "$GI/$f"; done
  : >"$GITLOG"; PATH="$SHIM:$PATH" gi_hook stop_audit '"stop_hook_active":false' >/dev/null; first="$(ci_calls)"
  : >"$GITLOG"; out="$(PATH="$SHIM:$PATH" gi_hook prompt '"prompt":"carry on"')"
  [ "$first" -ge 1 ] && [ "$(ci_calls)" = "0" ] && contains "$(context_of "$out")" "4 distinct files" \
    && ok "the same files a second time: no git call, same count (answers kept per session)" || no "git re-asked for classified files" "first=$first second=$(ci_calls) $out"
  mkdir -p "$GI/m1"; t_edit "$GI/m1/e.py"
  : >"$GITLOG"; out="$(PATH="$SHIM:$PATH" gi_hook prompt '"prompt":"carry on"')"
  [ "$(ci_calls)" = "1" ] && grep -q "m1 check-ignore" "$GITLOG" && contains "$(context_of "$out")" "5 distinct files" \
    && ok "one new file among classified ones: git is asked about it alone" || no "git asked about more than the new file" "calls=$(ci_calls) $out"
  # Paths that hold nothing keep the answers too: a notes-only turn, and the prompt line.
  new_transcript gi6
  t_prompt "take notes"; for f in 1 2 3 4 5; do t_edit "$GI/.scratch/m$f.md"; done
  : >"$GITLOG"; PATH="$SHIM:$PATH" gi_hook stop_audit '"stop_hook_active":false' >/dev/null; first="$(ci_calls)"
  : >"$GITLOG"; out="$(PATH="$SHIM:$PATH" gi_hook stop_audit '"stop_hook_active":false')"
  [ "$first" -ge 1 ] && [ "$(ci_calls)" = "0" ] && [ -z "$out" ] && ok "a turn that is not held keeps the answers: no git call the second time" || no "unheld stop audit lost the answers" "first=$first second=$(ci_calls) $out"
  new_transcript gi7
  t_prompt "implement"; for f in a.py b.py c.py d.py .scratch/n.md; do t_edit "$GI/$f"; done
  : >"$GITLOG"; PATH="$SHIM:$PATH" gi_hook prompt '"prompt":"carry on"' >/dev/null; first="$(ci_calls)"
  : >"$GITLOG"; out="$(PATH="$SHIM:$PATH" gi_hook prompt '"prompt":"carry on"')"
  [ "$first" -ge 1 ] && [ "$(ci_calls)" = "0" ] && contains "$(context_of "$out")" "4 distinct files" && ok "the prompt line keeps the answers: no git call the second time" || no "prompt hook lost the answers" "first=$first second=$(ci_calls) $out"
  new_transcript gi5
  mkdir -p "$GI/s1" "$GI/s2" "$GI/s3"
  t_prompt "implement"; for f in a.py s1/b.py s2/c.py s3/d.py; do t_edit "$GI/$f"; done
  : >"$GITLOG"; t0="$(date +%s)"
  out="$(SLOW_GIT=30 PATH="$SHIM:$PATH" gi_hook stop_audit '"stop_hook_active":false')"
  dt=$(( $(date +%s) - t0 ))
  [ "$(jget "$out" decision)" = "block" ] && contains "$(jget "$out" reason)" "edited 4 files" && [ "$dt" -le 10 ] && [ "$(ci_calls)" -lt 4 ] \
    && ok "a hanging git: no new call after the 6 s budget, the hook ends (${dt}s) and the files count" || no "git budget not kept" "dt=$dt calls=$(ci_calls) $out"
  : >"$GITLOG"; PATH="$SHIM:$PATH" gi_hook prompt '"prompt":"carry on"' >/dev/null
  [ "$(ci_calls)" = "4" ] && ok "timed-out and skipped directories are not remembered: asked again next time" || no "a timeout was remembered" "calls=$(ci_calls)"
else
  ok "Windows: PATH-shimmed git tests skipped"
fi
else
  ok "git not installed: git-ignore tests skipped"
fi

# =============================================================================
section "subagents (live 2.1.308 input: parent transcript_path + agent_id)"
WK="feature-crew:feature-builder"
# new_worker <name> <agent_id>: MT = parent transcript, WT = the worker's own,
# at the path Claude Code uses: <parent minus .jsonl>/subagents/agent-<id>.jsonl
new_worker() {
  new_transcript "$1"
  MT="$T"
  local id="${2#agent-}"
  WT="$WORK/$1/subagents/agent-$id.jsonl"
  mkdir -p "$WORK/$1/subagents"
  : >"$WT"
}
# in_worker <builder> [args...]: append rows to WT, marked as sidechain rows.
in_worker() {
  local before
  T="$WT"
  before="$(wc -l <"$WT")"
  "$@"
  py -c '
import sys
p, skip = sys.argv[1], int(sys.argv[2])
rows = open(p).read().splitlines()
out = rows[:skip] + [r.replace("{", "{\"isSidechain\":true,", 1) for r in rows[skip:]]
open(p, "w").write("\n".join(out) + "\n")' "$WT" "$before"
  T="$MT"
}
worker_hook() {
  # worker_hook <subcommand> <agent_id> <agent_type> [extra-json]
  run_hook "$1" "\"agent_id\":\"$2\",\"agent_type\":\"$3\"${4:+,$4}"
}
wstate() { printf '%s' "$FABLE_ADVISOR_HOME/state/$SID--$1.json"; }

new_worker w1 aw1
t_prompt "dispatch a worker"
in_worker t_prompt "Build the credit API"
for f in a.py b.py c.py; do in_worker t_edit "$f"; done
# Nudge forced on, so only the worker branch can keep it quiet.
FABLE_ADVISOR_EDIT_WATCH=1 worker_hook post-tool aw1 "$WK" '"tool_name":"Edit","prompt_id":"p-main","tool_input":{"file_path":"d.py"}'
# 1.10.3: workers keep the tally but get no mid-build four-file nudge.
[ -z "$HOOK_OUT" ] && ok "enforced worker: no PostToolUse nudge at 4 files (1.10.3)" || no "worker nudged" "$HOOK_OUT"
grep -q '"a.py"' "$(wstate aw1)" && grep -q '"d.py"' "$(wstate aw1)" && ok "enforced worker: its own transcript is scanned and the tally keeps all 4 files" || no "worker tally incomplete" "$(cat "$(wstate aw1)" 2>/dev/null)"
grep -q "event=edit-tally files=4 .*agent=aw1" "$FABLE_ADVISOR_HOME/events.log" && ok "enforced worker: events.log records the tally as edit-tally" || no "edit-tally not logged" "$(tail -n 3 "$FABLE_ADVISOR_HOME/events.log")"
! grep -q "event=edit-nudge .*agent=aw1" "$FABLE_ADVISOR_HOME/events.log" && ok "enforced worker: no edit-nudge logged" || no "worker edit-nudge logged"
[ -f "$(wstate aw1)" ] && ok "enforced worker: state lives in its own file (sid--agent_id)" || no "no worker state file"
if [ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ]; then ok "enforced worker edits never touch the parent's state (leak fix)"; else no "parent state written by worker" "$(cat "$FABLE_ADVISOR_HOME/state/$SID.json")"; fi
run_hook stop-audit '"stop_hook_active":false,"prompt_id":"p-main"'
[ -z "$HOOK_OUT" ] && ok "parent turn is not held for a worker's edits" || no "parent held for worker edits" "$HOOK_OUT"
worker_hook post-tool aw1 "$WK" '"tool_name":"Agent","tool_use_id":"toolu_w1","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review my diff","description":"w review"}'
grep -q '"last_consult_ts"' "$(wstate aw1)" && ok "worker's advisor dispatch is recorded for the worker" || no "worker consult not recorded"
[ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ] && ok "worker's consult does not count for the parent" || no "worker consult leaked to parent"

new_worker w2 agent-aw2
in_worker t_prompt "Build it"
in_worker t_edit a.py
worker_hook post-tool agent-aw2 "$WK" '"tool_name":"Edit","tool_input":{"file_path":"b.py"}'
grep -q '"a.py"' "$(wstate agent-aw2)" && ok "agent_id with an agent- prefix finds agent-<id>.jsonl" || no "prefixed agent_id path wrong" "$(cat "$(wstate agent-aw2)" 2>/dev/null)"

new_worker w3 aw3
in_worker t_prompt "Build it"
in_worker t_edit a.py; in_worker t_edit b.py; in_worker t_edit c.py
# Nudge forced on, so only the worker branch keeps it quiet and logs the tally.
FABLE_ADVISOR_EDIT_WATCH=1 worker_hook post-tool aw3 "feature-builder" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ -f "$(wstate aw3)" ] && [ -z "$HOOK_OUT" ] && grep -q "event=edit-tally files=4 .*agent=aw3$" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "bare agent_type 'feature-builder' is enforced too" || no "bare name not matched" "$HOOK_OUT"

# 1.10.2: the escalation worker is enforced by default as well, and a
# feature-builder entry does not also match feature-builder-deep (names are
# compared whole, so each worker type is listed on its own).
new_worker w3d aw3d
in_worker t_prompt "Build it deeper"
in_worker t_edit a.py; in_worker t_edit b.py; in_worker t_edit c.py
worker_hook post-tool aw3d "feature-crew:feature-builder-deep" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
grep -q "event=edit-tally files=4 .*agent=aw3d" "$FABLE_ADVISOR_HOME/events.log" && ok "feature-crew:feature-builder-deep is enforced by default" || no "deep worker not enforced" "$HOOK_OUT"
[ -f "$(wstate aw3d)" ] && ok "deep worker keeps its own state file" || no "no deep worker state file"
new_worker w3e aw3e
in_worker t_prompt "Build it deeper"
in_worker t_edit a.py; in_worker t_edit b.py; in_worker t_edit c.py
FABLE_ADVISOR_SUBAGENTS="feature-crew:feature-builder" worker_hook post-tool aw3e "feature-crew:feature-builder-deep" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ ! -f "$(wstate aw3e)" ] && ok "a feature-builder entry alone does not enforce feature-builder-deep" || no "deep worker matched by the feature-builder entry" "$HOOK_OUT"

# 1.11.0: feature-crew 0.5.0's Sonnet-tier worker is enforced by default too:
# its own tally, the worker policy at start, the end-of-run hold and the
# background-dispatch deny. A feature-builder entry alone does not cover it.
SW="feature-crew:feature-builder-sonnet"
new_worker w3s aw3s
in_worker t_prompt "Build it on sonnet"
in_worker t_edit a.py; in_worker t_edit b.py; in_worker t_edit c.py
FABLE_ADVISOR_EDIT_WATCH=1 worker_hook post-tool aw3s "$SW" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
grep -q "event=edit-tally files=4 .*agent=aw3s" "$FABLE_ADVISOR_HOME/events.log" && [ -f "$(wstate aw3s)" ] && [ -z "$HOOK_OUT" ] \
  && ok "feature-crew:feature-builder-sonnet is enforced by default (own tally, no nudge)" || no "sonnet worker not enforced" "$HOOK_OUT"
worker_hook subagent-start aw3s "$SW"
contains "$(context_of "$HOOK_OUT")" "Advisor policy for this worker" && ok "sonnet worker gets the worker policy at start" || no "no worker policy for the sonnet worker" "$HOOK_OUT"
worker_hook subagent-stop aw3s "$SW" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "sonnet worker is held at the end with 4 unreviewed files" || no "sonnet worker not held" "$HOOK_OUT"
worker_hook pre-agent aw3s "$SW" '"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"r","description":"r","run_in_background":true}'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "sonnet worker's background dispatch is denied" || no "sonnet worker's background dispatch not denied" "$HOOK_OUT"
new_worker w3t aw3t
in_worker t_prompt "Build it on sonnet"
in_worker t_edit a.py; in_worker t_edit b.py; in_worker t_edit c.py
FABLE_ADVISOR_SUBAGENTS="feature-crew:feature-builder" worker_hook post-tool aw3t "$SW" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ ! -f "$(wstate aw3t)" ] && ok "a feature-builder entry alone does not enforce feature-builder-sonnet" || no "sonnet worker matched by the feature-builder entry" "$HOOK_OUT"
worker_hook subagent-start aw3u "feature-builder-sonnet"
contains "$(context_of "$HOOK_OUT")" "Advisor policy for this worker" && ok "bare agent_type 'feature-builder-sonnet' is enforced too" || no "bare sonnet name not matched" "$HOOK_OUT"

new_worker w4 aw4
t_prompt "go"
for f in a.py b.py c.py d.py; do
  worker_hook post-tool aw4 general-purpose "\"tool_name\":\"Write\",\"prompt_id\":\"turn-gp\",\"tool_input\":{\"file_path\":\"$f\"}"
done
grep -q '"d.py"' "$FABLE_ADVISOR_HOME/state/$SID.json" 2>/dev/null && ok "in-tree subagent edits still count for the parent" || no "general-purpose edits not attributed to parent"
run_hook stop-audit '"stop_hook_active":false,"prompt_id":"turn-gp"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "parent is held for edits it delegated to an in-tree subagent" || no "delegated edits laundered" "$HOOK_OUT"
[ ! -f "$(wstate aw4)" ] && ok "in-tree subagents get no worker state" || no "worker state for general-purpose"

new_worker w5 aw5
worker_hook post-tool aw5 fable-advisor:advisor '"tool_name":"Bash","tool_input":{"command":"echo x > out.txt"}'
[ -z "$HOOK_OUT" ] && [ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ] && ok "the advisor's own tool calls are silent" || no "advisor calls counted"

new_worker w6 aw6
in_worker t_prompt "Build it"
in_worker t_edit a.py; in_worker t_edit b.py; in_worker t_edit c.py
FABLE_ADVISOR_SUBAGENTS=none worker_hook post-tool aw6 "$WK" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ ! -f "$(wstate aw6)" ] && ok "FABLE_ADVISOR_SUBAGENTS=none: no worker enforcement" || no "worker enforced despite none"
FABLE_ADVISOR_SUBAGENTS="my:agent" worker_hook post-tool aw6 "my:agent" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
[ -f "$(wstate aw6)" ] && ok "FABLE_ADVISOR_SUBAGENTS selects other agent types" || no "custom worker list ignored"

# 1.15.0: the worker hold does not count git-ignored files either.
if [ -d "${GI:-}" ]; then
  gw_stop() { gi_hook subagent_stop "\"agent_id\":\"$1\",\"agent_type\":\"$WK\",\"stop_hook_active\":false,\"last_assistant_message\":\"DONE\""; }
  new_worker gw1 agw1
  in_worker t_prompt "Write the notes"
  for f in 1 2 3 4 5; do in_worker t_edit "$GI/.scratch/n$f.md"; done
  out="$(gw_stop agw1)"
  [ -z "$out" ] && ok "worker hold: a worker whose only edits are ignored files is not held" || no "worker held for ignored files" "$out"
  new_worker gw2 agw2
  in_worker t_prompt "Build it"
  for f in a.py b.py c.py d.py .scratch/n.md; do in_worker t_edit "$GI/$f"; done
  out="$(gw_stop agw2)"; r="$(jget "$out" reason)"
  [ "$(jget "$out" decision)" = "block" ] && contains "$r" "edited 4 files" && ! contains "$r" "n.md" \
    && ok "worker hold: 4 real files plus 1 ignored: held, listing the 4" || no "ignored file in the worker hold" "$out"
else
  ok "git not installed: worker-hold git-ignore tests skipped"
fi

new_transcript ss-w
worker_hook subagent-start aw7 "$WK"
[ "$(jget "$HOOK_OUT" hookSpecificOutput.hookEventName)" = "SubagentStart" ] && contains "$(context_of "$HOOK_OUT")" "Advisor policy for this worker" && ok "subagent-start injects the worker policy into enforced types" || no "no worker policy" "$HOOK_OUT"
contains "$(context_of "$HOOK_OUT")" "absolute path" && ok "worker policy says the advisor reads by absolute path" || no "path guidance missing"
contains "$(context_of "$HOOK_OUT")" "crew-verify.log" && contains "$(context_of "$HOOK_OUT")" "original feature's base" && ok "worker policy names the verify log and the original feature's base" || no "worker policy lacks verify log / base wording" "$(context_of "$HOOK_OUT")"
p="$(context_of "$HOOK_OUT")"
contains "$p" "at most two planned consultations" && contains "$p" "one on the design" && contains "$p" "verification review of your final diff" \
  && ok "worker policy states the two-consultation budget (1.10.3)" || no "worker policy lacks the budget" "$p"
! contains "$p" "two viable approaches" && ! contains "$p" "a nudge once" && contains "$p" "no mid-build nudge" \
  && ok "worker policy drops the two-approaches trigger and the four-file nudge wording" || no "worker policy still has old triggers" "$p"
contains "$p" "<reviewed-commit>..HEAD" && contains "$p" "crew-fix.diff" && contains "$p" "diff -U25 <base>...HEAD" \
  && ok "worker policy: -U25 review diff, fix-diff re-review" || no "worker policy diff wording" "$p"
contains "$p" "when resumed after a review, gets only the fix diff" && ! contains "$p" "or after a resume" \
  && ok "worker policy: a fix diff when resumed after a review (1.11.0)" || no "worker policy resume wording" "$p"
! contains "$p" "absolute-git-dir" && contains "$p" "the directory your worker prompt names" \
  && ok "worker policy defers the diff/log location to the worker prompt (1.11.2)" || no "worker policy still names the git dir" "$p"
contains "$p" "start from the diff" && contains "$p" "run headers and tail" && ok "worker policy tells the advisor to start from the diff and the log's tail" || no "diff-first wording missing" "$p"
contains "$p" "Outside that budget" && contains "$p" "held once" && ok "worker policy: re-review sits outside the budget; full mode promises the hold" || no "budget scope / hold wording" "$p"
FABLE_ADVISOR_ENFORCE=nudge worker_hook subagent-start aw7n "$WK"
p="$(context_of "$HOOK_OUT")"
! contains "$p" "held once" && contains "$p" "no hold at the end in this mode" && ok "ENFORCE=nudge: worker policy does not promise a hold" || no "nudge-mode policy promises a hold" "$p"
FABLE_ADVISOR_SUBAGENT_STOP=0 worker_hook subagent-start aw7s "$WK"
contains "$(context_of "$HOOK_OUT")" "no hold at the end in this mode" && ok "SUBAGENT_STOP=0: worker policy does not promise a hold" || no "SUBAGENT_STOP=0 policy promises a hold" "$HOOK_OUT"
worker_hook subagent-start aw8 Explore
[ -z "$HOOK_OUT" ] && ok "subagent-start is silent for other types" || no "policy injected into Explore"
grep -q "event=subagent-start agent_type=Explore enforced=0" "$FABLE_ADVISOR_HOME/events.log" && ok "subagent-start logs the raw agent_type" || no "agent_type not logged"
FABLE_ADVISOR_ENFORCE=off worker_hook subagent-start aw7 "$WK"
[ -z "$HOOK_OUT" ] && ok "ENFORCE=off: no worker policy" || no "worker policy despite off"

new_worker st1 as1
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE\nbranch: crew/x"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$(jget "$HOOK_OUT" reason)" "edited 4 files since your last advisor consultation" && ok "subagent-stop holds an unreviewed 4-file worker" || no "worker not held" "$HOOK_OUT"
contains "$(jget "$HOOK_OUT" reason)" "absolute path" && ok "hold reason asks for a diff file by absolute path" || no "hold reason lacks path guidance"
r="$(jget "$HOOK_OUT" reason)"
contains "$r" "git -C <worktree> diff -U25" && ! contains "$r" '"$(git' && ! contains "$r" "absolute-git-dir" && contains "$r" "the directory your worker prompt names" && ok "hold reason gives a plain git -C command into the worker prompt's directory, not the git dir" || no "hold reason uses a refused git form or the git dir" "$r"
contains "$r" "crew-verify.log" && ok "hold reason hands the advisor the verify log" || no "hold reason lacks crew-verify.log" "$r"
contains "$r" "original feature's base" && ! contains "$r" "against your base branch" && ok "hold reason diffs against the original feature's base (deep/revision workers)" || no "hold reason base wording" "$r"
contains "$r" "diff -U25 <base>...HEAD" && contains "$r" "crew-review.diff" && ! contains "$r" "crew-fix.diff" \
  && ok "with no earlier review, the hold asks for a full -U25 review" || no "full-review hold wording" "$r"
worker_hook subagent-stop as1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ -z "$HOOK_OUT" ] && ok "the worker hold fires once per prompt" || no "held twice" "$HOOK_OUT"
grep -q "event=subagent-stop-hold" "$FABLE_ADVISOR_HOME/events.log" && ok "events.log records worker holds" || no "worker hold not logged"

new_worker st2 as2
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as2 "$WK" '"stop_hook_active":true'
[ -z "$HOOK_OUT" ] && ok "stop_hook_active: no second hold" || no "held on stop_hook_active"
worker_hook subagent-stop as2 "$WK" "\"stop_hook_active\":false,\"last_assistant_message\":$(json_str "NEEDS-ANSWER
branch: crew/x
question: which?")"
[ -z "$HOOK_OUT" ] && ok "a worker stopping with NEEDS-ANSWER is not held" || no "held a NEEDS-ANSWER" "$HOOK_OUT"
worker_hook subagent-stop as2 "$WK" "\"stop_hook_active\":false,\"last_assistant_message\":$(json_str '```
NEEDS-ANSWER
```')"
[ -z "$HOOK_OUT" ] && ok "NEEDS-ANSWER inside a code fence is recognised" || no "fenced NEEDS-ANSWER held"
in_worker t_tool_use Bash '{"command":"git commit -m wip"}'
printf '{"type":"assistant","isSidechain":true,"message":{"role":"assistant","content":[{"type":"text","text":"NEEDS-ANSWER\\nbranch: crew/x\\nquestion: which?"}]}}\n' >>"$WT"
worker_hook subagent-stop as2 "$WK" '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "without last_assistant_message, NEEDS-ANSWER is read from the worker transcript" || no "fallback missed NEEDS-ANSWER" "$HOOK_OUT"
# 1.11.2: a report sent through SubagentHandback is the worker's report too.
new_worker st2h as2h
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_tool_use SubagentHandback "{\"message\":$(json_str "NEEDS-ANSWER
branch: crew/x
question: which?")}"
worker_hook subagent-stop as2h "$WK" '"stop_hook_active":false,"last_assistant_message":""'
[ -z "$HOOK_OUT" ] && ok "a NEEDS-ANSWER sent as the last SubagentHandback message is not held" || no "held a hand-back NEEDS-ANSWER" "$HOOK_OUT"
printf '{"type":"user","isSidechain":true,"isMeta":true,"message":{"role":"user","content":"[handback-send-enforce] Your report has not been delivered"}}\n' >>"$WT"
worker_hook subagent-stop as2h "$WK" '"stop_hook_active":false,"last_assistant_message":""'
[ -z "$HOOK_OUT" ] && ok "a harness meta row after the hand-back does not drop its NEEDS-ANSWER" || no "meta row reset the hand-back" "$HOOK_OUT"
printf '{"type":"user","isSidechain":true,"isMeta":true,"origin":{"kind":"coordinator"},"message":{"role":"user","content":"The coordinator sent a message while you were working: the answer is A"}}\n' >>"$WT"
in_worker t_edit e.py
worker_hook subagent-stop as2h "$WK" '"stop_hook_active":false,"last_assistant_message":"Finished, report below."'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "a hand-back NEEDS-ANSWER from before the resume does not excuse the next stop" || no "stale hand-back excused a DONE" "$HOOK_OUT"
new_worker st2b as2b
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_tool_use SubagentHandback "{\"message\":$(json_str "NEEDS-ANSWER
question: which?")}"
worker_hook subagent-stop as2b "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE\nbranch: crew/x"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "a plain-text DONE after a hand-back NEEDS-ANSWER is held" || no "older hand-back excused a plain DONE" "$HOOK_OUT"
new_worker st2d as2d
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_tool_use SubagentHandback "{\"message\":$(json_str "DONE
branch: crew/x
advisor: not consulted: none")}"
worker_hook subagent-stop as2d "$WK" '"stop_hook_active":false,"last_assistant_message":""'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "a DONE via SubagentHandback with 4 unreviewed files is still held" || no "hand-back DONE not held" "$HOOK_OUT"

grep -q "event=subagent-stop-pass reason=needs-answer agent=as2" "$FABLE_ADVISOR_HOME/events.log" && ok "worker log lines carry agent=<id>" || no "agent tag missing in worker log"
worker_hook subagent-stop as2 Explore '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "subagent-stop ignores other agent types" || no "held an Explore agent"
FABLE_ADVISOR_SUBAGENT_STOP=0 worker_hook subagent-stop as2 "$WK" '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "SUBAGENT_STOP=0 disables the worker hold" || no "held despite SUBAGENT_STOP=0"
FABLE_ADVISOR_ENFORCE=nudge worker_hook subagent-stop as2 "$WK" '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "ENFORCE=nudge never holds a worker" || no "worker held in nudge mode"

new_worker st3 as3
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_consult
in_worker t_edit e.py
worker_hook subagent-stop as3 "$WK" '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "edits before the worker's consultation are not held" || no "held after a consultation" "$HOOK_OUT"

# 1.10.3: post-review fixes touching 4+ files are held for a fix-diff review,
# not a second full <base>...HEAD review.
t_review() { t_tool_use Agent '{"subagent_type":"fable-advisor:advisor","model":"fable","description":"review","prompt":"Verification review. Diff: /g/crew-review.diff, log: /g/crew-verify.log"}'; }
new_worker st6 as6
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_review
for f in e.py f.py g.py h.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as6 "$WK" '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
! contains "$r" "absolute-git-dir" && contains "$r" "the directory your worker prompt names" && contains "$r" "if it names none" \
  && ok "fix-diff hold defers the diff location to the worker prompt (1.11.2)" || no "fix-diff hold names the git dir" "$r"
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$r" "edited 4 files" && contains "$r" "e.py" && ! contains "$r" "a.py" \
  && ok "post-review fixes on 4+ files are still held once" || no "post-review fixes not held" "$HOOK_OUT"
contains "$r" "diff -U25 <reviewed-commit>..HEAD" && contains "$r" "crew-fix.diff" && ! contains "$r" "diff -U25 <base>...HEAD" \
  && contains "$r" "if you cannot name it" \
  && ok "after a review, the hold accepts a -U25 fix-diff review (full diff only as a fallback)" || no "fix-diff hold wording" "$r"
contains "$r" "the full \`<base>...HEAD\` diff as crew-review.diff instead, with <base> the base your brief names for the review (the original feature's base" \
  && ok "the fix-hold's full-diff fallback names the original feature's base (1.11.0)" || no "fix-hold fallback base wording" "$r"
grep -q "event=subagent-stop-hold files=4 .*agent=as6 kind=fix" "$FABLE_ADVISOR_HOME/events.log" && ok "events.log marks a fix-diff hold kind=fix" || no "hold kind not logged" "$(tail -n 2 "$FABLE_ADVISOR_HOME/events.log")"

new_worker st7 as7
in_worker t_prompt "Build it"
in_worker t_consult
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as7 "$WK" '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
contains "$r" "diff -U25 <base>...HEAD" && ! contains "$r" "crew-fix.diff" \
  && ok "a design consultation (no diff file) is not a review: the hold asks for the full diff" || no "design consult taken as a review" "$r"

# The heuristic is narrow: only the diff files the policy names make a review.
new_worker st9 as9
in_worker t_prompt "Build it"
in_worker t_tool_use Agent '{"subagent_type":"fable-advisor:advisor","model":"fable","description":"design","prompt":"Should I use moment.diff() or a.diff.ts helper? See /w/src/foo.diff"}'
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as9 "$WK" '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
contains "$r" "diff -U25 <base>...HEAD" && ! contains "$r" "crew-fix.diff" \
  && ok "a consultation mentioning other .diff names is not taken for a review" || no "near-miss taken as a review" "$r"

new_worker st10 as10
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_review
REV_ID="$LAST_ID"
in_worker t_denied_result "$REV_ID"
worker_hook subagent-stop as10 "$WK" '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
contains "$r" "diff -U25 <base>...HEAD" && ! contains "$r" "crew-fix.diff" \
  && ok "a denied review dispatch is no review: the hold asks for the full diff" || no "denied review counted" "$HOOK_OUT"

new_worker st11 as11
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_review
in_worker t_consult
for f in e.py f.py g.py h.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as11 "$WK" '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
contains "$r" "crew-fix.diff" && contains "$r" "e.py" && ! contains "$r" "a.py" \
  && ok "review, then a mid-way consultation, then 4 edits: still a fix-diff hold" || no "earlier review forgotten" "$r"

new_worker st8 as8
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_review
for f in e.py f.py g.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as8 "$WK" '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "post-review fixes on 3 files are not held" || no "held a small fix" "$HOOK_OUT"

new_worker st4 as4
in_worker t_prompt "Build it"
for f in a.py b.py; do in_worker t_edit "$f"; done
in_worker t_prompt "Answer: use option A"
for f in c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as4 "$WK" '"stop_hook_active":false'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "the count spans resumes (since last consult, not last prompt)" || no "resume reset the count" "$HOOK_OUT"

new_worker st5 as5
OTHER="$WORK/elsewhere/agent-as5.jsonl"; mkdir -p "$WORK/elsewhere"; : >"$OTHER"
WT="$OTHER"
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop as5 "$WK" "\"stop_hook_active\":false,\"agent_transcript_path\":\"$OTHER\""
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "agent_transcript_path wins over the derived path" || no "agent_transcript_path ignored" "$HOOK_OUT"

# =============================================================================
section "pre-agent (PreToolUse Agent|Task): workers never background a subagent"
# A background subagent's completion notice goes to the top-level session, never
# to the worker that started it, so a worker that backgrounds its advisor and
# ends its turn waiting stalls for good (seen live: 68 minutes).
BG_ADV='"tool_input":{"subagent_type":"fable-advisor:advisor","model":"fable","prompt":"review my diff","description":"r","run_in_background":true}'
is_deny() { [ "$(jget "$1" hookSpecificOutput.hookEventName)" = "PreToolUse" ] && [ "$(jget "$1" hookSpecificOutput.permissionDecision)" = "deny" ]; }

new_transcript pa-policy
worker_hook subagent-start pa0 "$WK"
contains "$(context_of "$HOOK_OUT")" "in the foreground" && contains "$(context_of "$HOOK_OUT")" "run_in_background" \
  && ok "worker policy says to dispatch the advisor in the foreground" || no "foreground rule missing from worker policy" "$HOOK_OUT"

new_worker pa1 pa1
worker_hook pre-agent pa1 "$WK" "\"tool_name\":\"Agent\",$BG_ADV"
is_deny "$HOOK_OUT" && ok "(a) enforced worker's background Agent call is denied" || no "background dispatch not denied" "$HOOK_OUT"
reason="$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)"
contains "$reason" "in the foreground" && contains "$reason" "without run_in_background" && contains "$reason" "[fable-advisor]" \
  && ok "(a) denial gives the foreground reason" || no "denial reason unhelpful" "$reason"
printf '%s' "$HOOK_OUT" | py -c '
import json, sys
d = json.load(sys.stdin)
h = d["hookSpecificOutput"]
assert set(d) == {"hookSpecificOutput"}, d
assert set(h) == {"hookEventName", "permissionDecision", "permissionDecisionReason"}, h
' && ok "(a) denial has exactly the plan gate's PreToolUse shape" || no "denial shape differs" "$HOOK_OUT"
grep -q "event=pre-agent-deny agent=pa1 subagent_type=fable-advisor:advisor" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "events.log records the denial with the worker and subagent type" || no "pre-agent denial not logged"
worker_hook pre-agent pa1 "$WK" '"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"find","description":"x","run_in_background":true}'
is_deny "$HOOK_OUT" && ok "(a) any subagent type the worker backgrounds is denied, not only the advisor" || no "background Explore passed" "$HOOK_OUT"
worker_hook pre-agent pa1 "$WK" '"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"r","run_in_background":"true"}'
is_deny "$HOOK_OUT" && ok "(a) a string \"true\" counts as background" || no "string true passed" "$HOOK_OUT"

worker_hook pre-agent pa1 "$WK" '"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review my diff","description":"r"}'
[ "$HOOK_RC" -eq 0 ] && [ -z "$HOOK_OUT" ] && ok "(b) the same call without run_in_background passes silently" || no "foreground call blocked" "$HOOK_OUT"
worker_hook pre-agent pa1 "$WK" '"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review my diff","run_in_background":false}'
[ -z "$HOOK_OUT" ] && ok "(b) run_in_background: false passes" || no "false blocked" "$HOOK_OUT"
worker_hook pre-agent pa1 "$WK" '"tool_name":"Agent","tool_input":"not a dict"'
[ "$HOOK_RC" -eq 0 ] && [ -z "$HOOK_OUT" ] && ok "(b) malformed tool_input passes (fail open)" || no "malformed tool_input misbehaved" "$HOOK_OUT"

run_hook pre-agent "\"tool_name\":\"Agent\",$BG_ADV"
[ -z "$HOOK_OUT" ] && ok "(c) the main session may background a subagent (control arm)" || no "main session denied" "$HOOK_OUT"
worker_hook pre-agent pa2 general-purpose "\"tool_name\":\"Agent\",$BG_ADV"
[ -z "$HOOK_OUT" ] && ok "(d) a non-worker subagent may background a subagent" || no "general-purpose denied" "$HOOK_OUT"
worker_hook pre-agent pa3 fable-advisor:advisor "\"tool_name\":\"Agent\",$BG_ADV"
[ -z "$HOOK_OUT" ] && ok "(d) the advisor itself is silent" || no "advisor denied" "$HOOK_OUT"
FABLE_ADVISOR_SUBAGENTS=none worker_hook pre-agent pa1 "$WK" "\"tool_name\":\"Agent\",$BG_ADV"
[ -z "$HOOK_OUT" ] && ok "(d) FABLE_ADVISOR_SUBAGENTS=none: no worker, no denial" || no "denied with no enforced workers" "$HOOK_OUT"

FABLE_ADVISOR_ENFORCE=off worker_hook pre-agent pa1 "$WK" "\"tool_name\":\"Agent\",$BG_ADV"
[ -z "$HOOK_OUT" ] && ok "(e) ENFORCE=off: passes" || no "denied despite off" "$HOOK_OUT"
FABLE_ADVISOR_ENFORCE=nudge worker_hook pre-agent pa1 "$WK" "\"tool_name\":\"Agent\",$BG_ADV"
is_deny "$HOOK_OUT" && ok "(e) ENFORCE=nudge still denies: it prevents a hang, not a skipped consultation" || no "nudge mode let a worker stall" "$HOOK_OUT"

worker_hook pre-agent pa1 "$WK" "\"tool_name\":\"Task\",$BG_ADV"
is_deny "$HOOK_OUT" && ok "(f) tool name Task is denied like Agent" || no "Task passed" "$HOOK_OUT"
contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "this Task call" && ok "(f) the reason names the tool that was called" || no "reason names the wrong tool"
worker_hook pre-agent pa1 "$WK" '"tool_name":"Task","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"r"}'
[ -z "$HOOK_OUT" ] && ok "(f) a foreground Task call passes" || no "foreground Task blocked" "$HOOK_OUT"
worker_hook pre-agent pa1 "$WK" '"tool_name":"Bash","tool_input":{"command":"sleep 1","run_in_background":true}'
[ -z "$HOOK_OUT" ] && ok "background Bash is not this hook's business (it does wake the worker)" || no "Bash denied" "$HOOK_OUT"

# The consultation tally is unchanged for the calls that go through.
new_worker pa4 pa4
worker_hook pre-agent pa4 "$WK" '"tool_name":"Agent","tool_use_id":"toolu_pa4","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review","description":"r"}'
worker_hook post-tool pa4 "$WK" '"tool_name":"Agent","tool_use_id":"toolu_pa4","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review","description":"r"}'
grep -q '"last_consult_ts"' "$(wstate pa4)" && ok "post-tool still records a worker's foreground Agent consultation" || no "worker consult not recorded"
new_worker pa7 pa7
worker_hook post-tool pa7 "$WK" "\"tool_name\":\"Agent\",\"tool_use_id\":\"toolu_pa7\",$BG_ADV"
! grep -q '"last_consult_ts"' "$(wstate pa7)" 2>/dev/null && ok "post-tool never records a worker's background dispatch as a consultation" || no "background dispatch recorded for the worker"
contains "$(FABLE_ADVISOR_ENFORCE=nudge py "$BIN/advisor_hooks.py" status </dev/null)" "background gate on" \
  && ok "status reports the background gate as on, nudge mode included" || no "status omits the background gate"
contains "$(FABLE_ADVISOR_SUBAGENTS=none py "$BIN/advisor_hooks.py" status </dev/null)" "background gate off" \
  && ok "status reports the background gate off without enforced workers" || no "background gate shown on with no workers"
new_transcript pa5
run_hook post-tool '"tool_name":"Task","tool_use_id":"toolu_pa5","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review","description":"r","run_in_background":true}'
grep -q '"last_consult_ts"' "$FABLE_ADVISOR_HOME/state/$SID.json" 2>/dev/null && ok "post-tool still records a main-session Task consultation" || no "main Task consult not recorded"

# A dispatch the hook denied never ran, so it must not excuse the worker's review.
new_worker pa6 pa6
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_tool_use Agent '{"subagent_type":"fable-advisor:advisor","model":"fable","prompt":"review my diff","description":"r","run_in_background":true}' toolu_bg6
printf '{"type":"user","isSidechain":true,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_bg6","is_error":true,"content":"PreToolUse:Agent hook denied: [fable-advisor] A worker must dispatch subagents in the foreground"}]}}\n' >>"$WT"
worker_hook subagent-stop pa6 "$WK" '"stop_hook_active":false'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "a denied background dispatch does not count as a consultation" || no "denied dispatch counted as a review" "$HOOK_OUT"
in_worker t_consult
worker_hook subagent-stop pa6 "$WK" '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "the foreground retry does count" || no "foreground retry not counted" "$HOOK_OUT"

HJ="$BIN/../hooks/hooks.json"
py - "$HJ" <<'PYEOF' && ok "hooks.json routes PreToolUse Agent|Task to pre-agent" || no "hooks.json missing the pre-agent entry"
import json, sys
d = json.load(open(sys.argv[1]))
pre = d["hooks"]["PreToolUse"]
hit = [e for e in pre if e.get("matcher") == "Agent|Task"
       and any(h.get("command", "").endswith("hook.sh\" pre-agent") for h in e["hooks"])]
assert hit, pre
PYEOF
if ! grep -q '"hooks"[[:space:]]*:' "$BIN/../.claude-plugin/plugin.json"; then
  ok "plugin.json has no hooks key (hooks/hooks.json is auto-loaded)"
else
  no "plugin.json has a hooks key: the duplicate disables every hook"
fi

# =============================================================================
section "robustness"
HOOK_OUT="$(printf 'not json' | bash "$BIN/hook.sh" prompt 2>/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && [ -z "$HOOK_OUT" ] && ok "garbage stdin: exit 0, no output" || no "garbage stdin misbehaved" "rc=$rc out=$HOOK_OUT"
HOOK_OUT="$(printf '' | bash "$BIN/hook.sh" stop-audit 2>/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && [ -z "$HOOK_OUT" ] && ok "empty stdin: exit 0, no output" || no "empty stdin misbehaved"
T="$WORK/does-not-exist.jsonl"; SID="sid-missing"
run_hook session-start '"source":"resume"'
contains "$(context_of "$HOOK_OUT")" "Advisor policy" && ok "missing transcript still injects the policy" || no "policy missing without transcript"
run_hook stop-audit '"stop_hook_active":false'
[ "$HOOK_RC" -eq 0 ] && [ -z "$HOOK_OUT" ] && ok "missing transcript: stop audit is silent" || no "stop audit misbehaved without transcript"
HOOK_OUT="$(printf '{}' | PATH=/nonexistent /bin/bash "$BIN/hook.sh" prompt 2>/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && [ -z "$HOOK_OUT" ] && ok "no python3 on PATH: wrapper is a silent no-op" || no "wrapper failed without python3" "rc=$rc out=$HOOK_OUT"
HOOK_OUT="$(bash "$BIN/hook.sh" 2>/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && ok "no subcommand: exit 0" || no "usage error is non-zero"
grep -q "event=stop-hold" "$FABLE_ADVISOR_HOME/events.log" && ok "events.log records holds" || no "events.log missing hold"
grep -q "event=plan-gate-deny" "$FABLE_ADVISOR_HOME/events.log" && ok "events.log records denials" || no "events.log missing denial"

# =============================================================================
section "pre-agent (main session): a Fable session gets the advisor one effort level up"
t_run() { printf '{"type":"assistant","message":{"model":"%s","role":"assistant","content":[{"type":"text","text":"hi"}]}}\n{"type":"api-request-blob","message":{"role":"system","output_config":{"effort":"%s"}}}\n' "$1" "$2" >>"$T"; }
ADV_IN='"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","model":"fable","prompt":"review","description":"r"}'
eff_of() { jget "$1" hookSpecificOutput.updatedInput.effort; }

new_transcript fx1; t_run claude-fable-5-1 xhigh
run_hook pre-agent "$ADV_IN"
[ "$(eff_of "$HOOK_OUT")" = "max" ] && ok "Fable session at xhigh: advisor runs at max" || no "xhigh not bumped to max" "$HOOK_OUT"
[ "$(jget "$HOOK_OUT" hookSpecificOutput.updatedInput.prompt)" = "review" ] && [ -z "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" ] \
  && ok "updatedInput keeps the call's fields and sets no permission decision" || no "updatedInput shape wrong" "$HOOK_OUT"
grep -q "event=advisor-effort model=claude-fable-5-1 session=xhigh to=max" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "events.log records the effort bump" || no "effort bump not logged"
t_run claude-fable-5-1 high; run_hook pre-agent "$ADV_IN"
[ "$(eff_of "$HOOK_OUT")" = "xhigh" ] && ok "newest effort wins: high -> xhigh" || no "high not bumped to xhigh" "$HOOK_OUT"
t_run claude-fable-5-1 max; run_hook pre-agent "$ADV_IN"
[ "$(eff_of "$HOOK_OUT")" = "max" ] && ok "session at max: advisor stays at max" || no "max misbehaved" "$HOOK_OUT"
t_run claude-fable-5-1 low; run_hook pre-agent "$ADV_IN"
[ -z "$HOOK_OUT" ] && ok "session at low: frontmatter high is kept (never a downgrade)" || no "low session changed effort" "$HOOK_OUT"
t_run claude-fable-5-1 xhigh
run_hook pre-agent '"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","model":"opus","prompt":"review"}'
[ -z "$HOOK_OUT" ] && ok "the opus retry is left alone" || no "opus retry changed" "$HOOK_OUT"
run_hook pre-agent '"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","model":"fable","prompt":"Health check. Reply ADVISOR OK."}'
[ -z "$HOOK_OUT" ] && ok "health checks are left alone" || no "health check changed" "$HOOK_OUT"
run_hook pre-agent '"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"find"}'
[ -z "$HOOK_OUT" ] && ok "other subagent types are left alone" || no "Explore changed" "$HOOK_OUT"
t_run claude-opus-5-5 xhigh; run_hook pre-agent "$ADV_IN"
[ -z "$HOOK_OUT" ] && ok "after a switch to Opus: no change" || no "non-Fable session changed effort" "$HOOK_OUT"
new_transcript fx2; t_prompt "hi"; run_hook pre-agent "$ADV_IN"
[ "$HOOK_RC" -eq 0 ] && [ -z "$HOOK_OUT" ] && ok "unknown model/effort: fails open" || no "unknown effort misbehaved" "$HOOK_OUT"

# =============================================================================
section "same-tier sessions (1.18.0): Fable and Mythos sessions skip the plan gate and stop audit"
t_model() { printf '{"type":"assistant","message":{"model":"%s","role":"assistant","content":[{"type":"text","text":"hi"}]}}\n' "$1" >>"$T"; }
st_plan() { new_transcript "$1"; [ -n "${2:-}" ] && t_model "$2"; t_prompt "plan it"; t_enter_plan; run_hook plan-gate '"tool_name":"ExitPlanMode"'; }
st_stop() { new_transcript "$1"; [ -n "${2:-}" ] && t_model "$2"; t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py; run_hook stop-audit '"stop_hook_active":false'; }
for m in claude-fable-5-1 claude-mythos-5; do
  st_plan "stp-$m" "$m"
  [ -z "$HOOK_OUT" ] && grep -q "event=plan-gate-skip.*reason=same-tier" "$FABLE_ADVISOR_HOME/events.log" \
    && ok "$m: plan gate skipped and logged" || no "$m plan gate not skipped" "$HOOK_OUT"
  st_stop "sts-$m" "$m"
  [ -z "$HOOK_OUT" ] && grep -q "event=stop-audit-skip.*reason=same-tier" "$FABLE_ADVISOR_HOME/events.log" \
    && ok "$m: stop audit skipped and logged" || no "$m stop audit not skipped" "$HOOK_OUT"
done
new_transcript stz claude-fable-5-1; t_model claude-fable-5-1; t_prompt "hi"; t_edit a.py
: >"$FABLE_ADVISOR_HOME/events.log"; run_hook stop-audit '"stop_hook_active":false'
! grep -q "stop-audit-skip" "$FABLE_ADVISOR_HOME/events.log" && ok "below-threshold Fable stop logs no skip" || no "skip logged below threshold"
for m in claude-opus-5-5 ""; do
  st_plan "stpo-$m" "$m"
  [ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "model '${m:-unknown}': plan gate still denies" || no "plan gate skipped for '$m'" "$HOOK_OUT"
  st_stop "stso-$m" "$m"
  [ -n "$HOOK_OUT" ] && ok "model '${m:-unknown}': stop audit still holds" || no "stop audit skipped for '$m'"
done
FABLE_ADVISOR_PLAN_GATE=1 st_plan stpe claude-fable-5-1
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "explicit PLAN_GATE=1 keeps the gate on for Fable" || no "explicit plan gate ignored" "$HOOK_OUT"
FABLE_ADVISOR_STOP_AUDIT=1 st_stop stse claude-fable-5-1
[ -n "$HOOK_OUT" ] && ok "explicit STOP_AUDIT=1 keeps the audit on for Fable" || no "explicit stop audit ignored"

# 1.18.1 follow-ups
st_edits() { new_transcript "$1"; [ -n "${2:-}" ] && t_model "$2"; t_prompt "go"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py; }
for m in claude-fable-5-1 claude-opus-5-5; do
  st_edits "stn-$m" "$m"; run_hook prompt "\"prompt\":$(json_str "ok carry on")"
  pl="$(contains "$(context_of "$HOOK_OUT")" "distinct files have been edited" && echo yes || echo no)"
  st_edits "stt-$m" "$m"; ctx="$(context_of "$(run_hook session-start '"source":"resume"'; echo "$HOOK_OUT")")"
  tl="$(contains "$ctx" "over the threshold" && echo yes || echo no)"
  tc="$(contains "$ctx" "4 distinct file(s) edited" && echo yes || echo no)"
  if [ "$m" = claude-fable-5-1 ]; then
    [ "$pl" = no ] && [ "$tl" = no ] && [ "$tc" = yes ] && ok "$m: no pending-edits line, no tally consult line, count kept" || no "$m nag on same tier" "$pl $tl $tc"
  else
    [ "$pl" = yes ] && [ "$tl" = yes ] && ok "$m: pending-edits and tally consult lines stay" || no "$m lost its nag" "$pl $tl"
  fi
done
# 1.18.2: STOP_AUDIT=0 turns the audit off but the session is still same-tier: no nag lines
st_edits stz claude-fable-5-1; FABLE_ADVISOR_STOP_AUDIT=0 run_hook prompt "\"prompt\":$(json_str "ok carry on")"
! contains "$(context_of "$HOOK_OUT")" "distinct files have been edited" && ok "STOP_AUDIT=0 on Fable: no pending-edits line" || no "STOP_AUDIT=0 brought the nag back" "$HOOK_OUT"
st_edits stz2 claude-fable-5-1; FABLE_ADVISOR_STOP_AUDIT=0 run_hook session-start '"source":"resume"'
ctx="$(context_of "$HOOK_OUT")"
contains "$ctx" "4 distinct file(s) edited" && ! contains "$ctx" "over the threshold" && ok "STOP_AUDIT=0 on Fable: count kept, no tally consult line" || no "STOP_AUDIT=0 tally nag" "$HOOK_OUT"
st_edits stz4 claude-fable-5-1; FABLE_ADVISOR_STOP_AUDIT=0 run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
fz="$(contains "$(context_of "$HOOK_OUT")" "4 distinct files" && echo yes || echo no)"
st_edits stz4o claude-opus-5-5; FABLE_ADVISOR_STOP_AUDIT=0 run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
oz="$(contains "$(context_of "$HOOK_OUT")" "4 distinct files" && echo yes || echo no)"
[ "$fz" = no ] && [ "$oz" = yes ] && ok "STOP_AUDIT=0: no edit nudge on Fable, still on Opus" || no "STOP_AUDIT=0 edit nudge" "fable=$fz opus=$oz"
st_edits stz5 claude-fable-5-1; FABLE_ADVISOR_STOP_AUDIT=0 FABLE_ADVISOR_EDIT_WATCH=1 run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "EDIT_WATCH=1 on Fable: the edit nudge is forced on" || no "EDIT_WATCH=1 ignored on Fable" "$HOOK_OUT"
st_edits stz6 claude-fable-5-1; FABLE_ADVISOR_ENFORCE=nudge run_hook edit-watch '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
contains "$(context_of "$HOOK_OUT")" "4 distinct files" && ok "nudge mode on Fable: the edit nudge stays" || no "nudge mode lost the edit nudge on Fable" "$HOOK_OUT"
st_edits stz3 claude-fable-5-1; FABLE_ADVISOR_STOP_AUDIT=1 run_hook prompt "\"prompt\":$(json_str "ok carry on")"
contains "$(context_of "$HOOK_OUT")" "distinct files have been edited" && ok "STOP_AUDIT=1 on Fable: the pending-edits line is back" || no "STOP_AUDIT=1 lost the nag" "$HOOK_OUT"
# Decision and plan nudges follow the gates; stalled and review stay.
nudge_on() { new_transcript "$1"; t_model "$2"; run_hook prompt "\"prompt\":$(json_str "$3")"; }
Q_DEC="should we use redis or postgres for the queue?"; Q_PLAN="refactor the auth module into its own package"
for m in claude-fable-5-2 claude-mythos-5-2; do
  nudge_on "snd-$m" "$m" "$Q_DEC"; d="$HOOK_OUT"; nudge_on "snp-$m" "$m" "$Q_PLAN"
  [ -z "$d$HOOK_OUT" ] && ok "$m: no decision or plan nudge" || no "$m still nudged" "$d$HOOK_OUT"
done
nudge_on snr claude-fable-5-2 "review this diff before I merge"
contains "$(context_of "$HOOK_OUT")" "review or second opinion" && ok "Fable: a review request is still nudged" || no "review nudge lost on Fable" "$HOOK_OUT"
nudge_on sns claude-fable-5-2 "still broken, same error"
contains "$(context_of "$HOOK_OUT")" "stalled fix" && ok "Fable: a stalled fix is still nudged" || no "stalled nudge lost on Fable" "$HOOK_OUT"
nudge_on snm1 claude-fable-5-2 "should we review this diff again?"
contains "$(context_of "$HOOK_OUT")" "review or second opinion" && ok "Fable: a decision prompt that also asks for a review gets the review nudge" || no "decision+review on Fable" "$HOOK_OUT"
nudge_on snm2 claude-fable-5-2 "still broken, should we rewrite it?"
contains "$(context_of "$HOOK_OUT")" "stalled fix" && ok "Fable: a decision prompt about a stalled fix gets the stalled nudge" || no "decision+stalled on Fable" "$HOOK_OUT"
nudge_on snm3 claude-fable-5-2 "should we refactor the auth module?"
[ -z "$HOOK_OUT" ] && ok "Fable: a decision and planning prompt gets no nudge" || no "decision+plan on Fable" "$HOOK_OUT"
run_hook status ''
contains "$HOOK_OUT" "prompt nudges on for stalled fixes and reviews only" && ok "status on Fable says which nudges are left" || no "status nudges on Fable" "$HOOK_OUT"
nudge_on sno claude-opus-5-6 "$Q_DEC"
contains "$(context_of "$HOOK_OUT")" "decision between options" && ok "Opus: the decision nudge stays" || no "decision nudge lost on Opus" "$HOOK_OUT"
FABLE_ADVISOR_PROMPT_NUDGE=1 nudge_on sn1 claude-fable-5-2 "$Q_DEC"
contains "$(context_of "$HOOK_OUT")" "decision between options" && ok "PROMPT_NUDGE=1 on Fable: the decision nudge is back" || no "PROMPT_NUDGE=1 ignored" "$HOOK_OUT"
FABLE_ADVISOR_ENFORCE=nudge nudge_on snn claude-fable-5-2 "$Q_DEC"
contains "$(context_of "$HOOK_OUT")" "decision between options" && ok "nudge mode on Fable: the decision nudge stays" || no "nudge mode lost it" "$HOOK_OUT"
new_transcript stnu; t_model claude-fable-5-1; t_prompt "plan it"; t_enter_plan
FABLE_ADVISOR_ENFORCE=nudge run_hook plan-gate '"tool_name":"ExitPlanMode"'
contains "$(context_of "$HOOK_OUT")" "has not been reviewed" && ok "nudge mode on Fable: the plan nudge is still emitted" || no "nudge lost on Fable" "$HOOK_OUT"
new_transcript std; t_model claude-fable-5-1
run_hook status ''
contains "$HOOK_OUT" "plan gate skipped" && contains "$HOOK_OUT" "stop audit skipped" && ok "status on a Fable session says the gates are skipped" || no "status text on Fable" "$HOOK_OUT"
new_transcript std2; t_model claude-opus-5-5
run_hook status ''
contains "$HOOK_OUT" "plan gate on" && contains "$HOOK_OUT" "stop audit on at 4" && ok "status on an Opus session keeps the gates on" || no "status text on Opus" "$HOOK_OUT"
new_transcript std3; run_hook session-start '"source":"startup"'
contains "$(context_of "$HOOK_OUT")" "skipped on Fable/Mythos" && ok "startup policy header says the gates skip Fable/Mythos sessions" || no "startup header text" "$HOOK_OUT"
FABLE_ADVISOR_PLAN_GATE=1 run_hook session-start '"source":"startup"'
! contains "$(context_of "$HOOK_OUT")" "plan gate on (skipped" && ok "explicit PLAN_GATE=1: the startup header does not claim a skip" || no "header claims skip despite explicit env"
new_transcript stsc; t_model claude-opus-5-5
printf '{"type":"assistant","isSidechain":true,"message":{"model":"claude-fable-5-1","role":"assistant","content":[{"type":"text","text":"x"}]}}\n' >>"$T"
t_prompt "plan it"; t_enter_plan; run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" = "deny" ] && ok "a sidechain Fable row does not make an Opus session read as Fable" || no "sidechain row leaked" "$HOOK_OUT"

# =============================================================================
section "async consultations (1.14.0): a launched advisor counts once its verdict is back"
# Live on Claude Code 2.1.341 every Agent call returns at once with
# {"isAsync":true,"status":"async_launched","agentId":...}; the verdict comes
# later, and the advisor's own SubagentStop carries agent_id == that agentId.
adv_async() {
  # adv_async <agentId> [subagent_type]: PostToolUse fields of an async dispatch
  printf '"tool_name":"Agent","tool_use_id":"toolu_%s","tool_input":{"subagent_type":"%s","model":"fable","prompt":"Critique this plan","description":"consult"},"tool_response":{"isAsync":true,"status":"async_launched","agentId":"%s","outputFile":"/tmp/x.output"}' "$1" "${2:-fable-advisor:advisor}" "$1"
}
adv_done() { run_hook subagent-stop "\"agent_id\":\"$1\",\"agent_type\":\"${2:-fable-advisor:advisor}\",\"stop_hook_active\":false,\"last_assistant_message\":\"MODEL: Fable\""; }
now_epoch() { py -c 'import sys, time; print(time.time() + float(sys.argv[1]))' "${1:-0}"; }
now_iso() { py -c 'import time; print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))'; }
is_plan_deny() { [ "$(jget "$1" hookSpecificOutput.permissionDecision)" = "deny" ]; }
# put_pending <agentId> <scope key> <age offset in seconds> [tool_use_id]: a pending file as post-tool writes it
put_pending() { printf '{"agentId":"%s","key":"%s","ts":%s,"tool_use_id":"%s"}' "$1" "$2" "$(now_epoch "$3")" "${4:-}" >"$FABLE_ADVISOR_HOME/state/$SID.pending.$1.json"; }
# t_consult_as <agentId> [subagent_type]: the transcript row of adv_async's dispatch (same tool_use_id)
t_consult_as() { t_tool_use Agent "{\"subagent_type\":\"${2:-fable-advisor:advisor}\",\"model\":\"fable\",\"description\":\"consult\",\"prompt\":\"Critique this plan: ...\"}" "toolu_$1"; }
t_notify() { t_prompt "<task-notification><task-id>$1</task-id><status>completed</status></task-notification>"; }
# The wait rule, word for word as feature-crew's -code workers carry it.
read -r -d '' ASYNC_WAIT_TEXT <<'TXT' || true
Agent dispatches return async_launched: the advisor's verdict arrives later as a task-notification that wakes you. Do not poll or sleep for it. If you need the verdict before going on, end your turn with the single line `WAITING-ADVISOR <agentId>` and continue when the notification arrives.
TXT
ASYNC_TEXT="$ASYNC_WAIT_TEXT Never report DONE or NEEDS-ANSWER, or act on a consultation, before its verdict arrives."

new_transcript ac1
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aA1)"
t_consult_as aA1  # the transcript shows the dispatch row at launch
[ -f "$FABLE_ADVISOR_HOME/state/$SID.pending.aA1.json" ] && ! grep -q '"pending"' "$FABLE_ADVISOR_HOME/state/$SID.json" && grep -q "event=consult-recorded" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "AC1 an async dispatch is recorded as a consultation and pending in a file of its own" || no "async dispatch not pending" "$(ls "$FABLE_ADVISOR_HOME/state")"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
r="$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)"
is_plan_deny "$HOOK_OUT" && contains "$r" "verdict has not arrived" \
  && ok "AC1 plan gate denies ExitPlanMode while the launched advisor has no verdict" || no "plan gate passed before the verdict" "$HOOK_OUT"
contains "$r" "$ASYNC_WAIT_TEXT Do not call ExitPlanMode again before its verdict arrives." && contains "$r" "call ExitPlanMode again" && contains "$r" "word for word" \
  && ok "AC1 the wait denial gives the WAITING-ADVISOR rule word for word and asks to relay the verdict" || no "wait denial wording" "$r"
! contains "$r" "Poll" && contains "$r" "aA1" && ok "AC1 the wait denial names the pending agentId and never mentions Poll" || no "wait denial mentions Poll or lacks the id" "$r"
contains "$r" "end your turn" && ! contains "$r" "releases by itself" \
  && ok "AC1 the wait denial says to end the turn and does not advertise the two-denial release" || no "wait denial invites a retry" "$r"
grep -q "event=plan-gate-wait .*pending=aA1" "$FABLE_ADVISOR_HOME/events.log" && ok "AC1 events.log records plan-gate-wait" || no "plan-gate-wait not logged"
adv_done aA1
[ -z "$HOOK_OUT" ] && [ -f "$FABLE_ADVISOR_HOME/state/$SID.done.aA1.json" ] \
  && ok "AC1 the advisor's SubagentStop writes a completion marker, silently" || no "no completion marker" "$HOOK_OUT"
grep -q "event=consult-done agent=aA1" "$FABLE_ADVISOR_HOME/events.log" && ok "AC1 events.log records consult-done" || no "consult-done not logged"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "AC1 once the verdict is back the plan gate passes" || no "gate stayed shut after the verdict" "$HOOK_OUT"

new_transcript ac1b
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aB1)"; t_consult_as aB1
t_exit_plan; t_denied_result "$LAST_ID"; t_exit_plan; t_denied_result "$LAST_ID"
run_hook plan-gate '"tool_name":"ExitPlanMode","tool_use_id":"toolu_current"'
is_plan_deny "$HOOK_OUT" && contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "verdict has not arrived" \
  && ok "AC1 retrying cannot reach the two-denial release while a verdict is pending" || no "retries released the gate before the verdict" "$HOOK_OUT"
t_exit_plan; t_denied_result "$LAST_ID"
run_hook plan-gate '"tool_name":"ExitPlanMode","tool_use_id":"toolu_current"'
is_plan_deny "$HOOK_OUT" && ok "AC1 ... nor after a third denial" || no "third retry released the gate" "$HOOK_OUT"
adv_done aB1
run_hook plan-gate '"tool_name":"ExitPlanMode","tool_use_id":"toolu_current"'
[ -z "$HOOK_OUT" ] && ok "AC1 ... and the verdict opens it" || no "gate shut after the verdict" "$HOOK_OUT"
new_transcript ac1c
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aB2)"; t_consult_as aB2
FABLE_ADVISOR_ENFORCE=nudge run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecision)" ] && contains "$(context_of "$HOOK_OUT")" "verdict has not arrived" \
  && ok "AC1 ENFORCE=nudge: the wait is context only" || no "nudge mode wait misbehaved" "$HOOK_OUT"
new_transcript ac1d
put_pending aPre "$SID" -60
t_prompt "plan it"
printf '{"type":"assistant","timestamp":"%s","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_ep","name":"EnterPlanMode","input":{}}]}}\n' "$(now_iso)" >>"$T"
t_consult
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "AC1 a consultation still running from before the planning episode does not hold it" || no "pre-episode pending blocked the gate" "$HOOK_OUT"
new_transcript ac1e
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aSec security-advisor:reviewer)"; t_consult_as aSec security-advisor:reviewer
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && ok "AC1 an async security-advisor review is awaited too" || no "security review not awaited" "$HOOK_OUT"
adv_done aSec security-advisor:reviewer
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "AC1 the security reviewer's SubagentStop releases it" || no "security reviewer marker ignored" "$HOOK_OUT"
new_transcript ac1f
FABLE_ADVISOR_ENFORCE=nudge adv_done aN1
FABLE_ADVISOR_SUBAGENT_STOP=0 adv_done aN2
[ -f "$FABLE_ADVISOR_HOME/state/$SID.done.aN1.json" ] && [ -f "$FABLE_ADVISOR_HOME/state/$SID.done.aN2.json" ] \
  && ok "AC1 the marker is written in nudge mode and with the worker hold off" || no "marker skipped by an early return"
FABLE_ADVISOR_ENFORCE=off adv_done aN3
[ ! -f "$FABLE_ADVISOR_HOME/state/$SID.done.aN3.json" ] && ! grep -q "event=consult-done agent=aN3" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "AC1 ENFORCE=off writes no marker (off silences every hook)" || no "marker written in off mode"
new_transcript ac1g
t_prompt "plan it"
printf '{"type":"assistant","timestamp":"%s","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_ep","name":"EnterPlanMode","input":{}}]}}\n' "$(now_iso)" >>"$T"
run_hook post-tool "$(adv_async aT1)"; t_consult_as aT1
run_hook post-tool "$(adv_async aT2 security-advisor:reviewer)"; t_consult_as aT2 security-advisor:reviewer
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && ok "AC1 a launch after a timed episode start is awaited" || no "timed episode start let a later launch through" "$HOOK_OUT"
adv_done aT1
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && grep -q "event=plan-gate-wait .*pending=aT2$" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "AC1 with two launched, one verdict back is not enough" || no "second pending entry lost" "$HOOK_OUT"
adv_done agent-aT2 security-advisor:reviewer
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "AC1 both back (one id reported with an agent- prefix): the gate passes" || no "prefixed agent_id not matched" "$HOOK_OUT"
new_transcript ac1h
t_prompt "plan it"; t_enter_plan
run_hook post-tool '"tool_name":"Task","tool_use_id":"toolu_tk","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"Critique","description":"c"},"tool_response":{"isAsync":true,"status":"async_launched","agentId":"aK1"}'
t_tool_use Task '{"subagent_type":"fable-advisor:advisor","prompt":"Critique"}'
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && ok "AC1 an async dispatch under the Task name is awaited too" || no "async Task dispatch not pending" "$HOOK_OUT"

new_worker acw asw1
t_prompt "dispatch a worker"
in_worker t_prompt "Build it"
worker_hook post-tool asw1 "$WK" "$(adv_async aW1)"
in_worker t_consult_as aW1
grep -q "\"key\": \"$SID--asw1\"" "$FABLE_ADVISOR_HOME/state/$SID.pending.aW1.json" && ! grep -q '"pending"' "$(wstate asw1)" \
  && ok "AC2 a worker's async dispatch is pending with the worker's own scope key" || no "worker pending stored in the wrong state" "$(cat "$FABLE_ADVISOR_HOME/state/$SID.pending.aW1.json" 2>/dev/null)"
worker_hook subagent-stop asw1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE\nbranch: crew/x"'
r="$(jget "$HOOK_OUT" reason)"
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$r" "verdict has not arrived" \
  && ok "AC2 an enforced worker is held while its advisor has no verdict (no edits needed)" || no "worker DONE passed before the verdict" "$HOOK_OUT"
contains "$r" "$ASYNC_TEXT" && contains "$r" "advisor: line" && contains "$r" "aW1" && ! contains "$r" "Poll" \
  && ok "AC2 the hold gives the WAITING-ADVISOR rule word for word and asks to quote the verdict in the advisor: line" || no "worker wait wording" "$r"
grep -q "event=subagent-stop-wait .*agent=asw1" "$FABLE_ADVISOR_HOME/events.log" && ok "AC2 events.log records subagent-stop-wait" || no "subagent-stop-wait not logged"
worker_hook subagent-stop asw1 "$WK" "\"stop_hook_active\":false,\"last_assistant_message\":$(json_str "NEEDS-ANSWER
question: which?")"
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "AC2 a NEEDS-ANSWER is held too while the verdict is out" || no "NEEDS-ANSWER passed before the verdict" "$HOOK_OUT"
worker_hook subagent-stop asw1 "$WK" '"stop_hook_active":true,"last_assistant_message":"Waiting for the verdict.\nWAITING-ADVISOR aW1"'
[ -z "$HOOK_OUT" ] && ok "AC2 answering the hold with WAITING-ADVISOR passes (stop_hook_active)" || no "WAITING-ADVISOR answer held" "$HOOK_OUT"
worker_hook subagent-stop asw1 "$WK" '"stop_hook_active":false,"last_assistant_message":"WAITING-ADVISOR aW1"'
[ -z "$HOOK_OUT" ] && grep -q "event=subagent-stop-pass reason=waiting-advisor agent=asw1" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "AC2 a worker that ends its turn with WAITING-ADVISOR on its own is not held: it is not a report" || no "WAITING-ADVISOR treated as a report" "$HOOK_OUT"
adv_done aW1
worker_hook subagent-stop asw1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE\nbranch: crew/x"'
[ -z "$HOOK_OUT" ] && ok "AC2 the worker is released once the advisor's SubagentStop marker exists" || no "worker still held after the verdict" "$HOOK_OUT"
# The whole async round with a change set: review launched, WAITING-ADVISOR,
# notification turn, then the real DONE.
new_worker acw2 asw2
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook post-tool asw2 "$WK" "$(adv_async aW2)"; in_worker t_consult_as aW2
worker_hook subagent-stop asw2 "$WK" '"stop_hook_active":false,"last_assistant_message":"WAITING-ADVISOR aW2"'
[ -z "$HOOK_OUT" ] || no "WAITING-ADVISOR held in the full round" "$HOOK_OUT"
adv_done aW2
in_worker t_notify aW2
worker_hook subagent-stop asw2 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE\nadvisor: reviewed"'
[ -z "$HOOK_OUT" ] && ok "AC2 after the marker, the real DONE of a 4-file worker whose review came back is not held" || no "reviewed worker held after the verdict" "$HOOK_OUT"
new_worker acw3 asw3
in_worker t_prompt "Build it"
worker_hook post-tool asw3 "$WK" "$(adv_async aW3)"; in_worker t_consult_as aW3
worker_hook post-tool asw3 "$WK" '"tool_name":"TaskStop","tool_input":{"task_id":"aW3"},"tool_response":{"message":"Successfully stopped task: aW3 (consult)","task_id":"aW3"}'
grep -q "event=consult-cancelled agent=aW3" "$FABLE_ADVISOR_HOME/events.log" || no "worker TaskStop not logged"
worker_hook subagent-stop asw3 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ -z "$HOOK_OUT" ] && ok "AC3 a worker's TaskStop of its pending advisor releases its hold" || no "worker TaskStop did not clear pending" "$HOOK_OUT"

new_transcript ac3
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aC1)"; t_consult_as aC1
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"other"},"tool_response":{"message":"Successfully stopped task: other (x)","task_id":"other"}'
! grep -q "event=consult-cancelled agent=other" "$FABLE_ADVISOR_HOME/events.log" && ok "AC3 stopping another task cancels nothing" || no "unrelated TaskStop logged"
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aC1"},"tool_response":{"message":"Successfully stopped task: aC1 (consult)","task_id":"aC1"}'
[ -z "$HOOK_OUT" ] && grep -q "event=consult-cancelled agent=aC1" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "AC3 TaskStop of a pending advisor logs consult-cancelled" || no "consult-cancelled not logged" "$HOOK_OUT"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
r="$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)"
is_plan_deny "$HOOK_OUT" && contains "$r" "has not been reviewed" && ! contains "$r" "verdict has not arrived" \
  && ok "AC3 a stopped advisor no longer holds the gate as pending and does not count as the plan's review" || no "cancelled consult counted or still pending" "$HOOK_OUT"
grep -q "event=consult-void .*cancelled=toolu_aC1" "$FABLE_ADVISOR_HOME/events.log" && ok "AC3 events.log records the cancelled consult as consult-void" || no "consult-void not logged"
new_worker acw5 asw5
in_worker t_prompt "Build it"
worker_hook post-tool asw5 "$WK" "$(adv_async aW5)"; in_worker t_consult_as aW5
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aW5"},"tool_response":{"message":"Successfully stopped task: aW5 (consult)","task_id":"aW5"}'
grep -q "event=consult-cancelled agent=aW5" "$FABLE_ADVISOR_HOME/events.log" && ok "AC3 the main session's TaskStop of a worker's advisor logs consult-cancelled" || no "cross-scope TaskStop not logged"
worker_hook subagent-stop asw5 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ -z "$HOOK_OUT" ] && ok "AC3 ... and releases the worker's hold" || no "worker still held after the main session stopped its advisor" "$HOOK_OUT"
new_transcript ac3b
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aX1)"; run_hook post-tool "$(adv_async agent-aX2)"; t_consult_as aX1; t_consult_as agent-aX2
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"agent-aX1"}'
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aX2"}'
grep -q "event=consult-cancelled agent=agent-aX1" "$FABLE_ADVISOR_HOME/events.log" && grep -q "event=consult-cancelled agent=aX2" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "AC3 TaskStop ids match with or without the agent- prefix, either way round" || no "prefixed TaskStop id not matched" "$(grep consult-cancelled "$FABLE_ADVISOR_HOME/events.log")"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "has not been reviewed" \
  && ok "AC3 both stopped (prefixed and unprefixed): neither counts, the plan is unreviewed" || no "prefixed stop misread" "$HOOK_OUT"
new_worker acw8 asw8
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook post-tool asw8 "$WK" "$(adv_async aW8)"; in_worker t_consult_as aW8
worker_hook post-tool asw8 "$WK" '"tool_name":"TaskStop","tool_input":{"task_id":"aW8"}'
worker_hook subagent-stop asw8 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$(jget "$HOOK_OUT" reason)" "edited 4 files" \
  && ok "AC3 a worker's cancelled review does not excuse its 4-file hold" || no "cancelled review excused the worker" "$HOOK_OUT"
new_transcript ac3c
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aC9)"; t_consult_as aC9
adv_done aC9
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aC9"}'
! grep -q "event=consult-cancelled agent=aC9" "$FABLE_ADVISOR_HOME/events.log" && ok "AC3 a TaskStop after the verdict cancels nothing" || no "finished consult re-marked as cancelled"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "AC3 ... and the finished consult still counts" || no "finished consult voided by a late TaskStop" "$HOOK_OUT"
py - "$HJ" <<'PYEOF' && ok "AC3 hooks.json routes PostToolUse TaskStop to post-tool" || no "hooks.json PostToolUse matcher lacks TaskStop"
import json, sys
d = json.load(open(sys.argv[1]))
post = d["hooks"]["PostToolUse"]
assert any("TaskStop" in e.get("matcher", "").split("|")
           and any(h.get("command", "").endswith("hook.sh\" post-tool") for h in e["hooks"]) for e in post), post
PYEOF

new_transcript ac4
put_pending aOld "$SID" -1860 toolu_aOld
t_prompt "plan it"; t_enter_plan; t_consult_as aOld
run_hook plan-gate '"tool_name":"ExitPlanMode"'
r="$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)"
is_plan_deny "$HOOK_OUT" && contains "$r" "has not been reviewed" && ! contains "$r" "verdict has not arrived" \
  && ok "AC4 a consultation pending for over 30 minutes no longer blocks as pending, and does not count either" || no "expired consult blocked or counted" "$HOOK_OUT"
grep -q "event=consult-void .*expired=toolu_aOld" "$FABLE_ADVISOR_HOME/events.log" && ok "AC4 events.log records the expired consult as consult-void" || no "expired consult not logged"
put_pending aYoung "$SID" -1740 toolu_aYoung; t_consult_as aYoung
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "verdict has not arrived" \
  && ok "AC4 one 29 minutes old still blocks as pending" || no "29-minute pending ignored" "$HOOK_OUT"
new_worker acw4 asw4
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_consult_as aOldW
put_pending aOldW "$SID--asw4" -1860 toolu_aOldW
worker_hook subagent-stop asw4 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
r="$(jget "$HOOK_OUT" reason)"
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$r" "edited 4 files" && ! contains "$r" "verdict has not arrived" \
  && ok "AC4 an expired review neither holds a worker as pending nor excuses its 4-file hold" || no "expired review mishandled for the worker" "$HOOK_OUT"

new_worker acn asn1
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop asn1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] || no "notification test: first hold missing" "$HOOK_OUT"
in_worker t_notify someTask
in_worker t_edit e.py
worker_hook subagent-stop asn1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ -z "$HOOK_OUT" ] && ok "a task-notification turn does not re-arm the worker's once-per-prompt hold" || no "hold re-fired after a notification turn" "$HOOK_OUT"

# Review round 3: the wait hold also binds under stop_hook_active, and
# WAITING-ADVISOR passes only as a bare wait with something left to wake it.
t_wait_denied() { printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"%s","is_error":true,"content":"PreToolUse:ExitPlanMode hook denied: [fable-advisor] The advisor'"'"'s verdict has not arrived yet (pending agentId: x)."}]}}\n' "$1" >>"$T"; }
new_worker acx asx1
in_worker t_prompt "Build it"
worker_hook post-tool asx1 "$WK" "$(adv_async aX5)"; in_worker t_consult_as aX5
worker_hook subagent-stop asx1 "$WK" '"stop_hook_active":true,"last_assistant_message":"DONE\nbranch: crew/x"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$(jget "$HOOK_OUT" reason)" "verdict has not arrived" \
  && ok "R3 a DONE right after a hold (stop_hook_active) is still held while the verdict is out" || no "DONE under stop_hook_active passed before the verdict" "$HOOK_OUT"
worker_hook subagent-stop asx1 "$WK" "\"stop_hook_active\":false,\"last_assistant_message\":$(json_str "DONE
branch: crew/x
WAITING-ADVISOR aX5")"
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "R3 a DONE block ending in WAITING-ADVISOR is a report, held while pending" || no "DONE with a trailing marker passed" "$HOOK_OUT"
worker_hook subagent-stop asx1 "$WK" "\"stop_hook_active\":false,\"last_assistant_message\":$(json_str "Review launched; waiting for its verdict.
WAITING-ADVISOR aX5")"
[ -z "$HOOK_OUT" ] && ok "R3 a multi-line wait message ending in WAITING-ADVISOR passes (stop_hook_active false)" || no "multi-line wait held" "$HOOK_OUT"
worker_hook subagent-stop asx1 "$WK" "\"stop_hook_active\":false,\"last_assistant_message\":$(json_str '```
WAITING-ADVISOR aX5
```')"
[ -z "$HOOK_OUT" ] && ok "R3 a fenced WAITING-ADVISOR line passes" || no "fenced marker held" "$HOOK_OUT"
adv_done aX5
worker_hook subagent-stop asx1 "$WK" '"stop_hook_active":false,"last_assistant_message":"WAITING-ADVISOR aX5"'
[ -z "$HOOK_OUT" ] && ok "R3 WAITING-ADVISOR after the verdict landed passes (its notification may still be queued)" || no "wait for a finished consult held" "$HOOK_OUT"
new_worker acy asy1
in_worker t_prompt "Build it"
worker_hook subagent-stop asy1 "$WK" '"stop_hook_active":false,"last_assistant_message":"WAITING-ADVISOR aNone"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$(jget "$HOOK_OUT" reason)" "no notification will wake you" \
  && ok "R3 WAITING-ADVISOR with nothing pending is held: nothing would wake the worker" || no "parked worker with nothing pending" "$HOOK_OUT"
worker_hook subagent-stop asy1 "$WK" '"stop_hook_active":true,"last_assistant_message":"WAITING-ADVISOR aNone"'
[ -z "$HOOK_OUT" ] && ok "R3 ... once (stop_hook_active passes)" || no "nothing-pending hold looped" "$HOOK_OUT"
worker_hook post-tool asy1 "$WK" "$(adv_async aY1)"; in_worker t_consult_as aY1
worker_hook post-tool asy1 "$WK" '"tool_name":"TaskStop","tool_input":{"task_id":"aY1"}'
worker_hook subagent-stop asy1 "$WK" '"stop_hook_active":false,"last_assistant_message":"WAITING-ADVISOR aY1"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "R3 WAITING-ADVISOR for a cancelled consult is held too" || no "wait on a cancelled consult passed" "$HOOK_OUT"
new_worker ace ase1
in_worker t_prompt "Build it"
worker_hook post-tool ase1 "$WK" "$(adv_async aX6)"; in_worker t_consult_as aX6
worker_hook subagent-stop ase1 "$WK" '"stop_hook_active":true,"last_assistant_message":"WAITING-ADVISOR aX6"'
[ -z "$HOOK_OUT" ] && ok "R3 right after a hold (stop_hook_active), a bare WAITING-ADVISOR gets through while pending" || no "escape path blocked" "$HOOK_OUT"
# A finished consult whose notification was already delivered wakes nobody.
# Live (2.1.341) a mid-turn delivery is an attachment row (queued_command)
# whose prompt carries <task-id>agentId</task-id>.
new_worker acf asf1
in_worker t_prompt "Build it"
worker_hook post-tool asf1 "$WK" "$(adv_async aD1)"; in_worker t_consult_as aD1
adv_done aD1
printf '{"type":"attachment","isSidechain":true,"attachment":{"type":"queued_command","prompt":"<task-notification>\\n<task-id>aD1</task-id>\\n<status>completed</status>"}}\n' >>"$WT"
worker_hook post-tool asf1 "$WK" "$(adv_async aR1)"; in_worker t_consult_as aR1
worker_hook post-tool asf1 "$WK" '"tool_name":"TaskStop","tool_input":{"task_id":"aR1"}'
worker_hook subagent-stop asf1 "$WK" '"stop_hook_active":false,"last_assistant_message":"WAITING-ADVISOR aR1"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && contains "$(jget "$HOOK_OUT" reason)" "no notification will wake you" \
  && ok "R3 a design consult whose notification already arrived does not let a wait on a cancelled review park the worker" || no "delivered notification still counted as a wake-up" "$HOOK_OUT"
# The wait hold is capped: after 3 holds for the same pending consult the
# stop goes through (the orchestrator then sees no verdict in the report).
new_worker acc asc1
in_worker t_prompt "Build it"
worker_hook post-tool asc1 "$WK" "$(adv_async aCap)"; in_worker t_consult_as aCap
held=0
for i in 1 2 3; do
  worker_hook subagent-stop asc1 "$WK" '"stop_hook_active":true,"last_assistant_message":"DONE"'
  [ "$(jget "$HOOK_OUT" decision)" = "block" ] && held=$((held + 1))
done
[ "$held" = 3 ] && ok "CAP the first 3 stops are held while the verdict is out" || no "only $held of 3 stops held"
worker_hook subagent-stop asc1 "$WK" '"stop_hook_active":true,"last_assistant_message":"DONE"'
[ -z "$HOOK_OUT" ] && grep -q "event=subagent-stop-wait-cap .*agent=asc1 .*pending=aCap" "$FABLE_ADVISOR_HOME/events.log" \
  && ok "CAP the 4th stop goes through and logs subagent-stop-wait-cap" || no "wait hold not capped" "$HOOK_OUT"
grep -q '"n": 3' "$FABLE_ADVISOR_HOME/state/$SID.waits.aCap.json" && ! grep -q '"n"' "$(wstate asc1)" 2>/dev/null \
  && ok "CAP the count lives in its own per-consult file, not in the shared state file" || no "cap count stored wrong" "$(cat "$FABLE_ADVISOR_HOME/state/$SID.waits.aCap.json" 2>/dev/null)"
worker_hook post-tool asc1 "$WK" "$(adv_async aCap2)"; in_worker t_consult_as aCap2
worker_hook subagent-stop asc1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "CAP a newly launched consult gets holds of its own" || no "new consult inherited the cap" "$HOOK_OUT"
new_worker acz asz1
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop asz1 "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
contains "$(jget "$HOOK_OUT" reason)" "$ASYNC_TEXT" && ok "R3 the 4-file hold carries the wait rule for the review it asks for" || no "edit hold lacks the wait rule" "$(jget "$HOOK_OUT" reason)"

new_transcript ag1
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aG1)"; t_consult_as aG1
t_exit_plan; t_wait_denied "$LAST_ID"; t_exit_plan; t_wait_denied "$LAST_ID"
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aG1"}'
run_hook plan-gate '"tool_name":"ExitPlanMode","tool_use_id":"toolu_current"'
is_plan_deny "$HOOK_OUT" && contains "$(jget "$HOOK_OUT" hookSpecificOutput.permissionDecisionReason)" "has not been reviewed" \
  && ok "R3 wait denials do not count toward the two-denial release" || no "wait denials used up the release" "$HOOK_OUT"
new_transcript ah1
t_prompt "plan it"; t_enter_plan
run_hook post-tool "$(adv_async aH1)"; t_consult_as aH1
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aH1"}'
adv_done aH1
grep -q '"how": "cancelled"' "$FABLE_ADVISOR_HOME/state/$SID.done.aH1.json" && ok "R3 a SubagentStop after a TaskStop keeps the cancelled marker" || no "cancelled marker overwritten" "$(cat "$FABLE_ADVISOR_HOME/state/$SID.done.aH1.json")"
new_transcript ai1
put_pending aNoId "$SID" -60
t_prompt "plan it"; t_enter_plan; t_consult
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aNoId"}'
run_hook plan-gate '"tool_name":"ExitPlanMode"'
grep -q "event=consult-void .*cancelled=-" "$FABLE_ADVISOR_HOME/events.log" && ok "R3 a cancelled consult with no tool_use_id is still logged as consult-void" || no "id-less void consult not logged"
new_transcript aj1
t_prompt "plan it"; t_enter_plan; t_consult
run_hook post-tool '"tool_name":"Agent","tool_use_id":"toolu_fgJ","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"Critique","description":"c"}'
run_hook post-tool "$(adv_async aJ1)"; t_consult_as aJ1
run_hook post-tool '"tool_name":"TaskStop","tool_input":{"task_id":"aJ1"}'
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "R3 a void latest consult does not hide an earlier real one in the episode" || no "earlier real consult lost" "$HOOK_OUT"

# Pending files are session-wide; only the dispatcher's own scope waits on one.
new_worker acs as1x
put_pending aMainX "$SID" -60; put_pending aOtherW "$SID--as2x" -60
in_worker t_prompt "Build it"; in_worker t_consult
worker_hook subagent-stop as1x "$WK" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ -z "$HOOK_OUT" ] && ok "scope: the main session's and another worker's pending consults do not hold this worker" || no "foreign pending held the worker" "$HOOK_OUT"
t_prompt "plan it"; t_enter_plan; t_consult
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && ok "scope: the session's own pending consult still holds its plan gate" || no "own pending ignored" "$HOOK_OUT"
rm -f "$FABLE_ADVISOR_HOME/state/$SID.pending.aMainX.json"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "scope: a worker's pending consult does not hold the main plan gate" || no "worker pending held the main gate" "$HOOK_OUT"

# Code Mode fires a Promise.all of dispatches as parallel hook processes: no
# pending entry may be lost to another process's write.
new_transcript ac7
t_prompt "plan it"; t_enter_plan
for i in 1 2 3 4 5 6 7 8; do
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s",%s}' "$SID" "$T" "$HOOK_CWD" "$(adv_async "aP$i")" \
    | bash "$BIN/hook.sh" post-tool >/dev/null 2>&1 &
done
wait
t_consult
run_hook plan-gate '"tool_name":"ExitPlanMode"'
n="$(grep "event=plan-gate-wait" "$FABLE_ADVISOR_HOME/events.log" | tail -n 1 | sed 's/.*pending=//' | tr ',' '\n' | grep -c '^aP')"
is_plan_deny "$HOOK_OUT" && [ "$n" = 8 ] && ok "AC1 eight async dispatches written in parallel are all pending" || no "parallel dispatches lost pending entries ($n of 8)" "$HOOK_OUT"
for i in 1 2 3 4 5 6 7; do adv_done "aP$i"; done
run_hook plan-gate '"tool_name":"ExitPlanMode"'
is_plan_deny "$HOOK_OUT" && ok "AC1 ... and the last one still holds the gate after the other seven finish" || no "last parallel dispatch not pending" "$HOOK_OUT"
adv_done aP8
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "AC1 ... and the gate passes once all eight are back" || no "gate shut after all parallel verdicts" "$HOOK_OUT"
# The same race made deterministic: a second dispatch's hook runs completely
# just before the first one writes its pending entry (with the old shared
# state field: between its load and its save).
new_transcript ac7b
t_prompt "plan it"; t_enter_plan
py - "$BIN" "$SID" "$T" <<'PYEOF'
import json, sys
sys.path.insert(0, sys.argv[1])
import advisor_hooks as h
sid, tp = sys.argv[2], sys.argv[3]
def inp(aid):
    return {"session_id": sid, "transcript_path": tp, "cwd": "/work/project", "tool_name": "Agent",
            "tool_use_id": "toolu_" + aid,
            "tool_input": {"subagent_type": "fable-advisor:advisor", "prompt": "Critique", "description": "c"},
            "tool_response": {"isAsync": True, "status": "async_launched", "agentId": aid}}
real_save, fired = h.save_state, []
def save(key, state):
    if not fired and "agentId" in json.dumps(state):
        fired.append(1)
        h.post_tool(inp("aI2"))
    real_save(key, state)
h.save_state = save
h.post_tool(inp("aI1"))
PYEOF
t_consult
run_hook plan-gate '"tool_name":"ExitPlanMode"'
l="$(grep "event=plan-gate-wait" "$FABLE_ADVISOR_HOME/events.log" | tail -n 1)"
is_plan_deny "$HOOK_OUT" && contains "$l" "aI1" && contains "$l" "aI2" \
  && ok "AC1 a dispatch written between another's load and save keeps both pending" || no "interleaved write dropped a pending entry" "$l"

new_transcript ac5
t_prompt "plan it"; t_enter_plan
run_hook post-tool '"tool_name":"Agent","tool_use_id":"toolu_fg","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"Critique","description":"c"},"tool_response":{"status":"completed","content":[{"type":"text","text":"VERDICT: ok"}]}'
grep -q '"last_consult_ts"' "$FABLE_ADVISOR_HOME/state/$SID.json" && [ -z "$(ls "$FABLE_ADVISOR_HOME/state/$SID.pending."* 2>/dev/null)" ] \
  && ok "AC5 a foreground (completed) dispatch is recorded with no pending entry" || no "foreground dispatch went pending" "$(cat "$FABLE_ADVISOR_HOME/state/$SID.json")"
run_hook plan-gate '"tool_name":"ExitPlanMode"'
[ -z "$HOOK_OUT" ] && ok "AC5 the foreground path opens the plan gate as before" || no "foreground path gated" "$HOOK_OUT"
new_transcript ac5b
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook post-tool "$(adv_async aS1)"; t_consult_as aS1
run_hook stop-audit '"stop_hook_active":false'
[ -z "$HOOK_OUT" ] && ok "AC5 main stop audit: a launched consultation still satisfies it (unchanged by design)" || no "stop audit waited on a pending consult" "$HOOK_OUT"

for n in feature-builder-code feature-builder-sonnet-code feature-builder-deep-code; do
  new_worker "ac6-$n" "a6$n"
  in_worker t_prompt "Build it"
  in_worker t_edit a.py; in_worker t_edit b.py; in_worker t_edit c.py
  FABLE_ADVISOR_EDIT_WATCH=1 worker_hook post-tool "a6$n" "feature-crew:$n" '"tool_name":"Edit","tool_input":{"file_path":"d.py"}'
  grep -q "event=edit-tally files=4 .*agent=a6$n" "$FABLE_ADVISOR_HOME/events.log" && [ -f "$(wstate "a6$n")" ] && [ -z "$HOOK_OUT" ] \
    && ok "AC6 feature-crew:$n is enforced by default (own tally)" || no "$n not enforced" "$HOOK_OUT"
  worker_hook subagent-start "a6$n" "feature-crew:$n"
  contains "$(context_of "$HOOK_OUT")" "Advisor policy for this worker" && ok "AC6 feature-crew:$n gets the worker policy" || no "$n has no worker policy" "$HOOK_OUT"
  worker_hook subagent-stop "a6$n" "feature-crew:$n" '"stop_hook_active":false,"last_assistant_message":"DONE"'
  [ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "AC6 feature-crew:$n is held with 4 unreviewed files" || no "$n not held" "$HOOK_OUT"
done

run_hook session-start '"source":"startup"'
c="$(context_of "$HOOK_OUT")"
contains "$c" "$ASYNC_TEXT" && ! contains "$c" "Poll" \
  && ok "session policy carries the WAITING-ADVISOR rule word for word, no Poll" || no "session policy lacks the async rule" "$c"
worker_hook subagent-start apol "$WK"
c="$(context_of "$HOOK_OUT")"
contains "$c" "$ASYNC_TEXT" && ! contains "$c" "Poll" && ! contains "$c" "never to you" \
  && ok "worker policy carries the WAITING-ADVISOR rule word for word, no Poll, no never-to-you claim" || no "worker policy lacks the async rule" "$c"
section "consult-done carries verdict= and model= (1.16.0)"
new_transcript vd1
vd_stop() { # <agentId> <last_assistant_message text | -> [transcript]
  local extra="\"agent_id\":\"$1\",\"agent_type\":\"${VD_TYPE:-fable-advisor:advisor}\",\"stop_hook_active\":false"
  [ "$2" != "-" ] && extra="$extra,\"last_assistant_message\":$(json_str "$2")"
  [ -n "${3:-}" ] && extra="$extra,\"agent_transcript_path\":\"$3\""
  run_hook subagent-stop "$extra"
}
vd_line() { grep "event=consult-done agent=$1 " "$FABLE_ADVISOR_HOME/events.log" | tail -1; }
vd_check() { # <agentId> <expected suffix> <label>
  [ "$(vd_line "$1" | sed 's/.*agent=[^ ]* //')" = "$2" ] && ok "$3" || no "$3" "$(vd_line "$1")"
}
vd_stop vP "VERDICT: Proceed, the plan is sound.
MODEL: Fable 5.2 (claude-fable-5-2)"
vd_check vP "type=fable-advisor:advisor verdict=proceed model=claude-fable-5-2" "VD proceed, claude id preferred, type logged"
! vd_line vP | grep -q "plan is sound" && ok "VD the verdict sentence never reaches the log" || no "free text logged"
vd_case() { # <id> <expected verdict> <verdict line text> [agent type]
  VD_TYPE="${4:-fable-advisor:advisor}" vd_stop "$1" "VERDICT: $3
MODEL: Fable 5.2"
  vd_check "$1" "type=${4:-fable-advisor:advisor} verdict=$2 model=fable-5.2" "VD '$3' -> $2"
}
vd_case vP1 proceed "Proceed — all four requested fixes are in at c310d84 and correct; two low-severity residuals remain"
vd_case vP2 proceed "Proceed. The fix diff is sound and every new test has a red run behind it"
vd_case vP3 proceed "Proceed; the fix is already in"
vd_case vP4 proceed "Proceed — nothing to change"
vd_case vC1 change "Change: drop X before merging"
vd_case vC2 change "Changes needed — one more narrow round"
vd_case vC3 change '`Change: drop X`'
vd_case vS1 stop "Stop: wrong direction"
vd_case vR1 proceed "No blocking weakness found in the diff" security-advisor:reviewer
vd_case vR2 change "Fix before shipping: the token check" security-advisor:reviewer
vd_case vR3 stop "Unsafe as it stands" security-advisor:reviewer
vd_case vR4 other "Cannot judge without the config" security-advisor:reviewer
vd_case vO1 other "Merge-ready"
vd_case vO2 other "Looks fine to me"
vd_stop vN "Some findings with no labelled lines"
vd_check vN "type=fable-advisor:advisor verdict=none model=none" "VD no VERDICT/MODEL lines give none"
vd_label() { # <id> <label text for verdict> <label text for model>
  vd_stop "$1" "intro
$2 Proceed
$3 Fable 5.2"
  vd_check "$1" "type=fable-advisor:advisor verdict=proceed model=fable-5.2" "VD label shape '$2'"
}
vd_label vL1 "> **VERDICT:**" "**MODEL:**"
vd_label vL2 "- VERDICT:" "- MODEL:"
vd_label vL3 "- **VERDICT:**" "- **MODEL:**"
vd_label vL4 "### VERDICT:" "### MODEL:"
vd_label vL5 "**VERDICT**:" "**MODEL**:"
vd_stop vU "VERDICT: Proceed
MODEL: Fäble 5.2"
vd_check vU "type=fable-advisor:advisor verdict=proceed model=fble-5.2" "VD non-ASCII model is sanitised to ASCII"
vd_stop vR "VERDICT: Proceed
MODEL: I am Fable 5.2, model ID unknown but a very long prose answer follows here"
[ "$(vd_line vR | sed 's/.*model=//' | wc -c)" -le 42 ] && ok "VD prose MODEL line is capped at 40 chars" || no "prose model uncapped" "$(vd_line vR)"
{
  printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Reading files first"}]}}\n'
  printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":%s}]}}\n' "$(json_str "grep hit: VERDICT: Stop")"
  printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":%s}]}}\n' "$(json_str "VERDICT: Change: step 2
MODEL: Fable 5.2")"
} >"$WORK/vd-adv.jsonl"
vd_stop vT - "$WORK/vd-adv.jsonl"
vd_check vT "type=fable-advisor:advisor verdict=change model=fable-5.2" "VD transcript fallback: the final message wins over interim text and tool results"
vd_stop vX - "$WORK/does-not-exist.jsonl"
vd_check vX "type=fable-advisor:advisor verdict=none model=none" "VD unreadable transcript logs none"
[ -f "$FABLE_ADVISOR_HOME/state/$SID.done.vC1.json" ] && ok "VD completion marker still written" || no "marker missing"

# =============================================================================
section "silent agents (1.20.0): threat-crew analysts are left alone"
AN="threat-crew:analyst"
AND="threat-crew:analyst-deep"
new_worker sl1 asl1
t_prompt "run the case"
worker_hook subagent-start asl1 "$AN"
[ -z "$HOOK_OUT" ] && ok "silent: no worker policy for threat-crew:analyst" || no "policy injected into analyst" "$HOOK_OUT"
grep -q "event=subagent-start agent_type=$AN enforced=0 silent=1" "$FABLE_ADVISOR_HOME/events.log" && ok "silent: subagent-start logs silent=1" || no "silent start not logged" "$(tail -n 2 "$FABLE_ADVISOR_HOME/events.log")"
worker_hook subagent-start asl1d "$AND"
[ -z "$HOOK_OUT" ] && ok "silent: no worker policy for threat-crew:analyst-deep" || no "policy injected into analyst-deep" "$HOOK_OUT"
for f in a.md b.md c.md d.md; do
  FABLE_ADVISOR_EDIT_WATCH=1 worker_hook post-tool asl1 "$AN" "\"tool_name\":\"Write\",\"prompt_id\":\"turn-sl\",\"tool_input\":{\"file_path\":\"$f\"}"
done
[ -z "$HOOK_OUT" ] && ok "silent: no edit nudge for an analyst" || no "analyst nudged" "$HOOK_OUT"
[ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ] && [ ! -f "$(wstate asl1)" ] && ok "silent: analyst edits touch neither the parent's state nor a worker state" || no "analyst edits tallied" "$(cat "$FABLE_ADVISOR_HOME/state/$SID.json" "$(wstate asl1)" 2>/dev/null)"
run_hook stop-audit '"stop_hook_active":false,"prompt_id":"turn-sl"'
[ -z "$HOOK_OUT" ] && ok "silent: parent is not held for an analyst's edits" || no "parent held for analyst edits" "$HOOK_OUT"
worker_hook post-tool asl1 "$AN" '"tool_name":"Agent","tool_use_id":"toolu_sl1","tool_input":{"subagent_type":"fable-advisor:advisor","prompt":"review","description":"r"},"tool_response":{"isAsync":true,"status":"async_launched","agentId":"slA"}'
[ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ] && [ ! -f "$FABLE_ADVISOR_HOME/state/$SID.pending.slA.json" ] && ok "silent: an analyst's advisor dispatch is no parent consultation and leaves no pending entry" || no "analyst consult counted" "$(ls "$FABLE_ADVISOR_HOME/state" | grep "$SID")"
# The parent's own unadvised edits are still held, the analyst's dispatch excuses nothing.
t_prompt "now edit"; for f in p.py q.py r.py s.py; do t_edit "$f"; done
worker_hook post-tool asl1 "$AN" '"tool_name":"Agent","tool_use_id":"toolu_sl2","tool_input":{"subagent_type":"security-advisor:reviewer","prompt":"review","description":"r"}'
run_hook stop-audit '"stop_hook_active":false'
[ "$(jget "$HOOK_OUT" decision)" = "block" ] && ok "silent: parent still held for its own edits after an analyst's reviewer dispatch" || no "analyst dispatch excused the parent" "$HOOK_OUT"
worker_hook pre-agent asl1 "$AN" '"tool_name":"Agent","tool_input":{"subagent_type":"fable-advisor:advisor","model":"fable","prompt":"review","description":"r"}'
[ -z "$HOOK_OUT" ] && ok "silent: no pre-agent output for an analyst" || no "pre-agent spoke to analyst" "$HOOK_OUT"

# Listed as a worker too: silent wins (no policy, no hold, no background deny, no tally).
BOTH="feature-crew:feature-builder,$AN"
new_worker sl2 asl2
in_worker t_prompt "Write the case report"
for f in a.md b.md c.md; do in_worker t_edit "$f"; done
FABLE_ADVISOR_SUBAGENTS="$BOTH" worker_hook subagent-start asl2 "$AN"
[ -z "$HOOK_OUT" ] && ok "silent wins: no worker policy for an analyst also in the workers list" || no "silent lost to workers at start" "$HOOK_OUT"
FABLE_ADVISOR_SUBAGENTS="$BOTH" worker_hook post-tool asl2 "$AN" '"tool_name":"Edit","tool_input":{"file_path":"d.md"}'
[ ! -f "$(wstate asl2)" ] && [ ! -f "$FABLE_ADVISOR_HOME/state/$SID.json" ] && ok "silent wins: no worker tally" || no "silent lost to workers at post-tool" "$(cat "$(wstate asl2)" 2>/dev/null)"
in_worker t_edit d.md
FABLE_ADVISOR_SUBAGENTS="$BOTH" worker_hook subagent-stop asl2 "$AN" '"stop_hook_active":false,"last_assistant_message":"DONE"'
[ -z "$HOOK_OUT" ] && ok "silent wins: no review hold at the end" || no "silent lost to workers at stop" "$HOOK_OUT"
FABLE_ADVISOR_SUBAGENTS="$BOTH" worker_hook subagent-stop asl2 "$AN" '"stop_hook_active":false,"last_assistant_message":"WAITING-ADVISOR x"'
[ -z "$HOOK_OUT" ] && ok "silent wins: no wait hold" || no "silent analyst got a wait hold" "$HOOK_OUT"
FABLE_ADVISOR_SUBAGENTS="$BOTH" worker_hook pre-agent asl2 "$AN" '"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"find","run_in_background":true}'
[ -z "$HOOK_OUT" ] && ok "silent wins: no background deny" || no "silent analyst denied" "$HOOK_OUT"
FABLE_ADVISOR_SUBAGENTS="$BOTH" worker_hook subagent-start asl2w "$WK"
contains "$(context_of "$HOOK_OUT")" "Advisor policy for this worker" && ok "silent: the other listed worker is still enforced" || no "worker lost its policy" "$HOOK_OUT"

# Bare frontmatter name, custom lists, and off.
new_worker sl3 asl3
# Matched exactly: another plugin's 'analyst' or a bare 'analyst' is not silenced by the default list.
FABLE_ADVISOR_SUBAGENTS="analyst" worker_hook subagent-start asl3 "analyst"
contains "$(context_of "$HOOK_OUT")" "Advisor policy for this worker" && ok "silent: a bare 'analyst' is not matched by the default list (exact match)" || no "bare analyst silenced" "$HOOK_OUT"
FABLE_ADVISOR_SILENT_AGENTS="analyst" FABLE_ADVISOR_SUBAGENTS="analyst" worker_hook subagent-start asl3 "analyst"
[ -z "$HOOK_OUT" ] && ok "silent: a bare name listed bare is silent" || no "bare listed analyst not silent" "$HOOK_OUT"
new_worker sl3o asl3o
t_prompt "go"
for f in a.py b.py c.py d.py; do
  worker_hook post-tool asl3o "other-plugin:analyst" "\"tool_name\":\"Write\",\"prompt_id\":\"turn-o\",\"tool_input\":{\"file_path\":\"$f\"}"
done
grep -q '"d.py"' "$FABLE_ADVISOR_HOME/state/$SID.json" 2>/dev/null && ok "silent: other-plugin:analyst stays inherit (edits count for the parent)" || no "other-plugin:analyst silenced"
new_worker sl3c asl3c
t_prompt "go"
for f in a.py b.py c.py d.py; do
  FABLE_ADVISOR_SILENT_AGENTS="my:quiet" worker_hook post-tool asl3 "$AN" "\"tool_name\":\"Write\",\"prompt_id\":\"turn-c\",\"tool_input\":{\"file_path\":\"$f\"}"
done
grep -q '"d.py"' "$FABLE_ADVISOR_HOME/state/$SID.json" 2>/dev/null && ok "custom silent list: an analyst no longer listed counts for the parent again (inherit)" || no "unlisted analyst not inherited"
FABLE_ADVISOR_SILENT_AGENTS="my:quiet" FABLE_ADVISOR_SUBAGENTS="my:quiet" worker_hook subagent-start asl3q "my:quiet"
[ -z "$HOOK_OUT" ] && ok "custom silent list selects other types (and wins over workers)" || no "custom silent list ignored" "$HOOK_OUT"
new_worker sl4 asl4
t_prompt "go"
for f in a.py b.py c.py d.py; do
  FABLE_ADVISOR_SILENT_AGENTS=none worker_hook post-tool asl4 "$AN" "\"tool_name\":\"Write\",\"prompt_id\":\"turn-n\",\"tool_input\":{\"file_path\":\"$f\"}"
done
grep -q '"d.py"' "$FABLE_ADVISOR_HOME/state/$SID.json" 2>/dev/null && ok "FABLE_ADVISOR_SILENT_AGENTS=none: analysts are in-tree subagents again" || no "none did not turn the list off"
new_worker sl5 asl5
t_prompt "go"
for f in a.py b.py c.py d.py; do
  FABLE_ADVISOR_SILENT_AGENTS="" worker_hook post-tool asl5 "$AN" "\"tool_name\":\"Write\",\"prompt_id\":\"turn-e\",\"tool_input\":{\"file_path\":\"$f\"}"
done
grep -q '"d.py"' "$FABLE_ADVISOR_HOME/state/$SID.json" 2>/dev/null && ok "FABLE_ADVISOR_SILENT_AGENTS empty: the list is off" || no "empty did not turn the list off"

# Status shows the list; the session and worker policies do not change.
new_transcript sl-st; t_prompt "hi"
run_hook status ''
contains "$HOOK_OUT" "silent agents: threat-crew:analyst, threat-crew:analyst-deep" && ok "status shows the silent list" || no "status lacks the silent list" "$HOOK_OUT"
FABLE_ADVISOR_SILENT_AGENTS=none run_hook status ''
contains "$HOOK_OUT" "silent agents: off" && ok "status shows an empty silent list as off" || no "status silent off wrong" "$HOOK_OUT"
run_hook session-start '"source":"startup"'
! contains "$(context_of "$HOOK_OUT")" "silent" && ! contains "$(context_of "$HOOK_OUT")" "threat-crew" && ok "silent list leaves the session policy unchanged" || no "session policy changed" "$(context_of "$HOOK_OUT")"
worker_hook subagent-start asl6 "$WK"
! contains "$(context_of "$HOOK_OUT")" "threat-crew" && ok "silent list leaves the worker policy unchanged" || no "worker policy names the silent list" "$(context_of "$HOOK_OUT")"

# =============================================================================
section "second-opinion wording (1.20.1): no stronger-model claim, degraded means not the dispatched model"
# Prose wraps, so compare with whitespace collapsed.
flat() { tr -s '[:space:]' ' ' <"$1"; }
ROOT="$BIN/.."
adv="$(flat "$ROOT/agents/advisor.md")"
rme="$(flat "$ROOT/README.md")"
! contains "$adv" "stronger model than the session may run on" && ! contains "$adv" "top-tier model" && ! contains "$adv" "smaller model" \
  && ok "advisor.md does not claim a stronger model than the session" || no "advisor.md still claims a stronger model"
contains "$adv" "description: >- Read-only second opinion from a fresh context" && contains "$adv" "not a guaranteed capability jump" \
  && ok "advisor description leads with the fresh, read-only second opinion" || no "advisor description leads with something else"
contains "$adv" "ExitPlanMode is denied until the plan was sent here and the verdict is back" && contains "$adv" "a turn that edits 4+ files with no consultation is held" \
  && contains "$adv" "two failed fix attempts on the same bug" && ok "advisor description keeps the triggers and gate sentences" || no "triggers or gates lost"
! printf '%s' "$adv" | grep -qE '(Opus|Sonnet|Fable) [0-9]' && ok "advisor.md names no model version" || no "advisor.md names a model version"
! contains "$rme" "escalates to Fable" && contains "$rme" "a fresh second opinion, not a guaranteed capability jump" \
  && ok "README promises Opus and Sonnet sessions a second opinion, not a step up" || no "README still promises a step up"
contains "$rme" "](#what-the-advisor-adds-to-your-session)" && grep -q '^## What the advisor adds to your session$' "$ROOT/README.md" \
  && ! contains "$rme" "#when-your-session-already-runs-on-fable" && ok "README section link matches its heading" || no "README section anchor broken"
contains "$rme" "reports a model other than the one dispatched" && contains "$rme" "chosen with \`--model\` is not degraded" \
  && ok "README states the degraded rule" || no "README degraded rule missing"
new_transcript sow1
run_hook session-start '"source":"startup"'
ctx="$(context_of "$HOOK_OUT")"
! contains "$ctx" "If MODEL is not Fable" && contains "$ctx" "If MODEL is not the model dispatched (Fable, unless the user asked for another with --model), label the verdict \"ADVISOR RUNNING DEGRADED\"" \
  && ok "policy: degraded means MODEL is not the model dispatched" || no "policy degraded rule wrong" "$ctx"
contains "$ctx" "retry once with model \"opus\" and label it degraded" && ok "policy: the opus retry is still degraded" || no "opus retry rule lost" "$ctx"
! printf '%s' "$ctx" | grep -qE '(Opus|Sonnet|Fable) [0-9]' && ok "policy names no model version" || no "policy names a model version" "$ctx"
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook stop-audit '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
! contains "$r" "if MODEL is not Fable" && contains "$r" "label it DEGRADED if MODEL is not the model dispatched (here Fable)" \
  && ok "stop hold: a hook-driven review not answered by the dispatched Fable is degraded" || no "stop hold degraded rule wrong" "$r"

# =============================================================================
section "judging advisor points (1.21.0): a worker judges each point; a rejection is visible"
JR='On the advisor'\''s verdict, check each point against the code: fix the ones that hold, inside your scope, and commit; leave the ones that do not hold unfixed and list each in your final report as `rejected: <point> — <evidence>`'
JD='A point you cannot disprove counts as one that holds.'
judged() {  # label, text
  contains "$2" "$JR" && contains "$2" "a file:line or a check's output" && contains "$2" "$JD" && ! contains "$2" "Fix what it flags" \
    && ok "$1 tells the worker to judge each point and list rejections" || no "$1 lacks the judging rule" "$2"
}
new_worker jp1 ajp1
worker_hook subagent-start ajp1 "$WK"
judged "worker policy" "$(context_of "$HOOK_OUT")"
new_worker jp2 ajp2
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop ajp2 "$WK" '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
judged "first-review hold" "$r"
contains "$r" 'rejected points under `open:`' && contains "$r" '`— rejected: <count>, see open`' \
  && ok "first-review hold places rejections in the DONE block" || no "first-review hold lacks the DONE-block format" "$r"
new_worker jp3 ajp3
in_worker t_prompt "Build it"
for f in a.py b.py c.py d.py; do in_worker t_edit "$f"; done
in_worker t_review
for f in e.py f.py g.py h.py; do in_worker t_edit "$f"; done
worker_hook subagent-stop ajp3 "$WK" '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
contains "$r" "crew-fix.diff" && ok "jp3 reaches the post-review-fix hold" || no "jp3 did not reach the fix-diff hold" "$r"
judged "post-review-fix hold" "$r"
contains "$r" 'rejected points under `open:`' && contains "$r" '`— rejected: <count>, see open`' \
  && ok "post-review-fix hold places rejections in the DONE block" || no "post-review-fix hold lacks the DONE-block format" "$r"
contains "$rme" "1.21.0 has workers judge" && contains "$rme" "a point the worker cannot disprove counts as one that holds" \
  && ok "README carries the 1.21.0 note" || no "README 1.21.0 note missing"
new_transcript jp4
t_prompt "implement"; t_edit a.py; t_edit b.py; t_edit c.py; t_edit d.py
run_hook stop-audit '"stop_hook_active":false'
r="$(jget "$HOOK_OUT" reason)"
contains "$r" "(here Fable), fix anything it finds that is clearly right, then finish. This hold fires once per turn." && ! contains "$r" "rejected:" && ! contains "$r" "disprove" \
  && ok "main-session hold is unchanged" || no "main-session hold changed" "$r"

! grep -q "event=hook-error" "$FABLE_ADVISOR_HOME/events.log" && ok "no hook failed open during the suite" || no "a hook errored" "$(grep "event=hook-error" "$FABLE_ADVISOR_HOME/events.log" | head -3)"

# =============================================================================
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
