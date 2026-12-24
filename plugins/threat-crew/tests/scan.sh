# bin/scan.py: rules, redaction, caps, paths, SARIF.
# Sourced by run-tests.sh after roots.sh; not run on its own.
unset THREAT_CREW

section "scanner"
SCT="$WORK/scantree"
mkdir -p "$SCT"
"$PY" -I "$TESTS/scan_fixture.py" "$SCT" "$WORK/scan-secrets"
ln -s "$WORK/elsewhere" "$SCT/linkdir"
printf 'eval(x)\n' >"$WORK/elsewhere/linked.js"
ln -s "$WORK/elsewhere/linked.js" "$SCT/linked.js"
mkfifo "$SCT/pipe.js"
scase() { # scase <slug> <read root...>: a case with these read roots and no samples
  local slug="$1"
  shift
  mkdir -p "$REPO/cases/$slug"
  "$PY" -I -c 'import json, sys; json.dump({"case": sys.argv[1], "case_type": "vuln-triage", "use": "internal", "isolation": "host", "samples": [], "read_roots": sys.argv[2:]}, sys.stdout)' \
    "$slug" "$@" >"$REPO/cases/$slug/case.json"
}
SC() { OUT="$(cd "$REPO" && "$PY" -I "$BIN/scan.py" "$@" 2>&1)"; RC=$?; }
scase scn "$SCT"
SC --case scn
SD="$REPO/cases/scn/dumps"
[ $RC = 0 ] && [ -f "$SD/scan-root1.txt" ] && [ -f "$SD/scan-root1.sarif" ] && ok "scan.py writes dumps/scan-root1.txt and .sarif" || no "scan did not run (exit $RC)" "$OUT"
missing=""
for r in secret-private-key secret-aws-access-key secret-github-token secret-slack-token secret-stripe-key secret-google-api-key \
  secret-llm-api-key secret-jwt secret-assignment js-eval js-command-injection js-shell-true py-command-injection \
  sql-string-interpolation js-xss-sink insecure-tls py-unsafe-deserialization java-deserialization weak-hash flask-debug \
  docker-user-root docker-latest-tag k8s-privileged k8s-host-namespace k8s-privilege-escalation docker-socket-mount \
  terraform-open-ingress terraform-public-storage gha-pull-request-target gha-write-all env-file-committed; do
  grep -qE "^\[[0-9]+\] $r \| (critical|high|medium|low) \| confidence (high|medium|low) \| CWE-[0-9]+" "$SD/scan-root1.txt" 2>/dev/null || missing="$missing $r"
done
[ -z "$missing" ] && ok "every ported rule finds its fixture, with severity, confidence and CWE" || no "rules without a hit:$missing"
leak=""
while IFS= read -r s; do
  grep -rqF -- "$s" "$SD" 2>/dev/null && leak="$leak $s"
  contains "$OUT" "$s" && leak="$leak stdout:$s"
done <"$WORK/scan-secrets"
[ -s "$SD/scan-root1.txt" ] && [ -z "$leak" ] && ok "no fixture secret reaches the text, the SARIF or stdout" || no "secrets in the output:$leak"
grep -qF 'at: roots/1/src/app.js line 3' "$SD/scan-root1.txt" 2>/dev/null && ok "a finding names roots/<n>/<path> line <n>, ready to cite" || no "no citeable location"
grep -qF 'at: roots/1/src/crlf.js line 2' "$SD/scan-root1.txt" 2>/dev/null && ok "...with the right line in a CRLF file" || no "CRLF line number"
grep -F 'at: roots/1/with space/a.js line 1' "$SD/scan-root1.txt" 2>/dev/null | grep -q 'cannot be cited' && ok "...and says when a path cannot be cited" || no "path with a space not marked"
if [ -s "$SD/scan-root1.txt" ]; then
  bad="$(grep -E 'at: roots/1/.*(node_modules|package-lock|app\.min\.js|linked\.js|linkdir/|binary\.dat|pipe\.js)' "$SD/scan-root1.txt"; grep -F 'at: roots/1/src/app.js line 17' "$SD/scan-root1.txt")"
  [ -z "$bad" ] && ok "skipped folders, lock files, minified and binary files, symlinks, pipes and comment lines give no finding" || no "scanned what it should skip" "$bad"
else
  no "skips: no scan output"
