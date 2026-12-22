#!/usr/bin/env bash
# Self-contained tests for the feature-crew plugin.
#
# Runs the SessionStart hook against throwaway git repos with crafted hook
# input, and checks the plugin's files agree with each other. Needs only bash
# and git. Run: bash tests/run-tests.sh
set -u

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The hooks read them (print mode, claude -p, sets ATTENDED=0; a Code Mode
# session sets CODE_MODE=1). Tests set them per case.
unset CLAUDE_CODE_SESSION_ATTENDED CLAUDE_CODE_EXPERIMENTAL_CODE_MODE
HOOK="$PLUGIN/bin/session-start.sh"
PASS=0
FAIL=0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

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

# Run the hook. $1 = source ("" to omit), $2 = cwd. Extra env goes before the
# call: FEATURE_CREW=off run_hook ... Sets OUT and RC.
OUT=""
RC=0
run_hook() {
  local inp
  if [ -n "$1" ]; then
    inp="$(printf '{"session_id":"t","hook_event_name":"SessionStart","cwd":"%s","source":"%s"}' "$2" "$1")"
  else
    inp="$(printf '{"session_id":"t","hook_event_name":"SessionStart","cwd":"%s"}' "$2")"
  fi
  OUT="$(cd "$2" && printf '%s' "$inp" | CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$HOOK" 2>&1)"
  RC=$?
}

has() { case "$OUT" in *"$1"*) return 0 ;; esac; return 1; }
# hasf: like has, with every whitespace run folded to one space on both sides,
# so re-wrapping the policy text cannot break a check.
hasf() {
  local text want
  text="$(printf '%s' "$OUT" | tr '\r\n\t' '   ' | tr -s ' ')"
  want="$(printf '%s' "$1" | tr '\r\n\t' '   ' | tr -s ' ')"
  case "$text" in *"$want"*) return 0 ;; esac
  return 1
}

git_quiet() { git -c init.defaultBranch=main -c user.email=t@t -c user.name=t "$@" >/dev/null 2>&1; }

REPO="$TMP/repo"
mkdir -p "$REPO"
git_quiet -C "$REPO" init
git_quiet -C "$REPO" commit --allow-empty -m "init"
git_quiet -C "$REPO" branch crew/credit-api
git_quiet -C "$REPO" worktree add "$TMP/wt-ui" -b crew/credit-ui
git_quiet -C "$TMP/wt-ui" commit --allow-empty -m "Add balance screen"
git_quiet -C "$REPO" branch other/not-crew

PLAIN="$TMP/plain"
mkdir -p "$PLAIN"

echo "hook output"

run_hook startup "$REPO"
if [ "$RC" -eq 0 ] && has "# feature-crew: orchestrator mode" && ! has "Session note"; then
  ok "startup in a git repo prints the policy, no session note"
else
  no "startup in a git repo prints the policy, no session note" "rc=$RC"
fi

run_hook "" "$REPO"
if [ "$RC" -eq 0 ] && has "orchestrator mode" && ! has "Session note"; then
  ok "missing source is treated as startup"
else
  no "missing source is treated as startup" "rc=$RC"
fi

FEATURE_CREW=off run_hook startup "$REPO"
if [ "$RC" -eq 0 ] && [ -z "$OUT" ]; then
  ok "FEATURE_CREW=off prints nothing"
else
  no "FEATURE_CREW=off prints nothing" "rc=$RC out=${OUT:0:80}"
fi

run_hook startup "$PLAIN"
if [ "$RC" -eq 0 ] && has "Inactive here" && ! has "orchestrator mode"; then
  ok "outside a git repo: one-line inactive note, no policy"
else
  no "outside a git repo: one-line inactive note, no policy" "rc=$RC out=${OUT:0:80}"
fi

run_hook compact "$REPO"
if has "orchestrator mode" && has "context was just compacted" && has "still running" && ! has "Crew branches"; then
  ok "compact: policy + re-read roster, no branch list"
else
  no "compact: policy + re-read roster, no branch list"
fi

run_hook resume "$REPO"
if has "orchestrator mode" && has 'started from "resume"' && has "stopped when it ended" &&
  has "crew/credit-api" && has "crew/credit-ui" && ! has "other/not-crew"; then
  ok "resume: stale-roster warning and only crew/* branches listed"
else
  no "resume: stale-roster warning and only crew/* branches listed" "${OUT##*Session note}"
fi

if printf '%s\n' "$OUT" | grep -q "crew/credit-ui .*Add balance screen.*\[worktree: .*wt-ui\]"; then
  ok "resume: branch line carries subject and its worktree path"
else
  no "resume: branch line carries subject and its worktree path" "$(printf '%s\n' "$OUT" | grep credit-ui)"
fi

if printf '%s\n' "$OUT" | grep "crew/credit-api" | grep -qv "worktree:"; then
  ok "resume: branch with no worktree has no worktree tag"
else
  no "resume: branch with no worktree has no worktree tag"
fi

run_hook fork "$REPO"
if has 'started from "fork"' && has "stopped when it ended" && has "crew/credit-api"; then
  ok "fork is treated like resume"
else
  no "fork is treated like resume"
fi

run_hook clear "$REPO"
if has 'started from "clear"' && has "stopped when it ended" && has "crew/credit-ui"; then
  ok "clear is treated like resume (/clear ends the session)"
else
  no "clear is treated like resume (/clear ends the session)"
fi

# A tag with a crew branch's name must not break the branch name or the
# worktree join (refname:short would print heads/crew/credit-ui).
git_quiet -C "$REPO" tag crew/credit-ui
run_hook resume "$REPO"
if printf '%s\n' "$OUT" | grep -q "^- crew/credit-ui .*\[worktree: "; then
  ok "a same-named tag does not mangle the branch line"
else
  no "a same-named tag does not mangle the branch line" "$(printf '%s\n' "$OUT" | grep credit-ui)"
fi

MANY="$TMP/many"
mkdir -p "$MANY"
git_quiet -C "$MANY" init
# An empty subject and one-character names keep 25 lines at most 700 bytes in
# total (28 each with English relative dates, hence LC_ALL=C below), under
# the 720-byte branch budget, so the line cap is what cuts.
git_quiet -C "$MANY" commit --allow-empty --allow-empty-message -m ""
for b in 0 1 2 3 a b c d e f g h i j k l m n o p q r s t u v w x y z; do
  git_quiet -C "$MANY" branch "crew/$b"
done
LC_ALL=C run_hook resume "$MANY"
n="$(printf '%s\n' "$OUT" | grep -c '^- crew/')"
if [ "$n" -eq 25 ]; then ok "branch list is capped at 25"; else no "branch list is capped at 25" "got $n"; fi

# 0.6.1: Claude Code keeps only a 2,000-character preview of hook stdout over
# 10,000 characters, so every path must stay under 8,000 bytes. Worst case:
# resume with 25+ long branch names, long subjects and long worktree paths.
bytes() { printf '%s\n' "$OUT" | wc -c | tr -d ' '; }
LONG="$TMP/long"
mkdir -p "$LONG"
git_quiet -C "$LONG" init
git_quiet -C "$LONG" commit --allow-empty -m "init"
subj="$(printf 'Long subject %.0s' $(seq 1 20))"
i=1
while [ "$i" -le 30 ]; do
  b="crew/a-rather-long-feature-branch-name-for-size-testing-$i"
  if [ "$i" -le 5 ]; then
    git_quiet -C "$LONG" worktree add "$TMP/a-long-worktree-directory-name-to-pad-the-path-out-$i" -b "$b"
    git_quiet -C "$TMP/a-long-worktree-directory-name-to-pad-the-path-out-$i" commit --allow-empty -m "$subj $i"
  else
    # Multibyte subjects: the byte budget must count bytes, not characters.
    git_quiet -C "$LONG" checkout -q -b "$b" main
    # The leading x makes a 69-byte cut split a 3-byte character.
    git_quiet -C "$LONG" commit --allow-empty -m "x$(printf '機能%.0s' $(seq 1 40)) $i"
  fi
  i=$((i + 1))
done
for src in startup compact resume fork clear; do
  run_hook "$src" "$LONG"
  if [ "$(bytes)" -lt 8000 ]; then ok "$src output is under 8,000 bytes ($(bytes))"; else no "$src output is under 8,000 bytes" "got $(bytes)"; fi
done
run_hook resume "$LONG"
if has "more not shown" && printf '%s\n' "$OUT" | grep '^- crew/' | grep -q '\.\.\.'; then
  ok "long branch lists are cut by a byte budget and subjects are shortened"
else
  no "long branch lists are cut by a byte budget and subjects are shortened" "$(printf '%s\n' "$OUT" | grep '^- ' | head -3)"
fi
valid_utf8() { python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")' 2>/dev/null; }
for loc in C en_US.UTF-8; do
  OUT="$(cd "$LONG" && printf '{"source":"resume"}' | LC_ALL="$loc" CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$HOOK" 2>&1)"
  if printf '%s' "$OUT" | grep -q '機能' && printf '%s' "$OUT" | valid_utf8; then
    ok "shortened multibyte subjects stay valid UTF-8 (LC_ALL=$loc)"
  else
    no "shortened multibyte subjects stay valid UTF-8 (LC_ALL=$loc)"
  fi
done

# utf8_cut on 1-, 2-, 3- and 4-byte characters at every cut length: never
# over the byte limit, never more than 3 bytes short, always valid UTF-8.
eval "$(sed -n '/^utf8_cut() {/,/^}/p' "$HOOK")"
bad=""
for txt in "abcdef" "ééééé" "機能機能" "😀😀😀" "a😀é機b"; do
  full="$(printf '%s' "$txt" | wc -c | tr -d ' ')"
  for n in 1 2 3 4 5 6 7 8 9 10; do
    want=$n
    [ "$full" -lt "$n" ] && want=$full
    for loc in C en_US.UTF-8; do
      got="$(LC_ALL=$loc utf8_cut "$txt" "$n")"
      len="$(printf '%s' "$got" | wc -c | tr -d ' ')"
      if [ "$len" -gt "$want" ] || [ "$len" -lt $((want - 3)) ] || ! printf '%s' "$got" | valid_utf8; then
        bad="$bad [$txt/$n/$loc:$len]"
      fi
    done
  done
done
for spec in "a😀é機b|4|a" "a😀é機b|6|a😀" "a😀é機b|7|a😀é" "a😀é機b|9|a😀é" "a😀é機b|10|a😀é機" \
  "機能機能|6|機能" "ééééé|4|éé" "abcdef|3|abc"; do
  IFS='|' read -r txt n want <<EOF
$spec
EOF
  for loc in C en_US.UTF-8; do
    got="$(LC_ALL=$loc utf8_cut "$txt" "$n")"
    [ "$got" = "$want" ] || bad="$bad [$txt/$n/$loc: got $got]"
  done
done
if [ -z "$bad" ]; then ok "utf8_cut never splits a character or exceeds the byte limit"; else no "utf8_cut never splits a character or exceeds the byte limit" "$bad"; fi

# The session note and root line come before the core, never after it.
for src in compact resume; do
  run_hook "$src" "$LONG"
  note="${OUT%%Session note*}"
  core="${OUT%%orchestrator mode (core rules)*}"
  root="${OUT%%feature-crew root (for the model check CLI)*}"
  if [ "${#note}" -lt "${#core}" ] && [ "${#root}" -lt "${#core}" ] && [ "${#core}" -lt "${#OUT}" ] &&
    [ "$(printf '%s\n' "$OUT" | tail -n 1)" = "$PLUGIN/policy/" ]; then
    ok "$src: session note and root line come before the core, full-policy directory last"
  else
    no "$src: session note and root line come before the core, full-policy directory last"
  fi
done
run_hook startup "$PLAIN"
if [ "$(bytes)" -lt 8000 ]; then ok "inactive note is under 8,000 bytes"; else no "inactive note is under 8,000 bytes"; fi

EMPTY="$TMP/empty"
mkdir -p "$EMPTY"
git_quiet -C "$EMPTY" init
git_quiet -C "$EMPTY" commit --allow-empty -m "init"
run_hook resume "$EMPTY"
if has "No crew/* branches exist"; then
  ok "resume with no crew branches says so"
else
  no "resume with no crew branches says so"
fi

# cwd in the input wins over the process directory, and a bogus cwd falls
# back to the process directory instead of failing.
OUT="$(cd "$PLAIN" && printf '{"cwd":"%s","source":"startup"}' "$REPO" | CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$HOOK")"
if has "orchestrator mode"; then ok "cwd from hook input is used"; else no "cwd from hook input is used"; fi
OUT="$(cd "$REPO" && printf '{"cwd":"/no/such/dir","source":"startup"}' | CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$HOOK")"
if has "orchestrator mode"; then ok "missing cwd dir falls back to the process dir"; else no "missing cwd dir falls back to the process dir"; fi

# Windows paths arrive JSON-escaped (C:\\Users\\x); the hook must unescape
# them. A directory with a backslash in its name stands in for one on macOS
# and Linux; Git Bash cannot create one, so it is skipped there.
case "$(uname -s)" in
  MINGW* | MSYS*) echo "  SKIP backslash cwd is unescaped (Git Bash cannot make the dir)" ;;
  *)
    BS="$TMP/back\\slash"
    mkdir -p "$BS"
    git_quiet -C "$BS" init
    esc="$(printf '%s' "$BS" | sed 's/\\/\\\\/g')"
    OUT="$(cd "$PLAIN" && printf '{"source":"startup","cwd":"%s"}' "$esc" | CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$HOOK")"
    if has "orchestrator mode"; then ok "backslash cwd is unescaped"; else no "backslash cwd is unescaped" "${OUT:0:80}"; fi
    ;;
esac

# Only the first "cwd" counts, even if a later field also carries one.
OUT="$(cd "$PLAIN" && printf '{"cwd":"%s","tool_input":{"cwd":"%s"},"source":"startup"}' "$REPO" "$PLAIN" | CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$HOOK")"
if has "orchestrator mode"; then ok "first cwd in the input wins"; else no "first cwd in the input wins"; fi

OUT="$(cd "$REPO" && printf 'not json' | CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$HOOK")"
RC=$?
if [ "$RC" -eq 0 ] && has "orchestrator mode"; then ok "garbage stdin still yields the policy"; else no "garbage stdin still yields the policy"; fi

OUT="$(cd "$REPO" && printf '{"source":"startup"}' | CLAUDE_PLUGIN_ROOT="$TMP/nowhere" bash "$HOOK")"
RC=$?
if [ "$RC" -eq 0 ] && has "Policy file missing" && [ "$(bytes)" -lt 8000 ]; then ok "missing policy file is reported, exit 0, short"; else no "missing policy file is reported, exit 0, short"; fi

