//! nominal-uninstall.exe: takes nominal off this Windows again.  Your keys, chats and settings
//! go only if you say so.  `--quiet` keeps them and asks nothing, `--all` takes them too and asks nothing.

use nominal_installer::{APP_KEY, Result, ask, base, edit_path, pause, reg, shell_folder, step, var};
use std::fs;
use std::path::Path;
use std::process::Command;

fn main() {
    let all = std::env::args().skip(1).any(|a| a == "--all");
    let quiet = all || std::env::args().skip(1).any(|a| a == "--quiet" || a == "/S");
    if !quiet && !ask("Remove nominal from this computer?", true) {
        return;
    }
    let everything = all || !quiet && ask("Also delete your API keys, chats and settings?", false);
    let code = match uninstall(everything) {
        Ok(()) => {
            println!("\nnominal is removed.");
            0
        }
        Err(e) => {
            eprintln!("\nnominal could not be removed: {e}");
            1
        }
    };
    pause(quiet);
    std::process::exit(code);
}

fn remove(path: &Path) {
    let gone = if path.is_dir() { fs::remove_dir_all(path) } else { fs::remove_file(path) };
    if let Err(e) = gone
        && path.exists()
    {
        println!("  {} stays: {e}", path.display());
    }
}

fn uninstall(everything: bool) -> Result {
    let base = base()?;
    let bin = base.join("bin");
    // The phone app's service, and the copy of it that runs
    let remote = bin.join("nominal-remote.exe");
    if remote.is_file() {
        let _ = Command::new(&remote).arg("uninstall").output();
        let _ = fs::remove_dir_all(var("LOCALAPPDATA")?.join("nominal-remote"));
    }
    // A program that still runs can't be deleted: find out before anything is gone
    if bin.exists() {
        let away = base.join("bin-removed");
        let _ = fs::remove_dir_all(&away);
        // `nominal uninstall` starts this and ends right after: give it a moment
        let mut moved = fs::rename(&bin, &away);
        for _ in 0..10 {
            if moved.is_ok() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(500));
            moved = fs::rename(&bin, &away);
        }
        moved.map_err(|_| "nominal is still running. Close all its windows and try again.".to_owned())?;
        step("Programs");
        remove(&away);
    }
    remove(&base.join("desktop"));

    step("Shortcuts and the Windows Terminal profile");
    for (folder, name) in [("Desktop", "Nominal.lnk"), ("Programs", "Nominal.lnk"), ("Programs", "Nominal Setup.lnk")] {
        if let Some(dir) = shell_folder(folder) {
            let _ = fs::remove_file(dir.join(name));
        }
    }
    let local = var("LOCALAPPDATA")?;
    remove(&local.join(r"Microsoft\Windows Terminal\Fragments\Nominal"));
    // The font with the logos of the model makers
    reg(&["delete", r"HKCU\Software\Microsoft\Windows NT\CurrentVersion\Fonts", "/v", "Nominal Icons (TrueType)", "/f"]);
    for f in fs::read_dir(local.join(r"Microsoft\Windows\Fonts")).into_iter().flatten().flatten() {
        if f.file_name().to_string_lossy().starts_with("nominal-icons-") {
            let _ = fs::remove_file(f.path()); // one in use goes with the next start of Windows
        }
    }

    step("PATH");
    edit_path(&bin.to_string_lossy(), false);

    if everything {
        step("Keys, chats and settings");
        remove(&base.join("keys"));
        remove(&var("APPDATA")?.join("maki"));
        remove(&var("APPDATA")?.join("nominal-remote"));
        remove(&var("USERPROFILE")?.join(".nominal"));
    }
    reg(&["delete", APP_KEY, "/f"]);

    // This program can't delete itself while it runs: a moment later cmd does, and the folder if it is empty
    let me = std::env::current_exe().map_err(|e| e.to_string())?;
    if me.starts_with(&base) {
        let line = format!("ping -n 3 127.0.0.1 >nul & del /q \"{}\" & rmdir \"{}\"", me.display(), base.display());
        let mut cmd = Command::new("cmd");
        cmd.args(["/d", "/c", &line]);
        #[cfg(windows)]
        std::os::windows::process::CommandExt::creation_flags(&mut cmd, 0x0800_0000); // no window
        let _ = cmd.spawn();
    }
    Ok(())
}
