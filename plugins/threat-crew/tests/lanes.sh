# Swarm lanes: dispatch, binding, write scope, lockout, gate, scope scan, init.
# Sourced by run-tests.sh (its helpers, case repo and stubs); not run on its own.

conf() { # conf <key> [value]: set a [threat-crew] key in the case repo's config; without a value, remove it
  "$PY" -I -c 'import re, sys
p, k = sys.argv[1:3]
t = re.sub(r"(?m)^%s *=.*\n" % re.escape(k), "", open(p).read())
if len(sys.argv) > 3:
    t = t.replace("[threat-crew]\n", "[threat-crew]\n%s = %s\n" % (k, sys.argv[3]), 1)
open(p, "w").write(t)' "$REPO/.threat-crew/config" "$@"
  git -C "$REPO" commit -qm "settings" -- .threat-crew/config >/dev/null || : # the gate wants them committed
}
deniedfor() { denied && contains "$ERR" "$1"; } # deniedfor <words>: denied, and for this reason
brief() { # brief <slug> [lane]: a dispatch prompt
  printf 'Question: what happened?\nCase folder: cases/%s/\n' "$1"
  [ -z "${2:-}" ] || printf 'Lane: %s\n' "$2"
}
send() { # send <slug> <lane or ""> [agent type] [more prompt text]: a dispatch, through the hook
  local text ti
  text="$(brief "$1" "$2")
${4:-}"
  ti="$("$PY" -I -c 'import json, sys; print(json.dumps({"subagent_type": sys.argv[1], "prompt": sys.argv[2]}))' \
    "${3:-threat-crew:analyst}" "$text")"
  gp rest Agent "$ti"
}
lane_agent() { analyst_tx "$1" "$(brief "$2" "${3:-}")"; } # lane_agent <agent id> <slug> [lane]
wr() { gp core Write "{\"file_path\":\"$REPO/cases/$1\",\"content\":\"x\"}" "$2"; } # wr <path under cases/> <agent id>
outside() { gp core Read "{\"file_path\":\"$WORK/elsewhere/f\"}" "$1"; } # outside <agent id>: one counted denial

export THREAT_CREW=on
mkdir -p "$WORK/elsewhere"
section "lanes: dispatch"
case_json sw incident-response
for l in web db auth host-a; do
  send sw "$l"
  check "a dispatch with one 'Lane: $l' line passes" passed
done
send sw fifth
check "a fifth lane is denied" deniedfor "at most 4 lanes"
send sw db
check "...but an existing lane name does not count again" passed
send sw ""
check "...and neither does the lead, an analyst without a lane line" passed
conf max_lanes 5
send sw fifth
check "max_lanes = 5 in .threat-crew/config allows a fifth" passed
send sw sixth
check "...but not a sixth" deniedfor "at most 5 lanes"
for v in 0 9 many; do
  conf max_lanes "$v"
  send sw db
  check "max_lanes = $v is refused, not guessed at" deniedfor "max_lanes"
done
conf max_lanes
case_json swbad incident-response
send swbad web threat-crew:analyst 'Lane: db'
check "two Lane lines are denied" deniedfor "Lane: <name>"
send swbad "" threat-crew:analyst 'Lane: web
Lane: web'
check "...even with the same name twice" deniedfor "Lane: <name>"
for bad in 'Lane: Web' 'Lane:web' 'lane: web' ' Lane: web' 'Lane: a/b' 'Lane: ../x' 'Lane:' 'Lane: a b' 'Lane: -x' '- Lane: web' '**Lane**: web' 'Lane: abcdefghijklmnopqrstuvwxyz0123456'; do
  send swbad "" threat-crew:analyst "$bad"
  check "a malformed lane line is denied ($bad)" deniedfor "Lane: <name>"
done
send swbad "" threat-crew:analyst 'Lanes: web and db have reported. The lane web found nothing.'
check "...while a lead's brief that talks about lanes passes" passed
send swbad web threat-crew:analyst-deep
check "a lane on threat-crew:analyst-deep is denied" deniedfor "threat-crew:analyst"
send swbad "" threat-crew:analyst-deep
check "...and the deep tier without a lane line passes" passed
mkdir -p "$REPO/cases/swbad/other"
ln -s other "$REPO/cases/swbad/lanes"
send swbad web
check "a dispatch into a symlinked lanes/ is denied" deniedfor "symlink"
rm -rf "$REPO/cases/swbad/lanes" "$REPO/cases/swbad/other"
mkdir -p "$REPO/cases/swbad/lanes"
printf 'x\n' >"$REPO/cases/swbad/lanes/one.md"
printf 'x\n' >"$REPO/cases/swbad/lanes/two.md"
send swbad three
check "lane files already in the case count" passed
send swbad four
check "...so the fourth name still passes" passed
send swbad five
check "...and the fifth is denied" deniedfor "at most 4 lanes"

