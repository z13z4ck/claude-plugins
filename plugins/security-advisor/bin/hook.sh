#!/usr/bin/env bash
# Thin wrapper so hooks.json has one entry point and a missing python3 never
# surfaces as a hook error: without python3 every hook is a silent no-op.
set -u

# `confirmed` is a gate, not a hook: without python3 it must fail closed.
nopython() {
  if [ "${1:-}" = confirmed ]; then
    echo "NOT-CONFIRMED python3 not found"
    exit 1
  fi
  exit 0
}
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Windows (Git Bash): `python3` is usually the Microsoft Store stub, which is on
# PATH but exits 49 without running anything, and python.org installs ship only
# python.exe / py.exe. Probe for an interpreter that actually runs. Elsewhere
# keep the zero-cost python3 lookup.
case "${OSTYPE:-}" in
  msys* | cygwin* | win*)
    PY=""
    for c in python3 python "py -3"; do
      if $c -c 'import sys; sys.exit(sys.version_info[0] != 3)' >/dev/null 2>&1; then
        PY="$c"
        break
      fi
    done
    [ -n "$PY" ] || nopython "$@"
    ;;
  *)
    command -v python3 >/dev/null 2>&1 || nopython "$@"
    PY=python3
    ;;
esac

# -I: isolated mode, so a PYTHONPATH or a json.py in the reviewed project cannot
# shadow the standard library and disable or impersonate the hooks.
# -X utf8: hook payloads and transcripts are UTF-8; Windows Python otherwise
# decodes pipes and files with the ANSI code page (-I ignores PYTHONUTF8).
exec $PY -I -X utf8 "$DIR/security_hooks.py" "$@"
