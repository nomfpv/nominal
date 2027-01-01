//! `nominal install`: puts the programs, maki, the config and the desktop parts in place. Not for typing: install.sh,
//! the Windows installer and the first start of a package run it, and `nominal update` of older versions too. Everything it needs except maki
//! itself is inside this program; maki lies next to it in every package and release. Running it again is safe: files the
//! user may have changed are kept. Installed by a package, the programs are in place already and only each user's part is
//! set up, by the first start after the package came or changed.

use crate::{Result, launch, mcp, sys};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The version of maki that nominal's own build is made of: see patches/ and xtask/src/maki.rs
const MAKI: &str = "0.8.2";

/// The file of a nominal release for this system
const RELEASE: Option<&str> = if cfg!(all(windows, target_arch = "x86_64")) {
    Some("nominal-windows-x86_64.zip")
} else if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
    Some("nominal-linux-x86_64.tar.gz")
} else if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
    Some("nominal-macos-aarch64.tar.gz")
} else {
    None
};

/// The assistant is called miku in nominal. These are the texts of maki that people get to read, and what the model is told
/// about its name. Paths, the plugin API and `maki --version` keep the real name, other parts rely on it.
const SHOWN: &[&str] = &[
    "You are Maki, an interactive",
    "Maki needs attention",
    "restart Maki",
    "Maki exited or reloaded",
    "Maki can load shared",
    "about Maki's self-signed",
    "Return to Maki and",
    "Maki no longer runs",
    "requires Maki ",
    "but this is Maki ",
    "another Maki process",
    "another maki process",
    "a newer maki",
    "a running maki",
    "tokens maki planned for",
    "maki has no price",
    "directories maki keeps them",
    "the maki agent for",
    "where maki keeps them now",
    "maki no longer reads",
    // Commands: `miku` is installed as another name of nominal, which hands these on
    "maki auth login",
    "maki mcp auth",
    "maki trust",
    "continue with: maki -r",
    "run maki update to get",
];

/// Writes the new name over the old one. Both have four letters, so nothing in the program moves.
/// Returns the texts that were not there.
fn rename(program: &mut [u8]) -> Vec<&'static str> {
    let spots: Vec<(&str, usize)> = SHOWN.iter().filter_map(|t| Some((*t, t.to_lowercase().find("maki")?))).collect();
    let mut missing = SHOWN.to_vec();
    for i in 0..program.len().saturating_sub(3) {
        if program[i + 1..i + 4] != *b"aki" || !matches!(program[i], b'm' | b'M') {
            continue;
        }
        for (text, at) in &spots {
            if i.checked_sub(*at).is_some_and(|start| program[start..].starts_with(text.as_bytes())) {
                missing.retain(|m| m != text);
                program[i + 1..i + 4].copy_from_slice(b"iku");
                break;
            }
        }
    }
    missing
}

macro_rules! files {
    ($($name:literal),* $(,)?) => { &[$(($name, include_str!(concat!("../../../maki/", $name)))),*] };
}
/// nominal's part of maki's config folder. Always replaced; own additions go into lua/user.lua.
const CONFIG: &[(&str, &str)] = files![
    "init.lua",
    "plugin.toml",
    "themes/nominal.toml",
    "lua/nominal/providers.lua",
    "lua/nominal/sent.lua",
    "lua/nominal/budget.lua",
    "lua/nominal/bar.lua",
    "lua/nominal/baritems.lua",
    "lua/nominal/barpick.lua",
    "lua/nominal/commands.lua",
    "lua/nominal/voice.lua",
    "lua/nominal/goal.lua",
    "lua/nominal/agents.lua",
    "lua/nominal/live.lua",
    "lua/nominal/alerts.lua",
    "lua/nominal/view.lua",
    "lua/nominal/claude_chats.lua",
    "lua/nominal/changes.lua",
    "lua/nominal/diff.lua",
    "lua/nominal/clicks.lua",
    "lua/nominal/menu.lua",
    "lua/nominal/guard.lua",
    "lua/nominal/documents.lua",
    "lua/nominal/start.lua",
    "lua/nominal/side.lua",
    "lua/nominal/motion.lua",
    "lua/nominal/meter.lua",
    "lua/nominal/shader.lua",
    "lua/nominal/info.lua",
    "lua/nominal/speed.lua",
    "lua/nominal/think.lua",
    "lua/nominal/workers.lua",
    "lua/nominal/overview.lua",
    "lua/nominal/remote.lua",
    "lua/nominal/inside.lua",
    "lua/nominal/project.lua",
    "lua/nominal/stage.lua",
    "lua/nominal/honest.lua",
    "lua/nominal/handoff.lua",
    "lua/nominal/util.lua",
];
const MARK: &str = "nominal: replaced by every install";