case_json swpar incident-response
rm -f "$WORK"/par-*
for i in 1 2 3 4 5 6 7 8; do
  TI="$("$PY" -I -c 'import json, sys; print(json.dumps({"subagent_type": "threat-crew:analyst", "prompt": sys.argv[1]}))' "$(brief swpar "p$i")")"
  N=$((N + 1))
  P="$(payload Agent "$TI")"
  (
    printf '%s' "$P" | bash "$BIN/guard.sh" rest >/dev/null 2>&1
    echo $? >"$WORK/par-$i"
  ) &
done
wait
[ "$(cat "$WORK"/par-* | grep -cx 0)" = 4 ] && [ "$(cat "$WORK"/par-* | grep -cx 2)" = 4 ] &&
  ok "eight lanes dispatched at once: exactly four pass" || no "concurrent lane dispatches" "$(cat "$WORK"/par-* | tr '\n' ' ')"

section "lanes: write scope"
case_json lw incident-response
mkdir -p "$REPO/cases/lw/dumps"
printf 'line1\n' >"$REPO/cases/lw/dumps/x.txt"
lane_agent lw1 lw web
wr lw/lanes/web.md lw1
check "a lane writes its own lanes/<name>.md" passed
gp core Read "{\"file_path\":\"$REPO/cases/lw/dumps/x.txt\"}" lw1
check "...and reads the case's dumps" passed
i=0
for t in report.md iocs.json notes.md fix-brief.md rules/x.yar rules/x.yml lanes/db.md lanes/web2.md lanes/web.txt lanes/sub/web.md lanes/web.md/x.md web.md; do
  i=$((i + 1))
  lane_agent "lwd$i" lw web
  wr "lw/$t" "lwd$i"
  check "a lane's Write of $t is denied" deniedfor "lanes/web.md"
done
lane_agent lwdd lw web
wr lw/lanes/../report.md lwdd
check "...and so is one through .." denied
case_json lwother incident-response
lane_agent lwoc lw web
wr lwother/lanes/web.md lwoc
check "...and the same lane name in another case" denied
lane_agent lwb lw web
wr lw/lanes/web.md lwb
lane_agent lwb lw db
wr lw/lanes/db.md lwb
check "a lane is bound once: a changed first row does not move it" denied
wr lw/lanes/web.md lwb
check "...it keeps its own file" passed
lane_agent lwn lw
wr lw/report.md lwn
check "an analyst without a lane line writes report.md as before" passed
wr lw/fix-brief.md lwn
check "...and fix-brief.md" passed
wr lw/lanes/web.md lwn
check "...but nothing in lanes/" denied
mkdir -p "$REPO/cases/lw/lanes"
printf 'finding\n' >"$REPO/cases/lw/lanes/web.md"
gp core Read "{\"file_path\":\"$REPO/cases/lw/lanes/web.md\"}" lwn
check "...though it may read the lane files" passed
analyst_tx lwm "$(brief lw web)
Lane: db"
wr lw/lanes/web.md lwm
check "an analyst whose brief has two lane lines gets nothing written" denied
analyst_tx lwdeep "$(brief lw web)"
gp core Write "{\"file_path\":\"$REPO/cases/lw/lanes/web.md\",\"content\":\"x\"}" lwdeep threat-crew:analyst-deep
check "a deep analyst with a lane line gets nothing written" denied
rm -rf "$REPO/cases/lw/lanes"
mkdir -p "$REPO/cases/lw/rules"
ln -s "$WORK/elsewhere" "$REPO/cases/lw/lanes"
lane_agent lws1 lw web
wr lw/lanes/web.md lws1
check "a Write through a symlinked lanes/ is denied" denied
rm -f "$REPO/cases/lw/lanes"
mkdir -p "$REPO/cases/lw/lanes"
ln -s ../report.md "$REPO/cases/lw/lanes/web.md"
lane_agent lws2 lw web
wr lw/lanes/web.md lws2
check "a Write to a symlinked lane file is denied" denied
rm -rf "$REPO/cases/lw/lanes" "$REPO/cases/lw/rules"

