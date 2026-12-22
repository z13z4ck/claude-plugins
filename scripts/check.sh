#!/usr/bin/env bash
# Check the whole repo: manifests, `claude plugin validate --strict`, and every
# plugins/*/tests/run-tests.sh, all in parallel. CI runs this same command.
#
#   bash scripts/check.sh                  everything
#   bash scripts/check.sh icm-architect    only the named suites (manifests still checked)
#
# Logs go to a new temp directory, deleted when everything passes. Set
# CHECK_LOG_DIR to choose the directory; it is then always kept.
# Must run in bash 3.2 (macOS), on Linux and in Git Bash.
set -u
unset CDPATH

LOGS="${CHECK_LOG_DIR:-}"
KEEP=1
unset CHECK_LOG_DIR
if [ -z "$LOGS" ]; then
  KEEP=0
  LOGS="$(mktemp -d "${TMPDIR:-/tmp}/plugin-check.XXXXXX")" || exit 1
fi
mkdir -p "$LOGS" && LOGS="$(cd "$LOGS" && pwd)" || exit 1
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

# Keep the suites from leaving __pycache__ in the tree; UTF-8 for Windows Python.
export PYTHONDONTWRITEBYTECODE=1 PYTHONUTF8=1

FAILED=0
PIDS=()
report() { printf '%-5s %-26s %s\n' "$1" "$2" "$3"; }
plain() { sed $'s/\033\\[[0-9;]*m//g; s/\r$//' "$1"; }

names=()
if [ $# -gt 0 ]; then
  for n in "$@"; do
    if [ ! -f "plugins/$n/tests/run-tests.sh" ]; then
      echo "check.sh: no suite at plugins/$n/tests/run-tests.sh" >&2
      [ "$KEEP" = 1 ] || rm -rf "$LOGS"
      exit 2
    fi
    names+=("$n")
  done
else
  for s in plugins/*/tests/run-tests.sh; do
    [ -f "$s" ] || continue
    s="${s#plugins/}"
    names+=("${s%%/*}")
  done
fi

stop() {
  trap - INT TERM
  [ "${#PIDS[@]}" -eq 0 ] || kill "${PIDS[@]}" 2>/dev/null
  wait
  echo "check.sh: interrupted, logs in $LOGS" >&2
  exit 130
}
trap stop INT TERM

# --- manifests ---------------------------------------------------------------
# The first Python 3 that really runs: Windows' python3 can be the Store stub.
PY=""
for c in python3 python "py -3"; do
  if $c -c 'import sys; sys.exit(sys.version_info[0] != 3)' >/dev/null 2>&1; then
    PY="$c"
    break
  fi
done

check_manifests() {
  if [ -z "$PY" ]; then
    echo "no Python 3 found to parse the manifests with"
    return 1
  fi
  # shellcheck disable=SC2086 # $PY may be "py -3"
  $PY - <<'PY'
import glob, json, os, sys

errors = []
parsed = {}
files = [".claude-plugin/marketplace.json"]
for pattern in (".claude-plugin/*.json", "hooks/*.json", ".mcp.json"):
    files += glob.glob("plugins/*/" + pattern)
for path in sorted(p.replace(os.sep, "/") for p in files):
    try:
        with open(path, encoding="utf-8") as f:
            parsed[path] = json.load(f)
    except (OSError, ValueError) as e:
        errors.append("%s: %s" % (path, e))

market = parsed.get(".claude-plugin/marketplace.json")
if market is not None:
    listed = set()
    try:
        for plugin in market["plugins"]:
            source = plugin["source"]
            if not isinstance(source, str):
                continue  # hosted in another repo
            path = os.path.normpath(source).replace(os.sep, "/")
            listed.add(path)
            if not os.path.isdir(path):
                errors.append("marketplace.json lists %s, but %s does not exist" % (plugin["name"], source))
            elif not os.path.isfile(path + "/.claude-plugin/plugin.json"):
                errors.append("%s has no .claude-plugin/plugin.json" % path)
    except (KeyError, TypeError) as e:
        errors.append("marketplace.json: unexpected structure (%s: %s)" % (type(e).__name__, e))
    else:
        for path in sorted(glob.glob("plugins/*/")):
            path = path.replace(os.sep, "/").rstrip("/")
            if path not in listed:
                errors.append("%s is not listed in marketplace.json" % path)

for e in errors:
    print(e)
if not errors:
    print("%d files parse, marketplace.json matches plugins/" % len(parsed))
sys.exit(bool(errors))
PY
}