# 0.18.0: a Code Mode script shows at most about 30,000 characters of each
# value it returns, so every policy file stays readable in one piece.
for f in "$PLUGIN"/policy/*.md; do
  sz="$(wc -c <"$f" | tr -d ' ')"
  if [ "$sz" -le 25000 ]; then ok "policy/$(basename "$f") is at most 25,000 bytes ($sz)"; else no "policy/$(basename "$f") is at most 25,000 bytes" "got $sz"; fi
done
for f in orchestrator.md orchestrator-events.md orchestrator-failures.md; do
  NOPOL="$TMP/nopol-$f"
  mkdir -p "$NOPOL"
  cp -R "$PLUGIN/policy" "$NOPOL/policy"
  rm -f "$NOPOL/policy/$f"
  OUT="$(cd "$REPO" && printf '{"source":"startup"}' | CLAUDE_PLUGIN_ROOT="$NOPOL" bash "$HOOK")"
  RC=$?
  if [ -f "$PLUGIN/policy/$f" ] && [ "$RC" -eq 0 ] && has "Policy file missing ($NOPOL/policy/$f)" && ! has "orchestrator mode (core"; then
    ok "a missing policy/$f is reported, exit 0"
  else
    no "a missing policy/$f is reported, exit 0" "rc=$RC ${OUT:0:120}"
  fi
done

# The hook prints the core, not the full policy, and ends the core with the
# absolute path of its directory and when to Read which file.
run_hook startup "$REPO"
if has "orchestrator mode (core rules)" && ! has "## Handle worker events" &&
  printf '%s\n' "$OUT" | grep -qxF "$PLUGIN/policy/" &&
  hasf "After every session start, compaction, resume or clear, Read each file before its first use:" &&
  hasf "- \`orchestrator.md\`: dispatches, revisions." &&
  hasf "- \`orchestrator-events.md\`: worker events, review or merge requests; again for a missing model-check line or fallback review." &&
  hasf "- \`orchestrator-failures.md\`: each time, before acting on a failed DONE or other rare event." &&
  hasf "In Code Mode return each file as its own key; if cut, read the rest by line range. If a Read fails, tell the user. Directory:" &&
  ! hasf "a stopped worker, a revision"; then
  ok "startup prints the core, the absolute full-policy directory, which file to Read when, and how in Code Mode"
else
  no "startup prints the core, the absolute full-policy directory, which file to Read when, and how in Code Mode"
fi
for phrase in "## Delegate, don't implement" "branch \`crew/<slug>\`" "## Pick the worker tier" \
  "| deep | \`feature-crew:feature-builder-deep\`" "## Roster" "**DONE**" "**NEEDS-ANSWER**" \
  "**Failed or unverified DONE**" "Never merge crew branches, push, or delete branches unless the user asks" \
  "accept only \`advisor: reviewed — \` with a Fable MODEL" "never resume unasked" \
  "read \`orchestrator-failures.md\` first" "climb once to deep (never from deep)" \
  "**Rare events** (before acting on any, read its file below): a rate-limit or overload error (one retry), a requested model unavailable or a \`FELL BACK\` line, no model-check line, a deep-tier worker failing again (the max-effort offer), a worker stopped by the user (save its patch at once)"; do
  if hasf "$phrase"; then ok "startup core carries: $phrase"; else no "startup core carries: $phrase"; fi
done

# has_phrase <file> <phrase>: fixed-string match after folding every run of
# whitespace (newlines included) to one space in both, so re-wrapping prose
# in a policy or agent file can never break a check.
has_phrase() {
  local text want
  text="$(tr '\r\n\t' '   ' <"$1" | tr -s ' ')"
  want="$(printf '%s' "$2" | tr '\r\n\t' '   ' | tr -s ' ')"
  case "$text" in *"$want"*) return 0 ;; *) return 1 ;; esac
}

echo "plugin files"

# 0.18.0: the full policy is three files. O: dispatching, tiers, roster,
# keep-alive, revisions; OE: worker events, gate, advisor check, merge; OF: the
# failure ladder and stopped workers. OA is all three joined, for "no longer
# says" checks.
O="$PLUGIN/policy/orchestrator.md"
OE="$PLUGIN/policy/orchestrator-events.md"
OF="$PLUGIN/policy/orchestrator-failures.md"
OA="$TMP/policy-all.md"
cat "$O" "$OE" "$OF" >"$OA"

if grep -q 'bash \\"${CLAUDE_PLUGIN_ROOT}/bin/session-start.sh\\"' "$PLUGIN/hooks/hooks.json"; then
  ok "hooks.json runs bin/session-start.sh through bash"
else
  no "hooks.json runs bin/session-start.sh through bash"
fi

if python3 - "$PLUGIN/hooks/hooks.json" <<'PY' 2>/dev/null
import json, sys
h = json.load(open(sys.argv[1]))["hooks"]
cmds = [x["command"] for e in h["UserPromptSubmit"] for x in e["hooks"]]
assert cmds == ['bash "${CLAUDE_PLUGIN_ROOT}/bin/model-check.sh"'], cmds
assert set(h) == {"SessionStart", "UserPromptSubmit"}, set(h)
PY
then
  ok "hooks.json registers the UserPromptSubmit model check through bash, no SubagentStop"
else
  no "hooks.json registers the UserPromptSubmit model check through bash, no SubagentStop"
fi

if grep -q '"version": "0.18.0"' "$PLUGIN/.claude-plugin/plugin.json" &&
  ! grep -qi 'on Fable' "$PLUGIN/.claude-plugin/plugin.json" &&
  ! grep -qi 'Fable worker' "$PLUGIN/.claude-plugin/plugin.json"; then
  ok "plugin.json is 0.18.0 and no longer says workers run on Fable"
else
  no "plugin.json is 0.18.0 and no longer says workers run on Fable"
fi

# 0.6.0: Fable is the advisor only. No worker agent pins it, no dispatch
# passes it, and the policy says so.
if ! grep -rqx 'model: [f]able' "$PLUGIN/agents" &&
  ! grep -q 'model: "fable"' "$PLUGIN"/policy/*.md &&
  ! grep -qiE 'fable[- ]tier|fable trigger' "$PLUGIN"/policy/*.md "$PLUGIN/agents"/*.md &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "Workers run on Sonnet or Opus, never on Fable: Fable is the advisor (\`fable-advisor:advisor\`) only" &&
  has_phrase "$O" "Workers run on Sonnet or Opus, never on Fable: Fable is the advisor (\`fable-advisor:advisor\`) only" &&
  has_phrase "$O" "Fable for a feature → deep tier, and tell the user in the dispatch reply that Fable is the advisor only"; then
  ok "no worker runs on Fable; a request for Fable gets the deep tier and the advisor-only note"
else
  no "no worker runs on Fable; a request for Fable gets the deep tier and the advisor-only note"
fi

# The README above its changelog never calls a worker tier Fable, and the
# marketplace entry carries the plugin.json description.
sed '/^## Changelog/,$d' "$PLUGIN/README.md" >"$TMP/readme-head.md"
if ! grep -qiE 'fable[- ]tier|fable trigger|Fable worker|\(Fable, ' "$TMP/readme-head.md"; then
  ok "README (above the changelog) has no Fable worker tier"
else
  no "README (above the changelog) has no Fable worker tier"
fi
MKT="$PLUGIN/../../.claude-plugin/marketplace.json"
if [ ! -f "$MKT" ]; then
  echo "  SKIP marketplace description (no marketplace.json beside this plugin)"
elif python3 - "$PLUGIN/.claude-plugin/plugin.json" "$MKT" <<'PY2' 2>/dev/null
import json, sys
pj = json.load(open(sys.argv[1]))
mk = json.load(open(sys.argv[2]))
e = [p for p in mk["plugins"] if p["name"] == "feature-crew"]
assert e and e[0]["description"] == pj["description"], "descriptions differ"
PY2
then
  ok "marketplace description matches plugin.json"
else
  no "marketplace description matches plugin.json"
fi

# A worker that ran on Fable is called out, never offered consent for.
if has_phrase "$OE" "If any model it ran is a Fable model, a worker built code on Fable, which must not happen" &&
  has_phrase "$OE" "never offer to keep Fable or consent to it for a worker" &&
  has_phrase "$OE" "for a worker that ran on Fable ask the user whether to resume it or re-dispatch"; then
  ok "policy calls out a worker that ran on Fable"
else
  no "policy calls out a worker that ran on Fable"
fi

if grep -q 'for c in python3 python "py -3"' "$PLUGIN/bin/model-check.sh" &&
  grep -q 'FEATURE_CREW:-on' "$PLUGIN/bin/model-check.sh" && grep -q 'PYTHONUTF8=1' "$PLUGIN/bin/model-check.sh"; then
  ok "model-check.sh probes for a working interpreter on Windows and honours FEATURE_CREW=off"
else
  no "model-check.sh probes for a working interpreter on Windows and honours FEATURE_CREW=off"
fi

if ! grep -q '"hooks"' "$PLUGIN/.claude-plugin/plugin.json"; then
  ok "plugin.json has no hooks key (hooks/hooks.json is auto-loaded)"
else
  no "plugin.json has no hooks key (hooks/hooks.json is auto-loaded)"
fi

fm="$(sed -n '2,/^---$/p' "$PLUGIN/agents/feature-builder.md")"
case "$fm" in
  *"name: feature-builder"*"background: true"*"isolation: worktree"*) ok "worker frontmatter: name, background, worktree isolation" ;;
  *) no "worker frontmatter: name, background, worktree isolation" ;;
esac

# 0.5.0: three tiers, same prompt. feature-builder-sonnet (sonnet/medium),
# feature-builder (opus/medium), feature-builder-deep (opus/xhigh, from 0.6.0).
fm_line() { sed -n '2,/^---$/p' "$1" | grep -x "$2" >/dev/null; }
S="$PLUGIN/agents/feature-builder-sonnet.md"
D="$PLUGIN/agents/feature-builder-deep.md"
tier_ok() {
  [ -f "$1" ] && fm_line "$1" "name: $2" && fm_line "$1" "model: $3" && fm_line "$1" "effort: $4" &&
    fm_line "$1" "background: true" && fm_line "$1" "isolation: worktree"
}
for spec in "feature-builder-sonnet sonnet medium" "feature-builder opus medium" "feature-builder-deep opus xhigh" \
  "feature-builder-sonnet-code sonnet medium" "feature-builder-code opus medium" "feature-builder-deep-code opus xhigh"; do
  set -- $spec
  if tier_ok "$PLUGIN/agents/$1.md" "$1" "$2" "$3"; then
    ok "$1: own name, model: $2, effort: $3, background, worktree"
  else
    no "$1: own name, model: $2, effort: $3, background, worktree" \
      "$(sed -n '2,/^---$/p' "$PLUGIN/agents/$1.md" 2>&1 | grep -E '^(name|model|effort):')"
  fi
done

# 0.10.0: Code Mode per worker (0.11.0: the default in a Code Mode session).
# The three base tiers drop
# REPL (so they keep direct tools in a Code Mode session); each -code variant
# keeps it, has no disallowedTools line, and says it is the Code Mode variant.
bad=""
for a in feature-builder-sonnet feature-builder feature-builder-deep; do
  fm_line "$PLUGIN/agents/$a.md" "disallowedTools: REPL" || bad="$bad $a"
  c="$PLUGIN/agents/$a-code.md"
  { [ -f "$c" ] && ! sed -n '2,/^---$/p' "$c" | grep -q '^disallowedTools:' &&
    sed -n '2,/^---$/p' "$c" | tr '\n' ' ' | grep -q "Code Mode variant of $a " &&
    has_phrase "$c" "by default in a Code Mode session" && ! has_phrase "$c" "over 10 minutes" &&
    ! has_phrase "$c" "long-running dev server" &&
    has_phrase "$c" "or the feature is frontend work or its checks need a browser"; } || bad="$bad $a-code"
done
has_phrase "$PLUGIN/agents/feature-builder.md" "variant instead by default, except for frontend work or checks that need a browser" ||
  bad="$bad feature-builder(description)"
if [ -z "$bad" ]; then
  ok "base tiers carry disallowedTools: REPL; their -code variants keep REPL, say they are the Code Mode variant and the default in a Code Mode session except for frontend/browser work"
else
  no "base tiers carry disallowedTools: REPL; their -code variants keep REPL, say they are the Code Mode variant and the default in a Code Mode session except for frontend/browser work" "$bad"
fi

# Each agent file's model: equals its TIERS family in bin/model-check.py and
# the alias in the policy table.
if python3 -B - "$PLUGIN" <<'PY2'
import sys
sys.dont_write_bytecode = True
import importlib.util, re, sys
root = sys.argv[1]
spec = importlib.util.spec_from_file_location("mc", root + "/bin/model-check.py")
mc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mc)
pols = [open(root + "/policy/" + f).read() for f in ("orchestrator.md", "orchestrator-core.md")]
for agent, (label, family) in mc.TIERS.items():
  for pol in pols:
    fm = open("%s/agents/%s.md" % (root, agent)).read().split("---")[1]
    model = re.search(r"^model: (\S+)$", fm, re.M).group(1)
    assert model == family, (agent, model, family)
    row = re.search(r"^\| %s \| `feature-crew:%s` .*\| `(\w+)` \|$" % (label, agent), pol, re.M)
    assert row and row.group(1) == family, (agent, row and row.group(1))
    assert "fable" not in family.lower(), agent
  # 0.10.0: the full table's <tier>+code row passes the base tier's alias.
  fm = open("%s/agents/%s-code.md" % (root, agent)).read().split("---")[1]
  assert re.search(r"^model: (\S+)$", fm, re.M).group(1) == family, agent + "-code"
  row = re.search(r"^\| %s\+code \| `feature-crew:%s-code` .*\| `(\w+)` \|$" % (label, agent), pols[0], re.M)
  assert row and row.group(1) == family, (agent + "-code", row and row.group(1))
PY2
then
  ok "agent model:, model-check TIERS and the policy alias tables agree, -code rows included (and none is fable)"
else
  no "agent model:, model-check TIERS and the policy alias tables agree, -code rows included (and none is fable)"
fi

# The core paraphrases the tier rules; their key conditions must match.
for f in orchestrator.md orchestrator-core.md; do
  if has_phrase "$PLUGIN/policy/$f" "concurrency, performance, security, or a cross-cutting refactor" &&
    has_phrase "$PLUGIN/policy/$f" "covers one area, and leaves no open decision"; then
    ok "$f states the deep trigger and the sonnet conditions"
  else
    no "$f states the deep trigger and the sonnet conditions"
  fi
done

# The core repeats the full policy's tier table; the rows must be identical.
tier_rows() { grep -E '^\| (sonnet|opus|deep) \|' "$1"; }
if [ "$(tier_rows "$PLUGIN/policy/orchestrator.md" | wc -l)" -eq 3 ] &&
  [ "$(tier_rows "$PLUGIN/policy/orchestrator.md")" = "$(tier_rows "$PLUGIN/policy/orchestrator-core.md")" ]; then
  ok "core and full policy have the same tier table (tier, agent type, model alias)"
else
  no "core and full policy have the same tier table (tier, agent type, model alias)" \
    "$(diff <(tier_rows "$PLUGIN/policy/orchestrator.md") <(tier_rows "$PLUGIN/policy/orchestrator-core.md") 2>&1 | head -4)"
fi

# 0.11.0: Code Mode per worker: the -code type by default in a Code Mode
# session, else only on the user's request; opt-out, the pre-emptive base
# type, its brief line, roster label and climb.
for f in orchestrator.md orchestrator-core.md; do
  P2="$PLUGIN/policy/$f"
  if ! has_phrase "$P2" "10 min full verify" && ! has_phrase "$P2" "~10 minutes" && ! has_phrase "$P2" "long-running dev server or watcher" &&
    { [ "$f" = orchestrator.md ] || { has_phrase "$P2" "In a Code Mode session" && has_phrase "$P2" "only on request" &&
      has_phrase "$P2" "unless declined or frontend/browser work"; }; } &&
    has_phrase "$P2" "plus \`-code\`, same \`model\`" && has_phrase "$P2" "\"Code mode: on\"" &&
    has_phrase "$P2" "roster tier e.g. \`sonnet+code\`" && has_phrase "$P2" "a climb goes to deep-code" &&
    { [ "$f" = orchestrator-core.md ] || { has_phrase "$P2" "\"Code mode: off\"" &&
      has_phrase "$P2" "or for all workers this session" &&
      has_phrase "$P2" "In a session running Code Mode" && has_phrase "$P2" "only if the user asked for it" &&
      has_phrase "$P2" "default applies only in a Code Mode session" &&
      has_phrase "$P2" "that choice sticks for the feature" &&
      has_phrase "$P2" "A session-wide opt-out gets its own roster item" &&
      has_phrase "$P2" "If the user asks for Code Mode for frontend work, that request wins" &&
      has_phrase "$P2" "pick the base type up front only when the feature is frontend work or its checks need a browser" &&
      has_phrase "$P2" "headless Chrome or Chromium, Playwright, Puppeteer, Cypress, Selenium, Claude in Chrome" &&
      has_phrase "$P2" "Backend work (APIs, services, DB access, CLIs, libraries, scripts, infra) keeps the \`-code\` type" &&
      has_phrase "$P2" "may be split into two workers, the backend on the \`-code\` type and the frontend on the base type" &&
      has_phrase "$P2" "any browser check means the base type" &&
      has_phrase "$P2" "by default, except for frontend work (below)" &&
      has_phrase "$P2" "Each half is then its own feature, with its own slug, branch, roster item and failure ladder" &&
      has_phrase "$P2" "A feature whose area is unclear and whose brief names no browser check is backend work" &&
      has_phrase "$P2" "the failure ladder still takes the feature off Code Mode" &&
      has_phrase "$P2" "A long full verify, a dev server or a watcher does not by itself select the base type" &&
      has_phrase "$P2" "a \`-code\` worker simply runs with the normal tools" &&
      has_phrase "$P2" "keeps its Code Mode choice" &&
      has_phrase "$OF" "(the deep tier), or \`feature-crew:feature-builder-deep-code\` if the worker was a \`-code\` type" &&
      has_phrase "$P2" "A Code Mode session cannot run it"; }; }; then
    ok "$f: Code Mode per worker, -code by default in a Code Mode session (base for frontend/browser work), else on request, opt-out, brief line, roster label, climb"
  else
    no "$f: Code Mode per worker, -code by default in a Code Mode session (base for frontend/browser work), else on request, opt-out, brief line, roster label, climb"
  fi
done

# 0.10.1, 0.14.0: a first -code worker whose browser tooling failed is
# re-dispatched once on its base type, never climbed to deep-code. 0.18.0: a
# verify timeout has its own rule (one resume, then the user).
if has_phrase "$OF" "Check the five rules below first" &&
  has_phrase "$OF" "Code Mode browser failure (check before step 1; the Transient-error rule wins over this one)" &&
  has_phrase "$OF" "A browser failure means a browser check" &&
  has_phrase "$OF" "because the browser tooling did not work under Code Mode" &&
  has_phrase "$OF" "whose report, error or verify log shows one" &&
  has_phrase "$O" "except after a browser failure" &&
  has_phrase "$OF" "not resumed in Code Mode and not climbed to deep-code" &&
  has_phrase "$OF" "the same tier's base agent type" &&
  has_phrase "$OF" "\`crew/<slug>-r<N>\` from the \`-code\` worker's branch" &&
  has_phrase "$OF" "Code Mode was dropped for that worker because its browser tooling did not work under Code Mode" &&
  has_phrase "$OF" "counts as the feature's one ladder step" &&
  has_phrase "$OF" "if the worker was a \`-code\` type and its failure was not a browser failure or a cut or unrun verify (those follow their own rules above)" &&
  has_phrase "$OF" "presume a browser failure unless the log shows no browser installed at all" &&
  has_phrase "$OF" "in a DONE or a NEEDS-ANSWER, comes here too" &&
  has_phrase "$OE" "asking because a browser check is blocked or cannot run goes to the Code Mode browser failure rule in \`orchestrator-failures.md\`" &&
  has_phrase "$OE" "In a Code Mode session, a browser check a feature's first \`-code\` worker reports as not run, not verified or blocked goes to the Code Mode browser failure rule in \`orchestrator-failures.md\` instead" &&
  has_phrase "$OE" "relay any other question in the block. If its log shows no browser installed at all, relay it as usual" &&
  has_phrase "$OF" "In a Code Mode session, when the cause is unclear" &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "named full verify command not run, a \`-code\` browser check blocked (even as NEEDS-ANSWER))" &&
  has_phrase "$OF" "This rule wins over the pre-existing exception (a browser check blocked by browser tooling under Code Mode is neither pre-existing nor a missing tool); Requested-model-unavailable wins over it" &&
  has_phrase "$OF" "A feature's first \`-code\` worker, before any resume or climb" &&
  has_phrase "$OF" "if it fails too, go to step 3 (no resume, no climb" &&
  has_phrase "$OF" "A browser failure from a later \`-code\` worker (after a resume or a climb to deep-code) goes to step 3 as well" &&
  has_phrase "$OF" "the Transient-error rule wins over this one" &&
  has_phrase "$OF" "a transient retry, a restart after a stop or a cut-verify resume does not count" &&
  has_phrase "$OF" "the feature stays off Code Mode and its live branch is \`crew/<slug>-r<N>\`" &&
  has_phrase "$OF" "rule above applies, or the Code Mode browser failure rule or the cut or unrun verify rule does" &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "\`-code\` verify timeout or browser failure"; then
  ok "policy: a -code worker's browser failure re-dispatches its base type once (no Code Mode resume, no deep-code climb)"
else
  no "policy: a -code worker's browser failure re-dispatches its base type once (no Code Mode resume, no deep-code climb)"
fi

# 0.18.0: a -code worker's cut or unrun full verify gets one resume, then the
# user, never a climb; it is no longer part of the browser rule.
if has_phrase "$OF" "Cut or unrun verify on a \`-code\` worker (check before step 1)" &&
  has_phrase "$OF" "exit 124 or 143, the REPL's 10-minute script stop) or ended unrun because the worker did not wait for it" &&
  has_phrase "$OF" "Resume that worker once for this (once per worker, whichever \`-code\` worker of the feature it is)" &&
  has_phrase "$OF" "This resume is not a ladder step" &&
  has_phrase "$OF" "let it go on in the background once its REPL timeout passes, and wait for its completion notification before it reports" &&
  has_phrase "$OF" "stop and ask the user, with the evidence; a base-type worker is one option" &&
  has_phrase "$OF" "Never climb to a higher tier for a timeout" &&
  has_phrase "$OF" "The Transient-error, Requested-model-unavailable and browser failure rules win over this one; it wins over the pre-existing exception (a baseline cut by a timeout is not pre-existing)" &&
  ! has_phrase "$OA" "verify timeout or browser failure"; then
  ok "policy: a -code worker's cut or unrun verify gets one resume, then the user, never a climb"
else
  no "policy: a -code worker's cut or unrun verify gets one resume, then the user, never a climb"
fi

# 0.18.0: a Code Mode session has no task-list tool: the roster is a file.
if has_phrase "$O" "With no task-list tool at all (a Code Mode session has none), keep the roster in one file, \`crew-roster.md\` in this session's scratchpad directory" &&
  has_phrase "$O" "Write the whole file on every event" &&
  has_phrase "$O" "(feature, name or ID, tier, branch, status, gate result, any \`rejection pending\` with the rejected point), the \"Code Mode: off for this session\" choice, and the keep-alive state" &&
  has_phrase "$O" "With neither a task-list tool nor a scratchpad directory, the table below is the only copy" &&
  has_phrase "$O" "Keep one task-list item per worker in this session's task-list tool" &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "(no such tool, e.g. Code Mode: \`crew-roster.md\` in your scratchpad directory)"; then
  ok "roster: crew-roster.md in the scratchpad when there is no task-list tool, task-list sessions unchanged"
else
  no "roster: crew-roster.md in the scratchpad when there is no task-list tool, task-list sessions unchanged"
fi
run_hook compact "$REPO"
if hasf "Re-read the roster before answering about worker status: your task list or, with no task-list tool (Code Mode), crew-roster.md in your scratchpad directory."; then
  ok "compact note: re-read the task list, or crew-roster.md without one"
else
  no "compact note: re-read the task list, or crew-roster.md without one"
fi

# 0.18.0: an interim report is not a worker event.
if has_phrase "$OE" "It is not a worker event and not a No report: no gate, no relay, no ladder, no resume, no CLI model check, no roster change, no roster table, no keep-alive arm; at most one line to the user, and always that line if it carries a DONE or NEEDS-ANSWER block" &&
  has_phrase "$OE" "for a worker you resumed after a \`likely stalled\` offer or to stop leftover work, treat the next DONE or NEEDS-ANSWER as final even if it is marked interim" &&
  has_phrase "$OE" "A later notification for a report already handled that way gets no second gate or report" &&
  has_phrase "$OE" "(not a ladder step; note it in its roster item, see Interim report)" &&
  has_phrase "$OE" "read it too before the first roster update" &&
  has_phrase "$O" "**Dispatching is not executing a plan.** With \`fable-advisor:advisor\` among your available agent types" &&
  has_phrase "$OE" "a final notification for it comes: handle that one as usual" &&
  has_phrase "$OE" "still interim long after, you may resume it with SendMessage to stop its leftover background work and report (not a ladder step)" &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "\`interim report\`: no event, await the final one"; then
  ok "policy: an interim report is not a worker event; the final notification is"
else
  no "policy: an interim report is not a worker event; the final notification is"
fi

# 0.14.0: the README explains the backend/frontend split in a Code Mode session.
R="$PLUGIN/README.md"
if has_phrase "$R" "0.14.0 a Code Mode session routes each feature by area" &&
  has_phrase "$R" "Backend work gets Code Mode only when the orchestrator session itself runs in Code Mode" &&
  has_phrase "$R" "**Frontend and browser work (from 0.14.0).**" &&
  has_phrase "$R" "whose browser check could not run, or failed, because the browser tooling did not work under Code Mode" &&
  has_phrase "$R" "(backend on \`-code\`, frontend on the base agent), each then its own feature" &&
  has_phrase "$R" "A feature of unclear area whose brief names no browser check counts as backend work" &&
  has_phrase "$R" "a browser failure still takes it off Code Mode" &&
  has_phrase "$R" "A browser check such a worker reports as blocked or not run, even as a question to you, goes the same way" &&
  has_phrase "$R" "that re-dispatch is the feature's one ladder step" &&
  grep -q '^- \*\*0.14.0\*\* — Code Mode for backend work' "$R"; then
  ok "README: backend work on -code, frontend/browser work on the base agent in a Code Mode session, 0.14.0 changelog"
else
  no "README: backend work on -code, frontend/browser work on the base agent in a Code Mode session, 0.14.0 changelog"
fi

# The deep worker is both the deep-tier first dispatch and the climb target,
# no longer escalation-only, and it is not a Fable tier.
dd="$(sed -n '2,/^---$/p' "$D" 2>/dev/null)"
case "$dd" in
  *"Escalation-only"* | *"Do NOT use it for"*) no "feature-builder-deep's description is no longer escalation-only" ;;
  *"Fable tier"* | *"model fable"*) no "feature-builder-deep's description no longer calls it a Fable tier" ;;
  *"Deep tier"*"model opus, effort xhigh"*"deep trigger"*"climb"*) ok "feature-builder-deep's description: deep-tier (Opus, xhigh) first dispatch and the climb target" ;;
  *) no "feature-builder-deep's description: deep-tier (Opus, xhigh) first dispatch and the climb target" ;;
esac

sd="$(sed -n '2,/^---$/p' "$S" 2>/dev/null | tr '\n' ' ' | tr -s ' ')"
case "$sd" in
  *"Sonnet tier"*"verify command"*"pattern to copy"*"one area"*"no open decision"*) ok "feature-builder-sonnet's description states the sonnet routing conditions" ;;
  *) no "feature-builder-sonnet's description states the sonnet routing conditions" ;;
esac

# Plugin agent files cannot include shared text, so the tiers are copies.
# Strip the lines allowed to differ (name, the folded description block,
# model, effort, disallowedTools) and the rest must match byte for byte.
strip_fm_diffs() {
  awk '
    /^---$/ { fences++ }
    fences == 1 && /^description:/ { skip = 1; next }
    fences == 1 && skip && /^  / { next }
    { skip = 0 }
    fences == 1 && (/^name: / || /^model: / || /^effort: / || /^disallowedTools: /) { next }
    { print }
  ' "$1"
}
for t in "$S" "$D" "$PLUGIN/agents/feature-builder-sonnet-code.md" "$PLUGIN/agents/feature-builder-code.md" \
  "$PLUGIN/agents/feature-builder-deep-code.md"; do
  if [ -f "$t" ] && [ "$(strip_fm_diffs "$PLUGIN/agents/feature-builder.md")" = "$(strip_fm_diffs "$t")" ]; then
    ok "$(basename "$t" .md) matches feature-builder apart from name, description, model, effort, disallowedTools"
  else
    no "$(basename "$t" .md) matches feature-builder apart from name, description, model, effort, disallowedTools" \
      "$(diff <(strip_fm_diffs "$PLUGIN/agents/feature-builder.md") <(strip_fm_diffs "$t") 2>&1 | head -5)"
  fi
done
if [ "$(ls "$PLUGIN/agents" | wc -l | tr -d ' ')" -eq 6 ]; then
  ok "exactly six worker agent files"
else
  no "exactly six worker agent files" "$(ls "$PLUGIN/agents")"
fi

if has_phrase "$O" "feature-crew:feature-builder" &&
  has_phrase "$O" "fable-advisor:advisor"; then
  ok "policy names the worker and the advisor by their qualified agent names"
else
  no "policy names the worker and the advisor by their qualified agent names"
fi

W="$PLUGIN/agents/feature-builder.md"
if has_phrase "$W" "is reported, never silently worked around" && ! grep -rq 'PROACTIVELY' "$PLUGIN/agents"; then
  ok "worker reports environment problems and its description has no PROACTIVELY"
else
  no "worker reports environment problems and its description has no PROACTIVELY"
fi
if has_phrase "$W" 'subagent_type: "fable-advisor:advisor"' && has_phrase "$W" "/tmp/crew/<slug>/crew-review.diff"; then
  ok "worker consults the advisor and writes its review diff outside the tree"
else
  no "worker consults the advisor and writes its review diff outside the tree"
fi

if [ "$(grep -c '^advisor: ' "$W")" -eq 2 ]; then
  ok "both final blocks (DONE, NEEDS-ANSWER) carry an advisor: line"
else
  no "both final blocks (DONE, NEEDS-ANSWER) carry an advisor: line" "found $(grep -c '^advisor: ' "$W")"
fi

if [ "$(grep -c '^model: <' "$W")" -eq 2 ]; then
  ok "both final blocks (DONE, NEEDS-ANSWER) carry a model: line"
else
  no "both final blocks (DONE, NEEDS-ANSWER) carry a model: line" "found $(grep -c '^model: <' "$W")"
fi

# 0.5.0: the label comes from the model-check hook line, not the worker's
# model: line, and a fallback reads WORKER FELL BACK TO <model>.
if has_phrase "$OE" "WORKER FELL BACK TO <model>" && ! has_phrase "$OA" "WORKER RAN DEGRADED" &&
  has_phrase "$OE" "not the worker's \`model:\` line (informational only), decides the label" &&
  has_phrase "$OE" "as chosen (<tier> tier)" && has_phrase "$OE" "FELL BACK: requested <requested>, ran <model>" &&
  has_phrase "$OE" "model could not be confirmed"; then
  ok "orchestrator labels from the model-check line: as chosen / WORKER FELL BACK TO / unconfirmed"
else
  no "orchestrator labels from the model-check line: as chosen / WORKER FELL BACK TO / unconfirmed"
fi

if has_phrase "$OE" "If no \`[feature-crew]\` line arrives with the report, run the check yourself" &&
  has_phrase "$OE" "bin/model-check.sh\" --agent <agent ID>" &&
  has_phrase "$PLUGIN/bin/session-start.sh" "feature-crew root (for the model check CLI)"; then
  ok "orchestrator falls back to the model-check CLI, and the hook prints the plugin root"
else
  no "orchestrator falls back to the model-check CLI, and the hook prints the plugin root"
fi

run_hook startup "$REPO"
if has "feature-crew root (for the model check CLI): $PLUGIN"; then
  ok "session-start prints the plugin root"
else
  no "session-start prints the plugin root" "${OUT:0:200}"
fi

# A fell-back run or a refused model never climbs onto the same model.
if has_phrase "$OF" "Requested model unavailable (check before step 1)" &&
  ! has_phrase "$OA" "Fable unavailable" &&
  has_phrase "$OF" "skip the whole ladder: no resume, no climb onto the same unavailable model" &&
  has_phrase "$OF" "the model check says the worker FELL BACK" &&
  has_phrase "$OF" "billing or authentication error"; then
  ok "orchestrator asks instead of escalating when the requested model is unavailable"
else
  no "orchestrator asks instead of escalating when the requested model is unavailable"
fi

# Routing: ordered rules, first match wins, stated in the brief, and the
# model alias passed as the Agent model parameter too.
sed -n '/^## Pick the worker tier/,/^## Keep a roster/p' "$O" >"$TMP/rt.txt"
r1="$(grep -n '^1\. The user named a model or tier' "$TMP/rt.txt" | cut -d: -f1)"
r2="$(grep -n '^2\. A deep trigger' "$TMP/rt.txt" | cut -d: -f1)"
r3="$(grep -n '^3\. Sonnet tier only if all of these hold' "$TMP/rt.txt" | cut -d: -f1)"
r4="$(grep -n '^4\. Otherwise → opus tier' "$TMP/rt.txt" | cut -d: -f1)"
if [ -n "$r1" ] && [ -n "$r2" ] && [ -n "$r3" ] && [ -n "$r4" ] &&
  [ "$r1" -lt "$r2" ] && [ "$r2" -lt "$r3" ] && [ "$r3" -lt "$r4" ] &&
  has_phrase "$TMP/rt.txt" "the first that matches decides" &&
  has_phrase "$TMP/rt.txt" "migration, a schema or data model, concurrency, performance, security, or a cross-cutting refactor" &&
  has_phrase "$TMP/rt.txt" "names a verify command, names an existing pattern in the codebase to copy, covers one area, and leaves no open decision" &&
  has_phrase "$TMP/rt.txt" "The brief states the tier and the rule that chose it"; then
  ok "routing: four ordered rules, first match wins, brief states tier and rule"
else
  no "routing: four ordered rules, first match wins, brief states tier and rule" "r1=$r1 r2=$r2 r3=$r3 r4=$r4"
fi

if has_phrase "$TMP/rt.txt" "pass the tier's model alias as the Agent tool's \`model\` parameter" &&
  has_phrase "$TMP/rt.txt" "\`feature-crew:feature-builder-sonnet\` (Sonnet, effort medium) | \`sonnet\`" &&
  has_phrase "$TMP/rt.txt" "\`feature-crew:feature-builder\` (Opus, effort medium) | \`opus\`" &&
  has_phrase "$TMP/rt.txt" "\`feature-crew:feature-builder-deep\` (Opus, effort xhigh) | \`opus\`" &&
  ! has_phrase "$OA" "First dispatch is always"; then
  ok "routing: every dispatch passes the tier's model alias as the Agent model parameter"
else
  no "routing: every dispatch passes the tier's model alias as the Agent model parameter"
fi

# One climb: sonnet/opus climb once to the deep tier; the deep tier asks,
# offering a fresh deep-tier worker at max effort (never a Fable worker).
if has_phrase "$OF" "From the sonnet or opus tier: dispatch a fresh \`feature-crew:feature-builder-deep\` with \`model: \"opus\"\` (the deep tier)" &&
  has_phrase "$OF" "From the deep or deep+code tier: no climb" &&
  has_phrase "$OF" "offer as one of the options a fresh deep-tier worker at \`max\` effort" &&
  has_phrase "$OF" "Dispatch it only once the user picks it" &&
  has_phrase "$OF" "with \`model: \"opus\"\` and \`effort: \"max\"\`" &&
  has_phrase "$OF" "Every dispatch for any other feature leaves the effort parameter out" &&
  has_phrase "$OF" "needs Claude Code 2.1.292 or later" &&
  has_phrase "$OF" "say that max is not available there" &&
  has_phrase "$OF" "Never offer a Fable worker" &&
  ! has_phrase "$OA" "offer a fresh worker at \`xhigh\` effort" &&
  has_phrase "$OF" "At most one model climb happens per feature"; then
  ok "ladder: one climb from sonnet/opus to the deep tier; the deep tier asks, offering effort max"
else
  no "ladder: one climb from sonnet/opus to the deep tier; the deep tier asks, offering effort max"
fi

# Rate-limit/overload errors are transient: exactly one retry of the same
# worker and brief, never the ladder, then the user.
if has_phrase "$OF" "Transient error (check before step 1)" &&
  has_phrase "$OF" "rate-limit or overload error, retry exactly once per feature" &&
  has_phrase "$OF" "same worker type with the same brief" &&
  has_phrase "$OF" "unless the Transient-error or Requested-model-unavailable rule above applies" &&
  has_phrase "$OF" "do not climb the ladder on transient errors" &&
  ! has_phrase "$OA" "billing, rate-limit or overload error"; then
  ok "orchestrator retries a rate-limit/overload failure once, then asks; billing/auth go straight to the user"
else
  no "orchestrator retries a rate-limit/overload failure once, then asks; billing/auth go straight to the user"
fi

# has_phrase itself: a phrase split across a line break still matches.
printf 'alpha beta\ngamma   delta\n' >"$TMP/wrap.txt"
if has_phrase "$TMP/wrap.txt" "beta gamma delta" && ! has_phrase "$TMP/wrap.txt" "beta delta"; then
  ok "phrase checks fold line wraps and repeated spaces"
else
  no "phrase checks fold line wraps and repeated spaces"
fi

# Verify-first: a check per criterion planned before coding, evidence per
# criterion in DONE, output in a log outside the tree that the advisor reads.
if has_phrase "$W" "proves each acceptance criterion" && has_phrase "$W" "crew-verify.log" &&
  has_phrase "$W" "per acceptance criterion" && has_phrase "$W" "not verified: <why>"; then
  ok "worker plans checks per criterion, logs output outside the tree, maps criteria to evidence"
else
  no "worker plans checks per criterion, logs output outside the tree, maps criteria to evidence"
fi

r7="$(sed -n '/^7\. \*\*Review/,/^8\. /p' "$W")"
case "$r7" in
  *crew-review.diff*crew-verify.log*) ok "worker hands the advisor its verify log with the review diff" ;;
  *) no "worker hands the advisor its verify log with the review diff" ;;
esac

if has_phrase "$O" "names the verify command" && has_phrase "$O" "ownership of the test files"; then
  ok "orchestrator briefs grant test-file ownership and name verify commands"
else
  no "orchestrator briefs grant test-file ownership and name verify commands"
fi

if has_phrase "$OF" "feature-crew:feature-builder-deep" && has_phrase "$OF" "crew/<slug>-deep" &&
  has_phrase "$OF" "Resume the same worker once" && has_phrase "$OF" "ask the user how to proceed" &&
  has_phrase "$OF" "baseline run"; then
  ok "orchestrator escalates: resume once, then feature-builder-deep on crew/<slug>-deep, then ask"
else
  no "orchestrator escalates: resume once, then feature-builder-deep on crew/<slug>-deep, then ask"
fi

steps="$(grep -o '^[0-9]\. \*\*' "$W" | cut -c1 | tr -d '\n')"
if [ "$steps" = 12345678 ]; then ok "worker steps are numbered 1-8 in order"; else no "worker steps are numbered 1-8 in order" "got $steps"; fi

# Claude Code's worktree guard refuses nested $(git ...) in an isolated
# worker (seen live), so the worker's instructions must not use it.
if ! grep -q '"\$(git ' "$W" && has_phrase "$W" 'git -C <worktree> diff -U25 <base>...HEAD > /tmp/crew/<slug>/crew-review.diff'; then
  ok "worker's diff instructions use plain git -C commands, no nested \$(git ...)"
else
  no "worker's diff instructions use plain git -C commands, no nested \$(git ...)"
fi

# The review must come after the commit: <base>...HEAD only sees commits.
c="$(grep -n '^6\. \*\*Commit' "$W" | cut -d: -f1)"
r="$(grep -n '^7\. \*\*Review' "$W" | cut -d: -f1)"
if [ -n "$c" ] && [ -n "$r" ] && [ "$c" -lt "$r" ]; then
  ok "worker reviews after committing"
else
  no "worker reviews after committing" "commit=$c review=$r"
fi

if has_phrase "$OE" "accept only \`advisor: reviewed" && has_phrase "$W" "advisor: <one of: reviewed"; then
  ok "orchestrator accepts only a 'reviewed' advisor line, which the worker can emit"
else
  no "orchestrator accepts only a 'reviewed' advisor line, which the worker can emit"
fi

if has_phrase "$OE" "Fallback review" && has_phrase "$OE" "worktree list --porcelain"; then
  ok "orchestrator falls back to its own review against the worker's worktree"
else
  no "orchestrator falls back to its own review against the worker's worktree"
fi

# A run_in_background subagent's completion notice goes to the top-level
# session, never to the worker that started it (seen live: a 68-minute stall).
if has_phrase "$W" "Never set \`run_in_background: true\` on an Agent call: that completion notice goes to the top-level session, not to you." &&
  ! grep -q 'FOREGROUND' "$W"; then
  ok "worker never sets run_in_background on an Agent call"
else
  no "worker never sets run_in_background on an Agent call"
fi
# 0.10.0 (live re-probe): every Agent dispatch in a worker returns
# async_launched and the verdict arrives only as a task-notification that
# wakes the worker; Poll never delivered one. The text is fable-advisor's too.
ASYNC="Agent dispatches return async_launched: the advisor's verdict arrives later as a task-notification that wakes you. Do not poll or sleep for it. If you need the verdict before going on, end your turn with the single line \`WAITING-ADVISOR <agentId>\` and continue when the notification arrives. Never report DONE or NEEDS-ANSWER, or act on a consultation, before its verdict arrives."
bad=""
for f in "$PLUGIN"/agents/*.md; do
  { has_phrase "$f" "$ASYNC" &&
    has_phrase "$f" "An advisor that ends without a verdict counts as a failed dispatch (\`advisor: not consulted: <why>\`). So does one the orchestrator tells you has not answered." &&
    has_phrase "$f" "never end your turn to wait for a command (\`WAITING-ADVISOR\` is for an advisor's verdict only)" &&
    has_phrase "$f" "Your final message must be exactly one of these two blocks, nothing else (a step-4 \`WAITING-ADVISOR\` line is not a final message; if the harness asks for a hand-back then, send that line as its message)"; } ||
    bad="$bad $(basename "$f")"
done
if [ -z "$bad" ]; then
  ok "every worker waits for the async verdict with WAITING-ADVISOR (fable-advisor's text), never DONE before it"
else
  no "every worker waits for the async verdict with WAITING-ADVISOR (fable-advisor's text), never DONE before it" "$bad"
fi
# 0.18.0: Poll is named once per worker, for a command the REPL moved to the
# background (step 5), never for the advisor's verdict.
bad="$(grep -rlw 'Poll' "$PLUGIN/policy" "$PLUGIN/README.md")"
for f in "$PLUGIN"/agents/*.md; do
  { [ "$(grep -cw 'Poll' "$f")" -eq 1 ] && sed -n '/^5\. \*\*Verify/,/^6\. /p' "$f" | grep -qw 'Poll'; } || bad="$bad $(basename "$f")"
done
if [ -z "$bad" ]; then
  ok "Poll is named only in the workers' step 5, once; not in the policy or README"
else
  no "Poll is named only in the workers' step 5, once; not in the policy or README" "$bad"
fi
if has_phrase "$W" "when that passes, the command is not killed but goes on in the background" &&
  has_phrase "$W" "Do not start the command again: call \`Poll\` until its completion arrives and take the exit code from that" &&
  has_phrase "$W" "never report DONE or NEEDS-ANSWER while a command you need is still running" &&
  has_phrase "$W" "with \`TaskStop\` (or by killing the process) before your final report" &&
  has_phrase "$W" "A script itself is stopped after 10 minutes, so keep an awaited limit well under that" &&
  has_phrase "$W" "it kills the command, so size it for a full run" &&
  has_phrase "$W" "With direct tools, if you background a command, keep working or wait on it with Monitor" &&
  ! has_phrase "$W" "Code Mode cannot"; then
  ok "worker: how to wait for a long command in Code Mode and with direct tools"
else
  no "worker: how to wait for a long command in Code Mode and with direct tools"
fi
# The orchestrator: a WAITING-ADVISOR completion is not a worker event and
# not a No report; a misrouted notice goes only to the worker waiting on it.
if has_phrase "$OE" "not a worker event and not a No report" &&
  has_phrase "$OE" "no CLI model check, no roster table and no keep-alive arm; leave its roster item unchanged" &&
  has_phrase "$OE" "Reply in one line at most, or not at all" &&
  has_phrase "$OE" "A completion from that worker after its DONE (a late verdict waking it) is not a worker event" &&
  has_phrase "$OE" "likely stalled\` line (the hook adds it on any prompt, a keep-alive wake included, once a wait passes 30 minutes, at most once per 30 minutes per wait): make its offer to the user in one line" &&
  has_phrase "$OE" "resume that worker with SendMessage: \"advisor <id> has not answered; carry on with \`advisor: not consulted: no verdict\`; use the verdict if it arrives before you report, ignore it after\" (not a ladder step; note it in its roster item, see Interim report), or stop it; act only on the user's answer" &&
  ! has_phrase "$OA" "If the user asks about a waiting worker" &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "- \`likely stalled\` line: make its offer; act on the answer." &&
  ! has_phrase "$OA" "second keep-alive wake since" &&
  has_phrase "$OE" "no DONE or NEEDS-ANSWER block (or \`WAITING-ADVISOR\` line)" &&
  has_phrase "$OE" "for an agent this session did not dispatch (never your own fallback-review advisor)" &&
  has_phrase "$OE" "to the worker that ended its turn with \`WAITING-ADVISOR <that id>\`" &&
  ! has_phrase "$OA" "while a worker says it is waiting on one" &&
  has_phrase "$O" "no worker owns" &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "unowned" &&
  has_phrase "$OE" "inside every feature-builder worker type, \`-code\` workers included" &&
  has_phrase "$PLUGIN/policy/orchestrator-core.md" "(no DONE/NEEDS-ANSWER block or \`WAITING-ADVISOR\` line, no error, not stopped)"; then
  ok "policy: WAITING-ADVISOR is not a worker event or a No report; forwarding only to the worker waiting on that id"
else
  no "policy: WAITING-ADVISOR is not a worker event or a No report; forwarding only to the worker waiting on that id"
fi
# The max-effort offer for a deep-code worker names the deep-code agent type.
if has_phrase "$OF" "From the deep or deep+code tier: no climb" &&
  has_phrase "$OF" "(\`feature-crew:feature-builder-deep-code\` for a \`-code\` worker)" &&
  ! has_phrase "$OA" "Code Mode may not suit a feature whose full verify command runs long"; then
  ok "policy: the max-effort offer names feature-builder-deep-code for a -code worker; a long verify no longer rules out Code Mode"
else
  no "policy: the max-effort offer names feature-builder-deep-code for a -code worker; a long verify no longer rules out Code Mode"
fi

if has_phrase "$W" "ask it once more only if a fix changed"; then
  ok "worker re-asks the advisor only after a behaviour change"
else
  no "worker re-asks the advisor only after a behaviour change"
fi

# isolation: worktree starts each worker on a Claude Code-made
# worktree-agent-<id> branch, abandoned once it switches to crew/<slug> (seen
# live: one leftover per worker). The worker deletes it, safely only.
if has_phrase "$W" "worktree-agent-" && has_phrase "$W" "git branch -d"; then
  ok "worker deletes its worktree-agent-* starting branch with git branch -d"
else
  no "worker deletes its worktree-agent-* starting branch with git branch -d"
fi

if ! has_phrase "$W" "git branch -D"; then
  ok "worker never force-deletes a branch (no git branch -D)"
else
  no "worker never force-deletes a branch (no git branch -D)"
fi

# Resumed workers repeated open: items the orchestrator had already handled.
if has_phrase "$W" "re-check every item"; then
  ok "worker re-checks its open: items on a revision"
else
  no "worker re-checks its open: items on a revision"
fi

if has_phrase "$OF" "Stopped by the user" &&
  has_phrase "$OE" "arrives here instead of in its worker" &&
  has_phrase "$OF" "diff --cached --binary"; then
  ok "orchestrator handles stopped workers and forwards misrouted subagent results"
else
  no "orchestrator handles stopped workers and forwards misrouted subagent results"
fi

# 0.4.1: token discipline. A two-consultation advisor budget, diff-first
# reviews with a fix-diff re-review, quiet checks, and a quiet verify command
# in each brief. No "smaller slices" rule (dropped by design).
if has_phrase "$W" "at most two planned consultations" && has_phrase "$W" "one on the design" &&
  has_phrase "$W" "one verification review of your final diff" &&
  has_phrase "$W" "Consult mid-way only after two failed attempts" &&
  ! has_phrase "$W" "two viable approaches"; then
  ok "worker states the two-consultation advisor budget, no two-approaches trigger"
else
  no "worker states the two-consultation advisor budget, no two-approaches trigger"
fi

if has_phrase "$W" "diff -U25 <base>...HEAD > /tmp/crew/<slug>/crew-review.diff" &&
  has_phrase "$W" "start from the diff, read only the log's run headers and tail" &&
  has_phrase "$W" "diff -U25 <reviewed-commit>..HEAD > /tmp/crew/<slug>/crew-fix.diff" && has_phrase "$W" "cannot name the reviewed commit"; then
  ok "worker sends a -U25 diff first and re-reviews only the fix diff"
else
  no "worker sends a -U25 diff first and re-reviews only the fix diff"
fi

# 0.6.2: worker scratch files live in literal /tmp/crew/<slug>/ (the worktree
# guard refused writes into .git/worktrees/<name>); the three agent files share
# one prompt body, nothing tells a worker to use <gitdir>, and the path is
# spelled only in the worker prompts (0.15.0: the gate's own crew-gate.log
# there is the one exception).
body() { sed '1,/^---$/d' "$1" | sed '1,/^---$/d'; }
bad=""
for f in "$PLUGIN"/agents/*.md; do [ "$(body "$W")" = "$(body "$f")" ] || bad="$bad $(basename "$f")"; done
if [ -z "$bad" ]; then
  ok "every worker agent file carries the same prompt body"
else
  no "every worker agent file carries the same prompt body" "$bad"
fi
if ! grep -l 'absolute-git-dir\|<gitdir>' "$PLUGIN"/agents/*.md >/dev/null &&
  has_phrase "$W" "mkdir -p /tmp/crew/<slug>" && has_phrase "$W" "check script goes in \`/tmp/crew/<slug>/\`" &&
  has_phrase "$W" "then the log path, /tmp/crew/<slug>/crew-verify.log" &&
  [ -z "$(grep -rn '/tmp/crew/' "$PLUGIN" --exclude-dir=agents --exclude=run-tests.sh | grep -v 'crew-gate')" ]; then
  ok "worker scratch files go to /tmp/crew/<slug>/, spelled only in the worker prompts"
else
  no "worker scratch files go to /tmp/crew/<slug>/, spelled only in the worker prompts" "$(grep -rn 'absolute-git-dir\|<gitdir>' "$PLUGIN"/agents; grep -rn '/tmp/crew/' "$PLUGIN" --exclude-dir=agents --exclude=run-tests.sh | grep -v crew-gate)"
fi
if has_phrase "$W" "deliver your report with \`SubagentHandback\`, send the whole block as its \`message\`; if that call is refused, write the same block as your final plain-text message"; then
  ok "worker sends its report through SubagentHandback, plain text if refused"
else
  no "worker sends its report through SubagentHandback, plain text if refused"
fi
for f in orchestrator-events.md orchestrator-core.md; do
  P2="$PLUGIN/policy/$f"
  if has_phrase "$P2" "**No report**" && has_phrase "$P2" "not a ladder step" && has_phrase "$P2" "failed DONE" &&
    ! grep -q 'git -C <worktree> rev-parse --absolute-git-dir' "$P2"; then
    ok "$f resumes a worker once for a missing report and does not look for its log in <gitdir>"
  else
    no "$f resumes a worker once for a missing report and does not look for its log in <gitdir>"
  fi
done
if has_phrase "$OE" "the path its DONE block's \`verified:\` line names" && has_phrase "$PLUGIN/policy/orchestrator-core.md" "verify log: the path in its DONE block"; then
  ok "fallback review takes the worker's verify log path from its DONE block"
else
  no "fallback review takes the worker's verify log path from its DONE block"
fi

r5="$(sed -n '/^5\. \*\*Verify/,/^6\. /p' "$W")"
if printf '%s\n' "$r5" >"$TMP/r5.txt" && has_phrase "$TMP/r5.txt" "only the tests affected by your change" &&
  has_phrase "$TMP/r5.txt" "failures-only reporter" && has_phrase "$TMP/r5.txt" "full suite once more, at the end, after the baseline" &&
  has_phrase "$TMP/r5.txt" "tail -n 40 /tmp/crew/<slug>/crew-verify.log" &&
  [ "$(grep -c 'crew-verify.log' "$TMP/r5.txt")" -le 3 ]; then
  ok "worker keeps check output out of context (quiet checks, tail -n 40)"
else
  no "worker keeps check output out of context (quiet checks, tail -n 40)"
fi

if has_phrase "$O" "quiet one the worker runs while iterating" && has_phrase "$O" "failures-only"; then
  ok "orchestrator briefs name a quiet verify command next to the full one"
else
  no "orchestrator briefs name a quiet verify command next to the full one"
fi

if ! grep -rqi 'smaller slice' "$PLUGIN/agents" "$PLUGIN/policy"; then
  ok "no smaller-slices rule"
else
  no "no smaller-slices rule"
fi

echo "model check"

# Fixture transcripts for bin/model-check.py. fx writes, under a throwaway
# CLAUDE_CONFIG_DIR, one parent session transcript with the Agent call and its
# result, and the worker's transcript (and .meta.json when asked):
#   fx <agent id> <tool-use id> <agent type> <name> <meta 0|1> <rows>
# <rows> is a comma list of model[@message id[@output tokens]]; "none" writes
# no worker transcript at all.
if ! command -v python3 >/dev/null 2>&1; then
  echo "  SKIP model check (no python3)"
else
MC="$PLUGIN/bin/model-check.sh"
CFG="$TMP/cfg"
SID="sess-1"
PARENT="$CFG/projects/proj/$SID.jsonl"
SUB="$CFG/projects/proj/$SID/subagents"
mkdir -p "$SUB"
LEDGER="$CFG/feature-crew/ledger/$SID.jsonl"
cat >"$TMP/fx.py" <<'PY'
import json, sys
parent, sub, aid, use, atype, name, meta, rows = sys.argv[1:9]
call = {"description": "Build " + name, "subagent_type": atype, "prompt": "brief", "run_in_background": True}
if name != "-":
    call["name"] = name
with open(parent, "a") as f:
    f.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": "claude-fable-5-2",
        "content": [{"type": "tool_use", "id": use, "name": "Agent", "input": call}]}}) + "\n")
    f.write(json.dumps({"type": "user", "toolUseResult": {"agentId": aid, "status": "async_launched"},
        "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": use,
        "content": [{"type": "text", "text": "Async agent launched successfully.\nagentId: %s" % aid}]}]}}) + "\n")
if meta == "1":
    json.dump({"agentType": atype, "description": "Build " + name, "toolUseId": use},
              open("%s/agent-%s.meta.json" % (sub, aid), "w"))
if rows != "none":
    with open("%s/agent-%s.jsonl" % (sub, aid), "w") as f:
        f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "brief"}}) + "\n")
        for i, r in enumerate(rows.split(",")):
            parts = r.split("@")
            model = parts[0]
            mid = parts[1] if len(parts) > 1 else "msg-%s-%d" % (aid, i)
            out = int(parts[2]) if len(parts) > 2 else 10
            f.write(json.dumps({"type": "assistant", "timestamp": "2026-11-10T10:00:%02d.000Z" % i,
                "uuid": "u%d" % i, "message": {"id": mid, "model": model, "role": "assistant",
                "content": [{"type": "text", "text": "x"}],
                "usage": {"input_tokens": 1, "output_tokens": out, "cache_read_input_tokens": 100,
                          "cache_creation_input_tokens": 5}}}) + "\n")
PY
fx() { python3 "$TMP/fx.py" "$PARENT" "$SUB" "$@"; }

# notify <agent id> <tool-use id>: run the hook on a task-notification.
# handback <from>: run it on a subagent hand-back message.
hook_in() {
  python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "transcript_path": sys.argv[2], "hook_event_name": "UserPromptSubmit", "prompt": sys.argv[3]}))' "$SID" "$PARENT" "$1"
}
notify() {
  OUT="$(hook_in "<task-notification>
<task-id>$1</task-id>
<tool-use-id>$2</tool-use-id>
<status>completed</status>
<summary>Agent finished</summary>
<result>DONE
branch: crew/x</result>
</task-notification>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
  RC=$?
}
handback() {
  OUT="$(hook_in "Another Claude session sent a message:
<agent-message from=\"$1\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
  DONE
  branch: crew/x
</agent-message>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
  RC=$?
}
ledger_last() { tail -n 1 "$LEDGER" 2>/dev/null; }
ledger_rows() { if [ -f "$LEDGER" ]; then wc -l <"$LEDGER" | tr -d ' '; else echo 0; fi; }
lj() { ledger_last | python3 -c 'import json,sys; r=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1" 2>/dev/null; }

fx aS toolu_S feature-crew:feature-builder-sonnet son 0 "claude-sonnet-5-5"
notify aS toolu_S
if [ "$RC" -eq 0 ] && has '"hookEventName": "UserPromptSubmit"' &&
  has "[feature-crew] worker son ran claude-sonnet-5-5 as chosen (sonnet tier)."; then
  ok "as-chosen: sonnet tier on a Sonnet model"
else
  no "as-chosen: sonnet tier on a Sonnet model" "$OUT"
fi

fx aO toolu_O feature-crew:feature-builder opu 0 "claude-opus-5-5"
notify aO toolu_O
if has "worker opu ran claude-opus-5-5 as chosen (opus tier)."; then ok "as-chosen: opus tier on an Opus model"; else no "as-chosen: opus tier on an Opus model" "$OUT"; fi

fx aF toolu_F feature-crew:feature-builder-deep dp 0 "claude-opus-5-5"
notify aF toolu_F
if has "worker dp ran claude-opus-5-5 as chosen (deep tier)." && [ "$(lj 'r["requested"]')" = deep ]; then
  ok "as-chosen: deep tier on an Opus model"
else
  no "as-chosen: deep tier on an Opus model" "$OUT"
fi

# 0.10.0: a -code (Code Mode) worker is checked as its base tier; the ledger
# keeps its own agent type.
if python3 -B - "$PLUGIN" <<'PY2'
import sys
sys.dont_write_bytecode = True
import importlib.util
spec = importlib.util.spec_from_file_location("mc", sys.argv[1] + "/bin/model-check.py")
mc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mc)
for base, want in (("feature-builder-sonnet", ("sonnet", "sonnet")), ("feature-builder", ("opus", "opus")),
                   ("feature-builder-deep", ("deep", "opus"))):
    for t in (base, base + "-code", "feature-crew:" + base, "feature-crew:" + base + "-code"):
        assert mc.tier_of(t) == want, (t, mc.tier_of(t))
for t in ("other-plugin:feature-builder-code", "feature-builder-code-code", "general-purpose-code", "-code"):
    assert mc.tier_of(t) is None, t
PY2
then
  ok "tier_of maps all six worker types (bare or plugin-scoped) to their tier, -code to its base"
else
  no "tier_of maps all six worker types (bare or plugin-scoped) to their tier, -code to its base"
fi
fx aC toolu_C feature-crew:feature-builder-deep-code dc 0 "claude-opus-5-5"
notify aC toolu_C
if has "worker dc ran claude-opus-5-5 as chosen (deep tier)." && [ "$(lj 'r["requested"]')" = deep ] &&
  [ "$(lj 'r["agent_type"]')" = feature-crew:feature-builder-deep-code ]; then
  ok "as-chosen: a deep-code worker on an Opus model is the deep tier; the ledger keeps its -code type"
else
  no "as-chosen: a deep-code worker on an Opus model is the deep tier; the ledger keeps its -code type" "$OUT"
fi

# 0.6.0: the deep tier runs on Opus; a deep worker that ran on Fable is not
# as chosen.
fx aB toolu_B feature-crew:feature-builder-deep fb 0 "claude-fable-5-2"
notify aB toolu_B
if has "worker fb FELL BACK: requested opus (deep tier), ran claude-fable-5-2." && has "WORKER FELL BACK TO claude-fable-5-2" &&
  [ "$(lj 'r["verdict"]')" = fell-back ]; then
  ok "fell-back: deep tier (opus) requested, Fable ran"
else
  no "fell-back: deep tier (opus) requested, Fable ran" "$OUT"
fi

fx aM toolu_M feature-crew:feature-builder mix 0 "claude-opus-5-5,claude-sonnet-5-5,claude-opus-5-5"
notify aM toolu_M
if has "worker mix FELL BACK: requested opus, ran claude-opus-5-5, claude-sonnet-5-5." &&
  has "WORKER FELL BACK TO claude-sonnet-5-5" &&
  [ "$(lj 'r["actual"]')" = "['claude-opus-5-5', 'claude-sonnet-5-5']" ]; then
  ok "mixed models count as fell-back, every model listed once"
else
  no "mixed models count as fell-back, every model listed once" "$OUT"
fi

fx aY toolu_Y feature-crew:feature-builder-sonnet syn 0 "claude-sonnet-5-5,<synthetic>,claude-sonnet-5-5"
notify aY toolu_Y
if has "worker syn ran claude-sonnet-5-5 as chosen" && [ "$(lj 'r["actual"]')" = "['claude-sonnet-5-5']" ] &&
  [ "$(lj 'r["usage"]["messages"]')" = 2 ]; then
  ok "<synthetic> rows are ignored"
else
  no "<synthetic> rows are ignored" "$OUT"
fi

fx aD toolu_D feature-crew:feature-builder dup 0 "claude-opus-5-5@m1@100,claude-opus-5-5@m1@100,claude-opus-5-5@m2@50"
notify aD toolu_D
if [ "$(lj 'r["usage"]["output_tokens"]')" = 150 ] && [ "$(lj 'r["usage"]["cache_read_input_tokens"]')" = 200 ] &&
  [ "$(lj 'r["usage"]["messages"]')" = 2 ]; then
  ok "usage is summed once per message.id"
else
  no "usage is summed once per message.id" "$(ledger_last)"
fi

# Ledger row: every field, under CLAUDE_CONFIG_DIR.
if [ -f "$LEDGER" ] && [ "$(lj 'sorted(r)')" = "['actual', 'agent_id', 'agent_type', 'description', 'ended_at', 'requested', 'usage', 'verdict']" ] &&
  [ "$(lj 'r["agent_id"]')" = aD ] && [ "$(lj 'r["agent_type"]')" = feature-crew:feature-builder ] &&
  [ "$(lj 'r["description"]')" = "Build dup" ] && [ "$(lj 'r["requested"]')" = opus ] &&
  [ "$(lj 'r["verdict"]')" = as-chosen ] && [ "$(lj 'r["ended_at"]')" = 2026-11-10T10:00:02.000Z ]; then
  ok "ledger row written to <CLAUDE_CONFIG_DIR>/feature-crew/ledger/<session_id>.jsonl with every field"
else
  no "ledger row written to <CLAUDE_CONFIG_DIR>/feature-crew/ledger/<session_id>.jsonl with every field" "$(ledger_last)"
fi
if [ ! -e "$HOME/.claude/feature-crew/ledger/$SID.jsonl" ]; then
  ok "CLAUDE_CONFIG_DIR is honoured (nothing written under ~/.claude)"
else
  no "CLAUDE_CONFIG_DIR is honoured (nothing written under ~/.claude)"
fi

# Missing .meta.json: the agent type comes from the parent's Agent call (every
# fixture above has no meta). The reverse: no parent call, meta.json only.
python3 -c 'import json,sys; json.dump({"agentType": "feature-crew:feature-builder-sonnet", "description": "meta only", "name": "metaw"}, open(sys.argv[1], "w"))' "$SUB/agent-aT.meta.json"
python3 -c 'import json,sys; open(sys.argv[1], "w").write(json.dumps({"type": "assistant", "timestamp": "t", "message": {"id": "z", "model": "claude-sonnet-5-5", "usage": {"output_tokens": 1}}}) + "\n")' "$SUB/agent-aT.jsonl"
notify aT toolu_none
if has "worker metaw ran claude-sonnet-5-5 as chosen (sonnet tier)."; then
  ok "agent type from the parent call without .meta.json, and from .meta.json without a parent call"
else
  no "agent type from the parent call without .meta.json, and from .meta.json without a parent call" "$OUT"
fi

# Both completion forms: a hand-back by agent id and by name.
fx aH toolu_H feature-crew:feature-builder-sonnet hb 1 "claude-sonnet-5-5"
handback aH
o1="$OUT"
handback hb
if case "$o1" in *"worker hb ran claude-sonnet-5-5 as chosen"*) true ;; *) false ;; esac &&
  has "worker hb ran claude-sonnet-5-5 as chosen"; then
  ok "a subagent hand-back <agent-message from=...> is checked, by agent id and by name"
else
  no "a subagent hand-back <agent-message from=...> is checked, by agent id and by name" "$o1 | $OUT"
fi

n="$(ledger_rows)"
OUT="$(hook_in "<agent-message from=\"aH\">
Still working, quick question about the schema?
</agent-message>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
if [ -z "$OUT" ] && [ "$(ledger_rows)" = "$n" ]; then
  ok "a mid-run agent message that is not a hand-back is ignored"
else
  no "a mid-run agent message that is not a hand-back is ignored" "$OUT"
fi

# 0.10.0: a worker that ends its turn with `WAITING-ADVISOR <id>` (waiting for
# its advisor's verdict) gets the waiting line instead of a model check, and
# no ledger row; a report for the same worker in the same prompt wins.
notify_r() {
  OUT="$(hook_in "<task-notification>
<task-id>$1</task-id>
<tool-use-id>$2</tool-use-id>
<status>completed</status>
<summary>Agent finished</summary>
<result>$3</result>
</task-notification>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
}
WL="[feature-crew] worker wt is waiting on its advisor (WAITING-ADVISOR a1b2c3): not a worker event and not a No report."
fx aV toolu_V feature-crew:feature-builder-code wt 0 "claude-opus-5-5"
n="$(ledger_rows)"
notify_r aV toolu_V "I need the verdict before the review step.
WAITING-ADVISOR a1b2c3"
o1="$OUT"
OUT="$(hook_in "<agent-message from=\"wt\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
  \`WAITING-ADVISOR a1b2c3\`
</agent-message>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
o2="$OUT"
if case "$o1" in *"$WL"*) true ;; *) false ;; esac && case "$o2" in *"$WL"*) true ;; *) false ;; esac &&
  ! case "$o1$o2" in *"as chosen"*) true ;; *) false ;; esac && [ "$(ledger_rows)" = "$n" ]; then
  ok "WAITING-ADVISOR completion (notification or hand-back): waiting line, no model check, no ledger row"
else
  no "WAITING-ADVISOR completion (notification or hand-back): waiting line, no model check, no ledger row" "$o1 | $o2"
fi
# A wake batched with a WAITING completion: the waiting line must not cancel
# the keep-alive line's re-arm.
if case "$o1" in *"it arms no keep-alive itself; obey a keep-alive line in the same prompt"*) true ;; *) false ;; esac &&
  has_phrase "$OE" "(it arms no keep-alive itself; obey a keep-alive line in the same prompt)"; then
  ok "the waiting line and the policy defer to a keep-alive line in the same prompt"
else
  no "the waiting line and the policy defer to a keep-alive line in the same prompt" "$o1"
fi
OUT="$(hook_in "<task-notification>
<task-id>aV</task-id>
<tool-use-id>toolu_V</tool-use-id>
<status>completed</status>
<result>WAITING-ADVISOR a1b2c3</result>
</task-notification>
<agent-message from=\"aV\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
  DONE
  branch: crew/x
</agent-message>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
o1="$OUT"
notify_r aV toolu_V "DONE
branch: crew/x
open: none (earlier: WAITING-ADVISOR a1b2c3)"
if case "$o1" in *"worker wt ran claude-opus-5-5 as chosen (opus tier)."*) true ;; *) false ;; esac &&
  ! case "$o1$OUT" in *"waiting on its advisor"*) true ;; *) false ;; esac && has "as chosen" &&
  [ "$(ledger_rows)" = $((n + 1)) ]; then
  ok "a DONE batched with or quoting a WAITING-ADVISOR line is checked as a report"
else
  no "a DONE batched with or quoting a WAITING-ADVISOR line is checked as a report" "$o1 | $OUT | rows $n -> $(ledger_rows)"
fi

# 0.18.0: a worker that stops with its own background command still running
# sends a completion at once, marked by the harness's <summary> (and <note>)
# before <result> (format as seen on 2.1.341 and 2.1.355). Its report may be
# interim: one line, no check, no ledger row; the final one is checked.
#   tn_i <agent id> <tool-use id> <summary tail> <result>
tn_i() {
  printf '%s' "<task-notification>
<task-id>$1</task-id>
<tool-use-id>$2</tool-use-id>
<output-file>/tmp/tasks/$1.output</output-file>
<status>completed</status>
<summary>Agent \"Build it\" $3</summary>
<note>This agent stopped with background work of its own still running. It may resume on its own when that work completes or reports, and the same task-id notifies again if it does; the result below may be interim.</note>
<result>$4</result>
</task-notification>"
}
IW="is waiting on its own background work"
run_i() { OUT="$(hook_in "$1" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"; }
fx aIn toolu_In feature-crew:feature-builder-code wi 0 "claude-opus-5-5"
IL="[feature-crew] worker wi: interim report, its own background work is still running."
n="$(ledger_rows)"
run_i "$(tn_i aIn toolu_In "$IW" "DONE
branch: crew/x")"
if has "$IL" && has "no gate, relay, ladder, roster change or roster table" &&
  has "needed if it carries a DONE or NEEDS-ANSWER block: name the worker, final report pending" &&
  has "Exception: if its roster item says its next report is final, treat this DONE or NEEDS-ANSWER as final" && ! has "as chosen" && [ "$(ledger_rows)" = "$n" ]; then
  ok "interim: a worker waiting on its own background work gets the interim line, no model line, no ledger row"
else
  no "interim: a worker waiting on its own background work gets the interim line, no model line, no ledger row" "$OUT | rows $n -> $(ledger_rows)"
fi
notify aIn toolu_In
if has "worker wi ran claude-opus-5-5 as chosen (opus tier)." && ! has "interim" && [ "$(ledger_rows)" = $((n + 1)) ]; then
  ok "interim: the final notification gets the normal model line and ledger row"
else
  no "interim: the final notification gets the normal model line and ledger row" "$OUT | rows $n -> $(ledger_rows)"
fi
run_i "$(tn_i aIn toolu_In "$IW" "WAITING-ADVISOR b7")"
if has "worker wi is waiting on its advisor" && ! has "interim"; then
  ok "interim: a WAITING-ADVISOR report keeps its own line when both match"
else
  no "interim: a WAITING-ADVISOR report keeps its own line when both match" "$OUT"
fi
# Quoted text inside <result>, a whole quoted notification included, is not
# the harness's: the report is checked as usual.
got=""
notify_r aIn toolu_In "DONE
changed: matches <summary>Agent \"x\" $IW</summary> and
<note>This agent stopped with background work of its own still running.</note>"
has "as chosen" && ! has "interim" && got="${got}q"
notify_r aIn toolu_In "DONE
changed: a fixture, $(tn_i aIn toolu_In "$IW" "DONE")
open: none"
has "as chosen" && ! has "interim" && got="${got}n"
notify_r aIn toolu_In "DONE
changed: a fixture, $(tn_i aC toolu_C "$IW" "DONE")
open: none"
has "worker wi ran" && ! has "worker dc" && ! has "interim" && got="${got}o"
if [ "$got" = qno ]; then
  ok "interim: the harness's words quoted inside <result> do not make a report interim"
else
  no "interim: the harness's words quoted inside <result> do not make a report interim" "got $got (want qno) | $OUT"
fi
# In one prompt: a final notification beats the interim one, in either order;
# the interim one beats the same stop's hand-back; other agents get no line.
got=""
fin="<task-notification>
<task-id>aIn</task-id>
<tool-use-id>toolu_In</tool-use-id>
<status>completed</status>
<summary>Agent \"Build it\" finished</summary>
<result>DONE</result>
</task-notification>"
int="$(tn_i aIn toolu_In "$IW" "DONE")"
run_i "$int
$fin"
has "as chosen" && ! has "interim" && got="${got}a"
run_i "$fin
$int"
has "as chosen" && ! has "interim" && got="${got}b"
n="$(ledger_rows)"
run_i "$int
<agent-message from=\"wi\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
  DONE
</agent-message>"
has "$IL" && ! has "as chosen" && [ "$(ledger_rows)" = "$n" ] && got="${got}h"
run_i "$int
<agent-message from=\"aIn\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
  DONE
</agent-message>"
has "$IL" && ! has "as chosen" && [ "$(ledger_rows)" = "$n" ] && got="${got}i"
# A hand-back whose text quotes an interim notification is a report; one that
# is a WAITING-ADVISOR line keeps that line beside an interim notification.
run_i "<agent-message from=\"wi\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
  DONE
  changed: a fixture, $int
</agent-message>"
has "as chosen" && ! has "interim" && got="${got}k"
run_i "$int
<agent-message from=\"wi\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
WAITING-ADVISOR b8
</agent-message>"
has "is waiting on its advisor (WAITING-ADVISOR b8)" && ! has "interim" && got="${got}w"
run_i "$int
<agent-message from=\"wi\">
[Subagent hand-back] The text below is the final report of a subagent. The report follows:
  DONE
  changed: a fixture, $int
</agent-message>"
has "$IL" && ! has "as chosen" && got="${got}r"
handback aIn
fx aIg toolu_Ig general-purpose gp 0 "claude-opus-5-5"
run_i "$(tn_i aIg toolu_Ig "$IW" "done")"
has "interim" || got="${got}g"
if [ "$got" = abhikwrg ]; then
  ok "interim: a final notification in the same prompt wins, a hand-back of the same stop does not, other agents get no line"
else
  no "interim: a final notification in the same prompt wins, a hand-back of the same stop does not, other agents get no line" "got $got (want abhikwrg) | $OUT"
fi

# 0.10.0: stall warning. A WAITING-ADVISOR completion records {worker,
# advisor id, time} in a per-worker file; the worker's next report clears it.
# Any prompt once the wait passes 30 minutes gets one "likely stalled" line,
# at most once per 30 minutes. Every hook run is a fresh process, so the
# record survives a compaction.
WF="$CFG/feature-crew/ledger/$SID.wait-aZ.json"
# wage <file> <key> <minutes>: move a wait record's time back; for "ts" also
# move its worker transcript's mtime with it (no activity since the wait).
wage() {
  python3 -c '
import json, os, sys
p, k, m = sys.argv[1], sys.argv[2], int(sys.argv[3])
d = json.load(open(p))
d[k] -= m * 60
json.dump(d, open(p, "w"))
if k == "ts" and d.get("transcript"):
    os.utime(d["transcript"], (d["ts"], d["ts"]))' "$@"
}
wait_age() { wage "$WF" "$@"; }
prompt() { OUT="$(hook_in "$1" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"; }
SL="for advisor verdict q9: likely stalled. Offer the user: resume it with SendMessage telling it the verdict did not arrive (it reports advisor: not consulted), or stop it."
fx aZ toolu_Z feature-crew:feature-builder-sonnet-code wz 0 "claude-sonnet-5-5"
notify_r aZ toolu_Z "WAITING-ADVISOR q9"
got=""
[ -f "$WF" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["advisor"] == "q9" and d["agent_id"] == "aZ" and d["name"] == "wz"' "$WF" 2>/dev/null && got="${got}r"
prompt "how are the workers doing?"
has "likely stalled" || got="${got}n"
[ -f "$WF" ] && wait_age ts 31
# The same wait seen again (the other completion form) keeps its time, and a
# CLI check with --no-ledger leaves the record alone. That notification is a
# prompt too, so it already carries the stall line.
notify_r aZ toolu_Z "WAITING-ADVISOR q9"
CLAUDE_CONFIG_DIR="$CFG" bash "$MC" --agent aZ --transcript "$PARENT" --no-ledger >/dev/null 2>&1
{ has "[feature-crew] worker wz has waited 31 min $SL" || has "[feature-crew] worker wz has waited 32 min $SL"; } && got="${got}l"
prompt "status again?"
has "likely stalled" || got="${got}q"
[ -f "$WF" ] && wait_age warned 31
prompt "and now?"
has "likely stalled" && got="${got}a"
# A new advisor id starts a new wait.
notify_r aZ toolu_Z "WAITING-ADVISOR q10"
prompt "and then?"
has "likely stalled" || got="${got}w"
handback aZ
[ ! -f "$WF" ] && got="${got}c"
prompt "later?"
has "likely stalled" || got="${got}s"
if [ "$got" = rnlqawcs ]; then
  ok "stall warning: recorded on WAITING (same id keeps its time, --no-ledger leaves it), none before 30 min, one line after, no repeat within 30 min, again after, a new id restarts, cleared by the report"
else
  no "stall warning: recorded on WAITING (same id keeps its time, --no-ledger leaves it), none before 30 min, one line after, no repeat within 30 min, again after, a new id restarts, cleared by the report" "got $got (want rnlqawcs) | $OUT"
fi
if [ ! -f "$CFG/feature-crew/ledger/$SID.wait-aV.json" ]; then
  ok "stall warning: the DONE batched with a WAITING line leaves no wait record"
else
  no "stall warning: the DONE batched with a WAITING line leaves no wait record"
fi
# A worker woken by its verdict writes its transcript again: a record whose
# transcript changed more than 60 s after the wait began is dropped with no
# line. A record older than 2 hours is dropped once it has been warned about.
WQ="$CFG/feature-crew/ledger/$SID.wait-aQ.json"
fx aQ toolu_Q feature-crew:feature-builder wq 0 "claude-opus-5-5"
notify_r aQ toolu_Q "WAITING-ADVISOR k1"
got=""
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["transcript"].endswith("agent-aQ.jsonl")' "$WQ" 2>/dev/null && got="${got}t"
[ -f "$WQ" ] && wage "$WQ" ts 31
touch "$SUB/agent-aQ.jsonl"
prompt "status?"
has "likely stalled" || got="${got}n"
[ ! -f "$WQ" ] && got="${got}d"
# A wait older than 2 hours that was never warned about warns once first,
# then the next prompt drops it with no line.
notify_r aQ toolu_Q "WAITING-ADVISOR k2"
[ -f "$WQ" ] && wage "$WQ" ts 121
prompt "status?"
has "advisor verdict k2: likely stalled" && [ -f "$WQ" ] && got="${got}W"
prompt "status?"
has "likely stalled" || got="${got}N"
# Kept as a dropped marker, so a transcript scan cannot bring the wait back.
python3 -c 'import json,sys; assert json.load(open(sys.argv[1])).get("dropped")' "$WQ" 2>/dev/null && got="${got}D"
# An unreadable transcript is no proof of activity: the hook still warns.
notify_r aQ toolu_Q "WAITING-ADVISOR k3"
[ -f "$WQ" ] && wage "$WQ" ts 31
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["transcript"] = sys.argv[2]; json.dump(d, open(p, "w"))' "$WQ" "$TMP/no-such-agent.jsonl" 2>/dev/null
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["transcript"].endswith("no-such-agent.jsonl")' "$WQ" 2>/dev/null &&
  prompt "status?" && has "advisor verdict k3: likely stalled" && got="${got}m"
handback aQ
if [ "$got" = tndWNDm ]; then
  ok "stall warning: a wait whose worker is active again is dropped with no line; one older than 2 hours warns once if never warned, then is dropped; an unreadable transcript still warns"
else
  no "stall warning: a wait whose worker is active again is dropped with no line; one older than 2 hours warns once if never warned, then is dropped; an unreadable transcript still warns" "got $got (want tndWNDm) | $OUT"
fi

# 0.10.0: on Claude Code 2.1.341 a worker's WAITING-ADVISOR stop sends the main
# session no notification. The hook also scans this session's feature-crew
# worker transcripts: a final assistant row that is only `WAITING-ADVISOR <id>`
# is a wait, aged by the file's mtime (the row format is the live one).
wrow() {  # wrow <agent id> <text> [user]: append a live-format row
  python3 -c '
import json, sys
p, text, kind = sys.argv[1], sys.argv[2], sys.argv[3]
row = {"parentUuid": "p", "isSidechain": True, "agentId": p.split("agent-")[-1][:-6], "type": kind,
       "uuid": "w-" + text[-6:], "timestamp": "2026-12-10T14:17:18.980Z"}
if kind == "assistant":
    row["message"] = {"model": "claude-opus-5-5", "id": "msg_w" + text[-6:], "role": "assistant",
                      "content": [{"type": "text", "text": text}], "stop_reason": "end_turn"}
    row["attributionAgent"] = "feature-crew:feature-builder-code"
    pre = json.dumps({"type": "api-request", "timestamp": "2026-12-10T14:17:18.251Z"}) + "\n"
else:
    row["message"] = {"role": "user", "content": text}
    pre = ""
with open(p, "a") as f:
    f.write(pre + json.dumps(row) + "\n")' "$SUB/agent-$1.jsonl" "$2" "${3:-assistant}"
}
age_file() { python3 -c 'import os,sys,time; t = time.time() - int(sys.argv[2]) * 60; os.utime(sys.argv[1], (t, t))' "$SUB/agent-$1.jsonl" "$2"; }
WK="$CFG/feature-crew/ledger/$SID.wait-aK.json"
WJ="$CFG/feature-crew/ledger/$SID.wait-aJ.json"
fx aK toolu_K feature-crew:feature-builder-code wk 1 "claude-opus-5-5"
wrow aK "WAITING-ADVISOR a3bb0b7794e032182"
fx aI toolu_I fable-advisor:advisor ai 1 "claude-fable-5-2"
wrow aI "WAITING-ADVISOR i1"
age_file aI 31
# The worker's advisor: its transcript and .meta.json sit in the same
# subagents folder, with no Agent call in the main transcript (as seen live).
printf '%s\n' '{"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "MODEL: Fable"}]}}' >"$SUB/agent-a3bb0b7794e032182.jsonl"
printf '%s' '{"agentType": "fable-advisor:advisor", "description": "consult"}' >"$SUB/agent-a3bb0b7794e032182.meta.json"
got=""
# The worker-to-advisor link: a completion for the advisor a worker waits on
# names that worker, even before 30 minutes.
notify_r a3bb0b7794e032182 toolu_adv "MODEL: Fable
VERDICT: Proceed."
has "[feature-crew] agent a3bb0b7794e032182 is the advisor that worker wk (agent aK) waits on (WAITING-ADVISOR a3bb0b7794e032182): forward this completion to that worker with SendMessage at once, verbatim; it is not a worker event." && got="${got}f"
prompt "status?"
has "likely stalled" || got="${got}n"
age_file aK 31
prompt "status?"
{ has "[feature-crew] worker wk has waited 31 min for advisor verdict a3bb0b7794e032182: likely stalled." ||
  has "[feature-crew] worker wk has waited 32 min for advisor verdict a3bb0b7794e032182: likely stalled."; } && [ -f "$WK" ] &&
  has "or stop it. Ignore this line unless the roster shows that worker still working." && got="${got}l"
has "advisor verdict i1" || got="${got}i"
prompt "status again?"
has "likely stalled" || got="${got}q"
wrow aK "<task-notification>verdict</task-notification>" user
prompt "and now?"
{ ! has "likely stalled" && [ ! -f "$WK" ]; } && got="${got}w"
fx aJ toolu_J feature-crew:feature-builder-deep wj 1 "claude-opus-5-5"
wrow aJ "WAITING-ADVISOR j1"
age_file aJ 180
prompt "status?"
has "[feature-crew] worker wj has waited 180 min for advisor verdict j1: likely stalled." && got="${got}o"
prompt "status?"
! has "likely stalled" && python3 -c 'import json,sys; assert json.load(open(sys.argv[1])).get("dropped")' "$WJ" 2>/dev/null && got="${got}t"
prompt "status?"
has "likely stalled" || got="${got}x"
wrow aJ "<task-notification>verdict</task-notification>" user
if [ "$got" = fnliqwotx ]; then
  ok "stall scan: a worker transcript ending in WAITING-ADVISOR is a wait (no notification needed): link to its advisor at once, warning after 30 min, none for non-workers, none once it woke, a 3-hour wait warns once then stays dropped"
else
  no "stall scan: a worker transcript ending in WAITING-ADVISOR is a wait (no notification needed): link to its advisor at once, warning after 30 min, none for non-workers, none once it woke, a 3-hour wait warns once then stays dropped" "got $got (want fnliqwotx) | $OUT"
fi
# A row whose text comes in two blocks (a preamble block, then the WAITING
# line) is a wait too: blocks join as lines.
if python3 -B - "$PLUGIN" "$TMP/two-blocks.jsonl" <<'PY2'
import importlib.util, json, sys
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("mc", sys.argv[1] + "/bin/model-check.py")
mc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mc)
row = {"type": "assistant", "message": {"role": "assistant", "content": [
    {"type": "text", "text": "I need the verdict first."}, {"type": "text", "text": "WAITING-ADVISOR m1"}]}}
open(sys.argv[2], "w").write(json.dumps(row) + "\n")
assert mc._final_wait(sys.argv[2]) == ("m1", None), mc._final_wait(sys.argv[2])
PY2
then
  ok "stall scan: a WAITING line in its own text block after a preamble block is a wait"
else
  no "stall scan: a WAITING line in its own text block after a preamble block is a wait"
fi
got=""
# A sentence before the WAITING line still makes a wait, as on the
# notification path.
wrow aK "I need the verdict before the review step.
WAITING-ADVISOR p1"
age_file aK 31
prompt "status?"
{ has "worker wk has waited 31 min for advisor verdict p1" || has "worker wk has waited 32 min for advisor verdict p1"; } && got="${got}P"
wrow aK "<task-notification>verdict</task-notification>" user
# A later wait on the same advisor id (resumed advisor) after a 2-hour drop
# is a new wait, not the dropped one.
wrow aJ "WAITING-ADVISOR j1"
age_file aJ 31
prompt "status?"
{ has "worker wj has waited 31 min for advisor verdict j1" || has "worker wj has waited 32 min for advisor verdict j1"; } && got="${got}R"
wrow aJ "<task-notification>verdict</task-notification>" user
# A recorded wait whose worker has since woken links nothing.
notify_r aK toolu_K "WAITING-ADVISOR s1"
wage "$WK" ts 2
wrow aK "<task-notification>verdict</task-notification>" user
printf '%s\n' '{"type": "assistant", "message": {"role": "assistant", "content": [{"type": "text", "text": "MODEL: Fable"}]}}' >"$SUB/agent-s1.jsonl"
printf '%s' '{"agentType": "fable-advisor:advisor"}' >"$SUB/agent-s1.meta.json"
notify_r s1 toolu_s1 "VERDICT: Proceed."
has "is the advisor that worker" || got="${got}S"
handback aK  # leave no waiting worker behind
if [ "$got" = PRS ]; then
  ok "stall scan: a preamble before the WAITING line counts, a new wait on the same advisor id after a drop warns again, a woken worker's old wait links nothing"
else
  no "stall scan: a preamble before the WAITING line counts, a new wait on the same advisor id after a drop warns again, a woken worker's old wait links nothing" "got $got (want PRS) | $OUT"
fi

# A notification and a hand-back for the same finished run add one ledger row.
fx aR toolu_R feature-crew:feature-builder once 0 "claude-opus-5-5"
n="$(ledger_rows)"
notify aR toolu_R
handback aR
CLAUDE_CONFIG_DIR="$CFG" bash "$MC" --agent aR >/dev/null 2>&1
if [ "$(ledger_rows)" = $((n + 1)) ]; then
  ok "the same finished run is recorded once (hook forms and CLI deduplicated)"
else
  no "the same finished run is recorded once (hook forms and CLI deduplicated)" "rows $n -> $(ledger_rows)"
fi

# Non-crew agents: an advisor, a general-purpose agent, another plugin's
# feature-builder. No line, no ledger row.
fx aA toolu_A fable-advisor:advisor adv 0 "claude-fable-5-2"
fx aG toolu_G general-purpose gp 0 "claude-opus-5-5"
fx aX toolu_X other-plugin:feature-builder oth 0 "claude-opus-5-5"
n="$(ledger_rows)"
notify aA toolu_A; o1="$OUT"
notify aG toolu_G; o2="$OUT"
notify aX toolu_X
if [ -z "$o1$o2$OUT" ] && [ "$(ledger_rows)" = "$n" ]; then
  ok "non-feature-crew agents are ignored (no line, no ledger row)"
else
  no "non-feature-crew agents are ignored (no line, no ledger row)" "$o1|$o2|$OUT"
fi

fx aU toolu_U feature-crew:feature-builder-deep gone 0 none
notify aU toolu_U
if has "worker gone (deep tier): model could not be confirmed (transcript unreadable)" &&
  [ "$(lj 'r["verdict"]')" = unknown ] && [ "$(lj 'r["actual"]')" = "[]" ]; then
  ok "unreadable worker transcript: verdict unknown"
else
  no "unreadable worker transcript: verdict unknown" "$OUT"
fi

# Fail-open: garbage, a non-object, a missing transcript, a prompt with no
# completion. Exit 0 and no output every time.
bad=""
for inp in 'not json' '[1,2]' '{"prompt": 5}' \
  '{"session_id":"s","transcript_path":"/no/such.jsonl","prompt":"<task-notification><task-id>aO</task-id><tool-use-id>toolu_O</tool-use-id></task-notification>"}' \
  "{\"session_id\":\"s\",\"transcript_path\":\"$PARENT\",\"prompt\":\"please build the thing\"}"; do
  OUT="$(printf '%s' "$inp" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
  RC=$?
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] || bad="$bad [$inp -> rc=$RC out=$OUT]"
done
OUT="$(printf '' | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
[ "$?" -eq 0 ] && [ -z "$OUT" ] || bad="$bad [empty]"
if [ -z "$bad" ]; then ok "fail-open: malformed or irrelevant input exits 0 with no output"; else no "fail-open: malformed or irrelevant input exits 0 with no output" "$bad"; fi

OUT="$(hook_in "<task-notification><task-id>aS</task-id><tool-use-id>toolu_S</tool-use-id></task-notification>" 2>/dev/null |
  FEATURE_CREW=off CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
if [ -z "$OUT" ]; then ok "FEATURE_CREW=off silences the model check"; else no "FEATURE_CREW=off silences the model check" "$OUT"; fi

# CLI fallback: finds the worker under CLAUDE_CONFIG_DIR/projects without a
# transcript path; --transcript lets --agent be a name.
OUT="$(CLAUDE_CONFIG_DIR="$CFG" bash "$MC" --agent aB --no-ledger 2>&1)"
o1="$OUT"
OUT="$(CLAUDE_CONFIG_DIR="$CFG" bash "$MC" --agent dp --transcript "$PARENT" --no-ledger 2>&1)"
o2="$OUT"
OUT="$(CLAUDE_CONFIG_DIR="$CFG" bash "$MC" --agent nobody --no-ledger 2>&1)"
case "$o1|$o2|$OUT" in
  *"worker fb FELL BACK: requested opus (deep tier), ran claude-fable-5-2."*"|"*"worker dp ran claude-opus-5-5 as chosen (deep tier)."*"|"*"worker nobody: model could not be confirmed"*)
    ok "CLI --agent prints the same line (by id, or by name with --transcript)" ;;
  *) no "CLI --agent prints the same line (by id, or by name with --transcript)" "$o1 | $o2 | $OUT" ;;
esac

# A task-notification with no <tool-use-id> (seen after a resume), and one
# whose tool-use id is not an Agent call here and has no .meta.json: both
# resolve through the launch result's agent id.
OUT="$(hook_in "<task-notification>
<task-id>aO</task-id>
<status>completed</status>
</task-notification>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
o1="$OUT"
notify aO toolu_elsewhere
if case "$o1" in *"worker opu ran claude-opus-5-5 as chosen (opus tier)."*) true ;; *) false ;; esac &&
  has "worker opu ran claude-opus-5-5 as chosen (opus tier)."; then
  ok "a notification without <tool-use-id>, or with a foreign one, resolves through the launch result"
else
  no "a notification without <tool-use-id>, or with a foreign one, resolves through the launch result" "$o1 | $OUT"
fi

# One worker named twice in one prompt (notification by id, hand-back by
# name) gives one line.
fx aW toolu_W feature-crew:feature-builder twice 0 "claude-opus-5-5"
OUT="$(hook_in "<task-notification><task-id>aW</task-id><tool-use-id>toolu_W</tool-use-id></task-notification>
<agent-message from=\"twice\">
[Subagent hand-back] DONE
</agent-message>" | CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
if [ "$(printf '%s' "$OUT" | grep -o 'worker twice ran' | wc -l | tr -d ' ')" = 1 ]; then
  ok "a worker reported in both forms in one prompt gives one line"
else
  no "a worker reported in both forms in one prompt gives one line" "$OUT"
fi

# A resumed worker that finishes again adds a second row with cumulative usage.
n="$(ledger_rows)"
python3 -c 'import json,sys; open(sys.argv[1], "a").write(json.dumps({"type": "assistant", "timestamp": "2026-11-10T11:00:00.000Z", "message": {"id": "late", "model": "claude-opus-5-5", "usage": {"output_tokens": 7}}}) + "\n")' "$SUB/agent-aW.jsonl"
notify aW toolu_W
if [ "$(ledger_rows)" = $((n + 1)) ] && [ "$(lj 'r["ended_at"]')" = 2026-11-10T11:00:00.000Z ] &&
  [ "$(lj 'r["usage"]["output_tokens"]')" = 17 ]; then
  ok "a resumed worker's next completion adds a row with cumulative usage"
else
  no "a resumed worker's next completion adds a row with cumulative usage" "$(ledger_last)"
fi

# 0.7.0: keep-alive. The orchestrator's background `sleep 2700` described
# "feature-crew keep-alive" wakes it; the hook says re-arm or stop (<reason>).
# kat <file> <5m tokens> <1h tokens>...: a main transcript whose assistant rows
# wrote those cache tokens (pairs, in order).
kat() {
  python3 - "$@" <<'PY'
import json, sys
path, nums = sys.argv[1], [int(x) for x in sys.argv[2:]]
with open(path, "w") as f:
    for i in range(0, len(nums), 2):
        f.write(json.dumps({"type": "assistant", "message": {"id": "m%d" % i, "model": "claude-fable-5-2",
            "usage": {"cache_read_input_tokens": 9, "cache_creation_input_tokens": nums[i] + nums[i + 1],
                      "cache_creation": {"ephemeral_5m_input_tokens": nums[i],
                                         "ephemeral_1h_input_tokens": nums[i + 1]}}}}) + "\n")
PY
}
KA_1H="$TMP/ka-1h.jsonl"
KA_5M="$TMP/ka-5m.jsonl"
kat "$KA_1H" 0 4000 0 0          # a 1h write, then a read-only turn
kat "$KA_5M" 0 4000 3000 0 0 0   # a 1h write, then 5m-only, then read-only
KA_WAKE='<task-notification>
<task-id>bka1</task-id>
<tool-use-id>toolu_bash_ka</tool-use-id>
<status>completed</status>
<summary>Background command "feature-crew keep-alive" completed (exit code 0)</summary>
</task-notification>'
# kahook <session id> <transcript> <prompt>: run the hook; sets OUT.
kahook() {
  OUT="$(python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "transcript_path": sys.argv[2], "hook_event_name": "UserPromptSubmit", "prompt": sys.argv[3]}))' "$1" "$2" "$3" |
    CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
}
ka_line() { printf '%s' "$OUT" | grep -o '\[feature-crew\] keep-alive: [^"\]*' | head -1; }
# ka_age <session id> <minutes>: move the session's last recorded wake that far
# into the past, as if that much time had passed.
ka_age() {
  python3 -c 'import json,sys; p=sys.argv[1]; st=json.load(open(p)); st["last"] -= float(sys.argv[2]) * 60; json.dump(st, open(p, "w"))' \
    "$CFG/feature-crew/ledger/$1.keepalive" "$2"
}
ka_word() { ka_line | sed 's/.*keep-alive: //'; }

kahook ka-a "$KA_1H" "$KA_WAKE"
if [ "$(ka_line)" = "[feature-crew] keep-alive: re-arm" ] && ! has "worker"; then
  ok "keep-alive: a wake on a 1-hour-cache transcript says re-arm, and the Bash task gives no worker line"
else
  no "keep-alive: a wake on a 1-hour-cache transcript says re-arm, and the Bash task gives no worker line" "$OUT"
fi

kahook ka-b "$KA_5M" "$KA_WAKE"
case "$(ka_line)" in
  "[feature-crew] keep-alive: stop ("*"5-minute only"*) ok "keep-alive: 5-minute-only cache writes say stop" ;;
  *) no "keep-alive: 5-minute-only cache writes say stop" "$OUT" ;;
esac

got=""
for i in 1 2 3 4 5 6 7 8; do
  [ "$i" -gt 1 ] && ka_age ka-c 46
  kahook ka-c "$KA_1H" "$KA_WAKE"
  case "$(ka_line)" in
    *": re-arm") got="${got}r" ;;
    *": re-arm only if a worker is still working") got="${got}c" ;;
    *"stop (8 keep-alive wakes in a row"*) got="${got}s" ;;
    *) got="${got}?" ;;
  esac
  if [ "$i" -eq 4 ]; then  # a duplicate mid-run must not count toward the 8
    kahook ka-c "$KA_1H" "$KA_WAKE"
    [ "$(ka_word)" = "stop (duplicate chain)" ] || got="${got}D"
  fi
done
if [ "$got" = rccccccs ]; then
  ok "keep-alive: wake 1 re-arms, wakes 2-7 re-arm only with a worker working, the 8th says stop"
else
  no "keep-alive: wake 1 re-arms, wakes 2-7 re-arm only with a worker working, the 8th says stop" "got $got"
fi

for i in 1 2 3 4 5 6 7; do
  [ "$i" -gt 1 ] && ka_age ka-d 46
  kahook ka-d "$KA_1H" "$KA_WAKE"
done
kahook ka-d "$KA_1H" "how are the workers doing?"
o1="$OUT"
ka_age ka-d 46
kahook ka-d "$KA_1H" "$KA_WAKE"
if [ -z "$o1" ] && [ "$(ka_line)" = "[feature-crew] keep-alive: re-arm" ]; then
  ok "keep-alive: an ordinary prompt prints nothing and resets the wake counter"
else
  no "keep-alive: an ordinary prompt prints nothing and resets the wake counter" "$o1 | $OUT"
fi

OUT="$(python3 -c 'import json,sys; print(json.dumps({"session_id": "ka-e", "transcript_path": sys.argv[1], "prompt": sys.argv[2]}))' "$KA_1H" "$KA_WAKE" |
  FEATURE_CREW_KEEPALIVE=off CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
if [ "$(ka_line)" = "[feature-crew] keep-alive: stop (FEATURE_CREW_KEEPALIVE=off)" ]; then
  ok "keep-alive: FEATURE_CREW_KEEPALIVE=off makes the hook say stop"
else
  no "keep-alive: FEATURE_CREW_KEEPALIVE=off makes the hook say stop" "$OUT"
fi

kahook ka-f "$TMP/no-such-transcript.jsonl" "$KA_WAKE"
o1="$OUT"
printf 'not json\n{"type":"assistant","message":"x"}\n' >"$TMP/ka-bad.jsonl"
kahook ka-f2 "$TMP/ka-bad.jsonl" "$KA_WAKE"
if case "$o1" in *"keep-alive: re-arm"*) true ;; *) false ;; esac && [ "$(ka_line)" = "[feature-crew] keep-alive: re-arm" ]; then
  ok "keep-alive: a missing or unparsable transcript defaults to re-arm"
else
  no "keep-alive: a missing or unparsable transcript defaults to re-arm" "$o1 | $OUT"
fi

# Duplicate chains: a wake under 40 minutes after the last recorded one stops
# that wake only and does not move the time, so the surviving chain re-arms
# 45 minutes after its own last wake. An ordinary prompt keeps the time.
got=""
kahook ka-j "$KA_1H" "$KA_WAKE"; got="$got$(ka_word)|"   # chain A at T
ka_age ka-j 5
kahook ka-j "$KA_1H" "status?"                          # an ordinary prompt
kahook ka-j "$KA_1H" "$KA_WAKE"; got="$got$(ka_word)|"   # chain B at T+5
ka_age ka-j 40
kahook ka-j "$KA_1H" "$KA_WAKE"; got="$got$(ka_word)|"   # chain A at T+45
ka_age ka-j 10
kahook ka-j "$KA_1H" "$KA_WAKE"; got="$got$(ka_word)|"   # a stray wake at T+55
ka_age ka-j 35
kahook ka-j "$KA_1H" "$KA_WAKE"; got="$got$(ka_word)"    # chain A at T+90
if [ "$got" = "re-arm|stop (duplicate chain)|re-arm|stop (duplicate chain)|re-arm only if a worker is still working" ]; then
  ok "keep-alive: a wake within 40 minutes stops as a duplicate chain; the surviving chain keeps re-arming"
else
  no "keep-alive: a wake within 40 minutes stops as a duplicate chain; the surviving chain keeps re-arming" "$got"
fi

# The threshold is 40 minutes: 39 stops, 41 re-arms (a duplicate leaves the time).
kahook ka-l "$KA_1H" "$KA_WAKE"
ka_age ka-l 39
kahook ka-l "$KA_1H" "$KA_WAKE"; got="$(ka_word)|"
ka_age ka-l 2
kahook ka-l "$KA_1H" "$KA_WAKE"; got="$got$(ka_word)"
if [ "$got" = "stop (duplicate chain)|re-arm only if a worker is still working" ]; then
  ok "keep-alive: the duplicate-chain threshold is 40 minutes"
else
  no "keep-alive: the duplicate-chain threshold is 40 minutes" "$got"
fi

bad=""
for st in 'garbage' '7' '{"wakes": 0, "last": "yesterday"}' '{"wakes": 0}' '{"wakes": 0, "last": 99999999999}'; do
  printf '%s' "$st" >"$CFG/feature-crew/ledger/ka-k.keepalive"
  kahook ka-k "$KA_1H" "$KA_WAKE"
  [ "$(ka_line)" = "[feature-crew] keep-alive: re-arm" ] || bad="$bad [$st -> $OUT]"
done
if [ -z "$bad" ]; then
  ok "keep-alive: a missing or unparsable last-wake time re-arms"
else
  no "keep-alive: a missing or unparsable last-wake time re-arms" "$bad"
fi

# Only a completed sleep inside a task notification is a wake: a quoted
# string or a killed sleep gets no line.
kahook ka-g "$KA_1H" 'the hook matches Background command "feature-crew keep-alive" completed'
o1="$OUT"
kahook ka-g "$KA_1H" "$(printf '%s' "$KA_WAKE" | sed 's/completed (exit code 0)/was killed/')"
if [ -z "$o1" ] && [ -z "$OUT" ]; then
  ok "keep-alive: a quoted wake string or a killed sleep gives no line"
else
  no "keep-alive: a quoted wake string or a killed sleep gives no line" "$o1 | $OUT"
fi

# A wake batched with a worker completion gives both lines; a sidechain row's
# 5-minute write does not count for the main session.
cat "$PARENT" "$KA_1H" >"$TMP/ka-both.jsonl"
python3 -c 'import json,sys; open(sys.argv[1], "a").write(json.dumps({"type": "assistant", "isSidechain": True, "message": {"usage": {"cache_creation": {"ephemeral_5m_input_tokens": 50, "ephemeral_1h_input_tokens": 0}}}}) + "\n")' "$TMP/ka-both.jsonl"
mkdir -p "$TMP/ka-both"
cp -R "$SUB" "$TMP/ka-both/"
# Seeded at 2 wakes: the batched worker completion resets the count, so plain re-arm.
mkdir -p "$CFG/feature-crew/ledger"
printf '{"wakes": 2}' >"$CFG/feature-crew/ledger/ka-h.keepalive"
kahook ka-h "$TMP/ka-both.jsonl" "$KA_WAKE
<task-notification><task-id>aO</task-id><tool-use-id>toolu_O</tool-use-id></task-notification>"
if [ "$(ka_line)" = "[feature-crew] keep-alive: re-arm" ] && has "worker opu ran claude-opus-5-5 as chosen"; then
  ok "keep-alive: a wake batched with a worker completion gives both lines; sidechain writes are ignored"
else
  no "keep-alive: a wake batched with a worker completion gives both lines; sidechain writes are ignored" "$OUT"
fi

# A worker report that quotes the wake string in its <result> is not a wake.
kahook ka-i "$PARENT" "<task-notification>
<task-id>aO</task-id>
<tool-use-id>toolu_O</tool-use-id>
<status>completed</status>
<result>DONE: matches Background command \"feature-crew keep-alive\" completed</result>
</task-notification>"
if has "worker opu ran claude-opus-5-5 as chosen" && ! has "keep-alive:"; then
  ok "keep-alive: a worker report quoting the wake string is not a wake"
else
  no "keep-alive: a worker report quoting the wake string is not a wake" "$OUT"
fi

# A worker completion resets the wake count like a user prompt: the idle
# window starts again from the last worker report.
got=""
for i in 1 2 3; do
  [ "$i" -gt 1 ] && ka_age ka-r 46
  kahook ka-r "$PARENT" "$KA_WAKE"; got="$got$(ka_word)|"
done
kahook ka-r "$PARENT" "<task-notification><task-id>aO</task-id><tool-use-id>toolu_O</tool-use-id></task-notification>"
has "worker opu ran" || got="${got}NOWORKER|"
ka_age ka-r 46
kahook ka-r "$PARENT" "$KA_WAKE"; got="$got$(ka_word)"
if [ "$got" = "re-arm|re-arm only if a worker is still working|re-arm only if a worker is still working|re-arm" ]; then
  ok "keep-alive: a worker completion resets the wake count, so the next wake re-arms unconditionally"
else
  no "keep-alive: a worker completion resets the wake count, so the next wake re-arms unconditionally" "$got"
fi

# A duplicate wake batched with a worker completion still resets the count,
# and leaves the last-wake time: 36 minutes later (46 after the first) the
# surviving chain's wake counts from zero.
got=""
kahook ka-m "$TMP/ka-both.jsonl" "$KA_WAKE"; got="$(ka_word)|"
ka_age ka-m 10
kahook ka-m "$TMP/ka-both.jsonl" "$KA_WAKE
<task-notification><task-id>aO</task-id><tool-use-id>toolu_O</tool-use-id></task-notification>"
got="$got$(ka_word)|"
has "worker opu ran claude-opus-5-5 as chosen" || got="${got}NOWORKER|"
ka_age ka-m 36
kahook ka-m "$TMP/ka-both.jsonl" "$KA_WAKE"; got="$got$(ka_word)"
if [ "$got" = "re-arm|stop (duplicate chain)|re-arm" ]; then
  ok "keep-alive: a duplicate wake batched with a worker completion resets the count and keeps the last-wake time"
else
  no "keep-alive: a duplicate wake batched with a worker completion resets the count and keeps the last-wake time" "$got"
fi

# A wake batched with a non-worker notification resets too; two wake blocks
# in one prompt do not, and give one keep-alive line.
mkdir -p "$CFG/feature-crew/ledger"
printf '{"wakes": 1}' >"$CFG/feature-crew/ledger/ka-n.keepalive"
kahook ka-n "$KA_1H" "$KA_WAKE
<task-notification><task-id>b77</task-id><status>completed</status><summary>Background command \"npm test\" completed</summary></task-notification>"
o1="$(ka_word)"
printf '{"wakes": 1}' >"$CFG/feature-crew/ledger/ka-o.keepalive"
kahook ka-o "$KA_1H" "$KA_WAKE
$KA_WAKE"
n="$(printf '%s' "$OUT" | grep -o 'keep-alive: ' | wc -l | tr -d ' ')"
if [ "$o1" = "re-arm" ] && [ "$(ka_word)" = "re-arm only if a worker is still working" ] && [ "$n" = 1 ]; then
  ok "keep-alive: a non-worker notification beside a wake resets the count; two wake blocks do not"
else
  no "keep-alive: a non-worker notification beside a wake resets the count; two wake blocks do not" "$o1 | $OUT"
fi

# Unattended (print mode sets CLAUDE_CODE_SESSION_ATTENDED=0): stop. 1 or
# empty (and unset, every other case here) is attended.
kawake_att() {
  OUT="$(python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "transcript_path": sys.argv[2], "prompt": sys.argv[3]}))' "$1" "$KA_1H" "$KA_WAKE" |
    CLAUDE_CODE_SESSION_ATTENDED="$2" CLAUDE_CONFIG_DIR="$CFG" bash "$MC" 2>&1)"
}
kawake_att ka-u0 0; o1="$(ka_line)"
kawake_att ka-u1 1; o2="$(ka_line)"
kawake_att ka-u2 ""; o3="$(ka_line)"
if [ "$o1" = "[feature-crew] keep-alive: stop (unattended session)" ] &&
  [ "$o2" = "[feature-crew] keep-alive: re-arm" ] && [ "$o3" = "[feature-crew] keep-alive: re-arm" ]; then
  ok "keep-alive: CLAUDE_CODE_SESSION_ATTENDED=0 says stop (unattended session); 1 or empty re-arms"
else
  no "keep-alive: CLAUDE_CODE_SESSION_ATTENDED=0 says stop (unattended session); 1 or empty re-arms" "$o1 | $o2 | $o3"
fi

# A worker completion is unchanged: its line only, no keep-alive line.
notify aO toolu_O
if has "worker opu ran claude-opus-5-5 as chosen (opus tier)." && ! has "keep-alive"; then
  ok "keep-alive: a worker completion still gives only its worker line"
else
  no "keep-alive: a worker completion still gives only its worker line" "$OUT"
fi

# 0.7.0: refresher. Every 10th genuine user prompt gets one fixed block of
# core rules; wakes, task notifications and worker reports neither count nor
# get it. rfhook <session id> <cwd> <prompt> [transcript]: sets OUT.
rfhook() {
  OUT="$(python3 -c 'import json,sys; print(json.dumps({"session_id": sys.argv[1], "cwd": sys.argv[2], "transcript_path": sys.argv[4], "hook_event_name": "UserPromptSubmit", "prompt": sys.argv[3]}))' "$1" "$2" "$3" "${4:-$KA_1H}" |
    CLAUDE_CONFIG_DIR="$CFG" CLAUDE_PLUGIN_ROOT="$PLUGIN" bash "$MC" 2>&1)"
}
# Note: kahook and hook_in send no cwd, so a 10th ordinary prompt on one of
# their session ids would get a refresher (the runner's folder is a repo).
# The refresher block from OUT, or nothing.
rf_block() {
  printf '%s' "$OUT" | python3 -c 'import json,sys
t = sys.stdin.read().strip()
c = json.loads(t)["hookSpecificOutput"]["additionalContext"] if t else ""
i = c.find("[feature-crew] refresher")
sys.stdout.write(c[i:] if i >= 0 else "")'
}
export FEATURE_CREW_REFRESH=on
got="" first="" same=1
i=1
while [ "$i" -le 25 ]; do
  rfhook rf-a "$REPO" "please build thing $i"
  b="$(rf_block)"
  if [ -n "$b" ]; then
    got="$got $i"
    if [ -z "$first" ]; then first="$b"; elif [ "$b" != "$first" ]; then same=0; fi
  fi
  i=$((i + 1))
done
fixed="${first%"$PLUGIN/policy/"}"
if [ "$got" = " 10 20" ] && [ "$same" -eq 1 ] && [ "$fixed" != "$first" ] &&
  [ "$(printf '%s' "$fixed" | wc -c)" -lt 560 ] &&
  case "$first" in *"Never merge, push or delete branches unless the user asks"*"Relay NEEDS-ANSWER question and options verbatim"*) true ;; *) false ;; esac &&
  case "$first" in *"do small unowned edits yourself"*"run and passing"*"advisor:"*"word for word"*) true ;; *) false ;; esac; then
  ok "refresher: only on the 10th and 20th genuine prompt, byte-identical, ending with the full-policy directory"
else
  no "refresher: only on the 10th and 20th genuine prompt, byte-identical, ending with the full-policy directory" "at:$got same=$same [$first]"
fi

# Wakes, task notifications and worker reports in between: no count, no
# block, and their own lines are unchanged.
i=1
while [ "$i" -le 9 ]; do rfhook rf-b "$REPO" "prompt $i"; i=$((i + 1)); done
bad=""
rfhook rf-b "$REPO" "$KA_WAKE"
{ [ -z "$(rf_block)" ] && [ "$(ka_line)" = "[feature-crew] keep-alive: re-arm" ]; } || bad="$bad [wake: $OUT]"
rfhook rf-b "$REPO" "<task-notification><task-id>aO</task-id><tool-use-id>toolu_O</tool-use-id></task-notification>" "$PARENT"
{ [ -z "$(rf_block)" ] && has "worker opu ran claude-opus-5-5 as chosen (opus tier)."; } || bad="$bad [worker: $OUT]"
rfhook rf-b "$REPO" '<task-notification><task-id>b77</task-id><status>completed</status><summary>Background command "npm test" completed</summary></task-notification>'
[ -z "$OUT" ] || bad="$bad [bash task: $OUT]"
rfhook rf-b "$REPO" '<agent-message from="opu">
DONE
branch: crew/x
</agent-message>' "$PARENT"
[ -z "$(rf_block)" ] || bad="$bad [hand-back: $OUT]"
rfhook rf-b "$REPO" "user text batched with <task-notification><task-id>b78</task-id></task-notification>"
[ -z "$OUT" ] || bad="$bad [batched prompt: $OUT]"
rfhook rf-b "$REPO" "prompt 10"
[ -n "$(rf_block)" ] || bad="$bad [10th genuine prompt got no block: $OUT]"
if [ -z "$bad" ]; then
  ok "refresher: wakes, task notifications and worker reports neither count nor get it; their lines are unchanged"
else
  no "refresher: wakes, task notifications and worker reports neither count nor get it; their lines are unchanged" "$bad"
fi

got=""
mkdir -p "$TMP/nogit"
i=1
while [ "$i" -le 10 ]; do
  FEATURE_CREW_REFRESH=off rfhook rf-c "$REPO" "prompt $i"; got="$got$OUT"
  rfhook rf-d "$TMP/nogit" "prompt $i"; got="$got$OUT"
  i=$((i + 1))
done
if [ -z "$got" ]; then
  ok "refresher: FEATURE_CREW_REFRESH=off disables it, and it stays silent outside a git work tree"
else
  no "refresher: FEATURE_CREW_REFRESH=off disables it, and it stays silent outside a git work tree" "$got"
fi

# An older state file (no prompts key) counts from zero, and a counted
# prompt keeps the last-wake time (so a wake 1 minute later is a duplicate).
python3 -c 'import json,sys,time; json.dump({"wakes": 0, "last": time.time() - 60}, open(sys.argv[1], "w"))' \
  "$CFG/feature-crew/ledger/rf-e.keepalive"
rfhook rf-e "$REPO" "hello"
o1="$OUT"
rfhook rf-e "$REPO" "$KA_WAKE"
st="$(cat "$CFG/feature-crew/ledger/rf-e.keepalive")"
if [ -z "$o1" ] && [ "$(ka_line)" = "[feature-crew] keep-alive: stop (duplicate chain)" ] &&
  case "$st" in *'"prompts": 1'*) true ;; *) false ;; esac; then
  ok "refresher: an older state file counts from zero and the counter keeps the keep-alive state"
else
  no "refresher: an older state file counts from zero and the counter keeps the keep-alive state" "$o1 | $OUT | $st"
fi

# 0.13.0: off by default; only FEATURE_CREW_REFRESH=on brings it.
unset FEATURE_CREW_REFRESH
got=""
i=1
while [ "$i" -le 10 ]; do rfhook rf-f "$REPO" "prompt $i"; got="$got$OUT"; i=$((i + 1)); done
if [ -z "$got" ]; then
  ok "refresher: no block on the 10th prompt with FEATURE_CREW_REFRESH unset"
else
  no "refresher: no block on the 10th prompt with FEATURE_CREW_REFRESH unset" "$got"
fi
fi

run_hook startup "$REPO"
o1="$OUT"
FEATURE_CREW_KEEPALIVE=off run_hook resume "$LONG"
if ! case "$o1" in *"Keep-alive is off"*) true ;; *) false ;; esac &&
  has "[feature-crew] Keep-alive is off (FEATURE_CREW_KEEPALIVE=off)" && [ "$(bytes)" -lt 8000 ]; then
  ok "session-start: FEATURE_CREW_KEEPALIVE=off prints the off line, still under 8,000 bytes ($(bytes))"
else
  no "session-start: FEATURE_CREW_KEEPALIVE=off prints the off line, still under 8,000 bytes" "bytes $(bytes)"
fi

CLAUDE_CODE_SESSION_ATTENDED=0 run_hook resume "$LONG"
o2="$OUT"; b2="$(bytes)"
CLAUDE_CODE_SESSION_ATTENDED=1 run_hook startup "$REPO"
if case "$o2" in *"[feature-crew] Keep-alive is off (unattended session): never arm it."*) true ;; *) false ;; esac &&
  [ "$b2" -lt 8000 ] && ! has "Keep-alive is off"; then
  ok "session-start: CLAUDE_CODE_SESSION_ATTENDED=0 prints the off line, under 8,000 bytes ($b2); 1 does not"
else
  no "session-start: CLAUDE_CODE_SESSION_ATTENDED=0 prints the off line, under 8,000 bytes; 1 does not" "bytes $b2"
fi

# 0.10.0: a Code Mode session refuses background Bash, so the keep-alive
# sleep cannot run there. Truthy is 1/true/yes/on in any case.
CM_OFF="[feature-crew] Keep-alive is off (Code Mode session: background Bash is unavailable): never arm it."
CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 run_hook resume "$LONG"
b1="$(bytes)"
bad=""
has "$CM_OFF" || bad="$bad 1"
for v in TRUE Yes on ON; do
  CLAUDE_CODE_EXPERIMENTAL_CODE_MODE="$v" run_hook startup "$REPO"
  has "$CM_OFF" || bad="$bad $v"
done
for v in 0 false off no ""; do
  CLAUDE_CODE_EXPERIMENTAL_CODE_MODE="$v" run_hook startup "$REPO"
  has "Keep-alive is off" && bad="$bad [$v]"
done
run_hook startup "$REPO"
has "Keep-alive is off" && bad="$bad [unset]"
if [ -z "$bad" ] && [ "$b1" -lt 8000 ]; then
  ok "session-start: CLAUDE_CODE_EXPERIMENTAL_CODE_MODE 1/true/yes/on prints the Code Mode off line, under 8,000 bytes ($b1); unset, 0, false, off, no or empty does not"
else
  no "session-start: CLAUDE_CODE_EXPERIMENTAL_CODE_MODE 1/true/yes/on prints the Code Mode off line, under 8,000 bytes; unset, 0, false, off, no or empty does not" "bytes $b1;$bad"
fi

# 0.11.0: the Code Mode reason wins over FEATURE_CREW_KEEPALIVE=off, since the
# orchestrator reads that line to default workers to their -code type.
FEATURE_CREW_KEEPALIVE=off CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 run_hook startup "$REPO"
if has "$CM_OFF"; then
  ok "session-start: Code Mode with FEATURE_CREW_KEEPALIVE=off still prints the Code Mode off line"
else
  no "session-start: Code Mode with FEATURE_CREW_KEEPALIVE=off still prints the Code Mode off line" "$(printf '%s\n' "$OUT" | grep 'Keep-alive')"
fi

# Worst case with 500 bytes to spare under 8,000 for a plugin path of up to
# 200 characters: resume with a full branch list, the Code Mode line (the
# longest keep-alive line) and a 200-character plugin path, printed twice.
LROOT="$TMP/$(printf 'p%.0s' $(seq 1 $((199 - ${#TMP}))))"
ln -s "$PLUGIN" "$LROOT"
OUT="$(cd "$LONG" && printf '{"source":"resume","cwd":"%s"}' "$LONG" |
  CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 CLAUDE_PLUGIN_ROOT="$LROOT" bash "$LROOT/bin/session-start.sh" 2>&1)"
# The fixture's branch lines rarely fill the budget: judge the ceiling, with
# the printed branch lines swapped for the whole cap read from the hook.
CAP="$(grep -o 'total" -gt [0-9]*' "$HOOK" | grep -o '[0-9]*$')"
ceil=$(($(bytes) - $(printf '%s\n' "$OUT" | grep '^- crew/' | wc -c) + ${CAP:-99999}))
if [ "${#LROOT}" -eq 200 ] && has "$CM_OFF" && has "more not shown" && has "$LROOT/policy/" &&
  [ "$ceil" -le 7500 ]; then
  ok "session-start worst case with a 200-character plugin path leaves 500 bytes under 8,000 (ceiling $ceil, measured $(bytes))"
else
  no "session-start worst case with a 200-character plugin path leaves 500 bytes under 8,000" "ceiling $ceil, bytes $(bytes), cap $CAP, path ${#LROOT}"
fi

for f in orchestrator.md orchestrator-core.md; do
  P2="$PLUGIN/policy/$f"
  if has_phrase "$P2" "re-arm only if a worker is still working" &&
    { [ "$f" = orchestrator.md ] || { has_phrase "$P2" "resume or DONE with no keep-alive pending" && has_phrase "$P2" "on plain \`re-arm\` always re-arm"; }; } &&
    { [ "$f" = orchestrator-core.md ] || { has_phrase "$P2" "take a worker's DONE" && has_phrase "$P2" "unattended session" &&
      has_phrase "$P2" "always start the same sleep again" && has_phrase "$P2" "latest session start printed"; }; }; then
    ok "$f: plain re-arm is unconditional, the conditional line, arming after a DONE, unattended stop"
  else
    no "$f: plain re-arm is unconditional, the conditional line, arming after a DONE, unattended stop"
  fi
done

for f in orchestrator.md orchestrator-core.md; do
  P2="$PLUGIN/policy/$f"
  if grep -q 'sleep 2700' "$P2" && has_phrase "$P2" "description exactly \`feature-crew keep-alive\`" &&
    has_phrase "$P2" "not a worker event" && grep -q "1/40" "$P2" && grep -qi "exception" "$P2" &&
    grep -q "keep-alive: re-arm\|\`re-arm\`" "$P2" && grep -q "resum" "$P2" && grep -q "duplicate chain" "$P2" && has_phrase "$P2" "still working" &&
    { [ "$f" = orchestrator-core.md ] || has_phrase "$P2" "keep-alive off: 5-minute cache"; }; then
    ok "$f: keep-alive arm, wake, never-sleep exception and reason"
  else
    no "$f: keep-alive arm, wake, never-sleep exception and reason"
  fi
done

if has_phrase "$OE" "A DONE whose checks pass is otherwise reported as normal" &&
  has_phrase "$OF" "Call the run max only if you passed that parameter and \`CLAUDE_CODE_EFFORT_LEVEL\` is not set to another level" &&
  has_phrase "$OF" "Before offering it, check" &&
  has_phrase "$OF" "or the variable is set at all, do not offer it" &&
  has_phrase "$OF" "and \`effort: \"max\"\` if its roster tier says \`(max)\`" &&
  has_phrase "$OF" "on the same tier (a \`(max)\` one with \`effort: \"max\"\` again)" &&
  has_phrase "$O" "A \`(max)\` feature's new worker is dispatched with \`effort: \"max\"\` too" &&
  has_phrase "$OF" "write its roster tier as \`deep (max)\`" &&
  has_phrase "$O" "so that line applies unless \`CLAUDE_CODE_EFFORT_LEVEL\` is set" &&
  has_phrase "$O" "Leave the Agent tool's \`effort\` parameter out" &&
  ! grep -rqi --exclude-dir=tests 'no effort' "$PLUGIN" &&
  ! has_phrase "$OA" "Read that file's \`effort:\` line" &&
  ! has_phrase "$PLUGIN/README.md" "a restart may be needed" &&
  has_phrase "$PLUGIN/README.md" "Claude Code 2.1.292 or later (optional)" &&
  has_phrase "$PLUGIN/README.md" "the offer is not made while \`CLAUDE_CODE_EFFORT_LEVEL\`" &&
  has_phrase "$PLUGIN/README.md" "unless \`CLAUDE_CODE_EFFORT_LEVEL\` is set" &&
  grep -qF -- '- **0.16.0** — The max-effort offer passes' "$PLUGIN/README.md" &&
  has_phrase "$PLUGIN/README.md" "To change a tier's model or effort, edit \`model:\` and \`effort:\`" &&
  ! has_phrase "$OA" "needs the user to set" &&
  ! has_phrase "$OA" "set \`effort: max\` in" &&
  ! has_phrase "$OA" "until reverted" &&
  ! has_phrase "$OA" "a restart may be needed" &&
  ! has_phrase "$PLUGIN/README.md" "you set \`effort: max\`" &&
  ! has_phrase "$PLUGIN/README.md" "until you revert it" &&
  has_phrase "$PLUGIN/README.md" "with \`effort: \"max\"\`" &&
  has_phrase "$O" "never pass a \`model\` alias other than the tier's"; then
  ok "policy: a passing fell-back DONE is only labelled; effort max is passed on the dispatch, no file edit; no off-tier alias"
else
  no "policy: a passing fell-back DONE is only labelled; effort max is passed on the dispatch, no file edit; no off-tier alias"
fi

if grep -rl $'\r' "$PLUGIN" >/dev/null 2>&1; then
  no "no CRLF line endings in the plugin" "$(grep -rl $'\r' "$PLUGIN")"
else
  ok "no CRLF line endings in the plugin"
fi

echo
# 0.7.1: advisor verdicts are relayed word for word.
FB="$(tr '\n' ' ' <"$OA" | tr -s ' ')"
fb="${FB#*Fallback review.}"; fb="${fb%%Act on the verdict*}"
if case "$fb" in *"word for word"*"block quote"*"labels included"*"whatever brevity or output style"*) true ;; *) false ;; esac; then
  ok "full policy's fallback review quotes the advisor lines word for word in a block quote, labels included, over any brevity"
else
  no "full policy's fallback review quotes the advisor lines word for word in a block quote, labels included, over any brevity"
fi
C2="$PLUGIN/policy/orchestrator-core.md"
DN="${FB#*Check the worker*review on DONE.}"; DN="${DN%%Fallback review.*}"
if has_phrase "$OE" "quote it word for word in a block quote" &&
  case "$DN" in *"block quote"*"whatever brevity or output style is in force"*) true ;; *) false ;; esac &&
  has_phrase "$OE" "plus the worker's \`advisor:\` line quoted word for word" &&
  has_phrase "$OE" "with its \`advisor:\` line, if it has one, quoted word for word"; then
  ok "full policy: DONE and NEEDS-ANSWER relay the advisor: line word for word, over any brevity"
else
  no "full policy: DONE and NEEDS-ANSWER relay the advisor: line word for word, over any brevity"
fi
if has_phrase "$C2" "plus its \`advisor:\` line quoted word for word" &&
  has_phrase "$C2" "plus its \`advisor:\` line word for word" &&
  has_phrase "$C2" "MODEL, VERDICT, RISKS lines word for word"; then
  ok "core: DONE, NEEDS-ANSWER and fallback review quote the advisor lines word for word"
else
  no "core: DONE, NEEDS-ANSWER and fallback review quote the advisor lines word for word"
fi
if has_phrase "$PLUGIN/bin/session-start.sh" "resume nothing by name or ID from before" &&
  has_phrase "$PLUGIN/bin/session-start.sh" "Before your first reply" &&
  has_phrase "$PLUGIN/bin/session-start.sh" "based on that branch"; then
  ok "session-start resume notes keep their full wording"
else
  no "session-start resume notes keep their full wording"
fi
for f in "$PLUGIN"/agents/feature-builder*.md; do
  if has_phrase "$f" "(labels left out), copied word for word, not a summary; after a fix re-review, copy the re-review's"; then
    ok "$(basename "$f") says MODEL and VERDICT are copied word for word"
  else
    no "$(basename "$f") says MODEL and VERDICT are copied word for word"
  fi
done

echo
# 0.8.0: the orchestrator grounds each brief in one scan of the code, and
# dependent features base on the first one's branch.
DG="${FB#*"## Delegate, don't implement"}"; DG="${DG%%"## Pick the worker tier"*}"
if case "$DG" in *"Ground the brief."*"ONE batched round of Grep, Glob and Read"*) true ;; *) false ;; esac &&
  has_phrase "$O" "every round trip here re-reads 150-300k of cached context" &&
  has_phrase "$O" "each named with its path" &&
  has_phrase "$O" "the existing pattern to copy (\`path:line\`)" &&
  has_phrase "$O" "mark each one in the brief as in scope or out of scope" &&
  has_phrase "$O" "the brief says what is still unknown; that is an open decision, so rule 3 cannot pick sonnet" &&
  has_phrase "$O" "one per request and never a second" &&
  has_phrase "$O" "Dispatch no Explore or research subagent" &&
  has_phrase "$O" "Skip the round when the user named the files, and on revisions and resumes" &&
  has_phrase "$O" "if it is not the brief's base branch, read the base in the same round with \`git grep <pattern> <base>\`"; then
  ok "full policy: ground the brief in one batched scan, paths, siblings in or out of scope, no sonnet on unknowns, skip cases"
else
  no "full policy: ground the brief in one batched scan, paths, siblings in or out of scope, no sonnet on unknowns, skip cases"
fi
if case "$DG" in *"even when they share no files"*) true ;; *) false ;; esac &&
  has_phrase "$O" "workers start from the base branch and nothing merges unasked" &&
  has_phrase "$O" "dispatch a dependent second feature only after the first's DONE is handled as a normal DONE, based on the branch that DONE names" &&
  has_phrase "$O" "keep it as a roster item \"queued behind <first>\" and tell the user it is held" &&
  has_phrase "$OE" "Dispatch any feature queued behind it" &&
  has_phrase "$O" "the file or symbol that creates the dependency" &&
  has_phrase "$C2" "One needing another's new code waits for its DONE, then bases on its branch (name the code)"; then
  ok "policy and core: a dependent second feature is queued until the first's normal DONE, then bases on its branch"
else
  no "policy and core: a dependent second feature is queued until the first's normal DONE, then bases on its branch"
fi
# 0.8.0: every new check is first shown to fail (a red run).
for f in "$PLUGIN"/agents/feature-builder*.md; do
  if has_phrase "$f" "run it once BEFORE the change, logged as a \`red\` run, and show that it fails" &&
    has_phrase "$f" "A check that passes before the change proves nothing: fix the check" &&
    has_phrase "$f" "\"no red run: <why>\"" &&
    has_phrase "$f" "Run the new check alone, or the quiet verify command for it, where it can be run on its own" &&
    has_phrase "$f" "a criterion that existing behaviour is kept" &&
    has_phrase "$f" "[; no red run: <why>]"; then
    ok "$(basename "$f") runs every new check red before the change"
  else
    no "$(basename "$f") runs every new check red before the change"
  fi
done
# 0.9.0: rules from the talk "All code is slop (except mine)".
for f in "$PLUGIN"/agents/feature-builder*.md; do
  if has_phrase "$f" "For a behaviour bug it flags, first add a check that fails, logged as a \`red\` run as step 3 defines, then fix it; where no failing check is possible, say \"no red run: <why>\" under \`verified:\`"; then
    ok "$(basename "$f") gives each advisor-flagged behaviour bug a red check before the fix"
  else
    no "$(basename "$f") gives each advisor-flagged behaviour bug a red check before the fix"
  fi
  if grep -qxF 'open: <follow-ups, plus every workaround or known-limit shortcut you left in the code (file — limit — proper fix), or none>' "$f"; then
    ok "$(basename "$f") reports every workaround it left under open:"
  else
    no "$(basename "$f") reports every workaround it left under open:"
  fi
  if has_phrase "$f" "Add no markdown files, notes or docs your brief does not ask for; explanations go in the DONE report."; then
    ok "$(basename "$f") adds no unasked-for markdown"
  else
    no "$(basename "$f") adds no unasked-for markdown"
  fi
done
if has_phrase "$OE" "telling it each behaviour bug gets a failing check first"; then
  ok "full policy: a resumed worker gives each flagged bug a failing check first"
else
  no "full policy: a resumed worker gives each flagged bug a failing check first"
fi
# 0.17.0: workers judge each advisor point; a rejection is visible and the
# orchestrator handles it.
for f in "$PLUGIN"/agents/feature-builder*.md; do
  if has_phrase "$f" "Check each point it raises against the code; fix the ones that hold, inside your scope." &&
    has_phrase "$f" "Leave the others unfixed and list each under \`open:\` as \`rejected: <point> — <evidence>\`, where the evidence is a file:line or a check's output." &&
    has_phrase "$f" "A point you cannot disprove counts as one that holds." &&
    has_phrase "$f" "[— fixed: <what>, not re-asked] [— rejected: <count>, see open]" &&
    ! has_phrase "$f" "Fix what it flags"; then
    ok "$(basename "$f") judges each advisor point and lists rejections"
  else
    no "$(basename "$f") judges each advisor point and lists rejections"
  fi
done
CR="$PLUGIN/policy/orchestrator-core.md"
ALL="$(tr '\n' ' ' <"$OE" | tr -s ' ')"
chk="${ALL#*Check the worker*review on DONE.}"; chk="${chk%%Fallback review.*}"
mrg="${ALL#*## Review and merge}"; mrg="${mrg%%## With fable-advisor*}"
if case "$chk" in *"or one whose negative points are each listed as fixed, rejected or open"*"a negative verdict with a point that is neither fixed, rejected nor listed as open"*"a rejected point never counts as fixed"*"Quote each \`rejected:\` entry to the user word for word, check its evidence against the branch yourself"*"say in one line whether you agree"*"A rejection alone needs no fallback review"*"not ready to merge until the user has accepted the rejections"*"If a rejected point does hold, offer to resume the worker to fix it; do not resume it unasked"*) true ;; *) false ;; esac &&
  case "$mrg" in *"nor while the user has not accepted every \`rejected:\` advisor point"*) true ;; *) false ;; esac &&
  ! has_phrase "$OA" "negative points are listed as fixed" &&
  ! has_phrase "$OA" "a negative verdict with no fix listed"; then
  ok "full policy: rejected advisor points are quoted, checked and block merge until accepted"
else
  no "full policy: rejected advisor points are quoted, checked and block merge until accepted"
fi
if has_phrase "$CR" "(negatives fixed, rejected or open)" &&
  has_phrase "$CR" "\`rejected:\` isn't fixed: quote each word for word, check its evidence, say if you agree" &&
  has_phrase "$CR" "Never call a branch merge-ready while a review it qualifies for is missing or against it, or a rejection unaccepted." &&
  ! has_phrase "$CR" "negatives listed as fixed"; then
  ok "core: short form of the rejected-point rule"
else
  no "core: short form of the rejected-point rule"
fi
if has_phrase "$O" "A done row with a rejection the user has not accepted adds \`rejection pending\`" &&
  has_phrase "$OE" "unless the advisor verdict asks for changes or a \`rejected:\` entry is not yet accepted" &&
  has_phrase "$OE" "Fewer \`rejected:\` entries than the \`advisor:\` line counts (ones already accepted aside) means a point is neither fixed, rejected nor listed as open" &&
  has_phrase "$OE" "If the fallback review's verdict asks for changes"; then
  ok "full policy: a pending rejection is kept on the roster, holds the queue, and a short count gets the fallback"
else
  no "full policy: a pending rejection is kept on the roster, holds the queue, and a short count gets the fallback"
fi
if has_phrase "$OF" "Its branch is \`crew/<slug>-r<N>\` from the feature's live branch, and its brief is built as the climb's brief below (the original brief, the original base named for review, what was tried and how it failed), with those branch and base lines; from then on that branch is the live one. If it fails too, stop and ask the user: no further resume or dispatch."; then
  ok "full policy: the max-effort worker has a branch, a brief and a stop"
else
  no "full policy: the max-effort worker has a branch, a brief and a stop"
fi
if grep -qF -- '- **0.17.0** — ' "$PLUGIN/README.md" &&
  has_phrase "$PLUGIN/README.md" "rejected: <point> — <evidence>" &&
  has_phrase "$PLUGIN/README.md" "until you accept the rejection"; then
  ok "README describes rejected advisor points and carries the 0.17.0 entry"
else
  no "README describes rejected advisor points and carries the 0.17.0 entry"
fi
if grep -qF -- '- **0.18.0** — ' "$PLUGIN/README.md" &&
  has_phrase "$PLUGIN/README.md" "Not checked live: the 0.18.0 policy and worker prompt themselves" &&
  has_phrase "$PLUGIN/README.md" "A long full verify, a dev server or a watcher no longer sends a feature to the base agent" &&
  grep -qF 'crew-roster.md' "$PLUGIN/README.md" && grep -qF '| `policy/orchestrator-failures.md` |' "$PLUGIN/README.md"; then
  ok "README carries the 0.18.0 entry, the roster file, the policy files and what was not checked live"
else
  no "README carries the 0.18.0 entry, the roster file, the policy files and what was not checked live"
fi
# 0.8.0: verify-log runs carry a fixed header the orchestrator greps on DONE.
for f in "$PLUGIN"/agents/feature-builder*.md; do
  if grep -qF '### crew-verify:' "$f" &&
    has_phrase "$f" "\`### crew-verify: <run> @ <commit>[ dirty] :: <command>\`" &&
    has_phrase "$f" "\`<run>\` is one of \`baseline\`, \`red\`, \`post-change\`" &&
    has_phrase "$f" "never nest \`\$(git ...)\`"; then
    ok "$(basename "$f") writes each verify-log run under a ### crew-verify: header"
  else
    no "$(basename "$f") writes each verify-log run under a ### crew-verify: header"
  fi
done
DE="${FB#*"**DONE**: label it"}"; DE="${DE%%"**NEEDS-ANSWER**"*}"
# 0.15.0: every DONE runs bin/crew-gate.sh (the full verify re-run at the
# branch head); the header grep is only the fallback when the gate is skipped.
if case "$DE" in *"On every DONE whose brief named a full verify command, with or without the advisor, run the gate"*"Bash timeout at 600000 ms"*"bash \"<feature-crew root>/bin/crew-gate.sh\" --branch <branch> --base <base> --timeout 540 -- '<full verify command>'"*"the command is one quoted argument, several full commands joined with \` && \` inside it"*"Any \`GATE: FAIL\`"*"is a \"Failed or unverified DONE\" (\`orchestrator-failures.md\`): quote the gate line and \`tail -n 40\` of its log as the evidence"*"A gate timeout (\`timed out after ...\`) gets one resume of the worker, quoting the gate line, then ask the user; never climb for it, in a Code Mode session too"*) true ;; *) false ;; esac; then
  ok "full policy: every DONE with a named full verify command runs the gate; GATE: FAIL goes to the ladder with the gate line and log tail"
else
  no "full policy: every DONE with a named full verify command runs the gate; GATE: FAIL goes to the ladder with the gate line and log tail"
fi
if case "$DE" in *"Skip the gate, saying \"gate skipped: <why>\""*"named no full verify command"*"runs over ~8 minutes (it would not finish inside the gate's \`--timeout 540\`) or needs a long-running dev server or watcher"*"or it is a browser check"*"grep '^### crew-verify:' <log> | tail -n 40; git diff --name-only <base>...<branch> | wc -l"*"a header shows a run happened, not that it passed"*"post-change"*"Log missing, or no headers in it: not a failure"*"Failed or unverified DONE"*"If none of these sends it to the ladder"*) true ;; *) false ;; esac; then
  ok "full policy: the gate's skip cases fall back to the ### crew-verify: header grep, a missing log is only reported"
else
  no "full policy: the gate's skip cases fall back to the ### crew-verify: header grep, a missing log is only reported"
fi
if case "$DE" in *"run the gate once more with \`--on-base\` added"*"the same failure there sends the DONE to that file's pre-existing exception"*"a pass or a different failure there leaves it on the ladder"*"the same missing-tool error there makes the gate inconclusive"*) true ;; *) false ;; esac &&
  case "$DE" in *"is not a code failure: resume the worker once to commit or clean up"*"never climb for it"*) true ;; *) false ;; esac &&
  case "$DE" in *"\`no such base\` or \`could not create a fresh checkout\` is the call's or the gate's own problem"*"no resume, no climb"*) true ;; *) false ;; esac &&
  has_phrase "$OF" "(for a gate FAIL, only when the \`--on-base\` run hits the same one)" &&
  has_phrase "$OF" "that its \`--on-base\` run confirms" &&
  case "$DE" in *"\`gate re-ran <command>: PASS\`"*) true ;; *) false ;; esac &&
  ! case "$DE" in *"you did not re-run it"*) true ;; *) false ;; esac &&
  has_phrase "$O" "\`done (gate PASS @ 06b8dbf)\`"; then
  ok "full policy: a pre-existing failure is confirmed with --on-base; the report says gate re-ran <command>: PASS; roster done (gate PASS @ head)"
else
  no "full policy: a pre-existing failure is confirmed with --on-base; the report says gate re-ran <command>: PASS; roster done (gate PASS @ head)"
fi
if ! has_phrase "$OA" "noted count" && ! has_phrase "$OA" "header count" && ! has_phrase "$OA" "log: 8 runs" &&
  ! has_phrase "$OA" "On a later DONE naming the same log"; then
  ok "full policy: no header-count bookkeeping left"
else
  no "full policy: no header-count bookkeeping left"
fi
if has_phrase "$OE" "file count is the \`files changed vs <base>\` number in the gate line" &&
  ! has_phrase "$OA" "Count \`git diff --name-only <base>...<branch> | wc -l\`" &&
  has_phrase "$OE" "the gate log (the path in the gate line, if the gate ran)"; then
  ok "full policy: the review check takes the file count from the gate line; the fallback review gets the gate log"
else
  no "full policy: the review check takes the file count from the gate line; the fallback review gets the gate log"
fi
if has_phrase "$C2" "**DONE**: run the gate (\`bin/crew-gate.sh\`), or say \"gate skipped: <why>\" in its skip cases" &&
  has_phrase "$C2" "\`GATE: FAIL\` → failed DONE" && has_phrase "$C2" "then report branch, changes, \"gate re-ran <command>: PASS\"" &&
  has_phrase "$C2" "File count: the gate line's (or header check's) vs the original feature's base" &&
  has_phrase "$C2" "(verify log: the path in its DONE block; gate log)" &&
  ! has_phrase "$C2" "one DONE command" && ! has_phrase "$C2" "count \`git diff --name-only"; then
  ok "core policy: DONE runs the gate, FAIL is a failed DONE, skips named, file count from the gate line"
else
  no "core policy: DONE runs the gate, FAIL is a failed DONE, skips named, file count from the gate line"
fi
for f in "$PLUGIN"/agents/feature-builder*.md; do
  if has_phrase "$f" "On DONE the orchestrator re-runs the brief's full verify command at your branch's committed head, so commit everything before your final full run, never report a run on a dirty tree as the final one, and leave \`git status --porcelain\` empty at DONE"; then
    ok "$(basename "$f") commits before the final full run the gate re-runs"
  else
    no "$(basename "$f") commits before the final full run the gate re-runs"
  fi
done
if case "$DE" in *"say the log is missing or has no run headers"*"Dispatch any feature queued behind it"*"unless the advisor verdict asks for changes"*"ask the user, naming what is queued"*) true ;; *) false ;; esac &&
  case "$DG" in *"its brief gets its own scan round then, reading that branch"*) true ;; *) false ;; esac; then
  ok "full policy: queued features are dispatched only on a clean DONE, with their own scan round"
else
  no "full policy: queued features are dispatched only on a clean DONE, with their own scan round"
fi
if has_phrase "$C2" "(queued / running / waiting on you / under review / escalated / done / failed)"; then
  ok "core: roster status list starts with queued, as in the full policy"
else
  no "core: roster status list starts with queued, as in the full policy"
fi
if has_phrase "$O" "\`| Worker | Tier | Branch | Status |\`" &&
  has_phrase "$O" "The table is extra to every line limit in this policy" &&
  has_phrase "$C2" "dispatch, resume, report and status reply with a Worker|Tier|Branch|Status table"; then
  ok "roster table: full and core require it on dispatch, resume, reports and status answers"
else
  no "roster table: full and core require it on dispatch, resume, reports and status answers"
fi

echo
echo "crew-gate"
# 0.15.0: bin/crew-gate.sh re-runs the brief's full verify command at the
# branch's committed head and prints exactly one GATE line; the command's own
# output goes only to the gate log. Logs and fresh checkouts go under $TMP.
GATE="$PLUGIN/bin/crew-gate.sh"
GR="$TMP/gate-repo"
GLOGS="$TMP/gate-logs"
GTMP="$TMP/gate-tmp"
mkdir -p "$GR" "$GTMP"
git_quiet -C "$GR" init
printf 'ignored.txt\n' >"$GR/.gitignore"
printf 'a\n' >"$GR/a.txt"
git_quiet -C "$GR" add -A
git_quiet -C "$GR" commit -m "init"
# crew/g-ok: a worker worktree, two files changed vs main, clean.
git_quiet -C "$GR" worktree add "$TMP/gate-wt-ok" -b crew/g-ok
printf 'b\n' >"$TMP/gate-wt-ok/b.txt"
printf 'a2\n' >"$TMP/gate-wt-ok/a.txt"
git_quiet -C "$TMP/gate-wt-ok" add -A
git_quiet -C "$TMP/gate-wt-ok" commit -m "ok"
# crew/g-dirty: a worktree with an uncommitted tracked change.
git_quiet -C "$GR" worktree add "$TMP/gate-wt-dirty" -b crew/g-dirty
printf 'changed\n' >"$TMP/gate-wt-dirty/a.txt"
# crew/g-untracked: a worktree with an untracked (not ignored) file.
git_quiet -C "$GR" worktree add "$TMP/gate-wt-untracked" -b crew/g-untracked
printf 'new\n' >"$TMP/gate-wt-untracked/new.txt"
# crew/g-ignored: a worktree with only an ignored file: clean.
git_quiet -C "$GR" worktree add "$TMP/gate-wt-ignored" -b crew/g-ignored
printf 'x\n' >"$TMP/gate-wt-ignored/ignored.txt"
# crew/g-fresh: a branch with no worktree, three files changed vs main.
git_quiet -C "$GR" checkout -q -b crew/g-fresh
printf '1\n' >"$GR/f1.txt"; printf '2\n' >"$GR/f2.txt"; printf '3\n' >"$GR/f3.txt"
git_quiet -C "$GR" add -A
git_quiet -C "$GR" commit -m "fresh"
git_quiet -C "$GR" checkout -q main

# gate <args...>: run the gate from the main checkout. Sets GOUT (stdout and
# stderr together), GRC, GLINES (line count of that output).
GOUT=""; GRC=0; GLINES=0
gate() {
  GOUT="$(cd "$GR" && CREW_GATE_LOG_ROOT="$GLOGS" TMPDIR="$GTMP" bash "$GATE" "$@" 2>&1)"
  GRC=$?
  GLINES="$(printf '%s\n' "$GOUT" | grep -c '')"
  [ -z "$GOUT" ] && GLINES=0
  return 0
}
gshort() { git -C "$GR" rev-parse --short "$1"; }
gcount() { git -C "$GR" diff --name-only "main...$1" | wc -l | tr -d ' '; }

if [ -f "$GATE" ]; then
  ok "crew-gate.sh exists"
else
  no "crew-gate.sh exists"
fi

MARK="gate-output-marker-$$"
gate --branch crew/g-ok --base main -- "echo $MARK; pwd; echo done"
h="$(gshort crew/g-ok)"
want="GATE: PASS crew/g-ok @ $h: exit 0 in "
case "$GOUT" in
  "$want"[0-9]*"s; files changed vs main: $(gcount crew/g-ok); log $GLOGS/g-ok/crew-gate.log") gp=1 ;;
  *) gp=0 ;;
esac
if [ "$gp" = 1 ] && [ "$GRC" -eq 0 ] && [ "$GLINES" -eq 1 ] && [ "$(gcount crew/g-ok)" = 2 ]; then
  ok "gate: PASS in the worker's clean worktree, one line, exit 0, files changed = git diff --name-only count"
else
  no "gate: PASS in the worker's clean worktree, one line, exit 0, files changed = git diff --name-only count" "rc=$GRC lines=$GLINES out=$GOUT"
fi
GLOG="$GLOGS/g-ok/crew-gate.log"
if [ -f "$GLOG" ] && grep -qF "$MARK" "$GLOG" && ! case "$GOUT" in *"$MARK"*) true ;; *) false ;; esac &&
  grep -qxF "### crew-gate: @ $h :: echo $MARK; pwd; echo done" "$GLOG" &&
  grep -q 'gate-wt-ok$' "$GLOG"; then
  ok "gate: command output goes to the gate log under a ### crew-gate: header, never to stdout; it ran in the worker's worktree"
else
  no "gate: command output goes to the gate log under a ### crew-gate: header, never to stdout; it ran in the worker's worktree" "$(cat "$GLOG" 2>/dev/null | head -5)"
fi

gate --branch crew/g-ok --base main -- "seq 1 5000; echo 'some Error: boom happened here'; echo trailing; exit 3"
case "$GOUT" in
  "GATE: FAIL crew/g-ok @ $h: exit 3 in "[0-9]*"s; files changed vs main: 2; log $GLOGS/g-ok/crew-gate.log; last failure line: some Error: boom happened here") gp=1 ;;
  *) gp=0 ;;
esac
if [ "$gp" = 1 ] && [ "$GRC" -eq 1 ] && [ "$GLINES" -eq 1 ] && [ "$(grep -c '^### crew-gate:' "$GLOG")" -eq 2 ]; then
  ok "gate: FAIL names the exit code and the last failure line, one line over 5,000 output lines, exit 1, log appended"
else
  no "gate: FAIL names the exit code and the last failure line, one line over 5,000 output lines, exit 1, log appended" "rc=$GRC lines=$GLINES out=$GOUT"
fi
long="$(printf 'x%.0s' $(seq 1 300))"
gate --branch crew/g-ok --base main -- "printf '\\033[31mFAIL\\033[0m $long\\n'; exit 1"
lf="${GOUT#*last failure line: }"
if [ "$GRC" -eq 1 ] && [ "${#lf}" -eq 200 ] && case "$lf" in "FAIL xxx"*) true ;; *) false ;; esac; then
  ok "gate: last failure line is stripped of colour codes and trimmed to 200 characters"
else
  no "gate: last failure line is stripped of colour codes and trimmed to 200 characters" "len ${#lf}: $lf"
fi

for mode in timeout fallback; do
  t0=$SECONDS
  if [ "$mode" = fallback ]; then
    GOUT="$(cd "$GR" && CREW_GATE_NO_TIMEOUT_CMD=1 CREW_GATE_LOG_ROOT="$GLOGS" TMPDIR="$GTMP" bash "$GATE" --branch crew/g-ok --base main --timeout 2 -- "echo started; sleep 30; echo $MARK-late" 2>&1)"
    GRC=$?
  else
    gate --branch crew/g-ok --base main --timeout 2 -- "echo started; sleep 30; echo $MARK-late"
  fi
  dt=$((SECONDS - t0))
  case "$GOUT" in
    "GATE: FAIL crew/g-ok @ $h: timed out after 2s; files changed vs main: 2; log $GLOGS/g-ok/crew-gate.log"*) gp=1 ;;
    *) gp=0 ;;
  esac
  if [ "$gp" = 1 ] && [ "$GRC" -eq 1 ] && [ "$dt" -lt 15 ] && [ "$(printf '%s\n' "$GOUT" | grep -c '')" -eq 1 ]; then
    ok "gate: a command over --timeout is killed and reported as timed out, exit 1 ($mode, ${dt}s)"
  else
    no "gate: a command over --timeout is killed and reported as timed out, exit 1 ($mode, ${dt}s)" "rc=$GRC out=$GOUT"
  fi
done

for b in g-dirty g-untracked; do
  rm -f "$TMP/gate-ran-$b"
  gate --branch "crew/$b" --base main -- "touch '$TMP/gate-ran-$b'"
  case "$GOUT" in
    "GATE: FAIL crew/$b @ $(gshort "crew/$b"): uncommitted changes; files changed vs main: 0; log $GLOGS/$b/crew-gate.log") gp=1 ;;
    *) gp=0 ;;
  esac
  if [ "$gp" = 1 ] && [ "$GRC" -eq 1 ] && [ ! -e "$TMP/gate-ran-$b" ]; then
    ok "gate: $b worktree fails with uncommitted changes and does not run the command"
  else
    no "gate: $b worktree fails with uncommitted changes and does not run the command" "rc=$GRC out=$GOUT"
  fi
done
gate --branch crew/g-ignored --base main -- "true"
if [ "$GRC" -eq 0 ] && case "$GOUT" in "GATE: PASS crew/g-ignored @ "*) true ;; *) false ;; esac; then
  ok "gate: an ignored file does not count as uncommitted"
else
  no "gate: an ignored file does not count as uncommitted" "rc=$GRC out=$GOUT"
fi

# A worktree whose HEAD is not the branch head: git keeps the two in step, so
# a git shim stands in for a commit landing between the two reads.
SHIM="$TMP/gate-shim"
mkdir -p "$SHIM"
REALGIT="$(command -v git)"
cat >"$SHIM/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = -C ] && case "\$2" in */gate-wt-ok) true ;; *) false ;; esac && [ "\$3" = rev-parse ] && [ "\${@: -1}" = HEAD ]; then
  echo 0123456789012345678901234567890123456789; exit 0