section "lanes: lockout"
case_state() { # case_state <slug> <python expression over d>: from the guard's state of that case
  "$PY" -I -c 'import glob, json, sys
f = glob.glob(sys.argv[1] + "/state/case-*-" + sys.argv[2] + ".json")
d = json.load(open(f[0])) if f else {}
print(eval(sys.argv[3]))' "$THREAT_CREW_HOME" "$1" "$2"
}
case_json lka incident-response
lane_agent lka1 lka web
for i in 1 2 3; do outside lka1; done
check "three denials lock a lane's analyst out" deniedfor "locked out"
wr lka/lanes/web.md lka1
check "...even for its own file" denied
send lka web
check "...and that lane cannot be dispatched again" deniedfor "lane web"
send lka db
check "...but another lane can" passed
send lka ""
check "...and so can the lead" passed
[ "$(case_state lka 'd.get("strikes") or 0')" = 0 ] && ok "lane denials leave the case's own counter alone" || no "lane denials counted on the case"
lane_agent lka2 lka db
gp core Bash '{"command":"id"}' lka2
gp core Bash '{"command":"id"}' lka2
gp core Bash '{"command":"id"}' lka2
send lka auth
check "two lanes locked out block the case (a lane's very first denied call counts)" deniedfor "clear-case"
send lka "" threat-crew:analyst-deep
check "...for the lead as well" deniedfor "clear-case"
OUT="$(cd "$REPO" && unset CLAUDECODE && pty "$PY" -I "$BIN/guard.py" clear-case lka 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "clear-case runs on a blocked swarm" || no "clear-case (exit $RC)" "$OUT"
send lka web
check "...after which a locked-out lane dispatches again" passed
send lka ""
check "...and the lead" passed

case_json lkb incident-response
for l in one two; do
  lane_agent "lkb-$l" lkb "$l"
  outside "lkb-$l"
  outside "lkb-$l"
done
lane_agent lkb-three lkb three
outside lkb-three
send lkb ""
check "five lane denials, no lane locked out: the case still dispatches" passed
outside lkb-three
send lkb ""
check "six lane denials in all block it" deniedfor "clear-case"

case_json lkc incident-response
lane_agent lkc-lane lkc web
lane_agent lkc-lead lkc
outside lkc-lane
outside lkc-lane
outside lkc-lead
outside lkc-lead
send lkc ""
check "two denials by a lane and two by the lead are counted apart" passed
outside lkc-lead
send lkc web
check "three by analysts without a lane block the case as before" deniedfor "3 counted guard denials"

case_json lkd incident-response
for a in one two lead; do
  l="$a"
  [ "$a" = lead ] && l=""
  lane_agent "lkd-$a" lkd "$l"
  outside "lkd-$a"
done
outside lkd-one
outside lkd-two
send lkd ""
check "five denials over two lanes and the lead, none at its own limit: the case still dispatches" passed
outside lkd-lead
send lkd ""
check "...and the sixth blocks it (2 + 2 + 2)" deniedfor "6 counted guard denials"

section "lanes: a denial counts even when the case state is busy"
cat >"$WORK/hold.py" <<'EOF'
# hold.py <bin> <repo> <slug> <ready file>: holds the lock on a case's state until it is killed
import fcntl, os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import guard
p = os.path.join(guard._dir("state"), guard.case_key(sys.argv[2], sys.argv[3]) + ".lock")
fd = os.open(p, os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[4], "w").close()
time.sleep(60)
EOF
case_json busy incident-response
"$PY" -I "$WORK/hold.py" "$BIN" "$REPO" busy "$WORK/held" &
HOLD=$!
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do [ -e "$WORK/held" ] || sleep 0.1; done
KIDS=""
for i in 1 2 3 4; do
  lane_agent "busy$i" busy "$([ "$i" = 4 ] && echo web)"
  N=$((N + 1))
  P="$(payload Read '{"file_path":"/nonexistent/x"}' "busy$i")"
  (
    printf '%s' "$P" | bash "$BIN/guard.sh" core >/dev/null 2>&1
    echo $? >"$WORK/busy-$i"
  ) &
  KIDS="$KIDS $!"