fi
grep -qF 'node_modules' "$SD/scan-root1.txt" 2>/dev/null && ok "...but the skipped folders are named" || no "skipped folders not named"
grep -qE 'roots/1/package.json \(npm\)' "$SD/scan-root1.txt" 2>/dev/null && ok "dependency manifests are listed" || no "manifests"
grep -A 5 'env-file-committed' "$SD/scan-root1.txt" 2>/dev/null | grep -q '3 KEY=VALUE entries' && ! grep -A 1 'env-file-committed' "$SD/scan-root1.txt" | grep -q example &&
  ok "a .env file is reported by its number of entries only; .env.example is not" || no ".env check" "$(grep -A 5 'env-file' "$SD/scan-root1.txt" 2>/dev/null)"
grep -qi 'heuristic baseline' "$SD/scan-root1.txt" 2>/dev/null && grep -qi 'authorisation' "$SD/scan-root1.txt" 2>/dev/null && ok "the output calls itself a heuristic baseline and names what rules cannot see" || no "no baseline note"
if [ -s "$SD/scan-root1.txt" ] && ! LC_ALL=C grep -q $'[\x01-\x08\x0b-\x1f\x7f]' "$SD/scan-root1.txt" "$SD/scan-root1.sarif" && ! LC_ALL=C grep -q $'\xe2\x80\xae' "$SD/scan-root1.txt" "$SD/scan-root1.sarif"; then
  grep -qF 'src/bi\u202edi\x1b[31m\x07.js' "$SD/scan-root1.txt" && ! grep -q IGNORE "$SD/scan-root1.txt" "$SD/scan-root1.sarif" &&
    ok "control and bidi characters in a file name are escaped, and no text of a file is quoted" || no "file name or quoted text" "$(grep -F 'src/bi' "$SD/scan-root1.txt" | head -3)"
else
  no "raw control or bidi characters in the output"
fi
"$PY" -I -c 'import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
r = d["runs"][0]
assert d["version"] == "2.1.0" and "sarif" in d["$schema"], "version"
assert r["tool"]["driver"]["name"] == "threat-crew", "tool"
ids = [x["id"] for x in r["tool"]["driver"]["rules"]]
assert len(ids) == len(set(ids)) > 25, "rules"
assert r["results"], "results"
for x in r["results"]:
    assert x["ruleId"] in ids and x["level"] in ("error", "warning", "note") and x["message"]["text"], x
    loc = x["locations"][0]["physicalLocation"]
    assert loc["region"]["startLine"] >= 1 and re.match(r"^[A-Za-z0-9._~/%-]+$", loc["artifactLocation"]["uri"]), loc
n = len(re.findall(r"(?m)^\[\d+\] ", open(sys.argv[2], encoding="utf-8").read()))
assert n == len(r["results"]), (n, len(r["results"]))' "$SD/scan-root1.sarif" "$SD/scan-root1.txt" 2>"$WORK/err" &&
  ok "the SARIF is valid JSON in the 2.1.0 shape, tool threat-crew, one result per finding" || no "SARIF" "$(tail -1 "$WORK/err")"
cp "$SD/scan-root1.txt" "$WORK/scan-first.txt" 2>/dev/null
SC --case scn --root 1
[ -s "$WORK/scan-first.txt" ] && cmp -s "$SD/scan-root1.txt" "$WORK/scan-first.txt" && ok "a second scan of the same tree gives the same text" || no "scan is not deterministic" "$(diff "$SD/scan-root1.txt" "$WORK/scan-first.txt" 2>&1 | head -5)"
"$PY" -I -c 'import ast, sys
allowed = {"os", "re", "sys", "json", "time", "stat", "tc_common", "guard", "case_gate"}
for node in ast.walk(ast.parse(open(sys.argv[1]).read())):
    names = [a.name for a in node.names] if isinstance(node, ast.Import) else [node.module] if isinstance(node, ast.ImportFrom) else []
    assert set(names) <= allowed, names
    if isinstance(node, ast.Attribute):
        assert node.attr not in ("system", "popen", "execv", "execve", "spawnv", "posix_spawn", "fork"), node.attr' "$BIN/scan.py" 2>"$WORK/err" &&
  ok "scan.py imports no process or network module and starts nothing" || no "scan.py imports" "$(tail -1 "$WORK/err")"

