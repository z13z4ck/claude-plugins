#!/usr/bin/env bash
# Self-contained tests for the icm-architect plugin.
#
# Builds small workspaces in a temp dir and runs the vendored scripts on them (links.py,
# index.py, quotes.py, viz.py), checks what the generated viz.html carries, and re-vendors the
# skill from a local stand-in for upstream with update.sh. Needs bash, git and python3. The CDN
# hash check needs curl and openssl, and the rendering check in node also needs node; without
# them, or offline, those checks print SKIP. Run: bash tests/run-tests.sh
# ICM_SKILL_DIR=<dir> tests another copy of the skill (update.sh does, before it swaps a new
# build in); the update.sh checks are left out then.
set -u

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL="${ICM_SKILL_DIR:-$PLUGIN/skills/icm-architect}"
SCRIPTS="$SKILL/scripts"
PASS=0
FAIL=0
SKIPPED=0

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
skip() {
  SKIPPED=$((SKIPPED + 1))
  printf '  \033[33mSKIP\033[0m %s\n' "$1"
}

# w FILE TEXT: write TEXT to FILE, making its folder.
w() {
  mkdir -p "$(dirname "$1")"
  printf '%s' "$2" >"$1"
}

# run SCRIPT ARGS...: run a vendored script isolated, as a workspace would. Sets OUT and RC.
OUT=""
RC=0
run() {
  local script="$1"
  shift
  OUT="$(python3 -I "$SCRIPTS/$script" "$@" 2>&1)"
  RC=$?
}
# runcmd CMD ARGS...: the same for any command.
runcmd() {
  OUT="$("$@" 2>&1)"
  RC=$?
}
has() { case "$OUT" in *"$1"*) return 0 ;; esac; return 1; }
tail4() { printf '%s' "$OUT" | tail -n 4 | tr '\n' ' '; }

# want NAME RC [TEXT ...]: PASS when the last run exited RC and printed every TEXT;
# a TEXT starting with ! must not appear.
want() {
  local name="$1" rc="$2" t
  shift 2
  for t in "$@"; do
    case "$t" in
      '!'*) if has "${t#!}"; then no "$name" "printed ${t#!}: $(tail4)"; return 0; fi ;;
      *) if ! has "$t"; then no "$name" "missing $t (rc=$RC): $(tail4)"; return 0; fi ;;
    esac
  done
  if [ "$RC" -eq "$rc" ]; then ok "$name"; else no "$name" "rc=$RC, want $rc: $(tail4)"; fi
}

# bundle VIZ_HTML PYTHON: run PYTHON with b bound to the page's data bundle. Sets OUT and RC.
bundle() {
  OUT="$(python3 -I -c 'import json, sys
text = open(sys.argv[1], encoding="utf-8").read().split("window.BUNDLE = ", 1)[1]
b = json.JSONDecoder().raw_decode(text)[0]
exec(sys.argv[2])' "$1" "$2" 2>&1)"
  RC=$?
}

echo "links.py"

WS="$TMP/ws"
w "$WS/AGENTS.md" $'# Demo\n\nSee [the note](notes/a.md).\n\n@notes/a.md\n'
w "$WS/notes/a.md" $'---\ntype: concept\ntitle: Note A\n---\n# A\n\nBack to [the entry](../AGENTS.md).\n'
run links.py "$WS"
want "a clean workspace passes" 0 "0 broken"

w "$TMP/broken/note.md" $'# Note\n\n[Missing](missing.md)\n'
run links.py "$TMP/broken"
want "a broken link fails and is named" 1 "note.md: missing.md"

run links.py "$TMP/no-such-folder"
want "a missing ROOT exits 2, not a silent pass (#30)" 2 "usage:" "!Traceback"
run links.py "$WS/AGENTS.md"
want "a file as ROOT exits 2 (#30)" 2 "usage:" "!Traceback"
for args in "--skip" "--graph" "--bogus|$WS" "$WS|extra"; do
  IFS='|' read -r -a argv <<<"$args"
  run links.py "${argv[@]}"
  want "links.py ${argv[*]#$TMP/} exits 2 without a traceback (#30)" 2 "usage:" "!Traceback"
done

w "$TMP/heading/start.md" $'## Read [the guide](guide.md)\n'
run links.py "$TMP/heading"
want "a link in a heading is checked (#40)" 1 "start.md: guide.md"