/// Writes a file in one step, so a crash never leaves half of it
pub fn write(file: &Path, data: &[u8]) -> Result<()> {
    let err = |e: std::io::Error| format!("{}: {e}", file.display());
    if let Some(dir) = file.parent() {
        fs::create_dir_all(dir).map_err(err)?;
    }
    let tmp = file.with_extension(format!("tmp{}", std::process::id()));
    fs::write(&tmp, data).map_err(err)?;
    // Windows refuses for a moment while another program reads the file
    for _ in 0..20 {
        if fs::rename(&tmp, file).is_ok() {
            return Ok(());
        }
        std::thread::sleep(std::time::Duration::from_millis(25));
    }
    fs::rename(&tmp, file).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        err(e)
    })
}

/// Puts a program in place, also while an older one is running
fn place(from: &Path, to: &Path) -> Result<()> {
    if let (Ok(a), Ok(b)) = (from.canonicalize(), to.canonicalize())
        && a == b
    {
        return Ok(());
    }
    let err = |e: std::io::Error| format!("{}: {e}", to.display());
    let new = to.with_extension("new");
    fs::copy(from, &new).map_err(err)?;
    let old = to.with_extension(format!("old{}", std::process::id()));
    if to.exists() {
        fs::rename(to, &old).map_err(err)?;
    }
    if let Err(e) = fs::rename(&new, to) {
        let _ = fs::rename(&old, to);
        return Err(err(e));
    }
    let _ = fs::remove_file(&old); // still running: the next install removes it
    Ok(())
}

fn step(s: &str) {
    println!("\x1b[36m==>\x1b[0m {s}");
}

pub fn run(args: &[String]) -> Result<u8> {
    let has = |f: &str| args.iter().any(|a| a == f);
    let source = args.iter().position(|a| a == "--source").and_then(|i| args.get(i + 1));
    let packaged = sys::packaged();
    let bin = match &packaged {
        Some(dir) => dir.clone(),
        None => sys::bin_dir()?,
    };
    let exe = |n: &str| bin.join(format!("{n}{}", sys::EXE));
    if packaged.is_none() {
        fs::create_dir_all(&bin).map_err(|e| format!("{}: {e}", bin.display()))?;
        for f in fs::read_dir(&bin).into_iter().flatten().flatten() {
            if f.path().extension().is_some_and(|e| e.to_string_lossy().starts_with("old")) {
                let _ = fs::remove_file(f.path());
            }
        }

        step("Programs");
        let me = std::env::current_exe().map_err(|e| e.to_string())?;
        place(&me, &exe("nominal"))?;
        for name in ["nominal-setup", "nominal-remote"] {
            let beside = me.with_file_name(format!("{name}{}", sys::EXE));
            if beside.is_file() {
                place(&beside, &exe(name))?;
            }
        }
        if let Some(s) = source {
            write(&bin.join("source"), s.as_bytes())?;
        }

        step(&format!("miku (maki {MAKI})"));
        maki(&me, &bin)?;
        #[cfg(windows)]
        listed_version();
    }

    step("Settings and plugins");
    config()?;
    let vibe = sys::home()?.join(".vibe").join("config.toml");
    if !vibe.exists() {
        write(&vibe, include_bytes!("../../../desktop/vibe-config.toml"))?;
    }

    if !has("--no-desktop") {
        step("Terminal, commands and shortcuts");
        if packaged.is_some() {
            // The package has the launcher and the profile itself: the scripts only run, nothing stays in the home folder
            let dir = std::env::temp_dir().join(format!("nominal-desktop-{}", std::process::id()));
            let result = desktop(&bin, &dir);
            let _ = fs::remove_dir_all(&dir);
            result?;
        } else {
            desktop(&bin, &sys::bin_dir()?.parent().unwrap_or(&bin).join("desktop"))?;
        }
    }
    mcp::first_setup()?;
    #[cfg(unix)]
    if has("--no-desktop") && packaged.is_none() {
        // The desktop script does this otherwise. A server needs the commands too.
        let dir = sys::home()?.join(".local").join("bin");
        let _ = fs::create_dir_all(&dir);
        for name in ["nominal", "nominal-remote"].into_iter().filter(|n| exe(n).is_file()) {
            let link = dir.join(name);
            if link.symlink_metadata().is_ok_and(|m| m.is_symlink()) {
                let _ = fs::remove_file(&link);
            }
            let _ = std::os::unix::fs::symlink(exe(name), &link);
        }
    }
    if cfg!(windows) && has("--no-desktop") {
        println!("\nWithout the desktop part nothing was added to PATH. The program is {}", exe("nominal").display());
    }
    if packaged.is_some() {
        retire_own_copy()?;
        write(&set_up()?, this_build().as_bytes())?;
    }
    // The phone app's service, for those who have it on, goes on with the new version
    remote(&exe("nominal-remote"), "restart");
    if cfg!(target_os = "macos") {
        println!(
            "\nDone. Open a new terminal and type: nominal\nInside, press fn F1 for the menu (or type /menu). All commands: nominal help"
        );
    } else {
        println!("\nDone. Open a new terminal and type: nominal\nInside, press F1 for the menu. All commands: nominal help");
    }
    Ok(0)
}

