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

# --- Commands in ~/.local/bin
mkdir -p "$HOME/.local/bin"
for n in nominal ds miku nominal-here nominal-fast nominal-usage nominal-mcp nominal-update nominal-claude nominal-claude-api nominal-agent; do
  ln -sfn "$bin/nominal" "$HOME/.local/bin/$n"
done
if [ -e "$bin/nominal-setup" ]; then ln -sfn "$bin/nominal-setup" "$HOME/.local/bin/nominal-setup"; fi
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo '  ~/.local/bin is not in your PATH. Add it, then open a new terminal.' ;; esac
# Older installs loaded nominal.sh from the shell's rc files
for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
  if [ -f "$rc" ] && grep -q '/nominal\.sh' "$rc"; then
    cp "$rc" "$rc.before-nominal-2"
    sed -i '\#^ *\(source\|\.\) .*/nominal\.sh"\{0,1\} *$#d' "$rc"
  fi
done

# --- Konsole profile and launcher
mkdir -p "$data/konsole" "$data/applications"
rm -f "$data/konsole/NominalNight.colorscheme" # until 2.0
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
