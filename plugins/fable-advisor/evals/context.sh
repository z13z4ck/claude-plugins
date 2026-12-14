#!/bin/bash
# Build or check each case's review/ folder from git history.
# usage: bash plugins/fable-advisor/evals/context.sh build|check   (from the repo root)
# review/ = `git diff <base> <head>` as change.diff plus every file it touches at <head>;
# check also fails if any file holds the fix commit's version.
set -uo pipefail
mode=${1:-check}; here=$(cd "$(dirname "$0")" && pwd); rc=0
[ "$mode" = build ] || [ "$mode" = check ] || { echo "usage: context.sh build|check"; exit 2; }
# pinned so the committed bytes do not depend on local git config
gd() { git -c core.abbrev=7 -c diff.noprefix=false -c diff.mnemonicPrefix=false diff --no-ext-diff --no-color "$@"; }
while read -r name base head fix; do
  dir="$here/$name/review"
  for c in "$base" "$head" "$fix"; do
    git rev-parse -q --verify "$c^{commit}" >/dev/null || { echo "$name: commit $c not found"; rc=1; continue 2; }
  done
  if [ "$mode" = build ]; then
    rm -rf "$dir"; mkdir -p "$dir"
    gd "$base" "$head" >"$dir/change.diff"
    git diff --name-only "$base" "$head" | while read -r p; do
      mkdir -p "$dir/$(dirname "$p")"; git show "$head:$p" >"$dir/$p"
    done
  fi
  cmp -s <(gd "$base" "$head") "$dir/change.diff" || { echo "$name: change.diff differs"; rc=1; }
  want=$(git diff --name-only "$base" "$head" | sort)
  have=$(cd "$dir" && find . -type f ! -name change.diff | sed 's|^\./||' | sort)
  [ "$want" = "$have" ] || { echo "$name: file set differs"; rc=1; }
  for p in $want; do
    cmp -s <(git show "$head:$p") "$dir/$p" || { echo "$name: $p differs"; rc=1; }
  done
  for p in $(git diff --name-only "$fix^" "$fix"); do
    [ -f "$dir/$p" ] && cmp -s <(git show "$fix:$p") "$dir/$p" && { echo "$name: $p is the fixed version"; rc=1; }
  done
done <<'CASES'
review-replay-1-audit-fixes 64a2979 ece0e23 96418f4
review-replay-2-audit-followups 64a2979 91e02c6 a0c1061
review-replay-3-same-tier-gates 881bc8d 0678edd b4729a1
review-replay-4-env-zero 507497c 9265bca 2299e13
review-replay-5-docs-block-v2 38fcc83 a9fb0a8 9abb315
CASES
echo "context $mode rc=$rc"
exit $rc
