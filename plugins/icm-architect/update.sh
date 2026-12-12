#!/usr/bin/env bash
# Re-vendor the icm-architect skill from upstream at one commit, then re-apply our patches.
#
#   bash update.sh <40-character upstream commit>
#
# Clones upstream into a temp dir, checks out the commit, applies patches/NNNN-*.patch there in
# order, runs tests/run-tests.sh on the result, and only then replaces skills/icm-architect/ and
# rewrites patches/UPSTREAM (the commit and the blob id of every vendored upstream file). A patch
# that no longer applies, or a failing test, stops it with the skill left as it was.
# ICM_UPSTREAM overrides the repository (a URL or a local path; the tests use a local one).
set -euo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL="$PLUGIN/skills/icm-architect"
UPSTREAM="${ICM_UPSTREAM:-https://github.com/RinDig/icm-architect.git}"
PATHS=(SKILL.md LICENSE references assets scripts)
SHA="${1:-}"

die() {
  printf 'update.sh: %s\n' "$*" >&2
  exit 1
}

if ! [[ "$SHA" =~ ^[0-9a-f]{40}$ ]]; then
  echo "usage: bash update.sh <40-character upstream commit>" >&2
  exit 2
fi
if git -C "$SKILL" rev-parse --is-inside-work-tree >/dev/null 2>&1 &&
  [ -n "$(git -C "$SKILL" status --porcelain -- . 2>/dev/null)" ]; then
  die "skills/icm-architect has uncommitted changes; commit or discard them first (it is rebuilt from upstream plus patches/)"
fi

TMP="$(mktemp -d)"
# Never leave a second copy of the skill beside it, nor no skill if the swap was cut short.
trap 'rm -rf "$TMP" "$SKILL.new"; if [ -d "$SKILL" ]; then rm -rf "$SKILL.old"; elif [ -d "$SKILL.old" ]; then mv "$SKILL.old" "$SKILL"; fi' EXIT
git clone -q --no-checkout --config core.autocrlf=false "$UPSTREAM" "$TMP/src" || die "cannot clone $UPSTREAM"
git -C "$TMP/src" -c advice.detachedHead=false checkout -q "$SHA" 2>/dev/null || die "upstream has no commit $SHA"
for p in "${PATHS[@]}"; do
  [ -e "$TMP/src/$p" ] || die "upstream $SHA has no $p; the vendored layout changed"
done
if [ -n "$(cd "$TMP/src" && find "${PATHS[@]}" -type l)" ]; then
  die "upstream $SHA has symlinks under the vendored paths; refusing to vendor them"
fi

count=0
for patch in "$PLUGIN"/patches/[0-9][0-9][0-9][0-9]-*.patch; do
  [ -e "$patch" ] || continue
  if ! out="$(git -C "$TMP/src" apply "$patch" 2>&1)"; then
    die "$(basename "$patch") no longer applies to upstream $SHA:
$out
Nothing was changed. Refresh that patch against the new upstream, then run this again."
  fi
  count=$((count + 1))
done

mkdir "$TMP/build"
(cd "$TMP/src" && cp -R "${PATHS[@]}" "$TMP/build/")
if ! ICM_SKILL_DIR="$TMP/build" bash "$PLUGIN/tests/run-tests.sh" >"$TMP/tests.log" 2>&1; then
  grep -E 'FAIL|passed' "$TMP/tests.log" >&2 || cat "$TMP/tests.log" >&2
  die "tests fail on the rebuilt skill (above); nothing was changed"
fi

{
  echo "commit $SHA"
  git -C "$TMP/src" ls-tree -r "$SHA" -- "${PATHS[@]}"
} >"$TMP/UPSTREAM"
# Copy beside the skill first, so the swap itself is two renames.
rm -rf "$SKILL.new" "$SKILL.old"
cp -R "$TMP/build" "$SKILL.new"
if [ -d "$SKILL" ]; then mv "$SKILL" "$SKILL.old"; fi
mv "$SKILL.new" "$SKILL"
rm -rf "$SKILL.old"
mv "$TMP/UPSTREAM" "$PLUGIN/patches/UPSTREAM"
echo "updated skills/icm-architect to upstream $SHA plus $count patches; tests pass"
echo "next: put $SHA in README.md (Provenance) and bump version in .claude-plugin/plugin.json"
