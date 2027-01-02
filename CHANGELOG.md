# What's new

## 2.4.5

- A pasted picture stands in the input as `[Image 1]`, right where the cursor is, no longer as "1 image" below the text. A
  click on it shows the picture before it is sent, Ctrl+click opens it on the desktop. `Backspace` takes the name whole, and
  the picture with it; undo brings both back. A message taken back from the queue, with Esc Esc or with `Up` has its pictures again
- The chat no longer draws the pictures you sent: the `[Image 1]` in your message opens them with a click. A photo from the phone
  gets such a name too

## 2.4.4

- While Claude reads what its workers found, the strip says "Reading", no longer "In the background" as if it were a command
- Under the mouse a worker on the board lights up to what it does, never its tools, tokens and time
- With many workers each tile on the board answers the mouse and a click on its own, not only those on the left, and has its ring as a row does

## 2.4.3

- The /btw window has a ✕ in its corner
- In the view of a worker, "‹ Main chat", "Tab next" and "Esc back" on top can be clicked and light up under the mouse, and
  a red "interrupt" stops it. A second click on the worker keeps it open
- The board of workers marks the one that is shown with a filled circle, as the right side does, and each one that works
  has a ✕ that stops it. A command in the background has the circle too, filled while the live panel shows it
- The ✕ of a command in the background stops it again, one of /bg as well as one of Claude's, and the live panel has
  "kill" for them too
- The logos of the model makers show in Konsole too, not only in Windows Terminal
- A chat opened with /resume-claude goes on in Claude Code's chat, on Claude, and is no longer on nominal's /resume list.
  Switching it to another model asks first; yes makes it a chat of nominal and names Claude Code's chat "… » Nominal migrated"
- A worker goes on when what started it ends, such as the chat or the shell of Claude: before, it died with it. Esc Esc
  stops the answer but not its workers; their reports come as a message once they are done. Its ✕ or interrupt stop it
- A Gemini worker no longer gives up when it needs a yes nobody can give, such as for reading .git; in plan mode it still
  changes nothing
- A package of the same version built again sets nominal up anew at its first start, so its plugins are the new ones
- The board and the strip stay while an agent without --agent works; its file made them vanish until the answer ended
- `nominal agent list | head` and the like end quietly, no longer with a crash report from the desktop

## 2.4.2

- A file the model writes is underlined in the head of its step like any other path, also with Claude; and a path of a
  file that isn't there yet gets its underline once the file is there
- The folder view (/view on a folder, a click on one) has a ✕ in its corner
- Ctrl+click on a changed file in the right column opens the whole file in the desktop's text editor; a plain click still
  shows its changes. Ctrl+click on a script opens it in the text editor too, where it is read and not run
- A picture in the chat no longer breaks through the command palette over it, and one that came right below the last row
  shows up instead of staying away
- Messages Claude has already taken no longer show up in the queue again for a moment when the next one is sent
- Up takes the newest waiting message out of the queue and back into the input, before it walks the history
- Ctrl+C in the input copies the selection and leaves it selected
- Paths in an answer open with a click while the model is still writing it, not only once it is done
- /btw with Claude: a copy of the chat's session answers at once, also while Claude works, without tools; the chat
  itself doesn't get the question. It used to wait for the answer to end and then land in the chat's session
- macOS keys that exist there: `Space` `b` scroll a page in the log, worker and diff views (a Mac has no `PgUp` `PgDn`), and the footers show them
- `⌃J` is the newline in a question in every terminal; `Shift+Enter` only arrives with the kitty keyboard protocol
- `⌃N` scrolls to the end of the chat on a Mac (`Ctrl+Alt+G` arrives as `Ctrl+G`, scroll to the start, there)
- On a Mac: `≤` `≥` step the thinking effort, `Ctrl+↑` `Ctrl+↓` go to your message before/after, `Ctrl+X Ctrl+S` sends now (`⌥,`/`.`, `⌥↑` `⌥↓`, `⌥S` type characters)
- Help, footers and docs show `fn F1`, `fn ↑` `fn ↓`, `fn ←` `fn →`, `fn ⌫` on a Mac instead of keys a Mac keyboard does not have
- The Mistral Vibe weekly limit next to the monthly budget, and the week counts first: the bottom bar (a new
  "Vibe week" item of `/bar`), `/usage`, the side and the start screen show both, and `/handoff` warns at 90% and
  offers on the week like on the others