fi
exec "$REALGIT" "\$@"
EOF
chmod +x "$SHIM/git"
GOUT="$(cd "$GR" && PATH="$SHIM:$PATH" CREW_GATE_LOG_ROOT="$GLOGS" TMPDIR="$GTMP" bash "$GATE" --branch crew/g-ok --base main -- "touch '$TMP/gate-ran-head'" 2>&1)"
GRC=$?
if [ "$GRC" -eq 1 ] && [ ! -e "$TMP/gate-ran-head" ] &&
  case "$GOUT" in "GATE: FAIL crew/g-ok @ $h: worktree not at branch head; files changed vs main: 2; log $GLOGS/g-ok/crew-gate.log") true ;; *) false ;; esac; then
  ok "gate: a worktree not at the branch head fails without running the command"
else
  no "gate: a worktree not at the branch head fails without running the command" "rc=$GRC out=$GOUT"
fi

gate --branch crew/nope --base main -- "true"
if [ "$GRC" -eq 1 ] && [ "$GLINES" -eq 1 ] && case "$GOUT" in "GATE: FAIL crew/nope: no such branch"*) true ;; *) false ;; esac; then
  ok "gate: an unknown branch fails with no such branch, exit 1"
else
  no "gate: an unknown branch fails with no such branch, exit 1" "rc=$GRC out=$GOUT"