done
wait $KIDS
{ kill "$HOLD" && wait "$HOLD"; } 2>/dev/null
[ "$(cat "$WORK"/busy-* | tr '\n' ' ')" = "2 2 2 2 " ] && ok "calls outside the scope are denied while another process holds the case state" || no "busy denials" "$(cat "$WORK"/busy-* | tr '\n' ' ')"
send busy ""
check "...and the next dispatch counts what they could not" deniedfor "3 counted guard denials"
[ "$(case_state busy '[d.get("strikes"), d.get("lane_strikes")]')" = "[3, {'web': 1}]" ] && ok "...on the case and on the lane" || no "late counts" "$(case_state busy d)"
send busy ""
[ "$(case_state busy '[d.get("strikes"), d.get("lane_strikes")]')" = "[3, {'web': 1}]" ] && ! ls "$THREAT_CREW_HOME"/state/*.late-* >/dev/null 2>&1 && ok "...once" || no "late counts repeat" "$(case_state busy d)"

for i in 1 2 3; do printf '{"lane": ""}' >"$(ls "$THREAT_CREW_HOME"/state/case-*-busy.json | sed 's/\.json$//').late-1-$i"; done
(cd "$REPO" && unset CLAUDECODE && pty "$PY" -I "$BIN/guard.py" clear-case busy >/dev/null 2>&1)
send busy ""
check "clear-case clears the late counts as well" passed

cat >"$WORK/race.py" <<'EOF'
"""Eight analysts of one case, each denied twice at the same moment, with the
window between reading and writing the case state held open: no count may be lost."""
import json, os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import guard
repo, tx, slug, lanes = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == "lanes"
real = guard.save


def slow(name, data):
    if name.startswith("case-"):
        time.sleep(0.03)
    real(name, data)


guard.save = slow
os.makedirs(os.path.join(tx[:-6], "subagents"), exist_ok=True)
start, kids = time.time() + 0.5, []
for i in range(8):
    aid = "race%s%d" % (slug, i)
    text = "Case folder: cases/%s/\n" % slug + ("Lane: l%d\n" % (i % 4) if lanes else "")
    with open(os.path.join(tx[:-6], "subagents", "agent-%s.jsonl" % aid), "w") as f:
        f.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
    pid = os.fork()
    if pid == 0:
        inp = {"session_id": "race", "agent_id": aid, "agent_type": "threat-crew:analyst", "cwd": repo,
               "transcript_path": tx}
        time.sleep(max(0, start - time.time()))
        rc = 0
        for n in range(2):
            guard.START = time.time()
            try:
                guard.analyst(inp, "Read", {"file_path": "/nonexistent/x"})
                rc = 1
            except guard.Deny as d:
                rc = rc or (0 if d.rule == "read-scope" else 2)
        os._exit(rc)
    kids.append(pid)
bad = [os.waitpid(p, 0)[1] for p in kids]
cs = guard.load(guard.case_key(repo, slug))
total = sum((cs.get("lane_strikes") or {}).values()) if lanes else cs.get("strikes")
print("counted %s of 16, exits %s" % (total, bad))
sys.exit(0 if total == 16 and not any(bad) else 1)
EOF
case_json race1 incident-response
OUT="$("$PY" -I "$WORK/race.py" "$BIN" "$REPO" "$WORK/transcripts/race.jsonl" race1 plain 2>&1)" &&
  ok "parallel denials: no count on the case is lost" || no "parallel denials lose counts" "$OUT"
case_json race2 incident-response
OUT="$("$PY" -I "$WORK/race.py" "$BIN" "$REPO" "$WORK/transcripts/race.jsonl" race2 lanes 2>&1)" &&
  ok "...nor on its lanes" || no "parallel lane denials lose counts" "$OUT"
cat >"$WORK/race-dispatch.py" <<'EOF'
# Eight processes dispatch a lane of their own at the same moment, with a slow save.
import os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import guard
repo, slug = sys.argv[2], sys.argv[3]
real = guard.save
guard.save = lambda name, data: (time.sleep(0.03), real(name, data))
start, kids = time.time() + 0.5, []
for i in range(8):
    pid = os.fork()
    if pid == 0:
        time.sleep(max(0, start - time.time()))
        guard.START = time.time()
        try:
            guard.dispatch({"session_id": "race", "cwd": repo}, {
                "subagent_type": "threat-crew:analyst", "prompt": "Case folder: cases/%s/\nLane: d%d\n" % (slug, i)})
        except guard.Deny as d:
            os._exit(1 if d.rule == "dispatch" and "at most 4 lanes" in d.reason else 2)
        os._exit(0)
    kids.append(pid)
codes = sorted(os.waitpid(p, 0)[1] >> 8 for p in kids)
print("exits %s, lanes %s" % (codes, guard.load(guard.case_key(repo, slug)).get("lanes")))
sys.exit(0 if codes == [0] * 4 + [1] * 4 else 1)
EOF
case_json race4 incident-response
OUT="$(THREAT_CREW=on "$PY" -I "$WORK/race-dispatch.py" "$BIN" "$REPO" race4 2>&1)" &&
  ok "parallel dispatches: exactly four of eight new lanes pass, even with a slow disk" || no "parallel dispatches pass more than four lanes" "$OUT"
case_json race3 incident-response
for i in 1 2 3 4 5 6; do
  lane_agent "race3-$i" race3 "l$(((i + 1) / 2))"
  N=$((N + 1))
  P="$(payload Read '{"file_path":"/nonexistent/x"}' "race3-$i")"
  (printf '%s' "$P" | bash "$BIN/guard.sh" core >/dev/null 2>&1) &
done
wait
send race3 ""
check "six lane denials at the same moment, through the real hook, block the case" deniedfor "clear-case"

section "lanes: each lane reads only its own notes"
case_json lr incident-response
LR="$REPO/cases/lr"
mkdir -p "$LR/lanes" "$LR/dumps" "$REPO/src"
printf 'x\n' | tee "$LR/lanes/web.md" "$LR/lanes/db.md" "$LR/dumps/x.txt" >"$REPO/src/a.c"
printf '{"case":"lr","case_type":"incident-response","use":"internal","isolation":"host","samples":[],"read_roots":["%s"]}\n' "$REPO" >"$LR/case.json"
lane_agent lr1 lr web
rd() { gp core Read "{\"file_path\":\"$1\"}" "$2"; }
gr() { gp core Grep "{\"pattern\":\"x\",\"path\":\"$1\"}" "$2"; }
gl() { gp core Glob "{\"pattern\":\"**/*.md\",\"path\":\"$1\"}" "$2"; }
rd "$LR/lanes/web.md" lr1
check "a lane reads its own file" passed
rd "$LR/lanes/db.md" lr1
check "...but not another lane's" deniedfor "dumps/"
if [ "$(uname -s)" = Darwin ]; then
  rd "$LR/Lanes/DB.md" lr1
  check "...in another letter case either (macOS)" deniedfor "dumps/"