/// `nominal-remote restart` or `uninstall`, which do nothing where it was never installed
fn remote(program: &Path, what: &str) {
    if program.is_file() {
        // No pipes: on Windows the service it starts would keep them open, and this would wait for ever
        let null = std::process::Stdio::null;
        let _ = Command::new(program).arg(what).stdin(null()).stdout(null()).stderr(null()).status();
    }
}

/// Before the package, nominal was installed for each user in ~/.local/share/nominal. The package takes over: its commands
/// are in /usr/bin, so the links in ~/.local/bin to that copy go, and the copy too, so that no old version starts.
fn retire_own_copy() -> Result<()> {
    let old = sys::bin_dir()?;
    if !old.join(format!("nominal{}", sys::EXE)).is_file() {
        return Ok(());
    }
    #[cfg(unix)]
    remove_links(&old)?;
    let all = old.parent().unwrap_or(&old);
    fs::remove_dir_all(all).map_err(|e| format!("{}: {e}", all.display()))?;
    println!("  the copy in {} is replaced by the package", all.display());
    Ok(())
}

/// `nominal uninstall`: everything of nominal goes, and with --all or a yes your keys, chats and settings too.
/// Windows: the uninstaller the installer put there. A package: its package manager, as `apt remove` would.
pub fn uninstall(args: &[String]) -> Result<u8> {
    let all = args.iter().any(|a| a == "--all");
    let yes = all || args.iter().any(|a| a == "--yes" || a == "-y");
    #[cfg(windows)]
    {
        let _ = yes;
        let exe = sys::bin_dir()?.parent().ok_or("no folder")?.join("nominal-uninstall.exe");
        if !exe.is_file() {
            return Err(format!("{} is missing: install nominal again, then uninstall it", exe.display()));
        }
        // In its own window: it waits until this nominal has ended
        let mut cmd = Command::new("cmd");
        cmd.args(["/c", "start", "", "/wait"]).arg(&exe);
        if all {
            cmd.arg("--all");
        }
        cmd.spawn().map_err(|e| format!("{}: {e}", exe.display()))?;
        println!("The uninstaller has opened.");
        Ok(0)
    }
    #[cfg(unix)]
    {
        use std::io::{IsTerminal, Write};
        let asks = std::io::stdin().is_terminal();
        let ask = |q: &str| -> bool {
            print!("{q} [y/N] ");
            let _ = std::io::stdout().flush();
            let mut line = String::new();
            asks && std::io::stdin().read_line(&mut line).is_ok() && matches!(line.trim(), "y" | "Y" | "yes" | "j" | "ja")
        };
        if !yes && !ask("Remove nominal?") {
            println!("Nothing was removed.");
            return Ok(1);
        }
        let home = sys::home()?;
        let data = all || ask("Also your keys, chats and settings?");

        // The plugins lead to a folder that goes now
        if sys::which("claude").is_some() {
            let _ = Command::new("claude").args(["plugin", "uninstall", "nominal@nominal"]).output();
        }
        if sys::which("agy").is_some() {
            let _ = Command::new("agy").args(["plugin", "uninstall", "nominal"]).output();
        }
        let _ = fs::remove_file(set_up()?);
        remote(&sys::packaged().map_or_else(sys::bin_dir, Ok)?.join("nominal-remote"), "uninstall");

        if let Some(dir) = sys::packaged() {
            remove_package(&dir)?;
        } else {
            let own = sys::bin_dir()?;
            remove_links(&own)?;
            let share = var_dir("XDG_DATA_HOME", ".local/share", &home);
            let ours = |file: &Path, mark: &str| fs::read_to_string(file).is_ok_and(|t| t.contains(mark));
            let mark = own.to_string_lossy().into_owned();
            let launcher = share.join("applications/nominal.desktop");
            if ours(&launcher, &mark) {
                let _ = fs::remove_file(&launcher);
            }
            let profile = share.join("konsole/Nominal.profile");
            if ours(&profile, &mark) {
                let _ = fs::remove_file(&profile);
                let _ = fs::remove_file(share.join("konsole/Nominal.colorscheme"));
            }
            let all = own.parent().unwrap_or(&own).to_path_buf();
            if all.exists() {
                fs::remove_dir_all(&all).map_err(|e| format!("{}: {e}", all.display()))?;
            }
            println!("  removed {}", all.display());
        }
        if data {
            let config = var_dir("XDG_CONFIG_HOME", ".config", &home);
            for dir in [
                config.join("nominal"),
                config.join("nominal-remote"),
                sys::maki_config()?,
                var_dir("XDG_STATE_HOME", ".local/state", &home).join("maki"),
                var_dir("XDG_DATA_HOME", ".local/share", &home).join("maki"),
                home.join(".nominal"),
            ] {
                if dir.exists() {
                    fs::remove_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
                    println!("  removed {}", dir.display());
                }
            }
        } else {
            println!("  your keys, chats and settings stay (nominal uninstall --all removes them too)");
        }
        println!("nominal is gone. Extra programs stay: uv tool uninstall mistral-vibe, npm uninstall -g --prefix ~/.local rea-agents");
        Ok(0)
    }
}