- `/model` says for every model what it can do: `tools, images` or `no tools, no images` between tier and price
- A command of Claude's in the background is known by its command again, and a click on it shows its output live: Claude
  Code lists it before it says which call started it. Its own agents are only on the board then too
- Workers no longer break on a model that doesn't take the thinking level they were started with: `reasoning_effort "none"`
  (from `--fast` or `/effort off`) is dropped for models that only take `low`/`high`/`max`, like `mistral-5-flash`, and
  `--effort` is checked where it comes in instead of going to the model unchecked

## 2.4.1

- `/thinking-default` (also in the F1 menu): how long each model thinks at first, and one level for all others. A chat gets
  it when it starts with that model or changes to it, `/thinking` still changes only the open chat
- `/notifications off` (also in the F1 menu) turns desktop notifications off in all windows at once: nominal's own when an
  answer is done or needs you, and those the model sends

## 2.4.0

- **Phone app** for Android and iOS (`phone/`), with `nominal-remote`, a small service for the PC (`crates/remote`, Linux and
  Windows): see and steer every running nominal over the local network or a VPN, without SSH, start a new one in any folder,
  send photos into a chat, and be told when one needs an answer. The service comes with nominal:
  `nominal-remote install`, then scan the code with the app. The app itself is a file of this release. docs/PHONE.md
- **Dictation**: `Alt+M` or `/voice`, speak German or English, press again, and the words are in the input, not sent.
  `Enter` while recording finishes and sends, `Esc` throws it away. Windows and Linux
- It all runs on your computer, inside maki (`patches/maki-voice.patch`): NVIDIA's Parakeet TDT 0.6b v3 with the Rust
  engine rten. The first time it asks before it downloads the model (660 MB). Nothing runs and no model is in memory
  while you don't dictate

## 2.3.2

- `nominal remote`: every running nominal can be watched and steered from the leaf app on the phone, over your own SSH,
  without starting anything first. `nominal remote off` turns it off. docs/REMOTE.md says how it works
- The phone also sees the workers of a chat: what each one does and its report, and can stop it
- A message from the phone while the model works goes the same way as Enter: into Claude's running work, else into the
  queue
- A new window of Windows Terminal opens large enough for the start screen (140x40; Windows Terminal 1.17 or newer)
- A small window shows a small start screen of nominal (the name and the keys that fit), no longer maki's own
- A message that Claude did not take is no longer lost when another tab is in front by then
- The weekly limit stands in the bottom bar beside the 5 hour limit
- `/bar` (also in the F1 menu, or click the bar): choose what the bottom bar shows from limits, model, context, this
  chat, speed, git, work and the computer, move things around, or take a ready-made set. The bar changes while you choose
- The bar fits narrow windows: long forms get shorter, meters smaller, then the least important goes
- Meters and numbers ease into their new value, warm from 75 %, red from 90 % (`/effects` turns the movement off)
- An agent of Claude Code that goes on as a worker is no chat of the user's: neither Claude Code's /resume nor nominal's
  /resume-claude lists it

## 2.3.1

- A chat of Claude Code opened with /resume-claude goes on in that very chat of Claude Code when Claude answers, no copy:
  Claude Code's /resume has all that was said in nominal, and what was said in Claude Code since is there the next time
  it is opened in nominal

## 2.3.0

- Claude's own agents in the background are only on the board of workers, no longer also as "In the background"
- A click on a command of Claude's in the background shows its output live, from the file Claude Code writes it into
- The board of workers and the lines above the input no longer vanish now and then while workers run: a command in the
  background that the bridge couldn't place made them fail every second

## 2.2.9

- `/resume-claude` lists only the chats of Claude Code itself, like Claude Code's own `/resume`: not those that
  `claude -p` made, such as nominal's own Claude chats and its workers
- A chat of Claude Code opened again with `/resume-claude` is the chat of nominal it became the first time, not a
  copy. One that was only opened and left without a message of the user's is removed again, so `/resume` lists only
  chats that went on in nominal

## 2.2.8

- Ctrl+Enter sends now, like Alt+S, in terminals that tell it from Enter (Konsole does). With the input empty it passes
  what waits in the queue into Claude's work at once
- A waiting message has the same ❯ as the input, in the queue and on the board
- A test makes sure that `/exit` ends nominal also while workers or a stuck answer run

## 2.2.7

- `nominal update` says from which version to which it updated, and downloads nothing when the newest one is already
  there. It takes the files of exactly the release it found