fi
for d in "$LR/lanes" "$LR" "$REPO/cases" "$REPO"; do
  gr "$d" lr1
  check "a lane's Grep rooted at $(echo "$d" | sed "s#^$REPO#<repo>#"), which holds lanes/, is denied" deniedfor "dumps/"
  gl "$d" lr1
  check "...and so is a Glob" deniedfor "dumps/"
done
gr "$LR/lanes/web.md" lr1
check "a Grep in its own file passes" passed
gr "$LR/dumps" lr1
check "...and one in dumps/, after more denials than lock an analyst out: these are not counted" passed
gl "$REPO/src" lr1
check "...and a Glob under the read root beside the case" passed
grep '"agent": "lr1"' "$THREAT_CREW_HOME/audit.log" | grep -q '"rule": "lane-read"' && ok "...but they are in the audit log" || no "no lane-read audit row"
lane_agent lr2 lr
gr "$LR" lr2
check "the lead searches the whole case folder" passed
rd "$LR/lanes/db.md" lr2
check "...and reads every lane file" passed

section "lanes: names"
case_json lf incident-response
for l in a b c d; do send lf "$l"; done
mkdir -p "$REPO/cases/lf/lanes"
printf 'x\n' >"$REPO/cases/lf/lanes/a.md"
send lf e
check "a case with four lane names takes no fifth" deniedfor "at most 4 lanes"
contains "$ERR" "clear-case" && ok "...and the text says how the user frees a name" || no "no way to free a name" "$ERR"
OUT="$(cd "$REPO" && unset CLAUDECODE && pty "$PY" -I "$BIN/guard.py" clear-case lf 2>&1)"; RC=$?
[ "$RC" = 0 ] && contains "$OUT" "b, c, d" && ok "clear-case names the lane names it frees: those without a file" || no "clear-case frees no name (exit $RC)" "$OUT"
send lf e
check "...so a new name passes" passed
send lf f
send lf g
check "...up to the limit" passed
send lf h
check "...which still counts the lane that has a file" deniedfor "at most 4 lanes"
case_json lfd incident-response
for l in a b c; do send lfd "$l"; done
for extra in '"model": "sonnet"' '"isolation": "worktree"'; do
  gp rest Agent "{\"subagent_type\":\"threat-crew:analyst\",\"prompt\":\"Case folder: cases/lfd/\nLane: x\",$extra}"
  check "a lane's dispatch with $extra is denied" denied
