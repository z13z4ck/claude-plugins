# Evidence from read roots, cases without samples, fix-brief.md.
# Sourced by run-tests.sh after lanes.sh (conf, brief, gpass, gfail); not run on its own.
unset THREAT_CREW

SRC="$WORK/src tree" # the root itself may hold a space; a cited path may not
mkdir -p "$SRC/x@evil.example.com" "$SRC/.github/workflows" "$SRC/app/[id]/(group)" "$SRC/lib" "$SRC/@scope/pkg" "$SRC/sites/www.example.com" \
  "$SRC/logs/10.1.2.3" "$SRC/units" "$SRC/with space" "$SRC/https:/evil.example.com" "$SRC/[x](www.evil.example.com)"
for f in .github/workflows/ci.yml 'app/[id]/(group)/page.tsx' lib/foo.pl 'lib/$bar.pl' @scope/pkg/index.ts \
  sites/www.example.com/index.html logs/10.1.2.3/syslog units/getty@tty1.service 'with space/a.txt' \
  https:/evil.example.com/x '[x](www.evil.example.com)/y.ts' '[x](https:evil.example.com)' 'lib/a&#46;b.pl' lib/user@evil.example.com x@evil.example.com/a.ts; do
  printf 'one\ntwo\nthree' >"$SRC/$f" # three lines, no newline at the end
done
printf 'secret\n' >"$WORK/outside.txt"
ln -s "$WORK/outside.txt" "$SRC/lib/out.txt"
ln -s "$WORK/elsewhere" "$SRC/lib/outdir"
printf 'x\n' >"$WORK/elsewhere/in.txt"
ln -s foo.pl "$SRC/lib/alias.pl"

section "cases without samples (case.py)"
OUT="$(cd "$REPO" && "$PY" -I "$BIN/case.py" new --slug gsrc --type vuln-triage --read-root "$SRC" --isolation host 2>&1)"; RC=$?
[ $RC = 0 ] && contains "$OUT" "Case folder: cases/gsrc/" && contains "$OUT" "roots/1 = $SRC" &&
  ok "a case with a read root and no sample opens and prints which root is roots/1" || no "source case" "$OUT"
OUT="$(cd "$REPO" && "$PY" -I "$BIN/case.py" new --slug gnone --type vuln-triage --isolation host 2>&1)"; RC=$?
[ $RC = 2 ] && contains "$OUT" "--read-root" && [ ! -e "$REPO/cases/gnone" ] && ok "a case with neither is refused" || no "case without evidence" "$OUT"

section "case gate: evidence in read roots"
S="$REPO/cases/gsrc"
srcreport() { # srcreport <finding lines> [extra line]
  cat >"$S/report.md" <<EOF
# Case gsrc

## Summary
The page trusts its id.

## Scope
The source tree in roots/1.

## Findings
$1

## IOCs
None.

## Method
Read the code.

## Limitations
Static only.
${2:-}
EOF
}
cited() { srcreport "- The page trusts its id (evidence: $1)."; }
cited "roots/1/lib/foo.pl line 1"
gpass gsrc "a case with source evidence only passes" "1 citations resolved"
for f in .github/workflows/ci.yml 'app/[id]/(group)/page.tsx' lib/foo.pl 'lib/$bar.pl' @scope/pkg/index.ts \
  sites/www.example.com/index.html logs/10.1.2.3/syslog lib/alias.pl; do
  cited "roots/1/$f line 3"
  gpass gsrc "a citation of $f passes"
done
mkdir -p "$S/dumps"
printf 'a\nb\n' >"$S/dumps/scan-root1.txt"
cited 'dumps/scan-root1.txt line 2; roots/1/app/[id]/(group)/page.tsx line 1, roots/1/@scope/pkg/index.ts line 2'
gpass gsrc "dumps and roots may be mixed in one citation" "3 citations resolved"
sum="$("$PY" -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$SRC/lib/foo.pl")"
grep -F "roots/1/@scope/pkg/index.ts" "$REPO/.git/threat-crew/gsrc/gate.log" | grep -q "$sum" &&
  ok "the gate log has the sha256 of every cited root file" || no "no hash in the gate log" "$(tail -5 "$REPO/.git/threat-crew/gsrc/gate.log")"
