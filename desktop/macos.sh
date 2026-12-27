#!/usr/bin/env bash
# macOS part of "nominal install": commands and font. Runs with the old bash of macOS (3.2).
set -euo pipefail
bin="$1"
have() { command -v "$1" >/dev/null 2>&1; }

# macOS has a git that only asks to install the real one
git --version >/dev/null 2>&1 || echo '  Missing: git. Install with: xcode-select --install'

commands="nominal ds miku nominal-here nominal-fast nominal-usage nominal-mcp nominal-update nominal-claude nominal-claude-api nominal-agent nominal-setup nominal-remote"
if [ -f "$bin/packaged" ]; then
  # The .pkg has the commands in /usr/local/bin: links an older one put here go
  for n in $commands; do
    case "$(readlink "$HOME/.local/bin/$n" 2>/dev/null)" in "$bin"/*) rm -f "$HOME/.local/bin/$n" ;; esac
  done
else
  # --- Commands in ~/.local/bin
  mkdir -p "$HOME/.local/bin"
  for n in $commands; do
    case "$n" in
      nominal-setup | nominal-remote) if [ -e "$bin/$n" ]; then ln -sfn "$bin/$n" "$HOME/.local/bin/$n"; fi ;;
      *) ln -sfn "$bin/nominal" "$HOME/.local/bin/$n" ;;
    esac
  done
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) echo "  ~/.local/bin is not in your PATH. Add it, then open a new terminal:
    echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zprofile" ;;
  esac
fi

# --- Font
if [ -z "$(find "$HOME/Library/Fonts" /Library/Fonts -iname 'JetBrainsMono*Nerd*' 2>/dev/null)" ]; then
  echo '  downloading JetBrainsMono Nerd Font'
  tmp="$(mktemp -d)"
  if curl -fsSL --proto =https -o "$tmp/f.tar.xz" https://github.com/ryanoasis/nerd-fonts/releases/download/v3.4.0/JetBrainsMono.tar.xz; then
    mkdir -p "$HOME/Library/Fonts" "$tmp/x"
    tar -xJf "$tmp/f.tar.xz" -C "$tmp/x"
    cp "$tmp/x"/JetBrainsMonoNerdFont-*.ttf "$HOME/Library/Fonts/"
    echo '  To use it, choose "JetBrainsMono Nerd Font" in the settings of your terminal'
  else
    echo '  the font could not be downloaded, skipping it'
  fi
  rm -rf "$tmp"
fi

# --- Extras for those who have the tools, the same as in linux.sh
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
