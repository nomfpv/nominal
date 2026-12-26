<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/hero-still.webp">
  <img src="docs/hero.webp" alt="nominal at work: the start screen, a question, the steps of the model with their results, the changed lines in red and green, and the answer. On the right its plan and the changed files" width="100%">
</picture>

<h3 align="center">A coding agent in your terminal, and you can follow every step it takes.</h3>

<p align="center">
  Claude, Gemini, Mistral, DeepSeek and GLM in one chat<br>
  <a href="#install"><b>Install</b></a> &nbsp;·&nbsp; <a href="#hands-on-the-keyboard">Keys</a> &nbsp;·&nbsp; <a href="INSTALL.md">Manual</a> &nbsp;·&nbsp; <a href="CHANGELOG.md">What's new</a>
</p>

Say what you want. Miku reads your files, changes them and runs the commands. What it says stands out, and every step hangs below
with its result and its time.

- **Your subscriptions work**: Claude, Google Antigravity and Mistral Vibe, or a plain API key. Switch in the middle of a chat with
  <kbd>Ctrl</kbd>+<kbd>L</kbd>.
- **Models on your own computer**: LM Studio and Ollama are [found by themselves](INSTALL.md#local-ai), without a key.
- **It knows your project from the first message**: a map and the places your question is about go along, so the model doesn't search
  for them step by step.
- **Say more while it works**: your message goes into the running work, nothing is interrupted.
- **Always informed**: folder, model, context and limits at the bottom, plan and changed files on the right.

## Install

```sh
# Linux (x86_64) and macOS (Apple silicon)
curl -fsSL https://raw.githubusercontent.com/nomfpv/nominal/main/install.sh | sh
```

```powershell
# Windows 10/11
irm https://raw.githubusercontent.com/nomfpv/nominal/main/install.ps1 | iex
```

Packages, updating and removing: [Get it running](#get-it-running).

## Workers you can walk into

<img src="docs/workers.webp" alt="three workers review a project. A click on the first one opens it in place of the chat, with its task, its steps and its report. A click on Main chat goes back" width="100%">

"Let three workers review this", and they start. Click one and it opens where the chat was. <kbd>Tab</kbd> goes to the next,
<kbd>Esc</kbd> goes back, and the work goes on all the time. They can come from other providers too: "let Gemini check what Claude wrote".

## It checks its own work

<img src="docs/check.webp" alt="the model says it is done, the check finds a bracket too many, the model takes it out, and the second check passes" width="100%">

After a change the fitting check runs by itself: `cargo check`, `tsc`, `go vet`, Python, shell scripts, JSON, and the short tests that
worked here before. If something broke, the model hears it and repairs it before it is done. If all is well, that costs nothing.

It also checks that the files an answer names exist, and tells you when code was changed but nothing was run. This catches some mistakes,
not all.

## Every change, easy to read and to take back

<img src="docs/diff.webp" alt="all changes of an answer: two files with line numbers, added lines in green, removed ones in red" width="100%">

One click on the line below an answer shows all it changed. `/undo` takes it back, message by message. Files, pictures and code blocks
can be clicked too.

<p align="center"><sub>The real program, recorded with a scripted model.</sub></p>

## Get it running

> [!WARNING]
> nominal runs commands and changes files **without asking**. Use it in folders where that is fine, and keep your work in git.

The commands at the top install nominal for your user alone, without sudo or admin rights, and it updates itself. Or take a
package from the [newest release](https://github.com/nomfpv/nominal/releases/latest):

| | Install | Update | Remove |
|---|---|---|---|
| **with the command above** | | `nominal update` (comes by itself) | `nominal uninstall` |
| **Windows** | [nominal-install-windows-x86_64.exe](https://github.com/nomfpv/nominal/releases/latest/download/nominal-install-windows-x86_64.exe): double-click it | `nominal update` (comes by itself) | Installed apps, or `nominal uninstall` |
| **Fedora** | `sudo dnf install ./nominal-*.rpm` | the new package | `sudo dnf remove nominal` |
| **Debian, Ubuntu** | `sudo apt install ./nominal_*.deb` | the new package | `sudo apt remove nominal` |
| **Arch, CachyOS** | `sudo pacman -U nominal-*.pkg.tar.zst` | the new package | `sudo pacman -R nominal` |
| **macOS** (Apple silicon) | `nominal-macos-aarch64.pkg`: double-click it | the new package | `nominal uninstall` |

`nominal uninstall` works with every kind, a package included, and asks whether your keys, chats and settings go too.
Removing a package with the package manager keeps them, as with other programs.

A window opens for your key. One is enough, and with `claude` or `agy` installed and logged in, or with LM Studio or Ollama running,
you need none. Then open a new terminal in your project:

```
nominal
```

The programs are not signed, so Windows may warn you the first time: "More info", then "Run anyway". On macOS: right-click the
.pkg, "Open". Windows is where nominal is used every day. Linux and macOS are new and not tested much yet.

<details>
<summary><b>build it yourself</b></summary>
<br>

You need [Rust](https://rustup.rs), git, a C and C++ compiler and CMake (maki is built too):

```
# Windows:        winget install Git.Git Rustlang.Rustup Kitware.CMake
#                 and the Visual Studio Build Tools with "Desktop development with C++"
# Fedora:         sudo dnf install gcc-c++ git cmake konsole libnotify
# CachyOS / Arch: sudo pacman -S --needed base-devel git cmake konsole libnotify
git clone https://github.com/nomfpv/nominal
cd nominal
cargo xtask install
```

`nominal update` then pulls and builds again. `cargo xtask package --local` makes the package of your Linux instead, and on
Windows `cargo xtask package` makes the installer.

</details>

## Hands on the keyboard

| | | | |
|---|---|---|---|
| <kbd>F1</kbd> | everything it can do, with search | `/goal <what>` | keep working until it is done |
| <kbd>Ctrl</kbd>+<kbd>L</kbd> | choose the model | `/diff` `/undo` | see changes, take them back |
| <kbd>Esc</kbd> <kbd>Esc</kbd> | stop the answer | `/workers` | look at all workers |
| <kbd>Alt</kbd>+<kbd>G</kbd> | go on after a stop | `/view` | look at files and pictures |
| <kbd>Alt</kbd>+<kbd>B</kbd> | right side: calm, everything, hidden | `/speed` | your models by measured speed |
| <kbd>Ctrl</kbd>+<kbd>B</kbd> | running command to the background | `/effects` | light and movement, on or off |
| <kbd>Ctrl</kbd>+<kbd>P</kbd> | earlier chats | `/resume-claude` | go on with a chat of Claude Code |

On a Mac <kbd>Alt</kbd> is <kbd>⌥</kbd>, and <kbd>Alt</kbd>+<kbd>B</kbd> is <kbd>⌥</kbd>+<kbd>D</kbd>. [All keys](INSTALL.md#inside-nominal)

<details>
<summary><b>commands outside of a chat</b></summary>
<br>

| | |
|---|---|
| `nominal` | start in this folder (short: `ds`); on Windows in its own tab, `nominal here` stays in this one |
| `nominal <folder>` | new window in that folder |
| `nominal fast` | without thinking: faster, fewer tokens |
| `nominal setup` | the window for your keys |
| `nominal usage` | how much Mistral budget is left |
| `nominal mcp` | MCP servers |
| `nominal glow` | pictures by the graphics card in Windows Terminal, on or off |
| `nominal agent` | workers in the background |
| `nominal doctor` | check that everything works |
| `nominal update` | get the newest version |

</details>

## Light on tokens and on your computer

- **Tokens**: the start of every request stays the same, so the provider's cache is used. Long output is cut, old pictures are dropped,
  long chats are summed up. With [rtk](https://github.com/rtk-ai/rtk) installed, command output gets shorter too.
- **Your computer**: Rust and Lua on top of [maki](https://github.com/tontinton/maki). The first screen is there in about 0.3 s, and Claude
  starts while you type.

<details>
<summary><b>what's in here</b></summary>
<br>

| | |
|---|---|
| [`crates/nominal`](crates/nominal) | the `nominal` command: start, install, update, MCP, workers, subscriptions |
| [`crates/keys`](crates/keys) | where the keys are stored |
| [`crates/setup`](crates/setup) | the key window |
| [`maki/`](maki) | settings, theme and Lua plugins for maki |
| [`desktop/`](desktop) | terminal profiles, colors, icon, shortcuts |
| [`claude-plugin/`](claude-plugin) | lets Claude Code and Antigravity start workers of the other providers |
| [`patches/`](patches) | what nominal changes in maki |
| [`tests/`](tests) | end-to-end tests against a mock server |

</details>

## Documentation

| | |
|---|---|
| [INSTALL.md](INSTALL.md) | all keys and commands, costs, MCP, your own settings, privacy, uninstall, help with problems |
| [CHANGELOG.md](CHANGELOG.md) | what is new in every version |
| [THIRD_PARTY.md](THIRD_PARTY.md) | what others made and nominal uses |
| [LICENSE](LICENSE) | what you may do with the code |

## License

Use, change, share and sell it, also in commercial projects, **if you give prominent credit**: near the top of your README, inside
your program where users see it, and on the download page.

> Based on nominal by nomfpv - https://github.com/nomfpv/nominal

A mention only in a license file or a dependency list is not enough. The exact conditions are in [LICENSE](LICENSE).

<sub>Built on [maki](https://github.com/tontinton/maki) by Tony Solomonik (MIT). Not affiliated with Anthropic, Google, Mistral or DeepSeek.</sub>
