#!/usr/bin/env bash
# Adds the files in the current folder to the release of $TAG, and their checksums to its sha256sums.txt. Windows, macOS
# and the phone app each do this when they are done, maybe at the same time: the branch release-lock-$TAG is the lock
# around sha256sums.txt, since only one of them can create it. FOLLOWS: the line of the notes that said they would follow.
set -euo pipefail
repo=$GITHUB_REPOSITORY
lock="release-lock-$TAG"
waited=0
until gh api -X POST "repos/$repo/git/refs" -f ref="refs/heads/$lock" -f sha="$GITHUB_SHA" > /dev/null 2>&1; do
  # one that died holding it gave it up long ago
  if [ "$waited" -ge 900 ]; then
    echo "the lock is held for 15 minutes: taken over"
    gh api -X DELETE "repos/$repo/git/refs/heads/$lock" || true
    waited=0
  fi
  sleep 5
  waited=$((waited + 5))
done
trap 'gh api -X DELETE "repos/$repo/git/refs/heads/$lock" > /dev/null' EXIT
gh release download "$TAG" -p sha256sums.txt --repo "$repo"
for f in *; do
  [ "$f" = sha256sums.txt ] && continue
  grep -v " $f\$" sha256sums.txt > rest || true
  sha256sum "$f" >> rest
  mv rest sha256sums.txt
done
gh release upload "$TAG" * --clobber --repo "$repo"
if [ -n "${FOLLOWS:-}" ]; then
  gh release view "$TAG" --json body --jq .body --repo "$repo" | grep -v "^$FOLLOWS" > ../notes.md
  gh release edit "$TAG" --notes-file ../notes.md --repo "$repo"
fi
