# What nominal uses from others

## The agent

**[maki](https://github.com/tontinton/maki)** 0.8.2, MIT License, Copyright (c) 2026 Tony Solomonik.
nominal uses its own build: the official source with the changes in [`patches/`](patches), built into every package
(`cargo xtask package`, on GitHub by [the release workflow](.github/workflows/packages.yml)). The license is in every package. In the installed copy the name in the visible
texts is "miku". The Mistral code in
`maki/lua/nominal/providers.lua` takes its handling of reasoning from maki's own Mistral plugin.

## Dictation

Built into nominal's maki ([`patches/maki-voice.patch`](patches)).

- **[rten](https://github.com/robertknight/rten)** (MIT or Apache-2.0, Copyright (c) Robert Knight) runs the model, with
  [rayon](https://github.com/rayon-rs/rayon) and [RustFFT](https://github.com/ejmahler/RustFFT) (both MIT or Apache-2.0).
- **The speech model** is not part of nominal. It is downloaded the first time you dictate, after asking:
  [Parakeet TDT 0.6b v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) by NVIDIA, in the
  [int8 ONNX form](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx) by istupakov, both under
  [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

## Looks

- **Font:** [JetBrainsMono Nerd Font](https://github.com/ryanoasis/nerd-fonts) (SIL Open Font License).
  Not part of this repository. The installer downloads it.
- **Logos of the model makers** (`desktop/nominal-icons.ttf`): the shapes are from [Lobe Icons](https://github.com/lobehub/lobe-icons),
  MIT License, Copyright (c) LobeHub. The logos are trademarks of their owners and only say whose model a worker runs on.
- **Light in Windows Terminal** (`desktop/glow.hlsl`): the mosaic follows [img-fx](https://image.jakubantalik.com), the liquid
  silver [metal-fx](https://metal.jakubantalik.com) and the light on the edges [border-beam](https://beam.jakubantalik.com),
  all MIT License, Copyright (c) 2026 Jakub Antalik. The simplex noise is from
  [webgl-noise](https://github.com/ashima/webgl-noise), MIT License, Copyright (C) 2011 Ashima Arts, Copyright (C) 2011-2016
  Stefan Gustavson. For both:

  > Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation
  > files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy,
  > modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
  > Software is furnished to do so, subject to the following conditions:
  >
  > The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
  >
  > THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
  > OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
  > LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
  > IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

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

## Phone app

`phone/` is built with [Flutter](https://flutter.dev) (BSD-3-Clause). The packages it uses are in `phone/pubspec.yaml`. It brings
[JetBrainsMono Nerd Font](https://github.com/ryanoasis/nerd-fonts) (SIL Open Font License, `phone/assets/fonts/OFL.txt`) and a copy
of `desktop/nominal-icons.ttf`. `nominal-remote` uses [qrcode](https://github.com/kennytm/qrcode-rust) (MIT or Apache-2.0) and
[if-addrs](https://github.com/messense/if-addrs) (MIT or BSD-3-Clause).

## Optional programs

Not part of nominal, with their own licenses and terms.

- **[REA](https://www.npmjs.com/package/rea-agents)** (`rea-agents` 6.10.1, MIT): reverse engineering. Installed if you
  have `npm`, and added as an MCP server.
- **[Mistral Vibe](https://github.com/mistralai/mistral-vibe)**: installed with [uv](https://github.com/astral-sh/uv), which the installer adds.
- **[yt-dlp](https://github.com/yt-dlp/yt-dlp)** and **pdftotext** (with Git for Windows, or
  [Poppler](https://poppler.freedesktop.org) on Linux and macOS): read videos and PDFs.
- **Claude Code** and the **Antigravity CLI**: used as helpers if you have them.
- **[Exa](https://exa.ai)**: the web search behind maki's search tool.