w "$TMP/fence/note.md" $'````markdown\n```\n[example](example.md)\n````\n[real](missing.md)\n'
run links.py "$TMP/fence"
want "a link inside a longer fence is skipped, one after it is checked (#35)" 1 "note.md: missing.md" "!example.md"

w "$TMP/titled/b.md" $'# B\n'
w "$TMP/titled/a.md" $'# A\n\nSee [b](b.md "the b note") and [c](missing.md \'title\').\n'
run links.py "$TMP/titled"
want "a link with a title is checked (#20)" 1 "a.md: missing.md" "1 broken"

w "$TMP/refs/a.md" $'# A\n\nSee [b][ref] and a claim.[^1]\n\n[ref]: missing.md "title"\n[^1]: a note, not a path\n'
run links.py "$TMP/refs"
want "a reference definition is checked, a footnote is not (#20)" 1 "a.md: missing.md" "1 broken"

w "$TMP/codespan/a.md" $'# A\n\nWrite links as `[text](path.md)` in notes.\n'
run links.py "$TMP/codespan"
want "a link shown in inline code is not checked (#20)" 0 "0 broken"

w "$TMP/prose/a.md" $'# A\n\n[Alice]: hello there\n[12:30]: We keep the folder small.\n[Sam]: Yes.\n[Jo]: (laughs)\n'
run links.py "$TMP/prose"
want "a [Name]: line of prose is not taken for a reference definition" 0 "0 broken"

w "$TMP/unc/a.md" $'---\nconsumes: //host/share/e.md\n---\n# A\n\n[x](//host/share/a.md) [y](%5C%5Chost%5Cshare%5Cb.md) [z](/\\host/share/d.md) [w](<//host/x.md>)\n\n@\\\\host\\x.md\n\n## Inputs\n- Reference: `//host/share/c.md`\n'
run links.py "$TMP/unc"
want "//host and \\\\host targets are never looked up (a Windows share lookup can leak credentials)" 0 "0 broken"

w "$TMP/consumes/data/one.md" $'# One\n'
w "$TMP/consumes/p.md" $'---\ntype: process\nconsumes:\n  - data/one.md\n  - data/two.md\n---\n# P\n'
run links.py "$TMP/consumes"
want "every item of a consumes: list is checked (#20)" 1 "p.md: data/two.md"

w "$TMP/consumes0/data/one.md" $'# One\n'
w "$TMP/consumes0/p.md" $'---\nconsumes:\n- data/one.md\n- data/two.md\nproduces:\n  - out/report.md\n---\n# P\n'
run links.py "$TMP/consumes0"
want "column-0 list items and produces: items are checked too" 1 "p.md: data/two.md" "p.md: out/report.md"

w "$TMP/skips/ok.md" $'# Ok\n'
for d in node_modules _archive _templates raw .hidden custom; do
  w "$TMP/skips/$d/x.md" $'[gone](missing.md)\n'
done
run links.py "$TMP/skips" --skip custom
want "dot, built-in and --skip folders stay unchecked (#41 prunes them)" 0 "1 files" "0 broken"

run links.py "$WS" --graph "$TMP/ws-graph.jsonl"
if [ "$RC" -eq 0 ] && python3 -I -c 'import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8")]
assert "root" in rows[0], rows[0]
assert {"edge": ["AGENTS.md", "notes/a.md"]} in rows, rows
assert any(r.get("node") == "notes/a.md" and r["title"] == "Note A" and r["type"] == "concept" for r in rows), rows' "$TMP/ws-graph.jsonl"; then
  ok "--graph writes the root, the nodes with their frontmatter, and the edges"
else
  no "--graph writes the root, the nodes with their frontmatter, and the edges" "rc=$RC $OUT"
fi

echo "index.py"

IX="$TMP/shelf"
w "$IX/one.md" $'---\ntitle: First\ndescription: A note.\nstatus: done\n---\n# First\n'
w "$IX/AGENTS.md" $'# Agents\n'
w "$IX/rec/CONTEXT.md" $'---\ntitle: Record\n---\n# R\n'
w "$IX/empty.md" $'---\ntitle: Empty status\nstatus:\ntype: concept\n---\n'
w "$IX/folded.md" $'---\ntitle: Folded\ndescription: >\n  first line\n  second line\nstatus: draft\n---\n'
run index.py "$IX"
want "index.py writes _index.md (on Python 3.9 too, #20)" 0 "_index.md: 4 notes"
INDEX="$(cat "$IX/_index.md" 2>/dev/null)"
case "$INDEX" in
  *"- [First](one.md) - A note. (done)"*"- [Record](rec/CONTEXT.md)"*)
    case "$INDEX" in
      *Agents*) no "_index.md lists notes and records, not catalogs" "$INDEX" ;;
      *) ok "_index.md lists notes and records, not catalogs" ;;
    esac ;;
  *) no "_index.md lists notes and records, not catalogs" "$INDEX" ;;
