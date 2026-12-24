# The two 0.2.0 guard rules: no network client from the main session, no unlisted subagent.
# Sourced by run-tests.sh after lanes.sh (conf, deniedfor); not run on its own.
section "guard: network clients in Bash (THREAT_CREW=on)"
OUT="$("$PY" -I "$TESTS/test_netrule.py" "$BIN" 2>&1)" && ok "which command lines run a network client: $OUT" || no "network client table" "$OUT"
export THREAT_CREW=on
P2=""
bashcmd() { # bashcmd <command>: through the hook; the payload stays in P2
  local ti
  ti="$("$PY" -I -c 'import json, sys; print(json.dumps({"command": sys.argv[1]}))' "$1")"
  N=$((N + 1))
  P2="$(payload Bash "$ti")"
  guard core "$P2"
}
nofb() { # nofb <mode> <payload>: the bash fallback alone, THREAT_CREW=on
  OUT="$(printf '%s' "$2" | env PATH="$WORK/nopy" THREAT_CREW=on bash "$WORK/nopybin/guard.sh" "$1" 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"
}
for c in 'curl https://example.com' 'ls | /usr/bin/wget -i -' 'A=1 sudo ssh host' 'echo $(dig x)' 'cat </dev/tcp/h/80' 'gh api /user' 'openssl s_client -connect h:443' 'rsync -a . h:/x'; do
  bashcmd "$c"
  check "denied: $c" deniedfor "network client"
  nofb core "$P2"
  check "...by the bash fallback too" denied
done
bashcmd 'curl https://example.com'
contains "$ERR" "THREAT_CREW_WEB=on" && ok "the denial names THREAT_CREW_WEB=on" || no "no way out named" "$ERR"
grep -q '"rule": "network"' "$THREAT_CREW_HOME/audit.log" && ok "...and is in the audit log as rule network" || no "network audit row"
for c in 'grep curl file' 'git push origin main' 'gh repo view a/b' 'gh auth status' "python3 -I $BIN/vm.py check" "bash $BIN/case-gate.sh --case demo"; do
  bashcmd "$c"
  check "passes: ${c//"$BIN"/<bin>}" passed
done
export THREAT_CREW_WEB=on
bashcmd 'curl https://example.com'
check "THREAT_CREW_WEB=on lifts the Bash rule" passed
gp rest mcp__files__list '{}'
check "...but not the MCP rule" deniedfor "mcp_allow"
unset THREAT_CREW_WEB
unset THREAT_CREW
bashcmd 'curl https://example.com'
check "without THREAT_CREW=on curl passes as before" passed

section "guard: MCP tools (THREAT_CREW=on)"
export THREAT_CREW=on
gp rest mcp__files__list '{}'
check "a tool of an unlisted MCP server is denied" deniedfor "mcp_allow"
contains "$ERR" "files" && contains "$ERR" "only the user" && ok "...naming the server, and that only the user edits the list" || no "mcp denial text" "$ERR"
conf mcp_allow "x, files"
gp rest mcp__files__list '{}'
check "...and passes once the server is in mcp_allow" passed
gp rest mcp__files2__list '{}'
check "a server whose name only starts like a listed one is denied" deniedfor "mcp_allow"
gp rest mcp__files_x__list '{}'
check "...also with an underscore" deniedfor "mcp_allow"
gp rest mcp__ '{}'
check "a tool name without a server is denied" deniedfor "mcp_allow"
conf mcp_allow x
P="$(payload mcp__files__list '{}')"
nofb rest "$P"
check "the bash fallback denies MCP tools" denied
unset THREAT_CREW
gp rest mcp__files__list '{}'
check "without THREAT_CREW=on MCP tools pass as before" passed

section "guard: subagents (THREAT_CREW=on)"
export THREAT_CREW=on
case_json agt vuln-triage
for t in general-purpose Explore claude fork fable-advisor:advisor threat-crew:analyst2 Security-Advisor:Reviewer; do
  gp rest Agent "{\"subagent_type\":\"$t\",\"prompt\":\"x\"}"
  check "subagent_type $t is denied" deniedfor "agent_types"
done
gp rest Task '{"subagent_type":"general-purpose","prompt":"x"}'
check "...also through the Task tool" deniedfor "agent_types"
for ti in '{"prompt":"x"}' '{"subagent_type":"","prompt":"x"}' '{"subagent_type":null,"prompt":"x"}' '{"subagent_type":["threat-crew:analyst"],"prompt":"x"}'; do
  gp rest Agent "$ti"
  check "a dispatch without a usable subagent_type is denied ($ti)" deniedfor "agent_types"
