#!/usr/bin/env bash
# threat-crew SessionStart hook: in a case repo with THREAT_CREW=on, put the
# orchestrator's core policy and the pre-engagement checks in context.
#
# Claude Code caps plain hook stdout at 10,000 characters (longer output is
# saved to a file and only a 2,000-character preview reaches context), so this
# prints a compact core policy (under 5 KB), the short health check and the
# absolute path of the full policy, which the core tells the orchestrator to
# Read before its first dispatch; tests/run-tests.sh keeps the whole output
# under 8,000 bytes.
#
#   THREAT_CREW not on    nothing (the guard hooks still run in every session)
#   not a git work tree   one line: inactive here
#   FEATURE_CREW on too   a warning line first (no co-activation logic)
#   otherwise             root line, health (python3 health.py --session-start,
#                         or a "python3 missing: dispatch nothing" line), the
#                         core policy, the full policy path
# Bash only (no jq, no python of its own).
set -u

on() { # on <value>: true as tc_common.truthy has it (blanks trimmed, any letter case)
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  case "$v" in 1 | [oO][nN] | [tT][rR][uU][eE] | [yY][eE][sS]) return 0 ;; esac
  return 1
}
on "${THREAT_CREW:-}" || exit 0

ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CORE="$ROOT/policy/orchestrator-core.md"
POLICY="$ROOT/policy/orchestrator.md"

input="$(cat 2>/dev/null || true)"
dir="$(printf '%s' "$input" | grep -o '"cwd"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 |
  sed 's/^"cwd"[[:space:]]*:[[:space:]]*"//; s/"$//; s/\\\\/\\/g')"
[ -n "$dir" ] && [ -d "$dir" ] || dir="${CLAUDE_PROJECT_DIR:-$PWD}"

if on "${FEATURE_CREW:-}"; then
  echo "[threat-crew] WARNING: FEATURE_CREW is also on in this session. The two orchestrators do not coordinate: set FEATURE_CREW=off in this case repo (/threat-crew:init does) and dispatch only threat-crew analysts here."
fi

if ! command -v git >/dev/null 2>&1 ||
  [ "$(git -C "$dir" rev-parse --is-inside-work-tree 2>/dev/null)" != true ]; then
  echo "[threat-crew] Inactive here: this folder is not a git work tree. Case work lives in a private case repo; do not dispatch threat-crew analysts."
  exit 0
fi
for f in "$CORE" "$POLICY"; do
  if [ ! -f "$f" ]; then
    echo "[threat-crew] Policy file missing ($f): dispatch nothing this session."
    exit 0
  fi
done

printf 'threat-crew root (for its bin/ scripts): %s\n' "$ROOT"
t=""
command -v timeout >/dev/null 2>&1 && t="timeout 20"
# shellcheck disable=SC2086 # $t is a command prefix or empty
if health="$(cd "$dir" && $t python3 -I "$ROOT/bin/health.py" --session-start 2>&1)"; then
  :
fi
if [ -z "$health" ] || ! printf '%s' "$health" | grep -q '^HEALTH: '; then
  health="HEALTH: FAIL (python3 3.9+ missing or the checks did not finish): the guard denies analyst calls and the gate fails; dispatch nothing until /threat-crew:health passes"
fi
shown="$(printf '%s' "$health" | head -c 2600)"
if [ "$shown" != "$health" ]; then # the verdict is the last line: never cut it off
  shown="$shown
[... cut at 2,600 bytes: /threat-crew:health prints every check]
$(printf '%s\n' "$health" | grep '^HEALTH: ' | tail -1)"
fi
printf '\n## Pre-engagement checks\n%s\n\n' "$shown"
cat "$CORE"
printf '%s\n' "$POLICY"
exit 0