fi
gate --branch crew/g-ok --base nope-base -- "true"
if [ "$GRC" -eq 1 ] && [ "$GLINES" -eq 1 ] && case "$GOUT" in "GATE: FAIL crew/g-ok @ $h: no such base nope-base"*) true ;; *) false ;; esac; then
  ok "gate: an unknown base fails with no such base, exit 1"
else
  no "gate: an unknown base fails with no such base, exit 1" "rc=$GRC out=$GOUT"
fi

hf="$(gshort crew/g-fresh)"
gate --branch crew/g-fresh --base main -- "pwd; ls f1.txt f2.txt f3.txt"
FLOG="$GLOGS/g-fresh/crew-gate.log"
fdir="$(grep "/crew-gate/g-fresh-$hf" "$FLOG" 2>/dev/null | grep -v '^### ' | head -1)"
case "$GOUT" in
  "GATE: PASS crew/g-fresh @ $hf (fresh checkout): exit 0 in "[0-9]*"s; files changed vs main: $(gcount crew/g-fresh); log $FLOG") gp=1 ;;
  *) gp=0 ;;
esac
if [ "$gp" = 1 ] && [ "$GRC" -eq 0 ] && [ "$(gcount crew/g-fresh)" = 3 ] &&
  case "$fdir" in *"/crew-gate/g-fresh-$hf"*) true ;; *) false ;; esac && [ ! -e "$fdir" ] &&
  ! git -C "$GR" worktree list --porcelain | grep -q 'crew-gate/'; then
  ok "gate: a branch with no worktree runs in a temporary detached checkout, says fresh checkout, removes it after"