#[cfg(unix)]
fn var_dir(var: &str, default: &str, home: &Path) -> PathBuf {
    std::env::var_os(var).filter(|v| !v.is_empty()).map_or_else(|| home.join(default), PathBuf::from)
}

/// A package goes with its package manager; the .pkg of macOS has none, so its files go
#[cfg(unix)]
fn remove_package(dir: &Path) -> Result<()> {
    let sudo = |args: &[&str]| -> Result<()> {
        println!("  sudo {}", args.join(" "));
        let ok = Command::new("sudo").args(args).status().is_ok_and(|s| s.success());
        if ok { Ok(()) } else { Err(format!("sudo {} did not work", args.join(" "))) }
    };
    let me = dir.join("nominal");
    let me = me.to_string_lossy();
    let owns = |cmd: &str, args: &[&str]| {
        sys::which(cmd).is_some() && Command::new(cmd).args(args).arg(&*me).output().is_ok_and(|o| o.status.success())
    };
    if cfg!(target_os = "macos") {
        let prefix = dir.parent().and_then(Path::parent).ok_or("no folder")?;
        let mut args = vec!["rm".to_string(), "-rf".into(), dir.to_string_lossy().into_owned()];
        for e in fs::read_dir(prefix.join("bin")).into_iter().flatten().flatten() {
            if fs::read_link(e.path()).is_ok_and(|to| to.starts_with("../lib/nominal") || to.starts_with(dir)) {
                args.push(e.path().to_string_lossy().into_owned());
            }
        }
        sudo(&args.iter().map(String::as_str).collect::<Vec<_>>())?;
        let _ = Command::new("sudo").args(["pkgutil", "--forget", "io.github.nomfpv.nominal"]).output();
        Ok(())
    } else if owns("dpkg", &["-S"]) {
        sudo(&["apt-get", "remove", "-y", "nominal"])
    } else if owns("pacman", &["-Qo"]) {
        sudo(&["pacman", "-R", "--noconfirm", "nominal"])
    } else if owns("rpm", &["-qf"]) {
        if sys::which("dnf").is_some() { sudo(&["dnf", "remove", "-y", "nominal"]) } else { sudo(&["rpm", "-e", "nominal"]) }
    } else {
        Err(format!("no package manager knows {me}"))
    }
}

/// The commands in ~/.local/bin that lead into `dir`
#[cfg(unix)]
fn remove_links(dir: &Path) -> Result<()> {
    let links = sys::home()?.join(".local").join("bin");
    for e in fs::read_dir(&links).into_iter().flatten().flatten() {
        if fs::read_link(e.path()).is_ok_and(|to| to.starts_with(dir)) {
            let _ = fs::remove_file(e.path());
        }
    }
    Ok(())
}

/// Where a package install notes the version it set up for this user
fn set_up() -> Result<PathBuf> {
    Ok(sys::nominal_dir()?.join("set-up"))
}

/// The version, and when the package made this program: a package of the same version built again sets up anew too
fn this_build() -> String {
    let made = std::env::current_exe().and_then(fs::metadata).and_then(|m| m.modified()).ok();
    let secs = made.and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map_or(0, |d| d.as_secs());
    format!("{} {secs}", env!("CARGO_PKG_VERSION"))
}

/// Installed by a package: the first start of a new version sets up this user's part, as `nominal install` does.
/// The desktop part only where there is a desktop.
pub fn first_start() -> Result<()> {
    if sys::packaged().is_none() || fs::read_to_string(set_up()?).is_ok_and(|v| v.trim() == this_build()) {
        return Ok(());
    }
    let remote = ["SSH_CONNECTION", "SSH_TTY", "NOMINAL_NO_DESKTOP"].iter().any(|v| std::env::var_os(v).is_some());
    let screen = cfg!(target_os = "macos") || std::env::var_os("DISPLAY").is_some() || std::env::var_os("WAYLAND_DISPLAY").is_some();
    println!("Setting up nominal {} for you", env!("CARGO_PKG_VERSION"));
    let desktop = !remote && screen;
    // No key yet: starting a chat opens the window for it, unless LM Studio, Ollama or a subscription is there
    run(&if desktop { vec![] } else { vec!["--no-desktop".to_owned()] }).map(|_| ())
}