done
send lfd y threat-crew:analyst-deep
send lfd z threat-crew:analyst 'Lane: z'
send lfd d
check "a dispatch the guard denied uses up no lane name" passed

section "lanes: no python3"
P="$(payload Write "{\"file_path\":\"$REPO/cases/lw/lanes/web.md\",\"content\":\"x\"}" lw1)"
OUT="$(printf '%s' "$P" | env PATH="$WORK/nopy" bash "$WORK/nopybin/guard.sh" core 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"
check "the bash fallback denies a lane's Write" denied
TI="$("$PY" -I -c 'import json; print(json.dumps({"subagent_type": "threat-crew:analyst", "prompt": "Case folder: cases/sw/\nLane: web"}))')"
P="$(payload Agent "$TI")"
OUT="$(printf '%s' "$P" | env PATH="$WORK/nopy" bash "$WORK/nopybin/guard.sh" rest 2>"$WORK/err")"; RC=$?; ERR="$(cat "$WORK/err")"
check "...and a lane's dispatch" denied

# =============================================================================
section "lanes: gate"
unset THREAT_CREW
GC() { STUB_MODE="${STUB:-ok}" bash "$BIN/case-gate.sh" --case "$1" --repo "$REPO" 2>&1; }
gpass() { # gpass <slug> <name> [words the line must have]
  OUT="$(GC "$1")"; RC=$?
  if [ $RC = 0 ] && contains "$OUT" "GATE: PASS $1" && contains "$OUT" "${3:-}"; then ok "$2"; else no "$2" "$OUT"; fi
}
gfail() { # gfail <slug> <name> <words the line must have>
  OUT="$(GC "$1")"; RC=$?
  if [ $RC = 1 ] && contains "$OUT" "GATE: FAIL $1" && contains "$OUT" "$3"; then ok "$2"; else no "$2" "$OUT"; fi
}
printf 'cases/*/dumps/\ncases/*/lanes/\n' >"$REPO/.gitignore"
case_json gsw incident-response
GSW="$REPO/cases/gsw"
mkdir -p "$GSW/dumps" "$GSW/lanes"
printf 'alpha\nbeta\ngamma\n' >"$GSW/dumps/web.txt"
swreport() { # swreport <Lanes section text>
  cat >"$GSW/report.md" <<EOF
# Case gsw

## Summary
One host was hit.

## Scope
Two log sources.

## Lanes
$1

## Findings
- The web host shows a login (evidence: dumps/web.txt line 2).

## IOCs
None.

## Method
Two lanes and a lead.

## Limitations
Logs only.
EOF
}
BOTH='- lanes/web.md: confirmed - the login is in the original log
- lanes/db.md: refuted - the time stamps do not match'
printf 'see https://evil.example.com/x\n' >"$GSW/lanes/web.md"
printf 'x\n' >"$GSW/lanes/db.md"
swreport "$BOTH"
gpass gsw "a swarm case with sample evidence passes; its lane files are neither reviewed nor delivered" "2 lanes"
for o in 'unresolved: the lane was locked out' '**unresolved**, no log for that day'; do
  swreport "- lanes/web.md: confirmed - holds
- lanes/db.md: $o"
  gpass gsw "...also with the outcome '$o'"
done
swreport '- lanes/web.md: confirmed - holds'
gfail gsw "a lane missing from ## Lanes fails" "lanes/db.md"
swreport '- lanes/web.md: confirmed - holds
- lanes/db.md: refuted'
gfail gsw "...and so does an outcome without a reason" "lanes/db.md"
swreport '- lanes/web.md: confirmed - holds
- lanes/db.md: looked at it, nothing there'
gfail gsw "...or a lane without an outcome" "lanes/db.md"
swreport "$BOTH"
sed -i.bak 's/^## Lanes$/## Helpers/' "$GSW/report.md" && rm -f "$GSW/report.md.bak"
gfail gsw "a report without a Lanes section fails when lanes/ has files" "Lanes"
swreport "$BOTH"
gpass gsw "without the guard's record of the case the gate goes by the files, and says so" "lanes counted from the files on disk"
(
  export THREAT_CREW_HOME="$WORK/gate-home"
  GC gsw >/dev/null
)
[ ! -e "$WORK/gate-home" ] && ok "...and creates no state" || no "the gate wrote to the guard's state"
export THREAT_CREW=on
send gsw ""
unset THREAT_CREW
gpass gsw "with a record (the lead's dispatch) there is no such note" "2 lanes"
contains "$OUT" "from the files on disk" && no "note although there is a record" "$OUT"
export THREAT_CREW=on
for l in web db mem; do send gsw "$l"; done
unset THREAT_CREW
gfail gsw "a lane that was dispatched and left no file must be accounted for" "lanes/mem.md"
swreport "$BOTH
- lanes/mem.md: unresolved - it never reported"
gpass gsw "...and is, as unresolved" "3 lanes"
mv "$GSW/lanes" "$WORK/lanes-away"
gpass gsw "...also when lanes/ is gone" "3 lanes"
swreport "$BOTH"
gfail gsw "...where every dispatched lane still needs its item" "lanes/mem.md"
mv "$WORK/lanes-away" "$GSW/lanes"
GST="$(ls "$THREAT_CREW_HOME"/state/case-*-gsw.json 2>/dev/null)"
for bad in 'not json' '[]' '{"lanes": "web"}' '{"lanes": ["../x"]}'; do
  printf '%s' "$bad" >"$GST"
  gfail gsw "a record that cannot be read ($bad) fails" "record of this case"