mkdir -p "$WORK/cleantree"
printf 'export function greet(name) { return name }\n' >"$WORK/cleantree/hello.js"
scase scm "$SCT" "$WORK/cleantree"
SC --case scm
[ $RC = 0 ] && [ -f "$REPO/cases/scm/dumps/scan-root2.txt" ] && grep -qF 'at: roots/1/' "$REPO/cases/scm/dumps/scan-root1.txt" &&
  grep -qi 'no rule matched' "$REPO/cases/scm/dumps/scan-root2.txt" && grep -qi 'not a proof' "$REPO/cases/scm/dumps/scan-root2.txt" &&
  ok "without --root every read root is scanned; a clean one is not called safe" || no "two roots" "$OUT"
rm -f "$REPO"/cases/scm/dumps/*
SC --case scm --root 2
[ $RC = 0 ] && [ -f "$REPO/cases/scm/dumps/scan-root2.txt" ] && [ ! -e "$REPO/cases/scm/dumps/scan-root1.txt" ] && ok "--root scans one" || no "--root 2" "$OUT"
for r in 0 3 x; do
  SC --case scm --root "$r"
  [ $RC = 2 ] && contains "$OUT" "--root" && ok "--root $r is refused" || no "--root $r ran" "$OUT"
done
SC --case nosuch
[ $RC = 2 ] && contains "$OUT" "case.json is missing" && ok "a case that does not exist is refused" || no "missing case scanned" "$OUT"
scase scs "$WORK"
SC --case scs
[ $RC = 2 ] && contains "$OUT" "samples store" && [ ! -e "$REPO/cases/scs/dumps/scan-root1.txt" ] && ok "a root that contains the samples store is refused" || no "store scanned" "$OUT"
scase scs "$THREAT_CREW_STORE"
SC --case scs
[ $RC = 2 ] && contains "$OUT" "samples store" && ok "...and so is the store itself" || no "store scanned" "$OUT"

section "scanner: caps and hostile input"
mkdir -p "$WORK/captree"
for i in 1 2 3 4 5 6; do printf 'eval(a)\neval(b)\n' >"$WORK/captree/f$i.js"; done
"$PY" -I -c 'open(__import__("sys").argv[1], "w").write("x\n" * 40000 + "eval(late)\n")' "$WORK/captree/big.js"
"$PY" -I -c 'open(__import__("sys").argv[1], "w").write("eval(q)\n" * 40)' "$WORK/captree/many.js"
"$PY" -I -c 'open(__import__("sys").argv[1], "w").write("eval(q);" + "a " * 9000 + "eval(z)\n")' "$WORK/captree/long.js"
scase scc "$WORK/captree"
capped() { # capped <python that sets caps on s> <text the dump must hold> <name>
  OUT="$(cd "$REPO" && "$PY" -I -c 'import sys
sys.path.insert(0, sys.argv[1])
import scan as s
exec(sys.argv[2])
sys.exit(s.main(["scan.py", "--case", "scc"]))' "$BIN" "$1" 2>&1)"; RC=$?
  [ $RC = 0 ] && grep '^CUT: ' "$REPO/cases/scc/dumps/scan-root1.txt" | grep -qF "$2" && contains "$OUT" "CUT" &&
    ok "$3" || no "$3" "$OUT $(grep '^CUT' "$REPO/cases/scc/dumps/scan-root1.txt" 2>/dev/null)"
}
capped 's.MAX_FILES = 3' "after 3 files" "the file cap cuts the scan and says so"
capped 's.MAX_FILE_BYTES = 50000' "over 50000 bytes" "...and so does the file size cap"
capped 's.MAX_FINDINGS = 4' "only the first 4 of" "...the findings cap"
capped 's.MAX_SECONDS = 0' "after 0 seconds" "...the time cap"
capped 's.MAX_LINE = 4000' "longer than 4000 characters" "...the line cap"
capped 's.MAX_PER_FILE = 15' "25 more hits" "...and the cap on one rule in one file"
"$PY" -I -c 'import os, sys
d = sys.argv[1]
n = 300000
jw = "ey" + "J-"
lines = {
    "sql.js": "WHERE " * 300 + "f\"" + "{" * n,
    "sql2.js": "SELECT " + "\x24{" * n,
    "sql3.js": ("SELECT + " + " " * 50) * 9000,
    "sql4.js": "WHERE " * n,
    "jwt.js": jw * n,
    "exec.js": "exec(" * n,
    "curl.sh": "curl" + " " * n + "x",
    "curl2.sh": "curl -" * n,
    "ignore.js": "password = \"" + "a" * 12 + "\"" + "<" * n,
    "url.js": "eval(x) " + "://:" * n,
    "sub.py": "subprocess.run(" * n,
    "yaml.py": "yaml.load(" * n,
    "word.js": "eval(x) " + "a.a-" * n,
    "assign.js": "eval(x) " + "secret_" * n,
    "entropy.js": "eval(x) " + "aB3/" * n,
    "docker/Dockerfile": "FROM a" + " " * n + "b c",
    "env/.env": "A" * n,
}
for name, text in lines.items():
    p = os.path.join(d, name)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w").write((text[:3999] + "\n") * 40 + text[:700000] + "\n")' "$WORK/slowtree"
scase scp "$WORK/slowtree"
S0=$SECONDS
SC --case scp
EL=$((SECONDS - S0))
[ $RC = 0 ] && [ "$EL" -lt 30 ] && ok "lines built to make the rules backtrack finish in ${EL}s" || no "pathological lines took ${EL}s (exit $RC)" "$OUT"
[ -s "$REPO/cases/scp/dumps/scan-root1.txt" ] && ! grep -q 'seconds' "$REPO/cases/scp/dumps/scan-root1.txt" && ok "...without the time cap having to cut them" || no "the time cap cut the scan" "$(grep '^CUT' "$REPO/cases/scp/dumps/scan-root1.txt" 2>/dev/null)"

section "scanner: names and time"
mkdir -p "$WORK/nametree"
"$PY" -I -c 'import os, sys
d, out = sys.argv[1:]
plain = ["src/task-management-dashboard.tsx", "src/desk_test_configurationhelpers.js", "sk-learn-pipeline-examples-2.js",
         "lib/EASTASIAPOPULATIONSTATISTICS.js", "lib/risk-assessment-overview-2026-final.js", "sk_test_configurationhelpers.js"]
hexes = "0123456789abcdef" * 4
secret = ["gh" + "p_" + "aB3" * 12, "sk-" + "ant-api03-" + "aB3_" * 12, "sk-" + "or-v1-" + hexes, "sk-" + "aB3" * 16,
          "sk" + "_live_" + "aB3" * 8, "AKI" + "A" + "ABCDEFGHIJ234567", "xox" + "b-" + "1234567890-abcdef"]
names = plain + [s + ".js" for s in secret] + ["old_" + s + "_1.js" for s in secret]
for n in names:
    p = os.path.join(d, n)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w").write("eval(x)\n")
open(out + "-plain", "w").write("\n".join(plain) + "\n")
open(out + "-secret", "w").write("\n".join(secret) + "\n")' "$WORK/nametree" "$WORK/names"
scase snm "$WORK/nametree"
SC --case snm
SN="$REPO/cases/snm/dumps/scan-root1.txt"
bad=""
while IFS= read -r n; do
  grep -qF "at: roots/1/$n line 1" "$SN" || bad="$bad $n"
done <"$WORK/names-plain"
[ -z "$bad" ] && ok "ordinary file names are printed as they are, so their findings can be cited" || no "redacted ordinary names:$bad" "$(grep REDACTED "$SN" | head -5)"
bad=""
while IFS= read -r n; do
  grep -qF -- "$n" "$SN" "$REPO/cases/snm/dumps/scan-root1.sarif" && bad="$bad $n"
done <"$WORK/names-secret"
[ -z "$bad" ] && [ "$(grep -c 'at: .*REDACTED' "$SN")" = 14 ] && ok "a secret in a file name is still redacted, also between underscores" || no "secret file names:$bad" "$(grep -c 'at: .*REDACTED' "$SN") of 14"
mkdir -p "$WORK/widetree"
(cd "$WORK/widetree" && for i in 1 2 3 4 5 6 7 8 9; do : >"$i.png"; : >"a$i.png"; : >"b$i.png"; : >"c$i.png"; done)
OUT="$("$PY" -I -c 'import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import scan
class Clock:
    now = 0
    def monotonic(self):
        self.now += 1
        return self.now
scan.time = Clock()
s = scan.Scan(sys.argv[2], 1, 12)
s.run()
print(s.by_name, s.cut)
sys.exit(0 if s.by_name < 36 and any("stopped after" in c for c in s.cut) else 1)' "$BIN" "$WORK/widetree" 2>&1)" &&
  ok "the time cap also holds inside one large folder of files it does not open" || no "time cap in a folder" "$OUT"
