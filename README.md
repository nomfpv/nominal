<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/hero-still.webp">
  <img src="docs/hero.webp" alt="nominal, a coding agent in your terminal, for Windows, Linux and macOS" width="100%">
</picture>

<h3 align="center">Say what you want. Miku reads your files, changes them and runs the commands.</h3>

<img src="docs/chat.webp" alt="a chat in nominal: the question, the commands it ran, the changed lines in red and green, the answer, and a column with progress, tokens and changed files" width="100%">

<p align="center"><sub>Claude, Gemini, Mistral, DeepSeek and GLM in one chat · switch with <kbd>Ctrl</kbd>+<kbd>L</kbd>, even in the middle</sub></p>

- **your subscriptions work**: Claude, Google Antigravity and Mistral Vibe, or a plain API key
- **models help each other**: "let Gemini review this" starts a worker of another provider
- **easy to read**: your questions stand out, changes are shown line by line, the work in between steps back
- **easy to take back**: `/diff` shows what changed, `/undo` reverts it message by message
- **you see what goes on**: a line for every command, worker and waiting message says if it runs, waits or went to the background
- **no guessing**: a timer and the tokens for every answer, tool and worker, and for the whole chat
- **small**: Rust and Lua on top of [maki](https://github.com/tontinton/maki), the first screen is there in about 0.3 s

> [!WARNING]
> nominal runs commands and changes files **without asking**. Use it in folders where that is fine, and keep your work in git.

## Get it running

Download it from the [newest release](https://github.com/nomfpv/nominal/releases/latest):

| | |
|---|---|
| **Windows 10/11** | [nominal-windows-x86_64.zip](https://github.com/nomfpv/nominal/releases/latest/download/nominal-windows-x86_64.zip): unpack it, double-click `Setup.cmd` |
| **Linux** (x86_64) | [nominal-linux-x86_64.tar.gz](https://github.com/nomfpv/nominal/releases/latest/download/nominal-linux-x86_64.tar.gz): unpack it, run `./install.sh` |
| **macOS** | [Apple chip](https://github.com/nomfpv/nominal/releases/latest/download/nominal-macos-aarch64.tar.gz) or [Intel](https://github.com/nomfpv/nominal/releases/latest/download/nominal-macos-x86_64.tar.gz): get it with the [command below](#macos) |

The programs are not signed, so Windows may warn you the first time: "More info", then "Run anyway".

<a id="macos"></a>macOS blocks such programs when a browser downloaded them. In the terminal this doesn't happen:

```bash
arch=$(uname -m | sed s/arm64/aarch64/)
curl -fL "https://github.com/nomfpv/nominal/releases/latest/download/nominal-macos-$arch.tar.gz" | tar -xz
./nominal/install.sh
```

A window opens for your key. One is enough, and with `claude` or `agy` installed and logged in you need none. Then open a new
terminal in your project:

```
nominal
```

Windows is where it is used every day. The Linux and macOS versions are new and not tested much yet.

<details>
<summary><b>build it yourself</b></summary>
<br>

**Windows**

```powershell
winget install Git.Git Rustlang.Rustup
# open a new terminal, then:
git clone https://github.com/nomfpv/nominal
cd nominal
.\Setup.cmd
```

If the build says "link.exe not found", see [INSTALL.md](INSTALL.md#installing).

**Linux**

```bash
# Fedora:         sudo dnf install gcc git curl tar konsole libnotify
# CachyOS / Arch: sudo pacman -S --needed base-devel git curl tar konsole libnotify
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
# open a new terminal, then:
git clone https://github.com/nomfpv/nominal
cd nominal
./install.sh
```

**macOS**

```bash
xcode-select --install
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
# open a new terminal, then:
git clone https://github.com/nomfpv/nominal
cd nominal
./install.sh
```

</details>

## Hands on the keyboard

| | |
|---|---|
| <kbd>F1</kbd> | everything it can do, with search |
| <kbd>Ctrl</kbd>+<kbd>L</kbd> | choose the model |
| <kbd>Esc</kbd> <kbd>Esc</kbd> | stop the answer |
| <kbd>Alt</kbd>+<kbd>G</kbd> | go on after a stop |
| <kbd>Alt</kbd>+<kbd>V</kbd> | look at files and pictures |
| <kbd>Alt</kbd>+<kbd>B</kbd> | the column on the right |
| `/goal <what>` | keep working until it is done |
| `/diff` `/undo` | see changes, take them back |

<details>
<summary><b>commands outside of a chat</b></summary>
<br>

| | |
|---|---|
| `nominal` | start in this terminal (short: `ds`) |
| `nominal <folder>` | new window in that folder |
| `nominal fast` | without thinking: faster, fewer tokens |
| `nominal setup` | the window for your keys |
| `nominal usage` | how much Mistral budget is left |
| `nominal mcp` | MCP servers |
| `nominal agent` | workers in the background |
| `nominal doctor` | check that everything works |
| `nominal update` | get the newest version |

</details>

## Less waste, fewer made-up answers

| | |
|---|---|
| **tokens** | the start of every request stays the same, so the provider's cache is used. long output is cut, old pictures are dropped, long chats are summed up. with [rtk](https://github.com/rtk-ai/rtk) installed, command output gets shorter too |
| **claims** | the model is told to look before it claims and to say when it doesn't know. after each answer nominal checks if the files it names exist, and tells you when code was changed but nothing was run |

The checks run on your computer after the answer: no extra tokens, no waiting. They catch some mistakes, not all.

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
| [`tests/`](tests) | end-to-end tests against a mock server |

</details>

## Documentation

| | |
|---|---|
| [INSTALL.md](INSTALL.md) | all keys and commands, costs, MCP, your own settings, privacy, uninstall, help with problems |
| [THIRD_PARTY.md](THIRD_PARTY.md) | what others made and nominal uses |
| [LICENSE](LICENSE) | what you may do with the code |

## License

Use, change, share and sell it, also in commercial projects, **if you give prominent credit**: near the top of your README, inside
your program where users see it, and on the download page.

> Based on nominal by nomfpv - https://github.com/nomfpv/nominal

A mention only in a license file or a dependency list is not enough. The exact conditions are in [LICENSE](LICENSE).

<sub>Built on [maki](https://github.com/tontinton/maki) by Tony Solomonik (MIT). Not affiliated with Anthropic, Google, Mistral or DeepSeek.</sub>