else
  no "gate: a branch with no worktree runs in a temporary detached checkout, says fresh checkout, removes it after" "rc=$GRC dir=$fdir out=$GOUT"
fi

# --on-base: the same command at the base's head, in a fresh checkout, to
# confirm a failure was already there.
gate --branch crew/g-ok --base main --on-base -- "test -f b.txt || { echo 'b.txt failed to exist'; exit 4; }"
case "$GOUT" in
  "GATE: FAIL main (base of crew/g-ok) @ $(gshort main) (fresh checkout): exit 4 in "[0-9]*"s; log $GLOGS/g-ok/crew-gate.log; last failure line: b.txt failed to exist") gp=1 ;;
  *) gp=0 ;;
esac
if [ "$gp" = 1 ] && [ "$GRC" -eq 1 ] && ! git -C "$GR" worktree list --porcelain | grep -q 'crew-gate/'; then
  ok "gate: --on-base re-runs the command on the base in a fresh checkout"
else
  no "gate: --on-base re-runs the command on the base in a fresh checkout" "rc=$GRC out=$GOUT"
fi

bad=""
gate --branch crew/g-ok --base main; [ "$GRC" -eq 2 ] && [ "$GLINES" -eq 1 ] || bad="$bad no-command"
gate --base main -- true; [ "$GRC" -eq 2 ] && [ "$GLINES" -eq 1 ] || bad="$bad no-branch"
gate --branch crew/g-ok -- true; [ "$GRC" -eq 2 ] && [ "$GLINES" -eq 1 ] || bad="$bad no-base"
gate --branch crew/g-ok --base main --timeout 0 -- true; [ "$GRC" -eq 2 ] || bad="$bad timeout0"
gate --branch crew/g-ok --base main --timeout abc -- true; [ "$GRC" -eq 2 ] || bad="$bad timeout-abc"
gate --branch crew/g-ok --base main --bogus -- true; [ "$GRC" -eq 2 ] || bad="$bad unknown-flag"
if [ -z "$bad" ]; then
  ok "gate: usage errors exit 2 with one line"