# --- background jobs ---------------------------------------------------------
# Each leaves <name>.log and, only if it ran to its end, <name>.result
# holding "<exit code> <seconds>".
validate_all() {
  local d out rc=0
  for d in "$@"; do
    if out="$(claude plugin validate --strict "$d" 2>&1)"; then
      echo "  PASS $d"
    else
      rc=1
      echo "  FAIL $d"
      printf '%s\n' "$out" | sed '/^$/d; s/^/       /'
    fi
  done
  return "$rc"
}

start() { # start <name> <command...>
  local name="$1"
  shift
  rm -f "$LOGS/$name.log" "$LOGS/$name.result"
  (
    child=""
    trap '[ -z "$child" ] || kill "$child" 2>/dev/null; exit 143' TERM
    t0=$SECONDS
    "$@" >"$LOGS/$name.log" 2>&1 </dev/null &
    child=$!
    wait "$child"
    echo "$? $((SECONDS - t0))" >"$LOGS/$name.result"
  ) &
  PIDS+=("$!")
}

show_failure() { # the failing check lines, or the end of the log if there are none
  local lines
  # A FAIL line, and the detail line the suites indent below it.
  lines="$(plain "$LOGS/$1.log" | awk '
    /^ *FAIL / { print "      " substr($0, 1, 300); detail = 1; next }
    detail && /^       / { print "      " substr($0, 1, 300) }
    { detail = 0 }')"
  if [ -z "$lines" ]; then
    lines="$(plain "$LOGS/$1.log" | tail -n 15 | cut -c1-300 | sed 's/^/        | /')"
  fi
  [ -z "$lines" ] || printf '%s\n' "$lines"
}

finish() { # finish <name> <label> <needs a summary line: 0|1>
  local rc="" secs="?" summary="" why=""
  [ ! -f "$LOGS/$1.result" ] || read -r rc secs <"$LOGS/$1.result"
  if [ "$3" = 1 ]; then
    summary="$(plain "$LOGS/$1.log" | grep -E '^(passed: *[0-9]+ +failed: *[0-9]+|[0-9]+ passed, [0-9]+ failed)' | tail -n 1)"
    [ -n "$summary" ] || why="no summary line, the suite did not finish"
  fi
  if [ "$rc" = 0 ] && [ -z "$why" ]; then
    report PASS "$2" "${secs}s${summary:+  $summary}"
    return
  fi
  FAILED=$((FAILED + 1))
  report FAIL "$2" "${secs}s  exit ${rc:-unknown}${summary:+, $summary}${why:+, $why}"
  echo "      log: $LOGS/$1.log"
  show_failure "$1"
}

if [ "${#names[@]}" -gt 0 ]; then
  for n in "${names[@]}"; do
    start "$n" "$BASH" "plugins/$n/tests/run-tests.sh"
  done
fi

VALIDATE=0
if command -v claude >/dev/null 2>&1; then
  VALIDATE=1
  targets=(.)
  if [ $# -gt 0 ]; then
    for n in "${names[@]}"; do targets+=("plugins/$n"); done
  else
    for d in plugins/*/; do targets+=("${d%/}"); done
  fi
  start _validate validate_all "${targets[@]}"
fi

manifests="$(check_manifests 2>&1 | tr -d '\r'; exit "${PIPESTATUS[0]}")"
manifests_rc=$?

wait

# --- results -----------------------------------------------------------------
if [ "$manifests_rc" -eq 0 ]; then
  report PASS manifests "$manifests"
else
  FAILED=$((FAILED + 1))
  report FAIL manifests ""
  printf '%s\n' "$manifests" | sed 's/^/        /'
fi

if [ "$VALIDATE" = 1 ]; then
  finish _validate "claude plugin validate" 0
else
  report SKIP "claude plugin validate" "claude is not on PATH"
fi

if [ "${#names[@]}" -eq 0 ]; then
  FAILED=$((FAILED + 1))
  report FAIL suites "no plugins/*/tests/run-tests.sh found"
else
  for n in "${names[@]}"; do finish "$n" "$n" 1; done
fi

echo
if [ "$FAILED" -gt 0 ]; then
  echo "FAILED: $FAILED of the checks above (${SECONDS}s), logs in $LOGS"
  exit 1
fi
echo "All checks passed (${SECONDS}s)"
[ "$KEEP" = 1 ] || rm -rf "$LOGS"