/// The version that Windows lists under installed apps, when the installer put it there
#[cfg(windows)]
fn listed_version() {
    const KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\nominal";
    let listed = Command::new("reg").args(["query", KEY]).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status();
    if listed.is_ok_and(|s| s.success()) {
        let mut c = Command::new("reg");
        let _ = c
            .args(["add", KEY, "/v", "DisplayVersion", "/d", env!("CARGO_PKG_VERSION"), "/f"])
            .stdout(std::process::Stdio::null())
            .status();
    }
}

fn config() -> Result<()> {
    let dir = sys::maki_config()?;
    let init = dir.join("init.lua");
    // Someone else's maki config: keep it
    if fs::read_to_string(&init).is_ok_and(|t| !t.contains(MARK)) {
        for f in ["init.lua", "plugin.toml"] {
            let (from, to) = (dir.join(f), dir.join(format!("{f}.before-nominal")));
            if from.exists() && !to.exists() {
                fs::copy(&from, &to).map_err(|e| format!("{}: {e}", to.display()))?;
                println!("  your {f} is now {}", to.display());
            }
        }
    }
    for (name, text) in CONFIG {
        write(&dir.join(name), text.as_bytes())?;
    }
    let own = dir.join("lua").join("user.lua");
    if !own.exists() {
        write(
            &own,
            b"-- Your own additions to nominal. Installs and updates never touch this file.\n-- The API: https://maki.sh/docs/lua-api/\n",
        )?;
    }
    println!("  {}", dir.display());
    Ok(())
}

fn sha256(file: &Path) -> Result<String> {
    let err = |e: std::io::Error| format!("{}: {e}", file.display());
    let (mut f, mut h, mut buf) = (fs::File::open(file).map_err(err)?, Sha256::new(), vec![0; 1 << 16]);
    loop {
        match f.read(&mut buf).map_err(err)? {
            0 => return Ok(h.finalize().iter().map(|b| format!("{b:02x}")).collect()),
            n => h.update(&buf[..n]),
        }
    }
}

fn must(cmd: &mut Command, what: &str) -> Result<()> {
    match cmd.status() {
        Ok(s) if s.success() => Ok(()),
        Ok(s) => Err(format!("{what} failed ({s})")),
        Err(e) => Err(format!("{what} failed: {e}")),
    }
}

/// maki comes next to this program, in every package and release; from the repository `cargo xtask install` builds it
fn maki(me: &Path, bin: &Path) -> Result<()> {
    let (target, stamp) = (bin.join(format!("maki{}", sys::EXE)), bin.join("maki.version"));
    let beside = me.with_file_name(target.file_name().unwrap_or_default());
    let same = |a: &Path, b: &Path| a.canonicalize().ok().is_some_and(|a| b.canonicalize().is_ok_and(|b| a == b));
    let from = match std::env::var_os("NOMINAL_MAKI_BUILT") {
        Some(built) => Some(PathBuf::from(built)),
        None => Some(beside).filter(|b| b.is_file() && !same(b, &target)),
    };
    let Some(from) = from else {
        if target.is_file() {
            println!("  the one there stays");
            return Ok(());
        }
        return Err("maki is missing: it comes with every nominal release. From the repository: cargo xtask install".into());
    };
    let program = fs::read(&from).map_err(|e| format!("{}: {e}", from.display()))?;
    put_maki(program, &target)?;
    write(&stamp, format!("nominal {}", env!("CARGO_PKG_VERSION")).as_bytes())
}

/// `_miku <from> <to>`: maki with its name in nominal, for the packages
pub fn miku(args: &[String]) -> Result<u8> {
    let [from, to] = args else { return Err("usage: nominal _miku <maki> <target>".into()) };
    put_maki(fs::read(from).map_err(|e| format!("{from}: {e}"))?, Path::new(to)).map(|()| 0)
}

/// Gives maki its name here and puts it in its place
fn put_maki(mut program: Vec<u8>, target: &Path) -> Result<()> {
    let missing = rename(&mut program);
    if !missing.is_empty() {
        println!("  still called maki in: {}", missing.join(" | "));
    }
    let ready = target.with_extension("ready");
    let result = (|| {
        fs::write(&ready, program).map_err(|e| format!("{}: {e}", ready.display()))?;
        #[cfg(unix)]
        fs::set_permissions(&ready, std::os::unix::fs::PermissionsExt::from_mode(0o755)).map_err(|e| e.to_string())?;
        // The new name broke the signature, and macOS kills programs whose signature is wrong. "-" needs no certificate.
        if cfg!(target_os = "macos") {
            must(Command::new("/usr/bin/codesign").args(["--force", "--sign", "-"]).arg(&ready), "signing maki")?;
        }
        place(&ready, target)
    })();
    let _ = fs::remove_file(&ready);
    result
}