done
gp rest Workflow '{"script":"x"}'
check "the Workflow tool is denied" deniedfor "Workflow"
gp rest Agent '{"subagent_type":"security-advisor:reviewer","prompt":"review"}'
check "the Mythos reviewer still passes" passed
gp rest Agent '{"subagent_type":"threat-crew:analyst","prompt":"Case folder: cases/agt/"}'
check "...and so does an analyst" passed
conf agent_types "Explore fable-advisor:advisor general-purpose"
gp rest Agent '{"subagent_type":"Explore","prompt":"x"}'
check "a type in agent_types passes" passed
gp rest Agent '{"prompt":"x"}'
check "...but a missing type does not, even with general-purpose listed" deniedfor "agent_types"
gp rest Agent '{"subagent_type":"Plan","prompt":"x"}'
check "...nor a type that is not listed" deniedfor "agent_types"
gp rest Workflow '{"script":"x"}'
check "...nor Workflow" deniedfor "Workflow"
conf agent_types
for ti in '{"subagent_type":"general-purpose","prompt":"x"}' '{"prompt":"x"}'; do
  P="$(payload Agent "$ti")"
  nofb rest "$P"
  check "the bash fallback denies subagents ($ti)" denied
done
P="$(payload Workflow '{"script":"x"}')"
nofb rest "$P"
check "...and Workflow" denied
unset THREAT_CREW
for ti in '{"subagent_type":"general-purpose","prompt":"x"}' '{"prompt":"x"}'; do
  gp rest Agent "$ti"
  check "without THREAT_CREW=on any subagent passes as before ($ti)" passed
done
gp rest Workflow '{"script":"x"}'
check "...and so does Workflow" passed
cp "$REPO/.threat-crew/config" "$WORK/goodconf"
printf '[threat-crew\n' >"$REPO/.threat-crew/config"
export THREAT_CREW=on
gp rest mcp__x__list '{}'
check "a config that does not parse allows no MCP server" denied
gp rest Agent '{"subagent_type":"Explore","prompt":"x"}'
check "...and no extra subagent" denied
cp "$WORK/goodconf" "$REPO/.threat-crew/config"
unset THREAT_CREW

section "guard: the repo's own settings in Bash (THREAT_CREW=on)"
export THREAT_CREW=on
while IFS= read -r c; do
  c="$(printf '%s' "$c" | sed "s#@R#$REPO#g")"
  bashcmd "$c"
  check "denied: $(printf '%s' "$c" | sed "s#$REPO#<repo>#g")" deniedfor "for the user to edit"
