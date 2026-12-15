#!/usr/bin/env bash
# crew-gate.sh: the orchestrator's DONE gate.
#
# A worker's DONE says its checks passed; this script finds out. It re-runs
# the brief's full verify command at the branch's committed head and prints
# exactly one line on stdout:
#
#   GATE: PASS <branch> @ <short>: exit 0 in 41s; files changed vs <base>: 5; log <log>
#   GATE: FAIL <branch> @ <short>: <why>; files changed vs <base>: 5; log <log>[; last failure line: <line>]
#
# <why> is "exit <n> in <s>s", "timed out after <s>s", "uncommitted changes"
# (the command is not run), "worktree not at branch head" (not run),
# "no such branch" or "no such base <base>". Exit 0 on PASS, 1 on FAIL,
# 2 on a usage error (one "GATE: USAGE: ..." line).
#
# Usage, from any checkout of the repository:
#   bash crew-gate.sh --branch <branch> --base <base> [--timeout <secs>]
#        [--on-base] [--repo <dir>] -- <full verify command>
#
# Where it runs: the worktree that has <branch> checked out (the worker's),
# which must be clean (untracked files that are not ignored count) and at the
# branch head. With no such worktree it makes a temporary detached checkout
# of the branch head under ${TMPDIR:-/tmp}/crew-gate/, runs there, removes it
# after, and says "(fresh checkout)": dependencies the worker installed are
# not there. --on-base runs the command at the branch's fork point from <base>
# (git merge-base) instead, always in a fresh checkout, to confirm a failure
# was already there before the branch.
#
# The one argument after -- (quote it; join several commands with && inside
# it) is run by `bash -c`, from the
# checkout's root, with stdin closed. Its output (stdout and stderr) is
# appended to <log> (${CREW_GATE_LOG_ROOT:-/tmp/crew}/<slug>/crew-gate.log,
# <slug> being the branch without crew/) under one line
# "### crew-gate: @ <short> :: <command>"; none of it reaches stdout.
#
# Timeout (default 600s): `timeout`, else `gtimeout`, else a background job
# and a watchdog (CREW_GATE_NO_TIMEOUT_CMD=1 forces the last, for tests).
#
# Bash and git only, no jq or Python, like session-start.sh.
set -u

usage() {
  printf 'GATE: USAGE: %s (crew-gate.sh --branch <branch> --base <base> [--timeout <secs>] [--on-base] [--repo <dir>] -- \047<command>\047)\n' "$1"
  exit 2
}

branch=""
base=""
secs=600
on_base=0
repo="."
have_cmd=0
while [ $# -gt 0 ]; do
  case "$1" in
    --branch) [ $# -ge 2 ] || usage "--branch needs a value"; branch="$2"; shift 2 ;;
    --base) [ $# -ge 2 ] || usage "--base needs a value"; base="$2"; shift 2 ;;
    --timeout) [ $# -ge 2 ] || usage "--timeout needs a value"; secs="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || usage "--repo needs a value"; repo="$2"; shift 2 ;;
    --on-base) on_base=1; shift ;;
    --) shift; have_cmd=1; break ;;
    *) usage "unknown argument: $1" ;;
  esac
done
[ -n "$branch" ] || usage "--branch is required"
[ -n "$base" ] || usage "--base is required"
[ "$have_cmd" = 1 ] && [ $# -gt 0 ] || usage "no command after --"
# One argument only: an unquoted `-- a && b` would have been split by the
# caller's shell, the gate running only `a` and the shell then running `b`.
[ $# -eq 1 ] || usage "quote the command as one argument after -- (got $# arguments)"
cmd="$1"
[ -n "$cmd" ] || usage "no command after --"
case "$secs" in
  '' | *[!0-9]*) usage "--timeout must be a whole number of seconds" ;;
esac
[ "$secs" -gt 0 ] || usage "--timeout must be over 0"
git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || usage "not inside a git repository: $repo"

slug="${branch#crew/}"
slug="$(printf '%s' "$slug" | tr '/ ' '--')"
logdir="${CREW_GATE_LOG_ROOT:-/tmp/crew}/$slug"
log="$logdir/crew-gate.log"

say() {
  printf '%s\n' "$1"
}

branch_sha="$(git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch^{commit}" 2>/dev/null)"
if [ -z "$branch_sha" ]; then
  say "GATE: FAIL $branch: no such branch"
  exit 1
