#!/usr/bin/env bash
# Linux part of "nominal install": commands, Konsole profile, app launcher, font. For Fedora, CachyOS/Arch and others.
set -euo pipefail
bin="$1" dir="$2"
have() { command -v "$1" >/dev/null 2>&1; }
data="${XDG_DATA_HOME:-$HOME/.local/share}"

# --- What nominal needs, with the command for this system
need=()
have git || need+=(git)
have konsole || need+=(konsole)
have notify-send || need+=(notify-send)
if [ ${#need[@]} -gt 0 ]; then
  if have dnf; then how="sudo dnf install ${need[*]/notify-send/libnotify}"
  elif have pacman; then how="sudo pacman -S ${need[*]/notify-send/libnotify}"
  elif have apt; then how="sudo apt install ${need[*]/notify-send/libnotify-bin}"
  else how="your package manager"; fi
  echo "  Missing: ${need[*]}. Install with: $how"
fi

commands="nominal ds miku nominal-here nominal-fast nominal-usage nominal-mcp nominal-update nominal-claude nominal-claude-api nominal-agent nominal-setup nominal-remote"
# A package brings the commands, the Konsole profile and the launcher itself (xtask/src/install.rs).
# What older packages put here for this user goes, so that it doesn't stay after the package.
packaged=""
if [ -f "$bin/packaged" ]; then
  packaged=1
  for n in $commands; do
    case "$(readlink "$HOME/.local/bin/$n" 2>/dev/null)" in "$bin"/*) rm -f "$HOME/.local/bin/$n" ;; esac
  done
  if grep -qs "^Exec=\"$bin/nominal-setup\"" "$data/applications/nominal.desktop"; then rm -f "$data/applications/nominal.desktop"; fi
  if grep -qs "^Command=\"$bin/nominal\"" "$data/konsole/Nominal.profile"; then
    rm -f "$data/konsole/Nominal.profile" "$data/konsole/Nominal.colorscheme"
  fi
fi

# --- Commands in ~/.local/bin
if [ -z "$packaged" ]; then
  mkdir -p "$HOME/.local/bin"
  for n in $commands; do
    case "$n" in
      nominal-setup | nominal-remote) if [ -e "$bin/$n" ]; then ln -sfn "$bin/$n" "$HOME/.local/bin/$n"; fi ;;
      *) ln -sfn "$bin/nominal" "$HOME/.local/bin/$n" ;;
    esac
  done
  case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo '  ~/.local/bin is not in your PATH. Add it, then open a new terminal.' ;; esac
fi
# Older installs loaded nominal.sh from the shell's rc files
for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
  if [ -f "$rc" ] && grep -q '/nominal\.sh' "$rc"; then
    cp "$rc" "$rc.before-nominal-2"
    sed -i '\#^ *\(source\|\.\) .*/nominal\.sh"\{0,1\} *$#d' "$rc"
  fi
done

# --- Konsole profile and launcher
rm -f "$data/konsole/NominalNight.colorscheme" # until 2.0
if [ -z "$packaged" ]; then
mkdir -p "$data/konsole" "$data/applications"
cp "$dir/Nominal.colorscheme" "$dir/Nominal.profile" "$data/konsole/"
cat >"$data/applications/nominal.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Nominal
Comment=AI coding agent in the terminal
Exec=konsole --separate --profile Nominal
Icon=$dir/nominal.png
Terminal=false
Categories=Development;
Actions=setup;

[Desktop Action setup]
Name=API keys
Exec="$bin/nominal-setup"
EOF
fi

# --- Font
if ! fc-list 2>/dev/null | grep -i 'JetBrainsMono.*Nerd' >/dev/null; then
  if ! have xz; then
    echo '  the font comes as .tar.xz and xz is missing, skipping it'
  else
    echo '  downloading JetBrainsMono Nerd Font'
    tmp="$(mktemp -d)"
    if curl -fsSL --proto =https -o "$tmp/f.tar.xz" https://github.com/ryanoasis/nerd-fonts/releases/download/v3.4.0/JetBrainsMono.tar.xz &&
      mkdir -p "$tmp/x" && tar -xJf "$tmp/f.tar.xz" -C "$tmp/x"; then
      mkdir -p "$data/fonts/JetBrainsMonoNerdFont"
      cp "$tmp/x"/JetBrainsMonoNerdFont-*.ttf "$data/fonts/JetBrainsMonoNerdFont/"
      if have fc-cache; then fc-cache -f "$data/fonts/JetBrainsMonoNerdFont"; fi
    else
      echo '  the font could not be downloaded, skipping it'
    fi
    rm -rf "$tmp"
  fi
fi

# --- The logos of the model makers, a small font: Konsole takes it for the characters the normal font doesn't have
mark="$HOME/.nominal/icons"
if have fc-cache; then
  mkdir -p "$data/fonts" "$(dirname "$mark")"
  if ! cmp -s "$dir/nominal-icons.ttf" "$data/fonts/nominal-icons.ttf"; then
    cp "$dir/nominal-icons.ttf" "$data/fonts/nominal-icons.ttf"
    fc-cache -f "$data/fonts" >/dev/null 2>&1 || true
  fi
  echo on >"$mark"
else
  rm -f "$mark"
fi

# --- Extras for those who have the tools
if have npm && ! have rea; then
  echo '  installing REA (reverse engineering)'
  npm install -g --prefix "$HOME/.local" rea-agents@6.10.1 >/dev/null 2>&1 || true
fi
if ! have uv; then
  echo '  installing uv'
  curl -LsSf --proto =https https://astral.sh/uv/install.sh | sh >/dev/null 2>&1 || true
  PATH="$PATH:$HOME/.local/bin"
fi
if have uv && ! have vibe; then echo '  installing Mistral Vibe'; uv tool install --managed-python --python 3.13 mistral-vibe >/dev/null 2>&1 || true; fi
if have claude && [ -f "$bin/source" ]; then
  echo '  Claude Code plugin'
  { claude plugin marketplace add "$(cat "$bin/source")"; claude plugin marketplace update nominal
    claude plugin install nominal@nominal --scope user; claude plugin update nominal@nominal; } >/dev/null 2>&1 || true
fi
if have agy && [ -f "$bin/source" ]; then
  echo '  Antigravity plugin'
  agy plugin install "$(cat "$bin/source")/claude-plugin" >/dev/null 2>&1 || true
fi