else
  no "gate: usage errors exit 2 with one line" "$bad"
fi

# Review fixes. An unquoted command (several words after --) would let the
# caller's shell split `a && b`: refused, exit 2.
rm -f "$TMP/gate-ran-split"
gate --branch crew/g-ok --base main -- touch "$TMP/gate-ran-split"
if [ "$GRC" -eq 2 ] && [ "$GLINES" -eq 1 ] && [ ! -e "$TMP/gate-ran-split" ] &&
  case "$GOUT" in "GATE: USAGE: quote the command as one argument"*) true ;; *) false ;; esac; then
  ok "gate: a command split over several arguments is a usage error, not run"
else
  no "gate: a command split over several arguments is a usage error, not run" "rc=$GRC out=$GOUT"
fi
gate --branch crew/g-ok --base main -- "echo one && echo two"
if [ "$GRC" -eq 0 ] && grep -qx two "$GLOG"; then
  ok "gate: a quoted compound command runs whole"
else
  no "gate: a quoted compound command runs whole" "rc=$GRC out=$GOUT"
fi
# A summary line like "542 passed, 0 failed" is not a failure line.
gate --branch crew/g-ok --base main -- "echo 'error: real problem'; echo '542 passed, 0 failed'; exit 1"
case "$GOUT" in *"; last failure line: error: real problem") gp=1 ;; *) gp=0 ;; esac
if [ "$gp" = 1 ]; then
  ok "gate: a zero-failures summary line is skipped, lowercase error: counts"
