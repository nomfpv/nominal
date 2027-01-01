#!/usr/bin/env bash
# Adds the files in the current folder to the release of $TAG, with their checksums in its sha256sums.txt. Windows, macOS
# and the phone app each do this when they are done, maybe at the same time. So sha256sums.txt is made anew from the
# checksums GitHub keeps of every file of the release, again and again until it is what the release holds: a job that
# wrote it from a list without the files of another one sees that and writes it once more. The line of the notes that
# said these files would follow (FOLLOWS) goes the same way.
set -euo pipefail
repo=$GITHUB_REPOSITORY
gh release upload "$TAG" * --clobber --repo "$repo"
work=$(mktemp -d)
same=0
for _ in $(seq 60); do
  gh api "repos/$repo/releases/tags/$TAG" > "$work/release.json"
  jq -r '.assets[] | select(.name != "sha256sums.txt") | "\(.digest | ltrimstr("sha256:"))  \(.name)"' "$work/release.json" |
    sort -k2 > "$work/sha256sums.txt"
  # every file has its checksum: GitHub gives it once the upload is done
  if grep -q '^null ' "$work/sha256sums.txt"; then
    sleep 5
    continue
  fi
  body=$(jq -r .body "$work/release.json")
  notes=$body
  if [ -n "${FOLLOWS:-}" ]; then
    notes=$(grep -v "^$FOLLOWS" <<< "$body" || true)
  fi
  now=$(gh release download "$TAG" -p sha256sums.txt -O - --repo "$repo" 2> /dev/null || true)
  if [ "$now" = "$(cat "$work/sha256sums.txt")" ] && [ "$notes" = "$body" ]; then
    same=$((same + 1))
    [ "$same" -ge 2 ] && exit 0
  else
    same=0
    [ "$now" = "$(cat "$work/sha256sums.txt")" ] || gh release upload "$TAG" "$work/sha256sums.txt" --clobber --repo "$repo"
    [ "$notes" = "$body" ] || gh release edit "$TAG" --notes "$notes" --repo "$repo"
  fi
  sleep 10
done
echo "sha256sums.txt and the notes did not come to rest" >&2
exit 1
