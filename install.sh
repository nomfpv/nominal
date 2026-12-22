#!/usr/bin/env bash
# Installs nominal on Linux (Fedora, CachyOS/Arch and others).
#   ./install.sh [--no-desktop]
# It only gets the two programs. "nominal install" does the rest.
# Running it again is fine; "nominal update" does exactly that.
set -euo pipefail

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
desktop=1
options=()
for arg in "$@"; do
  case "$arg" in
    --no-desktop) desktop=0; options+=(--no-desktop) ;;
    -h | --help) echo 'usage: ./install.sh [--no-desktop]'; exit 0 ;;
    *) echo "unknown option: $arg (usage: ./install.sh [--no-desktop])" >&2; exit 2 ;;
  esac
done

step() { printf '\033[36m==>\033[0m %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
die() { printf '\n%s\n' "$*" >&2; exit 1; }

# The packages the build needs, for this system
packages() {
  if have dnf; then echo '  sudo dnf install gcc git curl tar'
  elif have pacman; then echo '  sudo pacman -S --needed base-devel git curl tar'
  elif have apt; then echo '  sudo apt install build-essential git curl tar'
  else echo '  install a C compiler, git, curl and tar with your package manager'; fi
}
rustup_help() {
  echo "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"
}

for tool in curl tar; do
  have "$tool" || die "$tool is missing. Install the packages:
$(packages)"
done

[ -d "$HOME/.cargo/bin" ] && PATH="$PATH:$HOME/.cargo/bin"
tmp=''
trap '[ -z "$tmp" ] || rm -rf -- "$tmp"' EXIT

if [ -x "$repo/nominal" ]; then
  built="$repo" # a downloaded release: the programs are next to this file
elif have cargo; then
  options+=(--source "$repo")
  have cc || die "A C compiler is missing (needed to build). Install the packages:
$(packages)"
  step 'Building nominal (the first time takes a few minutes)'
  cargo build --quiet --release --locked --manifest-path "$repo/Cargo.toml" --target-dir "$repo/target" ||
    die 'The build failed, see above. If Rust is too old, run: rustup update'
  built="$repo/target/release"
else
  [ "$(uname -m)" = x86_64 ] || die "There is no ready-made nominal for $(uname -m). Build it with Rust:
$(rustup_help)"
  step 'Downloading the newest nominal release (with Rust installed it would be built here)'
  tmp="$(mktemp -d)"
  file='nominal-linux-x86_64.tar.gz'
  for f in "$file" sha256sums.txt; do
    curl -fL --proto '=https' --progress-bar -o "$tmp/$f" "https://github.com/nomfpv/nominal-maki/releases/latest/download/$f" ||
      die 'The download failed. Are you online?'
  done
  (cd "$tmp" && grep -E " \*?$file\$" sha256sums.txt | sha256sum -c - >/dev/null) ||
    die 'The download has the wrong checksum, so nothing was installed.'
  built="$tmp/x"
  mkdir -p "$built"
  tar -xzf "$tmp/$file" -C "$built"
fi

step 'Installing'
"$built/nominal" install "${options[@]}"

# No key yet: open the window for it
nominal="${XDG_DATA_HOME:-$HOME/.local/share}/nominal/bin/nominal"
if [ "$desktop" = 1 ] && [ -z "${SSH_CONNECTION:-}${SSH_TTY:-}" ] && [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
  keys="$("$nominal" key)"
  if ! grep -qv 'missing$' <<<"$keys"; then
    step 'No API key stored yet: opening the setup window'
    "$nominal" setup || echo "The window did not open. Add a key with: $nominal key set vibe"
  fi
fi