else
  no "gate: a zero-failures summary line is skipped, lowercase error: counts" "$GOUT"
fi
# --on-base runs at the fork point (merge-base), not a base tip that moved on.
fp="$(gshort main)"
git_quiet -C "$GR" commit --allow-empty -m "main moves on"
gate --branch crew/g-ok --base main --on-base -- "true"
case "$GOUT" in "GATE: PASS main (base of crew/g-ok) @ $fp (fresh checkout): exit 0 in "*) gp=1 ;; *) gp=0 ;; esac
if [ "$gp" = 1 ] && [ "$(gshort main)" != "$fp" ]; then
  ok "gate: --on-base runs at the branch's fork point from the base"
else
  no "gate: --on-base runs at the branch's fork point from the base" "fp=$fp out=$GOUT"
fi
# A gate stopped by TERM kills the command's process group and removes its
# fresh checkout, on both timer paths. A PATH shim around the timeout tool
# proves the tool path ran.
TSHIM="$TMP/gate-tshim"
mkdir -p "$TSHIM"
RT="$(command -v timeout || command -v gtimeout)"
if [ -n "$RT" ]; then
  printf '#!/usr/bin/env bash\n: >"%s/gate-tool-used"\nexec "%s" "$@"\n' "$TMP" "$RT" >"$TSHIM/timeout"
  chmod +x "$TSHIM/timeout"