fi
branch_short="$(git -C "$repo" rev-parse --short "$branch_sha" 2>/dev/null)"
base_sha="$(git -C "$repo" rev-parse --verify --quiet "$base^{commit}" 2>/dev/null)"
if [ -z "$base_sha" ]; then
  say "GATE: FAIL $branch @ $branch_short: no such base $base"
  exit 1
fi
count="$(git -C "$repo" diff --name-only "$base...$branch_sha" 2>/dev/null | wc -l | tr -d ' ')"

if [ "$on_base" = 1 ]; then
  sha="$(git -C "$repo" merge-base "$base_sha" "$branch_sha" 2>/dev/null)"
  [ -n "$sha" ] || sha="$base_sha"
  label="$base (base of $branch) @ $(git -C "$repo" rev-parse --short "$sha" 2>/dev/null)"
  files=""
else
  sha="$branch_sha"
  label="$branch @ $branch_short"
  files="; files changed vs $base: $count"
fi
short="$(git -C "$repo" rev-parse --short "$sha" 2>/dev/null)"

log_header() {
  mkdir -p "$logdir" 2>/dev/null
  printf '### crew-gate: @ %s :: %s\n' "$short" "$cmd" >>"$log" 2>/dev/null
}

# The worktree that has the branch checked out, if any (never for --on-base).
wt=""
if [ "$on_base" = 0 ]; then
  cur=""
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) cur="${line#worktree }" ;;
      "branch refs/heads/$branch") [ -d "$cur" ] && wt="$cur" ;;
    esac
  done <<EOF
$(git -C "$repo" worktree list --porcelain 2>/dev/null)
EOF
fi

fresh=""
pid=""
wpid=""
cleanup() {
  # A gate stopped mid-run takes the command's process group with it.
  if [ -n "$pid" ]; then
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
  fi
  if [ -n "$wpid" ]; then
    kill -KILL -- "-$wpid" 2>/dev/null || kill -KILL "$wpid" 2>/dev/null
  fi
  if [ -n "$fresh" ]; then
    git -C "$repo" worktree remove --force "$fresh" >/dev/null 2>&1
    rm -rf "$fresh" 2>/dev/null
    git -C "$repo" worktree prune >/dev/null 2>&1
  fi
  [ -n "${out:-}" ] && rm -f "$out" 2>/dev/null
  [ -n "${flag:-}" ] && rm -f "$flag" 2>/dev/null
  return 0
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

where=""
if [ -n "$wt" ]; then
  if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
    log_header
    { printf 'not run: uncommitted changes in %s\n' "$wt"; git -C "$wt" status --short 2>&1; } >>"$log" 2>/dev/null
    say "GATE: FAIL $label: uncommitted changes$files; log $log"
    exit 1
  fi
  if [ "$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null)" != "$branch_sha" ]; then
    log_header
    printf 'not run: worktree %s is not at the branch head %s\n' "$wt" "$short" >>"$log" 2>/dev/null
    say "GATE: FAIL $label: worktree not at branch head$files; log $log"
    exit 1
  fi
  dir="$wt"
else
  tmp="${TMPDIR:-/tmp}"
  tmp="${tmp%/}"
  mkdir -p "$tmp/crew-gate" 2>/dev/null
  fresh="$tmp/crew-gate/$slug-$short-$$"
  if ! git -C "$repo" worktree add --detach "$fresh" "$sha" >/dev/null 2>&1; then
    rm -rf "$fresh" 2>/dev/null
    fresh=""
    say "GATE: FAIL $label: could not create a fresh checkout$files"
    exit 1
  fi
  dir="$fresh"
  where=" (fresh checkout)"
fi

out="$(mktemp "${TMPDIR:-/tmp}/crew-gate-out.XXXXXX" 2>/dev/null)" || out="${TMPDIR:-/tmp}/crew-gate-out.$$"
flag="$out.timedout"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

tool=""
if [ -z "${CREW_GATE_NO_TIMEOUT_CMD:-}" ]; then
  # Probe it: Windows' own timeout.exe takes other arguments.
  for t in timeout gtimeout; do
    if command -v "$t" >/dev/null 2>&1 && "$t" -k 1 5 true </dev/null >/dev/null 2>&1; then
      tool="$t"
      break
    fi
  done
fi

start=$SECONDS
timed_out=0
if [ -n "$tool" ]; then
  # In the background so a TERM to the gate is handled at once (wait is
  # interruptible, a foreground child is not); job control gives it its own
  # process group for cleanup.
  set -m
  (cd "$dir" && exec "$tool" -k 10 "$secs" bash -c "$cmd") </dev/null >"$out" 2>&1 &
  pid=$!
  wait "$pid" 2>/dev/null
  rc=$?
  # The tool stops once its own child dies; sweep the group for descendants
  # that ignored TERM (or a stopped job) before the checkout goes.
  kill -KILL -- "-$pid" 2>/dev/null
  pid=""
  set +m
  elapsed=$((SECONDS - start))
  case "$rc" in
    124) timed_out=1 ;;
    137 | 143) [ "$elapsed" -ge "$secs" ] && timed_out=1 ;;
  esac