esac
if printf '%s\n' "$INDEX" | grep -qx -- '- \[Empty status\](empty.md)'; then
  ok "an empty status: does not take the next line (#20)"
else
  no "an empty status: does not take the next line (#20)" "$INDEX"
fi
if printf '%s\n' "$INDEX" | grep -qx -- '- \[Folded\](folded.md) - first line second line (draft)'; then
  ok "a folded > description reads as one line (#20)"
else
  no "a folded > description reads as one line (#20)" "$INDEX"
fi

echo "quotes.py"

# qb RAW NOTE [KEEP_OUT]: a fresh bundle with one source (key: talk) and one note, then quotes.py.
qb() {
  rm -rf "$TMP/q"
  w "$TMP/q/sources/raw/talk.txt" "$1"
  w "$TMP/q/concepts/idea.md" "$2"
  [ $# -gt 2 ] && w "$TMP/q/_meta/keep-out.txt" "$3"
  run quotes.py "$TMP/q"
}

qb $'[00:10] We keep the folder small.\n' $'"We keep the folder small" (talk 00:10)\n'
want "a real quote passes" 0 "ok: every quote matches"
qb $'[00:10] We keep the folder small.\n' $'"We make the folder huge" (talk 00:10)\n'
want "an invented quote fails" 1 "not found"
qb $'人工智能可以辅助视频制作。\n' $'"人工智能可以辅助视频制作" (talk)\n'
want "a real Chinese quote passes (#33)" 0 "1 quotes checked"
qb $'人工智能可以辅助视频制作。\n' $'"完全不相关的错误引文" (talk)\n'
want "an invented Chinese quote fails (#33)" 1 "not found"
qb $'We met at the cafe.\n' $'"We met at the café" (talk)\n'
want "an accent is not ignored: café is not cafe (#33)" 1 "not found"
qb $'Información pública.\n' $'"Informacio\xcc\x81n pu\xcc\x81blica" (talk)\n'
want "a decomposed (NFD) quote matches its composed (NFC) source" 0 "1 quotes checked"
qb $'[00:10] We keep the folder small.\n' $'"?!" (talk 00:10)\n'
want "a quote with no words left to check fails (#33)" 1 "no text to verify"
qb $'[00:10]\nWe keep the folder small.\nIt stays readable.\n\n[00:40]\nThen we move on.\n' $'"We keep the folder small. It stays readable" (talk 00:10)\n'
want "transcript text on the lines below its timestamp is matched (#20)" 0 "ok: every quote matches"
qb $'we should not remove this rule\n' $'"we should ... remove this rule" (talk)\n'
want "a cut that drops a negation fails" 1 "a cut drops a negation"
qb $'[00:10] hi\n' $'נתתי את זה לדני אתמול.\n' $'דני\n'
want "a Hebrew keep-out name is caught with a prefix attached (#20)" 1 "keep-out.txt"
qb $'[00:10] hi\n' $'قال لسمير ذلك.\n' $'سمير\n'
want "an Arabic keep-out name is caught with a prefix attached (#20)" 1 "keep-out.txt"
qb $'[00:10] hi\n' $'נתתי את זה לְדָנִי אתמול.\n' $'דני\n'
want "a keep-out name is caught through vowel marks in the text (#20)" 1 "keep-out.txt"
qb $'[00:10] hi\n' $'Alice wrote this.\n' $'Al\n'
want "an English keep-out phrase stays whole-word" 0 "ok: every quote matches"
run quotes.py "$TMP/no-such-folder"
want "a missing ROOT fails, not a silent pass (#47)" 1 "directory not found"

echo "method docs"

if grep -q 'That first line is the verdict and nothing else' "$SKILL/references/core.md"; then
  ok "core.md: the first line of check.md is the verdict alone (#24)"
else
  no "core.md: the first line of check.md is the verdict alone (#24)"
fi
if grep -q 'If there is neither, stop and ask the owner to make one.' "$SKILL/SKILL.md" &&
  grep -q 'Check that the backup named at step 1 still exists.' "$SKILL/SKILL.md"; then
  ok "SKILL.md: Restructure stops at step 1 without a backup (#31)"
else
  no "SKILL.md: Restructure stops at step 1 without a backup (#31)"
fi

echo "viz.py"

VW="$TMP/vws"
w "$VW/AGENTS.md" $'# Evil</script><script>alert("name")</script>\n\n[a](a.md)\n'
w "$VW/a.md" $'---\ntype: concept\n---\n# A\n\n<img src=x onerror=alert(1)>\n\n[report page](report.pdf#page=3)\n'
w "$VW/report.pdf" ""
mkdir -p "$TMP/out"
run links.py "$VW" --graph "$VW/graph.jsonl"
run viz.py "$VW/graph.jsonl" -o "$TMP/out/viz.html"
want "viz.py writes viz.html (on Python 3.9 too, #20)" 0 "wrote viz.html"
HTML="$(cat "$TMP/out/viz.html" 2>/dev/null)"
case "$HTML" in
  *'</script><script>alert('*) no "an AGENTS.md heading cannot close the page's script block (#20)" ;;
  *'Evil'*) ok "an AGENTS.md heading cannot close the page's script block (#20)" ;;
  *) no "an AGENTS.md heading cannot close the page's script block (#20)" "no page or no heading in it" ;;
