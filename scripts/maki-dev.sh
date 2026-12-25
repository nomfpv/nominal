#!/usr/bin/env bash
# Builds maki with nominal's patches for trying things out, fast after the first time.
#
#   scripts/maki-dev.sh            build, the binary is target/maki/target/fast/maki
#   scripts/maki-dev.sh install    build and install it with nominal (NOMINAL_MAKI_BUILT)
#   scripts/maki-dev.sh diff       what was changed by hand in target/maki, as a patch on top of patches/
#
# Change maki in target/maki and build with this script. The next run puts the tree back to the patches,
# so first keep a change as a patch of its own, applied after the others:
#   scripts/maki-dev.sh diff > patches/maki-zz-<name>.patch
#
# The tree in target/maki stays, so cargo keeps its cache. The patches go onto a clean copy next to it and only
# the files whose content changed are copied over: cargo then builds again only the crates that really changed.
# The profile "fast" is release without LTO and with incremental builds. Releases are still built by CI with
# release-lto (.github/workflows/maki.yml).
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
commit=$(sed -n 's/^ *MAKI_COMMIT: *//p' .github/workflows/maki.yml | tr -d "\"' ")
[ -n "$commit" ] || { echo "MAKI_COMMIT not found in .github/workflows/maki.yml" >&2; exit 1; }
src=target/maki-src
build=target/maki

if [ "${1:-}" = diff ]; then
  cd target
  diff -ruN --exclude=target --exclude=.git maki-src maki | sed 's|^--- maki-src/|--- a/|; s|^+++ maki/|+++ b/|' || true
  exit 0
fi

if [ "$(git -C "$src" rev-parse HEAD 2>/dev/null)" != "$commit" ]; then
  rm -rf "$src"
  git init -q "$src"
  git -C "$src" fetch -q --depth 1 https://github.com/tontinton/maki "$commit"
  git -C "$src" checkout -q FETCH_HEAD
fi
git -C "$src" checkout -q -- . && git -C "$src" clean -qfd
for p in patches/*.patch; do tr -d '\r' <"$p" | git -C "$src" apply -; done

mkdir -p "$build"
# -c: by content, so unchanged files keep their time and cargo its cache
rsync -rlc --delete --exclude /.git --exclude /target "$src/" "$build/"

cd "$build"
CARGO_PROFILE_FAST_INHERITS=release CARGO_PROFILE_FAST_LTO=false CARGO_PROFILE_FAST_INCREMENTAL=true \
  CARGO_PROFILE_FAST_CODEGEN_UNITS=256 \
  cargo build --profile fast --locked --bin maki
echo "$root/$build/target/fast/maki"

if [ "${1:-}" = install ]; then
  NOMINAL_MAKI_BUILT="$root/$build/target/fast/maki" cargo run -q --release --manifest-path "$root/Cargo.toml" -p nominal -- install
fi