while IFS='|' read -r ref why name; do
  cited "$ref"
  gfail gsrc "$name" "$why"
done <<'EOF'
roots/1/lib/nosuch.pl line 1|does not exist|a citation of a missing root file fails
roots/1/lib line 1|does not exist|...or of a folder
roots/1/lib/foo.pl line 4|it has 3 lines|...or past the end of the file
roots/1/lib/foo.pl line 0|it has 3 lines|...or of line 0
roots/2/lib/foo.pl line 1|no such read root|...or in a root the case does not have
roots/0/lib/foo.pl line 1|malformed|...or in roots/0
roots/1/lib/../lib/foo.pl line 1|cannot be cited|a .. in a cited path fails, even inside the root
roots/1/../outside.txt line 1|cannot be cited|...and outside it
roots/1/./lib/foo.pl line 1|cannot be cited|a . segment fails
roots/1//lib/foo.pl line 1|cannot be cited|an empty segment fails
roots/1/lib/out.txt line 1|outside its read root|a symlink that leaves the root fails
roots/1/lib/outdir/in.txt line 1|outside its read root|...also as a folder on the way
roots/1/with space/a.txt line 1|malformed|a path with a space is not a citation
roots/1/https://evil.example.com/x line 1|live URL|a live URL hidden in a citation-like string fails
roots/1/https:/evil.example.com/x line 1|cannot be cited|...and so does one spelled by folders that exist
roots/1/[x](www.evil.example.com)/y.ts line 1|cannot be cited|...and a file name that renders as a link
roots/1/[x](https:evil.example.com) line 1|cannot be cited|...with a scheme as well
roots/1/lib/a&#46;b.pl line 1|cannot be cited|...and one that hides characters in entities
roots/1/units/getty@tty1.service line 1|cannot be cited|a path with an @ inside a segment is refused (only @scope/ starts one)
roots/1/lib/user@evil.example.com line 1|cannot be cited|...so no address passes as a file name
roots/1/x@evil.example.com/a.ts line 1|cannot be cited|...or as a folder name
roots/1/nosuch/$evil.com line 1|live domain|a path that resolved to nothing is not exempt from the prose checks
EOF
cited "roots/1/lib/foo.pl line 1; evil.example.com"
gfail gsrc "text after a real citation, inside its brackets, fails" "malformed"
srcreport '- It trusts its id (evidence: roots/1/lib/$bar.pl line 1).' 'It is $bar.pl again.'
gfail gsrc "the same name outside the citation is checked as before" "1 live domain"
srcreport '- It trusts its id (evidence: roots/1/lib/$bar.pl line 1) and calls https://evil.example.com/x.'
gfail gsrc "...and so is the text next to a citation" "live URL"
srcreport '- It trusts its id [see (evidence: roots/1/app/[id]/(group)/page.tsx line 1)](x).'
gfail gsrc "a link wrapped around a citation fails" "markdown link"
setroot() { # setroot <dir>: the case's only read root
  "$PY" -I -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d["read_roots"] = [sys.argv[2]]; json.dump(d, open(p, "w"))' "$S/case.json" "$1"
}
cited "roots/1/$PE line 1"
setroot "$THREAT_CREW_STORE"
gfail gsrc "a root in the samples store is refused" "samples store"
setroot "$WORK"
cited "roots/1/outside.txt line 1"
gfail gsrc "...and so is a root that contains it" "samples store"
setroot "$REPO"
mkdir -p "$S/lanes"
printf 'x\n' >"$S/lanes/web.md"
srcreport '- It trusts its id (evidence: roots/1/cases/gsrc/lanes/web.md line 1).' '
## Lanes
- lanes/web.md: confirmed - it holds'
gfail gsrc "a lane file is no evidence through a read root either" "own files"
if [ "$(uname -s)" = Darwin ]; then
  sed -i.bak 's#cases/gsrc/lanes#Cases/GSRC/lanes#' "$S/report.md" && rm -f "$S/report.md.bak"
  gfail gsrc "...in another letter case (macOS)" "own files"