esac
case "$HTML" in
  *'<img src=x'*) no "note HTML in the data block is escaped as \\u003c (#20)" "raw <img in the page" ;;
  *'\u003cimg src=x'*) ok "note HTML in the data block is escaped as \\u003c (#20)" ;;
  *) no "note HTML in the data block is escaped as \\u003c (#20)" "note body missing" ;;
esac
case "$HTML" in
  *'](../vws/report.pdf#page=3)'*) ok "a #page fragment survives rebasing an asset link (#44)" ;;
  *) no "a #page fragment survives rebasing an asset link (#44)" ;;
esac
run viz.py "$VW/graph.jsonl" -o
want "viz.py -o with no value exits 2 (#30)" 2 "usage:" "!Traceback"

SRCS="$(printf '%s\n' "$HTML" | grep '<script src=')"
if [ "$(printf '%s\n' "$SRCS" | grep -c 'integrity="sha384-[A-Za-z0-9+/=]*" crossorigin="anonymous"')" -eq 2 ] &&
  [ "$(printf '%s\n' "$SRCS" | wc -l | tr -d ' ')" -eq 2 ] &&
  printf '%s\n' "$SRCS" | grep -q 'cytoscape@3\.28\.1/' && printf '%s\n' "$SRCS" | grep -q 'marked@12\.0\.0/'; then
  ok "only two CDN scripts, cytoscape 3.28.1 and marked 12.0.0, each pinned with SRI"
else
  no "only two CDN scripts, cytoscape 3.28.1 and marked 12.0.0, each pinned with SRI" "$SRCS"
fi
# The page reaches the network only for the two pinned scripts; the scripts import nothing that could.
URLS="$(printf '%s\n' "$HTML" | grep -v '^window\.BUNDLE' | grep -oE 'https?://[^"'"'"' )]+' | sort -u | tr '\n' ' ')"
if [ "$URLS" = "https://cdn.jsdelivr.net/npm/cytoscape@3.28.1/dist/cytoscape.min.js https://cdn.jsdelivr.net/npm/marked@12.0.0/marked.min.js https://relative.invalid/ " ]; then
  ok "the page names no URL but the two pinned scripts (and the safety check's dummy base)"
else
  no "the page names no URL but the two pinned scripts (and the safety check's dummy base)" "$URLS"