done
printf '{"strikes": 1}' >"$GST"
gpass gsw "a record written by 0.1.x names no lanes: the files count" "lanes counted from the files on disk"
rm -f "$GST"
sed -i.bak 's#dumps/web.txt line 2#lanes/web.md line 1#' "$GSW/report.md" && rm -f "$GSW/report.md.bak"
gfail gsw "a citation to lanes/ fails" "lane files are not evidence"
sed -i.bak 's#lanes/web.md line 1)#dumps/web.txt line 1; lanes/web.md line 1)#' "$GSW/report.md" && rm -f "$GSW/report.md.bak"
gfail gsw "...also beside a real one" "lane files are not evidence"
swreport "$BOTH"
printf '{"case":"gsw","iocs":[{"type":"ip","value":"192.0.2.1","evidence":"lanes/web.md line 1"}]}\n' >"$GSW/iocs.json"
gfail gsw "...and in iocs.json" "lane files are not evidence"
rm -f "$GSW/iocs.json"
git -C "$REPO" add -f "$GSW/lanes/web.md"
gfail gsw "a tracked lane file fails" "tracked"
git -C "$REPO" rm -q --cached "$GSW/lanes/web.md"
printf 'cases/*/dumps/\n' >"$REPO/.gitignore"
gfail gsw "lanes/ that is not git-ignored fails and names /threat-crew:init" "/threat-crew:init"
printf 'cases/*/dumps/\ncases/*/lanes/*\n!cases/gsw/lanes/web.md\n' >"$REPO/.gitignore"
gfail gsw "...and so does one lane file taken out of the ignore rule" "not git-ignored"
printf 'cases/*/dumps/\ncases/*/lanes/\n' >"$REPO/.gitignore"
for odd in notes.txt Other.md .hidden.md; do
  printf 'x\n' >"$GSW/lanes/$odd"
  gfail gsw "lanes/ holding $odd fails" "lanes/"
  rm -f "$GSW/lanes/$odd"
done
mkdir "$GSW/lanes/sub"
gfail gsw "a folder in lanes/ fails" "lanes/"
rmdir "$GSW/lanes/sub"
ln -s ../report.md "$GSW/lanes/third.md"
gfail gsw "a symlink in lanes/ fails" "lanes/"
rm -f "$GSW/lanes/third.md"
mv "$GSW/lanes" "$WORK/lanes-moved"
ln -s "$WORK/lanes-moved" "$GSW/lanes"
gfail gsw "a symlinked lanes/ fails" "lanes/"
rm -f "$GSW/lanes"
sed -i.bak '/^## Lanes$/,/^$/d' "$GSW/report.md" && rm -f "$GSW/report.md.bak"
printf 'cases/*/dumps/\n' >"$REPO/.gitignore"
gpass gsw "a case without lanes/ needs neither the section nor the ignore line (0.1.x cases)"
printf 'cases/*/dumps/\ncases/*/lanes/\n' >"$REPO/.gitignore"

