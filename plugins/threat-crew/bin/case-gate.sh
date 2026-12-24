#!/usr/bin/env bash
# case-gate.sh: threat-crew's deterministic gate for one finished case.
#
#   bash case-gate.sh --case <slug> [--repo <dir>] [--timeout <secs>]
#
# Prints exactly one line on stdout and exits 0 on PASS, 1 on FAIL, 2 on a
# usage error:
#
#   GATE: PASS <case> (<case_type>, <use>, isolation <vm|host>; report sha256 ...; N/N deliverables reviewed by <model>; ...); log <log>
#   GATE: FAIL <case>: <why>; <why>; ...; log <log>
#
# The checks (bin/case_gate.py): .threat-crew/config and .claude/settings.json
# are as HEAD has them; case.json declares a Defense Access case_type and a
# valid use; only allow-listed files in cases/<slug>/ (dumps/ and lanes/ aside,
# both git-ignored and untracked); report.md has Summary, Scope, Findings,
# IOCs, Method and Limitations, and Lanes when the case has lanes, with an
# outcome for each lane dispatched or on disk; every block of fix-brief.md
# cites evidence; every finding cites "(evidence: dumps/<file> line <n>)" or
# "(evidence: roots/<n>/<path> line <n>)" and every citation resolves (the log
# keeps the sha256 of each cited read-root file); no live URL, IPv4, domain or
# email in prose (report.md, notes.md, fix-brief.md, brief.md); no markdown
# image links; iocs.json parses; YARA rules compile, hit the case's samples and
# none of the optional clean corpus (through the broker's sandbox; "yara not
# verified" when yara is not installed); Sigma rules pass sigma check (or
# "sigma not verified"); every deliverable is CONFIRMED by the installed
# security-advisor for its current sha256 on a Mythos model; every git remote
# is listed in .threat-crew/config and, where gh or glab can tell, private.
#
# Details go to $(git rev-parse --git-common-dir)/threat-crew/<slug>/gate.log.
# Timeout (default 900 s): timeout, else gtimeout, else a watchdog.
set -u

usage() {
  printf 'GATE: USAGE: %s (case-gate.sh --case <slug> [--repo <dir>] [--timeout <secs>])\n' "$1"
  exit 2
}

slug=""
repo="."
secs=900
while [ $# -gt 0 ]; do
  case "$1" in
    --case) [ $# -ge 2 ] || usage "--case needs a value"; slug="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || usage "--repo needs a value"; repo="$2"; shift 2 ;;
    --timeout) [ $# -ge 2 ] || usage "--timeout needs a value"; secs="$2"; shift 2 ;;
    *) usage "unknown argument: $1" ;;
  esac
done
case "$slug" in
  '' | -* | *[!a-z0-9-]*) usage "--case must be a slug ([a-z0-9-])" ;;
esac
case "$secs" in '' | *[!0-9]*) usage "--timeout must be a whole number of seconds" ;; esac
[ "$secs" -gt 0 ] || usage "--timeout must be over 0"

top="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" || top=""
[ -n "$top" ] || usage "not inside a git repository: $repo"
common="$(git -C "$top" rev-parse --git-common-dir 2>/dev/null)"
case "$common" in /*) ;; *) common="$top/$common" ;; esac
logdir="$common/threat-crew/$slug"
mkdir -p "$logdir" 2>/dev/null
log="$logdir/gate.log"

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! python3 -I -c 'import sys; sys.exit(sys.version_info < (3, 9))' >/dev/null 2>&1; then
  printf 'GATE: FAIL %s: python3 (3.9 or later) not found, so nothing could be checked; log %s\n' "$slug" "$log"
  exit 1
fi

out="$(mktemp "${TMPDIR:-/tmp}/case-gate.XXXXXX")" || {
  printf 'GATE: FAIL %s: could not create a temporary file; log %s\n' "$slug" "$log"
  exit 1
}
trap 'rm -f "$out"' EXIT

tool=""
for t in timeout gtimeout; do
  if command -v "$t" >/dev/null 2>&1 && "$t" -k 1 5 true </dev/null >/dev/null 2>&1; then
    tool="$t"
    break
  fi
done
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
if [ -n "$tool" ]; then
  "$tool" -k 10 "$secs" python3 -I "$DIR/case_gate.py" --case "$slug" --repo "$top" --log "$log" </dev/null >"$out" 2>>"$log"
  rc=$?
else
  python3 -I "$DIR/case_gate.py" --case "$slug" --repo "$top" --log "$log" </dev/null >"$out" 2>>"$log" &
  pid=$!
  ( sleep "$secs"; kill -KILL "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  wpid=$!
  wait "$pid"
  rc=$?
  # reaped here, or bash may print "Terminated" for it on stderr
  { kill "$wpid"; wait "$wpid"; } 2>/dev/null
fi

line="$(head -n 1 "$out")"
case "$rc:$line" in
  "0:GATE: PASS $slug "* | "0:GATE: PASS $slug ("*)
    printf '%s\n' "$line"
    exit 0
    ;;
  "1:GATE: FAIL $slug"*)
    printf '%s\n' "$line"
    exit 1
    ;;
  124:* | 137:*)
    printf 'GATE: FAIL %s: timed out after %ss; log %s\n' "$slug" "$secs" "$log"
    exit 1
    ;;
esac
printf 'GATE: FAIL %s: the checker gave no verdict (exit %s); log %s\n' "$slug" "$rc" "$log"
exit 1