fi
# Whole import lines, so "import os, socket" or "from os import system" cannot slip through.
IMPORTS="$(grep -hE '^[[:space:]]*(import|from)[[:space:]]' "$SCRIPTS"/*.py | sed 's/[[:space:]]*$//' | sort -u | tr '\n' '|')"
if [ "$IMPORTS" = "from pathlib import Path|import argparse|import bisect|import fnmatch|import json|import os|import re|import sys|import unicodedata|import urllib.parse|" ] &&
  ! grep -nE '__import__|importlib|ctypes|os\.(system|popen|exec|spawn|posix_spawn|fork|startfile)' "$SCRIPTS"/*.py >/dev/null; then
  ok "the scripts import only the standard modules they need, and start no programs"
else
  no "the scripts import only the standard modules they need, and start no programs" "$IMPORTS"
fi
missing=""
for t in '<script id="note-safety">' 'tag(src) {' 'html: (html) => escapeHtml(html)' 'window.NOTES_SAFE = true;' \
  'if (window.NOTES_SAFE) {' 'bodyEl.textContent = body;' 'data.resource && safeHref(data.resource)' 'if (!safeHref(href)) {' \
  'const backlinks = Object.create(null);' 'const nodeIndex = Object.create(null);' 'noopener noreferrer' \
  'typeof bundle.bodies[conceptId] === "string"'; do
  case "$HTML" in *"$t"*) ;; *) missing="$missing [$t]" ;; esac
done
if [ -z "$missing" ]; then
  ok "the page escapes note HTML, filters links and falls back to plain text (static check)"
else
  no "the page escapes note HTML, filters links and falls back to plain text (static check)" "missing:$missing"
fi

for team in team-a team-b; do
  mkdir -p "$TMP/merge/$team/projects/demo"
done
w "$TMP/merge/team-a/projects/demo/note.md" $'# team-a\n\n[Other](../../../team-b/projects/demo/note.md)\n'
w "$TMP/merge/team-b/projects/demo/note.md" $'# team-b\n'
run links.py "$TMP/merge/team-a/projects/demo" --graph "$TMP/merge/a.jsonl"
run links.py "$TMP/merge/team-b/projects/demo" --graph "$TMP/merge/b.jsonl"
run viz.py "$TMP/merge/a.jsonl" "$TMP/merge/b.jsonl" "$TMP/merge/a.jsonl" -o "$TMP/merge/viz.html"
bundle "$TMP/merge/viz.html" '
ids = {n["data"]["label"]: n["data"]["id"] for n in b["nodes"]}
assert len(b["nodes"]) == 2 and ids["team-a"] != ids["team-b"], b["nodes"]
assert "# team-b" in b["bodies"][ids["team-b"]], b["bodies"]
assert [(e["data"]["source"], e["data"]["target"]) for e in b["edges"]] == [(ids["team-a"], ids["team-b"])], b["edges"]'
want "same-named workspaces drawn together keep both notes and the link between them (#42)" 0
if grep -qF '(${nodeIndex[src]?.displayId || src})' "$TMP/merge/viz.html"; then
  ok "backlinks show the readable id, not the merged-graph ordinal"
else
  no "backlinks show the readable id, not the merged-graph ordinal"
fi

echo "network checks"

CDN="$TMP/cdn"
mkdir -p "$CDN"
VERIFIED=""
if ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
  skip "CDN files match their pinned SRI hashes (no curl or openssl)"
else
  for pair in $(printf '%s\n' "$SRCS" | sed -n 's/.*src="\([^"]*\)" integrity="\([^"]*\)".*/\1|\2/p'); do
    url="${pair%%|*}"
    sri="${pair#*|}"
    name="$(basename "$url")"
    curl -fsSL --max-time 20 -o "$CDN/$name" "$url" 2>/dev/null
    rc=$?
    if [ "$rc" -eq 22 ]; then
      no "$name is still on the CDN" "HTTP error fetching $url"
      continue
    elif [ "$rc" -ne 0 ]; then
      skip "$name matches its pinned SRI hash (offline: curl exit $rc for $url)"
      continue
    fi
    got="sha384-$(openssl dgst -sha384 -binary "$CDN/$name" | openssl base64 -A)"
    if [ "$got" = "$sri" ]; then
      ok "$name on the CDN still matches its pinned SRI hash"
      VERIFIED="$VERIFIED $name"
    else
      no "$name on the CDN still matches its pinned SRI hash" "got $got, pinned $sri"
    fi
  done
fi

case "$VERIFIED" in
  *marked.min.js*)
    if ! command -v node >/dev/null 2>&1; then
      skip "note rendering with the real marked 12.0.0 (no node)"
    else
      # Run the page's note-safety block in node against the hash-checked marked, then render
      # hostile notes. Every href/src in the output, HTML-decoded once as a browser does, must be
      # http(s), mailto or relative, and no raw tag from a note may survive.
      cat >"$TMP/render.js" <<'JS'