fn download(url: &str, to: &Path, what: &str) -> Result<()> {
    must(Command::new("curl").args(["-fL", "--proto", "=https", "--progress-bar", "-o"]).arg(to).arg(url), what)
}

fn unpack(archive: &Path, dir: &Path) -> Result<()> {
    // Windows has its own tar, which also reads zip. The one from Git Bash can't.
    let tar = std::env::var_os("SystemRoot").filter(|_| cfg!(windows)).map(|r| PathBuf::from(r).join("System32/tar.exe"));
    must(Command::new(tar.unwrap_or("tar".into())).arg("-xf").arg(archive).arg("-C").arg(dir), "unpacking the download")
}

fn find(dir: &Path, name: &Path) -> Option<PathBuf> {
    fs::read_dir(dir).ok()?.flatten().find_map(|e| {
        let p = e.path();
        if p.is_dir() { find(&p, name) } else { (p.file_name() == Some(name.as_os_str())).then_some(p) }
    })
}

fn glows() -> bool {
    sys::nominal_dir().is_ok_and(|d| std::fs::read_to_string(d.join("glow")).map_or(true, |s| s.trim() != "off"))
}

/// Whether the Nominal profile of Windows Terminal is there and has its shader
pub fn glows_there() -> bool {
    let file = std::env::var_os("LOCALAPPDATA").map(|l| PathBuf::from(l).join("Microsoft/Windows Terminal/Fragments/Nominal/nominal.json"));
    let profile = file.and_then(|f| std::fs::read(f).ok()).and_then(|t| serde_json::from_slice::<serde_json::Value>(&t).ok());
    profile.is_some_and(|p| p["profiles"][0]["experimental.pixelShaderPath"].as_str().is_some_and(|s| !s.is_empty()))
}

/// `nominal glow [on|off]`: the pictures of the start screen, side column and input line in Windows Terminal, drawn by the graphics card
pub fn glow(args: &[String]) -> Result<u8> {
    if !cfg!(windows) {
        return Err("the glow is a shader for Windows Terminal, other terminals can't show it".into());
    }
    let on = match args.first().map(String::as_str) {
        None => !glows(),
        Some("on") => true,
        Some("off") => false,
        _ => return Err("usage: nominal glow [on|off]".into()),
    };
    let local = std::env::var_os("LOCALAPPDATA").map(PathBuf::from).ok_or("LOCALAPPDATA is not set")?;
    let file = local.join("Microsoft/Windows Terminal/Fragments/Nominal/nominal.json");
    let text = std::fs::read_to_string(&file).map_err(|_| "the Nominal profile of Windows Terminal is missing: install nominal again")?;
    let mut profile: serde_json::Value = serde_json::from_str(&text).map_err(|e| format!("{}: {e}", file.display()))?;
    let icon = profile["profiles"][0]["icon"].as_str().unwrap_or("").to_owned();
    let shader = Path::new(&icon).with_file_name("glow.hlsl");
    if on && !shader.is_file() {
        return Err(format!("{} is missing: install nominal again", shader.display()));
    }
    profile["profiles"][0]["experimental.pixelShaderPath"] = if on { shader.to_string_lossy().into() } else { "".into() };
    write(&sys::nominal_dir()?.join("glow"), if on { b"on" } else { b"off" })?;
    write(&file, format!("{profile:#}\n").as_bytes())?;
    // Windows Terminal reads the profile again when its own settings file changes; the content stays as it is
    for package in ["Microsoft.WindowsTerminal_8wekyb3d8bbwe", "Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe"] {
        if let Ok(f) = std::fs::File::options().append(true).open(local.join("Packages").join(package).join("LocalState/settings.json")) {
            let _ = f.set_modified(std::time::SystemTime::now());
        }
    }
    println!("The glow is {}", if on { "on" } else { "off" });
    Ok(0)
}