fi
for mode in timeout fallback; do
  if [ "$mode" = timeout ] && [ -z "$RT" ]; then
    echo "  SKIP gate: TERM to the gate kills the running command and removes the fresh checkout (timeout): no timeout or gtimeout installed"
    continue
  fi
  SLP="47.$$${#mode}"
  rm -f "$TMP/gate-tool-used"
  if [ "$mode" = fallback ]; then
    ( cd "$GR" && CREW_GATE_NO_TIMEOUT_CMD=1 CREW_GATE_LOG_ROOT="$GLOGS" TMPDIR="$GTMP" exec bash "$GATE" --branch crew/g-fresh --base main -- "sleep $SLP" >/dev/null 2>&1 ) &
  else
    ( cd "$GR" && PATH="$TSHIM:$PATH" CREW_GATE_LOG_ROOT="$GLOGS" TMPDIR="$GTMP" exec bash "$GATE" --branch crew/g-fresh --base main -- "sleep $SLP" >/dev/null 2>&1 ) &
  fi
  gpid=$!
  sleep 2
  kill -TERM "$gpid" 2>/dev/null
  wait "$gpid" 2>/dev/null
  sleep 1
  if ! pgrep -f "sleep $SLP" >/dev/null 2>&1 && ! git -C "$GR" worktree list --porcelain | grep -q 'crew-gate/' &&
    [ -z "$(ls "$GTMP/crew-gate" 2>/dev/null)" ] &&
    { [ "$mode" = fallback ] || [ -e "$TMP/gate-tool-used" ]; }; then
    ok "gate: TERM to the gate kills the running command and removes the fresh checkout ($mode)"
  else
    no "gate: TERM to the gate kills the running command and removes the fresh checkout ($mode)" "$(pgrep -fl "sleep $SLP"; git -C "$GR" worktree list; ls "$TMP/gate-tool-used" 2>&1)"
    pkill -f "sleep $SLP" 2>/dev/null
  fi
done
# After a timeout, a descendant that ignores TERM is killed too, on both paths.
for mode in timeout fallback; do
  if [ "$mode" = timeout ] && [ -z "$RT" ]; then
    echo "  SKIP gate: after a timeout no descendant of the command survives (timeout): no timeout or gtimeout installed"
    continue
  fi
  SLP="48.$$${#mode}"
  if [ "$mode" = fallback ]; then
    GOUT="$(cd "$GR" && CREW_GATE_NO_TIMEOUT_CMD=1 CREW_GATE_LOG_ROOT="$GLOGS" TMPDIR="$GTMP" bash "$GATE" --branch crew/g-ok --base main --timeout 1 -- "(trap '' TERM; sleep $SLP); true" 2>&1)"
  else
    GOUT="$(cd "$GR" && PATH="$TSHIM:$PATH" CREW_GATE_LOG_ROOT="$GLOGS" TMPDIR="$GTMP" bash "$GATE" --branch crew/g-ok --base main --timeout 1 -- "(trap '' TERM; sleep $SLP); true" 2>&1)"
  fi
  sleep 1
  if ! pgrep -f "sleep $SLP" >/dev/null 2>&1 && case "$GOUT" in "GATE: FAIL crew/g-ok @ $h: timed out after 1s"*) true ;; *) false ;; esac; then
    ok "gate: after a timeout no descendant of the command survives ($mode)"
  else
    no "gate: after a timeout no descendant of the command survives ($mode)" "$GOUT $(pgrep -fl "sleep $SLP")"
    pkill -f "sleep $SLP" 2>/dev/null
  fi
done

if has_phrase "$PLUGIN/README.md" "the full verify runs over ~8 minutes or needs a long-running dev server or watcher" &&
  has_phrase "$PLUGIN/README.md" "a gate timeout gets one resume, then the user" &&
  ! grep -F -- '- **0.15.0**' "$PLUGIN/README.md" | grep -qF '~10 minutes' &&
  grep -F -- '- **0.15.0**' "$PLUGIN/README.md" | grep -qF 'over ~8 minutes'; then
  ok "README: the gate is skipped over ~8 minutes; a gate timeout gets one resume, no climb"
else
  no "README: the gate is skipped over ~8 minutes; a gate timeout gets one resume, no climb"
fi
if grep -qF '| `bin/crew-gate.sh` |' "$PLUGIN/README.md" && grep -qF -- '- **0.15.0** — A deterministic DONE gate.' "$PLUGIN/README.md" &&
  has_phrase "$PLUGIN/README.md" "the main session runs \`bin/crew-gate.sh\` (since 0.15.0)"; then
  ok "README documents the gate in the components table, the verify-log section and the changelog"
else
  no "README documents the gate in the components table, the verify-log section and the changelog"
fi

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