const fs = require("fs");
const vm = require("vm");
globalThis.window = globalThis;
globalThis.marked = require(process.argv[2]);
const page = fs.readFileSync(process.argv[3], "utf8");
const block = (page.split('<script id="note-safety">')[1] || "").split("</script>")[0];
const fails = [];
try { vm.runInThisContext(block); } catch (e) { fails.push("note-safety block: " + e.message); }
if (window.NOTES_SAFE !== true) fails.push("NOTES_SAFE not set");
const decode = (s) => s.replace(/&(#x[0-9a-f]+|#\d+|amp|lt|gt|quot|colon|tab|newline);/gi, (m, e) => {
  const named = { amp: "&", lt: "<", gt: ">", quot: '"', colon: ":", tab: "\t", newline: "\n" };
  if (e[0] !== "#") return named[e.toLowerCase()];
  return String.fromCodePoint(e[1] === "x" || e[1] === "X" ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10));
});
// A blocklist oracle, unlike the page's allowlist, so a shared mistake cannot pass both.
const unsafe = (u) => {
  const s = decode(u).replace(/[\x00-\x20]/g, "").toLowerCase();
  return /^(javascript|vbscript|data|file):/.test(s) || /^[\\/]{2}/.test(s);
};
const hostile = {
  "raw script": "<script>alert(1)</script>",
  "raw img": "<img src=x onerror=alert(1)>",
  "raw-block bypass": "<code><img src=x onerror=alert(1)//",
  "block html": "<div onclick=alert(1)>\nhi\n</div>",
  "javascript link": "[x](javascript:alert(1))",
  "entity colon link": "[x](javascript&colon;alert(1))",
  "entity j link": "[x](&#106;avascript:alert(1))",
  "tab in scheme": "[x](<java\tscript:alert(1)>)",
  "data link": "[x](data:text/html,<script>alert(1)</script>)",
  "vbscript link": "[x](vbscript:msgbox)",
  "file link": "[x](file:///etc/passwd)",
  "network path": "[x](//evil.example/x)",
  "backslash network path": "[x](\\\\evil.example\\x)",
  "autolink": "<javascript:alert(1)>",
  "reference link": "[x][r]\n\n[r]: javascript&colon;alert(1)",
  "image": "![i](javascript:alert(1))",
  "entity image": "![i](&#106;avascript:alert(1))",
  "slash-backslash network path": "[x](/\\evil.example/x)",
  "https without slashes": "[x](https:evil.example)",
  "remote image": "![i](https://evil.example/p.png?d=secret)",
  "network-path image": "![i](//evil.example/p.png)",
  "upper-case scheme image": "![i](HTTPS://evil.example/p.png)",
  "tab before an image scheme": "![i](<\thttps://evil.example/p.png>)",
  "slash-backslash image": "![i](/\\evil.example/p.png)",
  "quote in title": "[x](a.md 'say \"hi\" onmouseover=alert(1)')",
};
// Where a browser on a file:// page would really go: http(s), mailto, or a local file.
const resolvesSafely = (u) => {
  try {
    const x = new URL(decode(u), "file:///C:/ws/out/viz.html");
    return ["http:", "https:", "mailto:"].includes(x.protocol) || (x.protocol === "file:" && x.host === "");
  } catch (e) {
    return true;
  }
};
for (const [name, md] of Object.entries(hostile)) {
  const out = marked.parse(md, { breaks: false, gfm: true });
  if (/<(script|img src=x|div)/i.test(out)) fails.push(`${name}: raw tag survived: ${out}`);
  if (/<[a-z][^>]*\son[a-z]+\s*=/i.test(out.replace(/"[^"]*"/g, '""'))) fails.push(`${name}: event handler: ${out}`);
  for (const m of out.matchAll(/<img[^>]*\ssrc="([^"]*)"/g)) {
    if (/^([a-z][a-z0-9+.-]*:|[\\/]{2})/i.test(decode(m[1]).replace(/[\x00-\x20]/g, ""))) fails.push(`${name}: remote image: ${out}`);
  }
  for (const m of out.matchAll(/\s(?:href|src)="([^"]*)"/g)) {
    if (unsafe(m[1]) || !resolvesSafely(m[1])) fails.push(`${name}: unsafe target ${m[1]}`);
  }
}
const kept = {
  "https link": ["[x](https://example.com/a?b=1&c=2)", 'href="https://example.com/a?b=1&amp;c=2"'],
  "mailto link": ["[x](mailto:a@example.com)", 'href="mailto:a@example.com"'],
  "relative link": ["[x](notes/a.md#part)", 'href="notes/a.md#part"'],
  "internal link": ["[x](/team/note.md)", 'href="/team/note.md"'],
  "relative image": ["![a chart](img/chart.png)", 'src="img/chart.png" alt="a chart"'],
  "remote image as a link": ["![a chart](https://example.com/c.png)", '<a href="https://example.com/c.png">a chart</a>'],
  "autolink with &": ["<https://a.example/?a=1&b=2>", 'href="https://a.example/?a=1&amp;b=2"'],
  "title with a quote": ["[x](a.md 'say \"hi\"')", 'title="say &quot;hi&quot;"'],
  "code span": ["`<b>`", "<code>&lt;b&gt;</code>"],
  "fenced code": ["```\n<b>x</b>\n```", "&lt;b&gt;x&lt;/b&gt;"],
  "emphasis": ["**bold** and *it*", "<strong>bold</strong> and <em>it</em>"],
};
for (const [name, [md, want]] of Object.entries(kept)) {
  const out = marked.parse(md, { breaks: false, gfm: true });
  if (!out.includes(want)) fails.push(`${name}: want ${want} in ${out}`);
}
for (const [href, want] of [["javascript:alert(1).md", false], ["notes/a.md", true], ["../vws/a.md", true]]) {
  if (typeof safeHref !== "function" || safeHref(href) !== want) fails.push(`safeHref(${href}) should be ${want}`);
}
if (fails.length) { console.log(fails.join("\n")); process.exit(1); }
console.log("ok");
JS
      runcmd node "$TMP/render.js" "$CDN/marked.min.js" "$TMP/out/viz.html"
      want "hostile notes render safely with the real marked 12.0.0; safe links, images and code stay" 0 "ok"
    fi
    ;;
  *) skip "note rendering with the real marked 12.0.0 (marked.min.js was not fetched and hash-checked)" ;;
