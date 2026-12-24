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