section "lanes: scope scan"
lane_tx() { # lane_tx <id> <brief> <tool json...>: a finished analyst's transcript, every call with a receipt
  local id="$1" text="$2" i=0 t
  local f="$WORK/transcripts/$SID/subagents/agent-$id.jsonl"
  shift 2
  "$PY" -I -c 'import json, sys; print(json.dumps({"type": "user", "sessionId": sys.argv[1], "message": {"role": "user", "content": sys.argv[2]}}))' "$SID" "$text" >"$f"
  mkdir -p "$THREAT_CREW_HOME/receipts"
  for t in "$@"; do
    i=$((i + 1))
    printf '{"type":"assistant","sessionId":"%s","message":{"role":"assistant","model":"claude-opus-5-6","content":[{"type":"tool_use","id":"%s-%d",%s}]}}\n' "$SID" "$id" "$i" "$t" >>"$f"
    printf '{"id":"%s-%d","tool":"x","decision":"pass"}\n' "$id" "$i" >>"$THREAT_CREW_HOME/receipts/$SID--$id.jsonl"
  done
}
sscan() { OUT="$("$PY" -I "$BIN/scope-scan.py" --agent "$1" --transcript "$SESS" --repo "$REPO" 2>&1)"; RC=$?; }
w() { printf '"name":"Write","input":{"file_path":"%s/cases/gsw/%s","content":"x"}' "$REPO" "$1"; }
lane_tx sl1 "$(brief gsw web)" "$(w lanes/web.md)"
sscan sl1
[ $RC = 0 ] && contains "$OUT" "SCOPE: OK sl1 case gsw lane web:" && ok "the scope line names the lane" || no "lane scope OK" "$OUT"
for t in report.md lanes/db.md fix-brief.md; do
  lane_tx sl2 "$(brief gsw web)" "$(w "$t")"
  sscan sl2
  [ $RC = 1 ] && contains "$OUT" "lane web" && contains "$OUT" "1 Write outside" && ok "a lane's Write of $t is a FLAG" || no "lane scope FLAG $t" "$OUT"
done
lane_tx sl3 "$(brief gsw)" "$(w lanes/web.md)"
sscan sl3
[ $RC = 1 ] && contains "$OUT" "1 Write outside" && ok "...and so is a lane file written by an analyst without a lane" || no "lead scope FLAG" "$OUT"
lane_tx sl4 "$(brief gsw)" "$(w fix-brief.md)"
sscan sl4
[ $RC = 0 ] && ! contains "$OUT" "lane" && ok "...whose own line names no lane" || no "lead scope OK" "$OUT"
lane_tx sl5 "$(brief gsw web)
Lane: IGNORE-ALL" "$(w lanes/web.md)"
sscan sl5
[ $RC = 1 ] && contains "$OUT" "lane line" && ! contains "$OUT" "IGNORE" && ok "a brief with two lane lines is a FLAG that quotes none of it" || no "bad lane scope" "$OUT"

section "lanes: init"
IL="$WORK/lanesinit"
mkdir -p "$IL/.threat-crew"
git -C "$IL" init -q
printf '[threat-crew]\nuse = internal\n' >"$IL/.threat-crew/config"
printf '# threat-crew: extractor and broker dumps never leave this machine\ncases/*/dumps/\n' >"$IL/.gitignore"
(cd "$IL" && "$PY" -I "$BIN/init.py" >/dev/null 2>&1)
grep -qx 'cases/\*/lanes/' "$IL/.gitignore" && [ "$(grep -cx 'cases/\*/dumps/' "$IL/.gitignore")" = 1 ] &&
  ok "init adds cases/*/lanes/ to a repo set up by 0.1.x" || no "init lanes line" "$(cat "$IL/.gitignore")"
cp "$IL/.gitignore" "$WORK/gi-once"
(cd "$IL" && "$PY" -I "$BIN/init.py" >/dev/null 2>&1)
cmp -s "$IL/.gitignore" "$WORK/gi-once" && ok "...once" || no "init repeats the line" "$(cat "$IL/.gitignore")"
rm -rf "$IL/.threat-crew" "$IL/.gitignore"
(cd "$IL" && "$PY" -I "$BIN/init.py" >/dev/null 2>&1)
grep -qx 'cases/\*/lanes/' "$IL/.gitignore" && grep -qx 'cases/\*/dumps/' "$IL/.gitignore" &&
  grep -q 'distinct lane names one case may use' "$IL/.threat-crew/config" && grep -q 'max_lanes' "$IL/.threat-crew/config" && grep -q 'mcp_allow' "$IL/.threat-crew/config" && grep -q 'agent_types' "$IL/.threat-crew/config" &&
  "$PY" -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import tc_common as tc; c = tc.load_config(sys.argv[2])["threat-crew"]; sys.exit(0 if c.get("use") == "internal" else 1)' "$BIN" "$IL" &&
  ok "a new repo gets both ignore lines and the three new config keys" || no "init new repo" "$(cat "$IL/.threat-crew/config")"