- The note at the start after an update says from which version to which. One about a new version comes only if that
  version is newer than the one that runs
- nominal's version stands at the right of the line below the input

## 2.2.6

- A message added while Claude works always stands on the board with its text until Claude takes it. If Claude doesn't
  take it, it waits in the queue for the next answer instead of getting lost
- Claude no longer stays "Writing" forever after taking over a chat that has `<task-notification>` in it: Claude Code
  doesn't repeat such a message, so the answer was never seen as done

## 2.2.5

- The Konsole profile of nominal never opens links on a plain click itself: a click on a path or file:// link opens it
  only in nominal, Ctrl+click in the desktop's app
- On the board of workers every row lights up the same under the mouse, also one with a short name. Workers in the
  background no longer get a line of their own above it
- A chat from `/resume-claude` shows Claude Code's tool calls with nominal's tools (`bash`, `read`, ...), the others
  as text, and says which agents of Claude Code it had. One that was not done goes on as a worker, in Claude Code with
  all it did (`claude_agent` of the workers, `nominal agent run --claude-agent <id>`)

## 2.2.4

- `/resume-claude` loads every chat of Claude Code: also those over 64 MB, through the notes Claude Code writes between
  the messages, and with the results of tools that ran at the same time
- The packages have the same name in every release: `nominal-linux-x86_64.rpm`, `.deb` and `.pkg.tar.zst`, so the
  install commands in the README work with a link

## 2.2.3

- On leaving, the line to come back says `nominal --resume <id>`, not the path of maki inside nominal

## 2.2.2

- **Installing with one command**, for your user alone and without sudo or admin rights:
  `curl -fsSL https://raw.githubusercontent.com/nomfpv/nominal/main/install.sh | sh` on Linux and macOS,
  `irm https://raw.githubusercontent.com/nomfpv/nominal/main/install.ps1 | iex` on Windows. nominal then updates itself
- macOS gets a `nominal-macos-aarch64.tar.gz` too, for that command and for `nominal update`
- **`nominal uninstall`** removes nominal on every system and asks whether your keys, chats and settings go too (`--all`: without
  asking). With a package it runs `dnf remove`, `apt remove` or `pacman -R`, on Windows it opens the uninstaller
- **A package leaves nothing behind**: the commands, the app launcher and the Konsole profile are in the package now, so
  `apt remove` and the others take them along. The first start only sets up your settings and removes what older packages put
  into your home folder
- On Windows the install command runs the installer, so there is an uninstaller and an entry under installed apps there too
- Without `xz` the desktop setup on Linux skips the font instead of failing

## 2.2.1

- **A worker continued with `nominal agent run --resume` is back on the board** while it works, and `Alt+W` and `x` know it
  again. Before, the UI held on to its old end and let it go, so nothing moved. Its file is only read again when it changed,
  and one stopped with the answer stays stopped until a run with a newer start begins
- On a Mac the shortcuts have its signs (`⌃L`, `⌥W`) and work without setting up the terminal, also on German keyboards. `Alt+B` is
  `⌥D` there, `Alt+L` is `⌥X`, `Alt+S` is `⌃X ⌃S`: the old ones are taken by `⌥←`, `@` and `ß`. `⌃X ⌃U` and `⌃X ⌃E`
  undo typing and open the message in your editor, as in the shell
