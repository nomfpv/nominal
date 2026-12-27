# The phone app

The running nominals of your computers on the phone: a native app for Android and iOS (`phone/`, Flutter), and a small service for the PC (`crates/remote`, Linux and Windows). It works over your own network or VPN, without SSH and with no server in between.

- Every running nominal with its chats: read along live, write, take photos right in the chat or attach pictures, run `/commands`, stop
- Answer permissions, questions and plans; model, thinking, plan or build; workers with their steps and reports
- Start a new nominal in any folder of the PC, also when none is running
- The terminal itself, live, with keys
- Notifications when a chat asks something or is done; several PCs at once

## Set up

`nominal-remote` comes with nominal 2.4.0 and newer.

1. On the phone: install the app from the [newest release](https://github.com/nomfpv/nominal/releases/latest). Android: `nominal-remote-android-arm64.apk`. iOS: `nominal-remote-ios-unsigned.ipa`, which has to be signed while sideloading (AltStore, SideStore, Sideloadly).
2. On the PC: `nominal-remote install`. It starts now and with every login, and shows a QR code.
3. In the app: **Scan the code**.

| Command | |
|---|---|
| `nominal-remote pair` | show the code again |
| `nominal-remote new-code` | a new code; every phone has to be connected again |
| `nominal-remote port <n>` | another port than 7717 |
| `nominal-remote uninstall` | stop it and don't start it any more |

On Windows the firewall asks once: allow it for private networks.

**Security:** the connection is not encrypted, and whoever has the code can run commands on the PC through nominal. Don't forward the port to the internet.

**iOS:** the system cuts connections shortly after you leave the app, so notifications only come while it is open or was just left. On Android a service keeps the connection.

## Build

| | |
|---|---|
| PC service | `cargo build --release -p nominal-remote` |
| Android | `cd phone && flutter build apk --release --split-per-abi --target-platform android-arm64` |
| iOS | `cd phone && flutter build ios` on a Mac. The workflow *Phone* leaves an unsigned IPA to sideload (AltStore, SideStore, Sideloadly) |
| Tests | `cargo test -p nominal-remote`, `cd phone && flutter test` |

`cargo xtask install` and every package build the PC service too; the app is built on its own. An own Android signing key goes into `phone/android/key.properties` (`storeFile`, `storePassword`, `keyAlias`, `keyPassword`), which git ignores; without it the debug key signs.

A release (a pushed tag) builds the app too, signs the APK with the key in the repository's secrets and adds both files. The version is that of nominal. An APK from your own computer has another key: Android installs it only after the released one is removed.

## Between the app and nominal-remote

One TCP connection (port 7717), UTF-8, one JSON object a line. No encryption: for the local network or a VPN only.

1. The app: `{"hello":1,"code":"..."}` within 10 s. The service: `{"t":"welcome","name","os","home","version"}`, or after a second `{"t":"denied"}` and the end.
2. The service starts `nominal remote serve` and passes its lines on, unchanged in both directions. They are described in [REMOTE.md](REMOTE.md).
3. Lines from the app with `"pc":true` are answered by the service itself:

| `do` | fields | answer |
|---|---|---|
| `ping` | | `{"t":"pong"}`. The app sends it when it heard nothing for 7 s, in the background 30 s. The service hangs up after 100 s without a line |
| `ls` | `id, path` (empty or `~`: the home folder; `/` on Windows: the drives) | `re` with `data: {path, parent, git, dirs: [{name, path, git, hidden}]}` |
| `mkdir` | `id, path, name` | `re` with `data: {path}` |

`{"t":"trouble","error"}`: nominal could not be started. A line is at most 5 MB here, and 4 MB for `serve`.

The scanned code: `nominal://pair?h=<address>,<address>&p=<port>&c=<code>&n=<name>`. The app tries all addresses at once.