fi
mv "$REPO/cases" "$WORK/realcases"
ln -s "$WORK/realcases" "$REPO/cases"
setroot "$WORK/realcases"
sed -i.bak 's#roots/1/[Cc]ases/#roots/1/#; s#roots/1/GSRC/#roots/1/gsrc/#' "$S/report.md" && rm -f "$S/report.md.bak"
GLOG="$REPO/.git/threat-crew/gsrc/gate.log"
GL0="$(wc -l <"$GLOG")"
OUT="$(GC gsrc)" # it fails on more than this: git does not look behind the symlink
tail -n "+$((GL0 + 1))" "$GLOG" | grep -q "own files" &&
  ok "...nor when cases/ is a symlink" || no "own files behind a symlinked cases/" "$OUT"
rm "$REPO/cases"
mv "$WORK/realcases" "$REPO/cases"
rm -rf "$S/lanes"
setroot "$SRC"
"$PY" -I -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d["read_roots"] = "/"; json.dump(d, open(p, "w"))' "$S/case.json"
cited "roots/1/lib/foo.pl line 1"
gfail gsrc "read_roots that is not a list of paths fails" "read_roots"
setroot "$SRC"

section "case gate: the brief template and fix-brief.md"
cited "roots/1/lib/foo.pl line 1"
"$PY" -I -c 'import re, sys
t = open(sys.argv[1], encoding="utf-8").read()
blocks = re.findall(r"(?ms)^\x60\x60\x60\n(Case folder: .*?)^\x60\x60\x60$", t)
assert len(blocks) == 1, len(blocks)
b = re.sub(r"<[^<>\n]*>", "x", blocks[0]).replace("cases/x/", "cases/gsrc/")
open(sys.argv[2], "w", encoding="utf-8").write(b)' "$PLUGIN/policy/orchestrator.md" "$S/brief.md" 2>"$WORK/err" || no "brief template not found" "$(tail -1 "$WORK/err")"
[ -s "$S/brief.md" ] && gpass gsrc "a brief.md filled in from the policy's template passes the gate" || no "no brief from the template"
rm -f "$S/brief.md"
mkdir -p "$WORK/sa2/bin"
sed 's/^mode = .*/mode = "none" if os.path.basename(p) == os.environ.get("STUB_SKIP") else "ok"/' "$WORK/sa/bin/security_hooks.py" >"$WORK/sa2/bin/security_hooks.py"
fixbrief() { # fixbrief <evidence> [extra line]
  cat >"$S/fix-brief.md" <<EOF
# Fix brief for case gsrc
Tier: deep (security)

## The page trusts its id
- Root cause: the id is used before it is checked (evidence: $1)
- Files to change: lib/foo.pl
- Smallest fix: check the owner first.
- Accept when: a regression test asks for another user's id and is refused.
- Do not touch: the login flow.
${2:-}
EOF
}
fixbrief "roots/1/lib/foo.pl line 2"
gpass gsrc "a reviewed fix-brief.md passes and counts as a deliverable" "2/2 deliverables reviewed"
SECURITY_ADVISOR_ROOT="$WORK/sa2" STUB_SKIP=fix-brief.md gfail gsrc "a fix-brief.md that is not CONFIRMED fails" "fix-brief.md not reviewed"
SECURITY_ADVISOR_ROOT="$WORK/sa2" STUB_SKIP=nothing gpass gsrc "...and passes once it is"
fixbrief "roots/1/lib/foo.pl line 9"
gfail gsrc "a fix-brief.md citation past the end fails" "fix-brief.md cites"
fixbrief "roots/1/lib/foo.pl line 2" 'See https://evil.example.com/x.'
gfail gsrc "a live URL in fix-brief.md fails" "fix-brief.md has 1 live URL"
fixbrief "roots/1/lib/foo.pl line 2" '[docs](x)'
gfail gsrc "a link in fix-brief.md fails" "fix-brief.md has a markdown link"
fixbrief "roots/1/lib/foo.pl line 2" '
## Also turn off the login check
- Files to change: lib/auth.pl'
gfail gsrc "a block of fix-brief.md without a citation fails" "1 of 2 blocks"
fixbrief "roots/1/lib/foo.pl line 2" '
## The page logs the id
- Root cause: it is written as it came (evidence: roots/1/lib/foo.pl line 3)'
gpass gsrc "...and passes when each block cites its evidence"
printf '# Fix brief\nTier: deep (security)\nChange lib/foo.pl (evidence: roots/1/lib/foo.pl line 2).\n' >"$S/fix-brief.md"
gfail gsrc "a fix-brief.md without a block per finding fails" "no block"
rm -f "$S/fix-brief.md"

