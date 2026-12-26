#!/bin/sh
# Installs the newest nominal release for you alone, without a package and without sudo:
#   curl -fsSL https://raw.githubusercontent.com/nomfpv/nominal/main/install.sh | sh
# It downloads the programs, checks their checksum and lets `nominal install` put them in your home
# folder. From then on `nominal update` takes the next release by itself.
set -eu

FROM="https://github.com/nomfpv/nominal/releases/latest/download"

say() { printf '%s\n' "$*"; }
fail() { say "nominal: $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

main() {
    have curl || fail "curl is missing"
    have tar || fail "tar is missing"
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64) file=nominal-linux-x86_64.tar.gz ;;
        Darwin-arm64) file=nominal-macos-aarch64.tar.gz ;;
        MINGW* | MSYS* | CYGWIN*) fail "on Windows, download and run $FROM/nominal-install-windows-x86_64.exe" ;;
        *) fail "there is no ready-made nominal for $(uname -s) on $(uname -m): build it yourself, see INSTALL.md" ;;
    esac

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT INT TERM

    curl -fsSL "$FROM/sha256sums.txt" -o "$tmp/sums" || fail "cannot reach the newest release"
    sum=$(grep -E "[ *]$file\$" "$tmp/sums" | cut -d ' ' -f 1)
    [ -n "$sum" ] || fail "the newest release has no $file yet (macOS comes a while after the others)"

    say "Downloading $file"
    curl -fL --progress-bar "$FROM/$file" -o "$tmp/$file"
    if have sha256sum; then got=$(sha256sum "$tmp/$file"); else got=$(shasum -a 256 "$tmp/$file"); fi
    [ "${got%% *}" = "$sum" ] || fail "the download has the wrong checksum, so nothing was installed"

    tar -xzf "$tmp/$file" -C "$tmp"
    "$tmp/nominal/nominal" install
}

main "$@"