- **A model for simple work**: press `#` on a model in `/model`, like Haiku in a Claude subscription, and long reading goes to it. That
  saves limit, but takes longer. [More about it](INSTALL.md#a-model-for-simple-work)
- **Models on your own computer**: if LM Studio or Ollama runs, its models are in `/model`, for workers too. You need no key for that.
  `nominal local` shows what was found, or takes the address of a server elsewhere. [More about it](INSTALL.md#local-ai)
- **`/handoff`**: when a limit of the model in use reaches 90%, a note above the input says how much is used, when it is
  new, and which model `/handoff` goes on with (subscriptions first); after a failed turn with a used-up limit the note
  offers the same. `/handoff [model]` switches the chat to that model — and continues a failed or stopped answer at once

## 2.2.0

- **Packages for every system**: a Windows installer (`nominal-install-windows-x86_64.exe`, removed again under the installed apps),
  `.rpm`, `.deb` and Arch packages, and a macOS `.pkg`. A Linux package or the .pkg sets each user up at the first start.
  `install.sh`, `install.ps1` and `Setup.cmd` are gone; from the repository it is `cargo xtask install`
- maki is built into every package: no separate maki release and no download of it while installing. Who had nominal in
  `~/.local/share/nominal` and installs a package gets that copy replaced at the first start
- The changes, a log and the workers have a `✕` to close them, as the viewer
- `/resume-claude` goes on with a chat of Claude Code from the same folder. It becomes a chat of nominal, on the model chosen now
- **Commands show their output live** in a panel on the right, the chat shows it once they ended. Each one folds, has `close`
  for its view and, in the background, `kill`. A click on a command in the background opens it there, its `✕` stops it, and the
  model hears that it was stopped
- **Pictures are sharp in Konsole and foot**: they are drawn with sixel, not in coarse blocks, and leave no grey edges behind
- The model decides which pictures stand in the chat (`![what it shows](path)`). Pictures it only reads stay out
- A click on a path opens it in nominal's viewer, with a `✕` to close it; Ctrl+click opens it in its app. A folder goes into a new
  tab of an open Dolphin window. Paths are underlined, also in the output of commands, `~` and Windows paths included, and they
  light up under the mouse, which turns into a hand
- Messages sent while the model works stand right above the input as `Queued › …`, below what the model does and the commands in
  the background. A command that blocks moves to the background, so the message is answered
- The name of the chat stands at the right of the line above the input. The tab of the terminal says `nominal`, not `maki`
- Selecting in the input marks the text and copies nothing. It stays marked, and Backspace or typing replaces it
- A command in the background no longer stays "working" on the board after it ended, and it is shown as a command, not as a model
- Notifications of the model are short: what matters to you or what you have to do

## 2.1.1

- **Workers have the logo of their model**: Claude, Gemini, DeepSeek, Mistral, Z.ai. A click on it tells the exact model and the
  effort it really works with, also when the model took another one than was asked for
- Workers that ended leave the board, the right side and `Alt+W` after 3 minutes. In `Alt+W`, `Tab` still shows all of them
- The cursor in the input no longer flickers while something moves on the screen

## 2.1.0

The biggest change so far: a new look, quicker and better answers, and workers you can open.

**A new look, the same for every model**

- What the model says stands out. Its steps hang below in columns: what, where, result, time
- Changed lines in red and green over the full width, with line numbers and the changed words marked
- A line above the input says what happens right now, with time, steps and tokens
- The bar at the bottom shows folder, branch, model, context and limits
- The column on the right shows only the plan, the changes and the workers. `Alt+B` switches to everything, or hides it
- A new start screen, and new colors in the terminal and in the key window

**Quicker and better answers**

- **Head start**: the first message takes along a map of the project and the places it is about
- **It checks its own work**: after changes the fitting check runs, and the model repairs what it broke
- **It remembers** which build and test commands work in a project
- Claude starts while you type. `/speed` compares how fast your models really are
- `NOMINAL_PROJECT=off` turns off the first three. The map and errors count as normal tokens

**Workers**

- Click a worker and it opens in place of the chat, `Esc` goes back
- As many as you ask for, from every provider, on a live board. `Alt+W` shows them all
- When they are done, Claude's answer to their reports now comes by itself, also when reading them takes long. Before, it could stay
  hidden until your next message

**While it works**

- Your message goes into the running work, nothing is interrupted
- `Ctrl+C` no longer ends work that is still running
- Live status with every model, not only with the Claude subscription
- `/goal` no longer pauses by itself between two quick rounds

**Click it**

- Files open at the right line, pictures in your picture app, code goes to the clipboard, the line below an answer shows its changes

**Also new**

- The code runs on **macOS** too, thanks to [@xeonixo](https://github.com/xeonixo). There is no download for it, you [build it yourself](INSTALL.md#building-it-on-macos)
- nominal updates itself. `nominal update off` ends that
- nominal brings its own build of maki 0.8.2. The changes are in [`patches/`](patches)

**Update**: `nominal update`, or download it below and run the installer again. Your keys, chats and settings stay.

## 2.0.1

- With a Claude subscription a short follow-up question took about 1.3 s instead of 4.5 s
- Lines above the input for every command, worker, goal and waiting message
- Times and tokens for every answer, tool and worker
- `Ctrl+B`, `/undo`, changed files and `/goal` work with the Claude subscription

## 2.0.0

- nominal built anew on [maki](https://github.com/tontinton/maki), for Windows and Linux