esac

if [ -n "${ICM_SKILL_DIR:-}" ]; then
  printf '%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIPPED"
  [ "$FAIL" -eq 0 ]
  exit
fi

echo "update.sh"

runcmd bash "$PLUGIN/update.sh"
want "update.sh with no commit prints usage and exits 2" 2 "usage:"

git_quiet() { git -c init.defaultBranch=main -c user.email=t@t -c user.name=t -c commit.gpgsign=false -c core.autocrlf=false "$@" >/dev/null 2>&1; }

# Undo every patch, newest first, on a copy of the skill: what is left must be upstream, file for
# file, as patches/UPSTREAM records it (so no hand edit can hide outside the patches).
RV="$TMP/reverse"
cp -R "$SKILL" "$RV"
git_quiet init "$RV"
reversed=1
patches=("$PLUGIN"/patches/[0-9][0-9][0-9][0-9]-*.patch)
for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
  p="${patches[$i]}"
  if ! git -C "$RV" apply -R "$p" 2>"$TMP/apply-err"; then
    reversed=0
    no "patches undo cleanly, newest first" "$(basename "$p"): $(cat "$TMP/apply-err")"
    break
  fi
done
if [ "$reversed" -eq 1 ]; then
  want_list="$(tail -n +2 "$PLUGIN/patches/UPSTREAM" 2>/dev/null | awk -F'\t' '{split($1, a, " "); print a[3] " " $2}' | sort)"
  got_list="$(cd "$RV" && find . -type f ! -path './.git/*' ! -name .DS_Store | sed 's|^\./||' | sort | while IFS= read -r f; do printf '%s %s\n' "$(git hash-object --no-filters "$f")" "$f"; done | sort)"
  if [ -n "$want_list" ] && [ "$want_list" = "$got_list" ]; then
    ok "undoing every patch gives back upstream exactly, as patches/UPSTREAM records it"
  else
    no "undoing every patch gives back upstream exactly, as patches/UPSTREAM records it" "$(diff <(printf '%s\n' "$want_list") <(printf '%s\n' "$got_list") | head -n 6 | tr '\n' ' ')"
  fi
fi