/// The desktop part is a script per system: this is what the systems are good at, and it is easy to read
fn desktop(bin: &Path, dir: &Path) -> Result<()> {
    let put = |name: &str, text: &str| write(&dir.join(name), text.as_bytes());
    let mut cmd;
    write(&dir.join("nominal.png"), include_bytes!("../../../desktop/nominal.png"))?;
    if cfg!(windows) {
        write(&dir.join("nominal.ico"), include_bytes!("../../../desktop/nominal.ico"))?;
        let esc = |p: &Path| p.to_string_lossy().replace('\\', "\\\\");
        write(&dir.join("nominal-icons.ttf"), include_bytes!("../../../desktop/nominal-icons.ttf"))?;
        put("glow.hlsl", include_str!("../../../desktop/glow.hlsl"))?;
        let glow = if glows() { esc(&dir.join("glow.hlsl")) } else { String::new() };
        let profile = include_str!("../../../desktop/nominal.json");
        put("nominal.json", &profile.replace("{{BIN}}", &esc(bin)).replace("{{DIR}}", &esc(dir)).replace("{{GLOW}}", &glow))?;
        put("windows.ps1", include_str!("../../../desktop/windows.ps1"))?;
        cmd = Command::new("powershell.exe");
        cmd.args(["-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]).arg(dir.join("windows.ps1"));
    } else if cfg!(target_os = "macos") {
        put("macos.sh", include_str!("../../../desktop/macos.sh"))?;
        cmd = Command::new("bash");
        cmd.arg(dir.join("macos.sh"));
    } else {
        put("Nominal.colorscheme", include_str!("../../../desktop/Nominal.colorscheme"))?;
        put("Nominal.profile", &include_str!("../../../desktop/Nominal.profile").replace("{{BIN}}", &bin.to_string_lossy()))?;
        write(&dir.join("nominal-icons.ttf"), include_bytes!("../../../desktop/nominal-icons.ttf"))?;
        put("linux.sh", include_str!("../../../desktop/linux.sh"))?;
        cmd = Command::new("bash");
        cmd.arg(dir.join("linux.sh"));
    }
    must(cmd.arg(bin).arg(dir), "setting up the desktop")
}

/// The repository this was installed from, if it is still there
fn repository() -> Option<PathBuf> {
    let source = fs::read_to_string(sys::bin_dir().ok()?.join("source")).ok()?;
    Some(PathBuf::from(source.trim())).filter(|s| s.join(".git").exists())
}
pub fn from_repository() -> bool {
    repository().is_some()
}

pub fn update() -> Result<u8> {
    if let Some(dir) = sys::packaged() {
        println!(
            "nominal came as a package ({}): update it like your other programs, or install the newest package from\n  {LATEST}",
            dir.display()
        );
        return Ok(0);
    }
    let Some(source) = repository() else {
        let ours = env!("CARGO_PKG_VERSION");
        let Some(version) = crate::update::latest().map(|v| crate::update::newer(&v, ours))? else {
            println!("nominal {ours} is the newest version");
            return Ok(0);
        };
        update_from_release(&version)?;
        println!("nominal is updated from {ours} to {version}");
        return Ok(0);
    };
    step(&format!("git pull in {}", source.display()));
    must(Command::new("git").arg("-C").arg(&source).args(["pull", "--ff-only"]), "git pull")?;
    must(Command::new("cargo").args(["xtask", "install"]).current_dir(&source), "the build")?;
    Ok(0)
}

const LATEST: &str = "https://github.com/nomfpv/nominal/releases/latest";

/// For those who installed from a release and have no repository: that release, not one that came out in the meantime
pub fn update_from_release(version: &str) -> Result<u8> {
    let from = format!("{}/download/v{version}", LATEST.trim_end_matches("/latest"));
    let file = RELEASE.ok_or("there is no ready-made nominal for this kind of computer: clone the repository and run its installer")?;
    let tmp = sys::bin_dir()?.join(format!("download-{}", std::process::id()));
    fs::create_dir_all(tmp.join("x")).map_err(|e| e.to_string())?;
    let result = (|| {
        step(&format!("Downloading nominal {version}"));
        let (archive, sums) = (tmp.join(file), tmp.join("sha256sums.txt"));
        download(&format!("{from}/{file}"), &archive, "the download of nominal")?;
        download(&format!("{from}/sha256sums.txt"), &sums, "the download of the checksums")?;
        let sums = fs::read_to_string(&sums).map_err(|e| e.to_string())?;
        if !listed(&sums, file, &sha256(&archive)?) {
            return Err("the download has the wrong checksum, so nothing was installed".into());
        }
        unpack(&archive, &tmp.join("x"))?;
        let name = format!("nominal{}", sys::EXE);
        let new = find(&tmp.join("x"), name.as_ref()).ok_or("nominal is not in its download")?;
        must(Command::new(new).arg("install"), "the installation")
    })();
    let _ = fs::remove_dir_all(&tmp);
    result.map(|()| 0)
}

/// Is this the checksum of the file in a list made by sha256sum?
fn listed(sums: &str, file: &str, sum: &str) -> bool {
    sums.lines().any(|l| l.split_once(' ').is_some_and(|(s, f)| s == sum && f.trim_start_matches([' ', '*']) == file))
}

pub fn doctor() -> Result<u8> {
    let mut bad = 0;
    let mut check = |ok: bool, name: &str, note: &str| {
        println!("  {} {name:<22} {note}", if ok { "\x1b[32m✓\x1b[0m" } else { "\x1b[31m✗\x1b[0m" });
        bad += !ok as u8;
    };
    let version = launch::maki(launch::Mode::Normal).and_then(|(mut c, _)| c.arg("--version").output().map_err(|e| e.to_string()));
    let version = version.map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned()).unwrap_or_default();
    let runs = version == format!("maki {MAKI}");
    check(runs, "miku", &if version.is_empty() { "doesn't start".into() } else { version.replace("maki ", "") });
    let dir = sys::maki_config()?;
    let same = CONFIG.iter().all(|(n, t)| fs::read_to_string(dir.join(n)).is_ok_and(|x| x == *t));
    check(
        same,
        "settings and plugins",
        if same { "" } else { "differ from this version: install nominal again, see https://github.com/nomfpv/nominal#install" },
    );
    let keys: Vec<&str> = nominal_keys::KEYS.iter().filter(|k| nominal_keys::get(k).is_some()).map(|k| k.id).collect();
    let servers: Vec<_> = crate::local::find().iter().map(|s| format!("{} {}", s.name, s.place())).collect();
    let note = match (keys.is_empty(), servers.is_empty()) {
        (false, _) => keys.join(", "),
        (_, false) => format!("none needed for {}", servers.join(" and ")),
        _ => "none, run: nominal setup".into(),
    };
    check(!keys.is_empty() || !servers.is_empty(), "API keys", &note);
    check(sys::sibling("nominal-setup").is_ok(), "setup window", "");
    check(sys::which("git").is_some(), "git", "");
    // macOS always has its Terminal
    if !cfg!(target_os = "macos") {
        check(
            sys::which(if cfg!(windows) { "wt" } else { "konsole" }).is_some(),
            if cfg!(windows) { "Windows Terminal" } else { "Konsole" },
            "for nominal pop",
        );
    }
    println!("\n  Optional:");
    let what = if servers.is_empty() { "models of LM Studio or Ollama, see: nominal local".into() } else { servers.join(", ") };
    println!("  {} {:<22} {what}", if servers.is_empty() { "-" } else { "✓" }, "local AI");
    for (name, what) in [
        ("claude", "your Claude subscription in /model and as a worker"),
        ("agy", "your Antigravity subscription in /model and as a worker"),
        ("rea", "reverse engineering (MCP)"),
        ("rtk", "shorter command output for the model, saves tokens"),
        ("yt-dlp", "reading YouTube videos"),
    ] {
        println!("  {} {name:<22} {what}", if sys::which(name).is_some() { "✓" } else { "-" });
    }
    Ok(bad.min(1))
}

#[cfg(test)]
mod tests {

    #[test]
    fn checksums() {
        let sums = "aa  nominal-linux-x86_64.tar.gz\nbb *nominal-windows-x86_64.zip\n";
        assert!(super::listed(sums, "nominal-linux-x86_64.tar.gz", "aa"));
        assert!(super::listed(sums, "nominal-windows-x86_64.zip", "bb"));
        assert!(!super::listed(sums, "nominal-linux-x86_64.tar.gz", "bb"));
        assert!(!super::listed("", "nominal-linux-x86_64.tar.gz", ""));
    }

    #[test]
    fn miku() {
        let mut p = b"\0run `maki auth login`\0~/.config/maki/init.lua\0require maki.ui\0restart Maki ".to_vec();
        let missing = super::rename(&mut p);
        assert_eq!(p, b"\0run `miku auth login`\0~/.config/maki/init.lua\0require maki.ui\0restart Miku ");
        assert_eq!(missing.len(), super::SHOWN.len() - 2);
        let mut p = b"You are Maki, an interactive CLI".to_vec();
        super::rename(&mut p);
        assert_eq!(p, b"You are Miku, an interactive CLI");
    }

    #[test]
    fn replaces_files_and_programs() {
        let d = std::env::temp_dir().join(format!("nominal-inst-{}", std::process::id()));
        let (a, b) = (d.join("a.exe"), d.join("b.exe"));
        super::write(&a, b"new").unwrap();
        super::write(&b, b"old").unwrap();
        super::place(&a, &b).unwrap();
        assert_eq!(std::fs::read(&b).unwrap(), b"new");
        super::place(&b, &b).unwrap();
        assert_eq!(std::fs::read_dir(&d).unwrap().count(), 2);
        assert_eq!(super::sha256(&b).unwrap(), "11507a0e2f5e69d5dfa40a62a1bd7b6ee57e6bcd85c67c9b8431b36fff21c437");
        std::fs::remove_dir_all(&d).unwrap();
    }

    /// A plugin file that isn't listed would be missing after an install
    #[test]
    fn config_is_complete() {
        fn walk(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
            for e in std::fs::read_dir(dir).unwrap().flatten() {
                if e.path().is_dir() { walk(&e.path(), out) } else { out.push(e.path()) }
            }
        }
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../maki");
        let mut found = Vec::new();
        walk(&root, &mut found);
        for f in found {
            let name = f.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
            assert!(super::CONFIG.iter().any(|c| c.0 == name), "{name} is not in CONFIG");
        }
    }

    #[test]
    fn config_carries_the_mark() {
        assert!(super::CONFIG[0].1.contains(super::MARK));
    }
}
