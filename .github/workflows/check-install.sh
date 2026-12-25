#!/usr/bin/env bash
# For CI: builds nominal and maki and installs them into an empty home folder (cargo xtask install), then checks the
# result with "nominal doctor".
# Hands NOMINAL_MAKI and NOMINAL_BIN on to the following steps.
set -euo pipefail

home="${RUNNER_TEMP:-$(mktemp -d)}/nominal-home"
rm -rf "$home"
mkdir -p "$home"
# Rust stays where it is, everything else goes into the empty folder
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}"

if [ "${OS:-}" = Windows_NT ]; then
  CARGO_HOME="$(cygpath -w "$CARGO_HOME")" RUSTUP_HOME="$(cygpath -w "$RUSTUP_HOME")"
  w="$(cygpath -w "$home")"
  mkdir -p "$home/AppData/Roaming" "$home/AppData/Local"
  export NOMINAL_KEY_STORE="$w\\keys" USERPROFILE="$w" APPDATA="$w\\AppData\\Roaming" LOCALAPPDATA="$w\\AppData\\Local"
  cargo xtask install --no-desktop
  bin="$home/AppData/Local/nominal/bin" exe=.exe
else
  export HOME="$home" NOMINAL_KEY_STORE="$home/keys"
  unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME
  cargo xtask install --no-desktop
  bin="$home/.local/share/nominal/bin" exe=''
fi
nominal="$bin/nominal$exe"

"$nominal" help >/dev/null
"$nominal" mcp
"$nominal" agent list
"$nominal" compact

# A made-up key, so that doctor finds one. Nothing is sent anywhere.
# Konsole and Windows Terminal are missing here, so doctor's exit code says nothing: look at the lines.
report="$(MISTRAL_API_KEY_VIBE=not-a-real-key "$nominal" doctor || true)"
printf '%s\n' "$report"
plain="$(printf '%s\n' "$report" | sed $'s/\x1b\\[[0-9;]*m//g')"
for name in 'miku ' 'settings and plugins' 'API keys' 'setup window' 'git '; do
  if ! grep -qF "✓ $name" <<<"$plain"; then
    echo "doctor: '$name' is not ok" >&2
    exit 1
  fi
done

if [ -n "${GITHUB_ENV:-}" ]; then
  maki="$bin/maki$exe" built="$PWD/target/release/nominal$exe"
  if [ "${OS:-}" = Windows_NT ]; then maki="$(cygpath -w "$maki")" built="$(cygpath -w "$built")"; fi
  printf 'NOMINAL_MAKI=%s\nNOMINAL_BIN=%s\n' "$maki" "$built" >>"$GITHUB_ENV"
fi