# A local stand-in for upstream at that tree, and a copy of the plugin to update.
FU="$TMP/fake-upstream"
mkdir -p "$FU"
(cd "$RV" && tar cf - --exclude .git --exclude .DS_Store .) | (cd "$FU" && tar xf -)
git_quiet -C "$FU" init
git_quiet -C "$FU" add -A
git_quiet -C "$FU" commit -m upstream
FSHA="$(git -C "$FU" rev-parse HEAD)"
PC="$TMP/plugin"
mkdir -p "$PC"
cp -R "$PLUGIN/skills" "$PLUGIN/tests" "$PC/"
cp -R "$PLUGIN/patches" "$PC/" 2>/dev/null
cp "$PLUGIN/update.sh" "$PC/" 2>/dev/null
rm -f "$PC/skills/icm-architect/SKILL.md"
w "$PC/skills/icm-architect/stray.txt" "left over"
ICM_UPSTREAM="$FU" runcmd bash "$PC/update.sh" "$FSHA"
want "update.sh rebuilds the skill from upstream plus the patches and tests it" 0 "$FSHA"
if diff -r -x .DS_Store "$PC/skills/icm-architect" "$SKILL" >/dev/null 2>&1 &&
  [ "$(tail -n +2 "$PC/patches/UPSTREAM" 2>/dev/null)" = "$(tail -n +2 "$PLUGIN/patches/UPSTREAM" 2>/dev/null)" ] &&
  [ "$(head -n 1 "$PC/patches/UPSTREAM" 2>/dev/null)" = "commit $FSHA" ]; then
  ok "the rebuilt skill is byte-identical to the vendored one, and UPSTREAM names the new commit"
else
  no "the rebuilt skill is byte-identical to the vendored one, and UPSTREAM names the new commit" "$(diff -rq -x .DS_Store "$PC/skills/icm-architect" "$SKILL" 2>&1 | head -n 3 | tr '\n' ' ')"
fi

# Upstream changes a line the first patch touches: update.sh must stop and change nothing.
sed -i.bak 's/cytoscape@3\.28\.1/cytoscape@3.29.0/' "$FU/scripts/viz.py" && rm -f "$FU/scripts/viz.py.bak"
git_quiet -C "$FU" commit -am "move cytoscape"
FSHA2="$(git -C "$FU" rev-parse HEAD)"
ICM_UPSTREAM="$FU" runcmd bash "$PC/update.sh" "$FSHA2"
if [ "$RC" -ne 0 ] && has "0001-" && has "no longer applies" && diff -r -x .DS_Store "$PC/skills/icm-architect" "$SKILL" >/dev/null 2>&1 &&
  [ "$(head -n 1 "$PC/patches/UPSTREAM" 2>/dev/null)" = "commit $FSHA" ]; then
  ok "a patch that no longer applies stops update.sh loudly, naming it, with nothing changed"
else
  no "a patch that no longer applies stops update.sh loudly, naming it, with nothing changed" "rc=$RC $(tail4)"
fi

# Upstream breaks a script but every patch still applies: the tests on the build stop update.sh.
git_quiet -C "$FU" checkout "$FSHA"
printf 'raise SystemExit(3)\n' >>"$FU/scripts/index.py"
git_quiet -C "$FU" commit -am "break index.py"
FSHA3="$(git -C "$FU" rev-parse HEAD)"
ICM_UPSTREAM="$FU" runcmd bash "$PC/update.sh" "$FSHA3"
if [ "$RC" -eq 1 ] && has "tests fail" && diff -r -x .DS_Store "$PC/skills/icm-architect" "$SKILL" >/dev/null 2>&1 &&
  [ "$(head -n 1 "$PC/patches/UPSTREAM" 2>/dev/null)" = "commit $FSHA" ]; then
  ok "a build that fails the tests stops update.sh with nothing changed"
else
  no "a build that fails the tests stops update.sh with nothing changed" "rc=$RC $(tail4)"
fi

# Inside a git checkout, update.sh will not overwrite uncommitted edits to the skill.
git_quiet -C "$PC" init
git_quiet -C "$PC" add -A
git_quiet -C "$PC" commit -m plugin
w "$PC/skills/icm-architect/SKILL.md" "edited by hand"
ICM_UPSTREAM="$FU" runcmd bash "$PC/update.sh" "$FSHA"
want "update.sh refuses to overwrite uncommitted edits to the skill" 1 "uncommitted"

printf '%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIPPED"
[ "$FAIL" -eq 0 ]