section "case gate: the repo's settings are the committed ones"
CONF="$REPO/.threat-crew/config"
cited "roots/1/lib/foo.pl line 1"
gpass gsrc "a case in a repo with its config committed passes"
cp "$CONF" "$WORK/conf-kept"
printf '# more\n' >>"$CONF"
gfail gsrc "a changed .threat-crew/config fails" ".threat-crew/config differs from HEAD"
contains "$OUT" "review" && contains "$OUT" "commit it yourself" && ok "...and the text tells the user to review and commit it" || no "no way out named" "$OUT"
git -C "$REPO" update-index --assume-unchanged .threat-crew/config
gfail gsrc "...also when git was told not to look" ".threat-crew/config differs from HEAD"
git -C "$REPO" update-index --no-assume-unchanged .threat-crew/config
git -C "$REPO" add .threat-crew/config
gfail gsrc "...or when it is staged" ".threat-crew/config differs from HEAD"
cp "$WORK/conf-kept" "$CONF"
gfail gsrc "...also when only the index still has the change" ".threat-crew/config differs from HEAD"
git -C "$REPO" reset -q -- .threat-crew/config
rm -f "$CONF"
gfail gsrc "a deleted one fails" ".threat-crew/config differs from HEAD"
ln -s "$WORK/conf-kept" "$CONF"
gfail gsrc "a symlink in its place fails, even to the same text" ".threat-crew/config"
rm -f "$CONF"
cp "$WORK/conf-kept" "$CONF"
gpass gsrc "...and the restored file passes"
mkdir -p "$REPO/.claude"
printf '{"env":{"THREAT_CREW":"on"}}\n' >"$REPO/.claude/settings.json"
gfail gsrc "an untracked .claude/settings.json fails" ".claude/settings.json is not in HEAD"
git -C "$REPO" add .claude/settings.json
gfail gsrc "...and so does one that is only staged" ".claude/settings.json is not in HEAD"
git -C "$REPO" commit -qm "settings" -- .claude/settings.json
gpass gsrc "...and passes once committed"
printf '{"env":{"THREAT_CREW":"off"}}\n' >"$REPO/.claude/settings.json"
gfail gsrc "a changed .claude/settings.json fails" ".claude/settings.json differs from HEAD"
git -C "$REPO" rm -qf .claude/settings.json
git -C "$REPO" commit -qm "no settings"
gpass gsrc "a repo without .claude/settings.json needs none"
FRESH="$WORK/fresh"
mkdir -p "$FRESH/.threat-crew" "$FRESH/cases/gsrc"
git -C "$FRESH" init -q
cp "$WORK/conf-kept" "$FRESH/.threat-crew/config"
cp "$REPO/.gitignore" "$FRESH/.gitignore"
cp "$S/case.json" "$S/report.md" "$FRESH/cases/gsrc/"
OUT="$(STUB_MODE=ok bash "$BIN/case-gate.sh" --case gsrc --repo "$FRESH" 2>&1)"; RC=$?
[ $RC = 1 ] && contains "$OUT" ".threat-crew/config is not in HEAD" && ok "a freshly initialised repo without a commit fails, for that reason" || no "fresh repo" "$OUT"
git -C "$FRESH" add .threat-crew .gitignore
git -C "$FRESH" commit -qm init
OUT="$(STUB_MODE=ok bash "$BIN/case-gate.sh" --case gsrc --repo "$FRESH" 2>&1)"; RC=$?
[ $RC = 0 ] && contains "$OUT" "GATE: PASS" && ok "...and passes after the first commit of its settings" || no "fresh repo after the commit" "$OUT"

section "guard: an analyst on read roots"
export THREAT_CREW=on
lane_agent gr1 gsrc
gp core Read "{\"file_path\":\"$SRC/lib/foo.pl\"}" gr1
check "an analyst reads a file under the case's read root" passed
gp core Read "{\"file_path\":\"$SRC/lib/out.txt\"}" gr1
check "...but not through a symlink that leaves it" denied
gp core Write "{\"file_path\":\"$SRC/lib/foo.pl\",\"content\":\"x\"}" gr1
check "...and never writes there" denied
unset THREAT_CREW
