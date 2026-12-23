# What nominal uses from others

## The agent

**[maki](https://github.com/tontinton/maki)** 0.8.1, MIT License, Copyright (c) 2026 Tony Solomonik.
nominal downloads the official release and checks its checksum. In the installed copy it changes the name in the visible
texts to "miku", nothing else. The Mistral code in
`maki/lua/nominal/providers.lua` takes its handling of reasoning from maki's own Mistral plugin.

## Looks

- **Font:** [JetBrainsMono Nerd Font](https://github.com/ryanoasis/nerd-fonts) (SIL Open Font License).
  Not part of this repository. The installer downloads it.

## Rust libraries

Built into the programs. The full list with versions is in `Cargo.lock`.

| Library | Used for | License |
|---|---|---|
| [eframe / egui](https://github.com/emilk/egui) | the key window | MIT or Apache-2.0 |
| [windows-sys](https://github.com/microsoft/windows-rs) | Windows key store and system calls | MIT or Apache-2.0 |
| [serde_json](https://github.com/serde-rs/json) | JSON | MIT or Apache-2.0 |
| [sha2](https://github.com/RustCrypto/hashes) | checksums | MIT or Apache-2.0 |
| [toml_edit](https://github.com/toml-rs/toml) | editing `mcp.toml` | MIT or Apache-2.0 |
| [image](https://github.com/image-rs/image) | pictures in the file viewer | MIT or Apache-2.0 |

## Optional programs

Not part of nominal, with their own licenses and terms.

- **[REA](https://www.npmjs.com/package/rea-agents)** (`rea-agents` 6.10.1, MIT): reverse engineering. Installed if you
  have `npm`, and added as an MCP server.
- **[Mistral Vibe](https://github.com/mistralai/mistral-vibe)**: installed with [uv](https://github.com/astral-sh/uv), which the installer adds.
- **[yt-dlp](https://github.com/yt-dlp/yt-dlp)** and **pdftotext** (with Git for Windows, or
  [Poppler](https://poppler.freedesktop.org) on Linux and macOS): read videos and PDFs.
- **Claude Code** and the **Antigravity CLI**: used as helpers if you have them.
- **[Exa](https://exa.ai)**: the web search behind maki's search tool.