done <<'EOF'
echo x >> .threat-crew/config
sed -i.bak 's/a/b/' ./.threat-crew/config
printf x > @R/.threat-crew/config
cat x > ".threat-crew"/'config'
echo x > .threat-c\rew/config
tee -a .threat-crew//./config
cd .threat-crew && echo x >> config
cd .threat-crew; rm config
rm -rf .threat-crew
rm -rf .threat-crew;ls
python3 -c "open('.threat-crew/config', 'a')"
echo x > .claude/settings.json
tee ./.claude//settings.local.json
cp x @R/.claude/settings.json
cd .claude && echo x > settings.json
(cd .claude; rm settings.local.json)
cp /tmp/settings.json .claude/
sed -i s/on/off/ .claude/settings*.json
mv x .claude/{settings.json,y}
rm .claude/*.json
git checkout -- .threat-crew/config
git restore .claude/settings.json
git diff --output=.threat-crew/config
git log --outp=.threat-crew/config
git diff .threat-crew/config > .claude/settings.json
git diff .threat-crew/config >.threat-crew/config
git -c core.pager=x diff .threat-crew/config
git diff .threat-crew/config; rm x
git diff .threat-crew/config && rm x
git show $(rm x) .threat-crew/config
git diff --ext-diff .threat-crew/config
git -C /tmp checkout .threat-crew/config
GIT_EXTERNAL_DIFF=x git diff .threat-crew/config
EOF
bashcmd 'git status .threat-crew/config
rm .threat-crew/config'
check "...and a second line after an allowed first one" deniedfor "for the user to edit"
while IFS= read -r c; do
  c="$(printf '%s' "$c" | sed "s#@R#$REPO#g; s#@B#$BIN#g")"
  bashcmd "$c"
  check "passes: $(printf '%s' "$c" | sed "s#$REPO#<repo>#g; s#$BIN#<bin>#g")" passed
done <<'EOF'
git diff .threat-crew/config
git diff HEAD -- .threat-crew/config .claude/settings.json
git -C @R diff --cached --stat .claude/settings.json
git --no-pager diff .claude/settings.json
git status .claude/settings.json
git status --short -- .threat-crew
git show HEAD:.threat-crew/config
git log --oneline -3 -- .threat-crew/config
git log -n 5 -p .claude/settings.json
git status
git add cases/demo
python3 -I @B/init.py
python3 -I @B/case.py check demo
bash @B/case-gate.sh --case demo
ls .claude/agents
ls -la .claude
cat settings.json
ls x.threat-crew .threat-crew-notes
EOF
bashcmd 'echo x >> .threat-crew/config'
contains "$ERR" "git diff" && ok "the denial names the git commands that may read them" || no "no way to look named" "$ERR"
OUT="$("$PY" -I -c 'import signal, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import guard
signal.alarm(4)
for text in (".claude/" * 100000, "settings" * 100000, ".claude settings" * 50000, "git diff " + "-p " * 100000 + ";", ".threat" * 100000):
    guard.text_names_settings(text)
    guard.git_look(text)' "$BIN" 2>&1)" && ok "text built to make this rule slow is read in time" || no "slow settings rule" "$OUT"
for c in 'echo x >> .threat-crew/config' 'echo x > .claude/settings.json' 'cd .threat-crew && rm config'; do
  bashcmd "$c"
  nofb core "$P2"
  check "the bash fallback denies: $c" denied
done
unset THREAT_CREW
bashcmd 'echo x >> .threat-crew/config'
check "without THREAT_CREW=on it passes as before" passed

section "guard: Monitor and other tools that run a command"
moncmd() { # moncmd <command>: a Monitor call through the core hook; the payload stays in P2
  local ti
  ti="$("$PY" -I -c 'import json, sys; print(json.dumps({"description": "d", "timeout_ms": 1000, "command": sys.argv[1]}))' "$1")"
  N=$((N + 1))
  P2="$(payload Monitor "$ti")"
  guard core "$P2"
}
WS='{"description":"d","timeout_ms":1000,"ws":{"url":"wss://example.com/x"}}'
moncmd "tail -f $THREAT_CREW_STORE/x"
check "every session: a Monitor command that names the store is denied" deniedfor "samples store"
OUT="$(printf '%s' "$P2" | env PATH="$WORK/nopy" bash "$WORK/nopybin/guard.sh" core 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"
check "...by the bash fallback too" deniedfor "samples store"
moncmd 'tail -f app.log'
check "...and an ordinary one passes" passed
OUT="$(printf '%s' "$P2" | env PATH="$WORK/nopy" bash "$WORK/nopybin/guard.sh" core 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"
check "...also in the fallback" passed
moncmd 'curl https://example.com'
check "...and curl outside a THREAT_CREW=on session" passed
gp core Monitor "$WS"
check "...and a WebSocket" passed
gp rest PowerShell '{"command":"curl https://example.com"}'
check "...and a command of another tool" passed
export THREAT_CREW=on
while IFS='|' read -r why c; do
  moncmd "$c"
  check "THREAT_CREW=on: Monitor is denied: $c" deniedfor "$why"
  nofb core "$P2"
  check "...by the bash fallback too" denied
done <<'EOF'
network client|curl https://example.com
network client|while true; do curl -s https://example.com; sleep 5; done
for the user to edit|echo x >> .threat-crew/config
only the user|python3 /x/bin/guard.py clear-case demo
review ledger|cat ~/x/confirmations.jsonl
EOF
moncmd 'tail -f app.log'
check "...and an ordinary command passes" passed
gp core Monitor "$WS"
check "a Monitor WebSocket is a network client" deniedfor "network client"
export THREAT_CREW_WEB=on
gp core Monitor "$WS"
check "...which THREAT_CREW_WEB=on lifts" passed
unset THREAT_CREW_WEB
gp rest PowerShell '{"command":"curl https://example.com"}'
check "the same rules hold for any tool with a command: PowerShell" deniedfor "network client"
gp rest mcp__x__run "{\"command\":\"cat $THREAT_CREW_STORE/a\"}"
check "...and an allowed MCP server's" deniedfor "samples store"
gp rest mcp__x__run '{"command":"ls"}'
check "...whose other commands pass" passed
gp rest mcp__x__run '{"command":["curl"]}'
check "...and a command that is no text is not read" passed
gp core Monitor '{"command":"ls"}' monx
check "an analyst has no Monitor" denied
unset THREAT_CREW

section "guard: MCP resources (THREAT_CREW=on)"
gp rest ListMcpResourcesTool '{}'
check "without THREAT_CREW=on MCP resources are listed as before" passed
export THREAT_CREW=on
for ti in 'ReadMcpResourceTool {"server":"files","uri":"file:///x"}' 'ListMcpResourcesTool {"server":"files"}' 'ListMcpResourcesTool {}' \
  'ReadMcpResourceTool {"uri":"file:///x"}' 'ReadMcpResourceTool {"server":["x"],"uri":"y"}' 'ListMcpResourcesTool {"server":""}'; do
  gp rest "$(printf '%s' "$ti" | cut -d ' ' -f 1)" "$(printf '%s' "$ti" | cut -d ' ' -f 2-)"
  check "$ti is denied" deniedfor "mcp_allow"
done
gp rest ReadMcpResourceTool '{"server":"x","uri":"file:///x"}'
check "a resource of a server in mcp_allow passes" passed
gp rest ListMcpResourcesTool '{"server":"x"}'
check "...and so does its list" passed
P="$(payload ReadMcpResourceTool '{"server":"files","uri":"file:///x"}')"
nofb rest "$P"
check "the bash fallback denies MCP resources" denied
unset THREAT_CREW