else
  # Job control puts the command and the watchdog in their own process
  # groups, so a kill reaches every process the command started.
  set -m
  (cd "$dir" && exec bash -c "$cmd") </dev/null >"$out" 2>&1 &
  pid=$!
  (
    sleep "$secs"
    : >"$flag"
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
    sleep 10
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null
  ) >/dev/null 2>&1 &
  wpid=$!
  wait "$pid" 2>/dev/null
  rc=$?
  # Sweep the command's group: a descendant that ignored TERM after a
  # timeout, or a stopped job, goes before the checkout does.
  kill -KILL -- "-$pid" 2>/dev/null
  kill -TERM -- "-$wpid" 2>/dev/null || kill -TERM "$wpid" 2>/dev/null
  wait "$wpid" 2>/dev/null
  pid=""
  wpid=""
  set +m
  elapsed=$((SECONDS - start))
  [ -e "$flag" ] && timed_out=1
fi

log_header
cat "$out" >>"$log" 2>/dev/null

# The last line that looks like a failure (a "0 failed" summary does not),
# colour codes and CRs stripped, trimmed to 200 characters; else the last
# non-blank line. LC_ALL=C: BSD sed stops on invalid UTF-8 otherwise.
esc="$(printf '\033')"
clean() {
  LC_ALL=C sed "s/$esc\\[[0-9;?]*[A-Za-z]//g" "$out" 2>/dev/null | LC_ALL=C tr -d '\r'
}
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s:0:200}"
}
detail=""
if [ "$timed_out" = 1 ] || [ "$rc" -ne 0 ]; then
  fl="$(clean | LC_ALL=C grep -E 'FAIL|Error|ERROR|error:|failed' | LC_ALL=C grep -vE '(^|[^0-9])0 failed' | tail -n 1)"
  if [ -n "$fl" ]; then
    detail="; last failure line: $(trim "$fl")"
  else
    fl="$(clean | LC_ALL=C grep -v '^[[:space:]]*$' | tail -n 1)"
    [ -n "$fl" ] && detail="; last output line: $(trim "$fl")"
  fi
fi

if [ "$timed_out" = 1 ]; then
  say "GATE: FAIL $label$where: timed out after ${secs}s$files; log $log$detail"
  exit 1
fi
if [ "$rc" -eq 0 ]; then
  say "GATE: PASS $label$where: exit 0 in ${elapsed}s$files; log $log"
  exit 0
fi
say "GATE: FAIL $label$where: exit $rc in ${elapsed}s$files; log $log$detail"
exit 1
