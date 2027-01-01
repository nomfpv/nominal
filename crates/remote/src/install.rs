//! Starting with the login: a systemd user service, a launch agent, or an entry in the registry.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

fn quiet(program: &str, args: &[&str]) -> bool {
    Command::new(program).args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s| s.success())
}

#[cfg(not(windows))] // the service files of Linux and macOS; Windows keeps it in the registry
fn write(path: &Path, text: &str) -> Result<(), String> {
    let dir = path.parent().ok_or("no folder")?;
    std::fs::create_dir_all(dir).and_then(|()| std::fs::write(path, text)).map_err(|e| format!("{}: {e}", path.display()))
}

/// Where this program stays. Installed with nominal (maki is beside it) that is here, so that an update of nominal updates it
/// too. Else it is copied. Windows always gets a copy: a running program would keep nominal's own folder from being removed.
fn copy() -> Result<PathBuf, String> {
    let me = std::env::current_exe().map_err(|e| e.to_string())?;
    if cfg!(not(windows)) {
        let real = me.canonicalize().map_err(|e| e.to_string())?;
        if with_nominal(&real) {
            return Ok(real);
        }
    }
    let to = if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .ok_or("LOCALAPPDATA is not set")?
            .join("nominal-remote")
            .join("nominal-remote.exe")
    } else {
        crate::config::home()?.join(".local/bin/nominal-remote")
    };
    if me != to {
        let part = to.with_extension("part");
        std::fs::create_dir_all(to.parent().ok_or("no folder")?)
            .and_then(|()| std::fs::copy(&me, &part))
            .and_then(|_| rename(&part, &to))
            .map_err(|e| format!("{}: {e}", to.display()))?;
    }
    Ok(to)
}

/// On Windows the one that was just stopped holds its file for a moment
fn rename(from: &Path, to: &Path) -> std::io::Result<()> {
    let mut tries = if cfg!(windows) { 10 } else { 0 };
    loop {
        match std::fs::rename(from, to) {
            Err(_) if tries > 0 => tries -= 1,
            done => return done,
        }
        std::thread::sleep(std::time::Duration::from_millis(300));
    }
}

/// Whether `program` lies in the folder of an installed nominal
fn with_nominal(program: &Path) -> bool {
    program.with_file_name("maki").is_file()
}

#[cfg(target_os = "linux")]
mod system {
    use super::*;
    const UNIT: &str = "nominal-remote.service";

    fn unit() -> Result<PathBuf, String> {
        Ok(crate::config::home()?.join(".config/systemd/user").join(UNIT))
    }

    pub fn install() -> Result<(), String> {
        let program = copy()?;
        let text = format!(
            "[Unit]\nDescription=nominal on the phone, over the local network\nAfter=graphical-session.target\n\
            # Gone with nominal's package: then it stays quiet\nConditionPathExists={0}\n\n[Service]\nExecStart=\"{0}\"\nRestart=always\nRestartSec=3\n\
            # The windows it opens stay when it is restarted\nKillMode=process\n\n[Install]\nWantedBy=default.target\n",
            program.display()
        );
        write(&unit()?, &text)?;
        if quiet("systemctl", &["--user", "daemon-reload"])
            && quiet("systemctl", &["--user", "enable", UNIT])
            && quiet("systemctl", &["--user", "restart", UNIT])
        {
            return Ok(());
        }
        Err("systemd did not start it. Run `nominal-remote` in a terminal instead.".into())
    }

    pub fn uninstall() -> Result<(), String> {
        quiet("systemctl", &["--user", "disable", "--now", UNIT]);
        let _ = std::fs::remove_file(unit()?);
        quiet("systemctl", &["--user", "daemon-reload"]);
        Ok(())
    }

    pub fn restart() {
        quiet("systemctl", &["--user", "try-restart", UNIT]);
    }
}

#[cfg(target_os = "macos")]
mod system {
    use super::*;

    fn plist() -> Result<PathBuf, String> {
        Ok(crate::config::home()?.join("Library/LaunchAgents/nominal-remote.plist"))
    }

    pub fn install() -> Result<(), String> {
        let program = copy()?;
        let text = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>nominal-remote</string>
<key>ProgramArguments</key><array><string>{}</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
</dict></plist>
"#,
            program.display()
        );
        let file = plist()?;
        write(&file, &text)?;
        let file = file.to_string_lossy();
        quiet("launchctl", &["unload", &file]);
        if quiet("launchctl", &["load", "-w", &file]) { Ok(()) } else { Err("launchctl did not start it".into()) }
    }

    pub fn uninstall() -> Result<(), String> {
        let file = plist()?;
        quiet("launchctl", &["unload", "-w", &file.to_string_lossy()]);
        let _ = std::fs::remove_file(file);
        Ok(())
    }

    pub fn restart() {
        if let Ok(file) = plist()
            && file.is_file()
        {
            let file = file.to_string_lossy();
            if quiet("launchctl", &["unload", &file]) {
                quiet("launchctl", &["load", &file]);
            }
        }
    }
}

#[cfg(windows)]
mod system {
    use super::*;
    use std::os::windows::process::CommandExt;
    const RUN: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";
    const NAME: &str = "nominal-remote";

    /// Every other nominal-remote but this one
    fn stop() {
        let me = format!("PID ne {}", std::process::id());
        quiet("taskkill", &["/F", "/IM", "nominal-remote.exe", "/FI", &me]);
    }

    fn start(program: &Path) -> Result<(), String> {
        let mut cmd = Command::new(program);
        cmd.arg("run").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        cmd.creation_flags(0x0800_0000).spawn().map(drop).map_err(|e| e.to_string())
    }

    pub fn install() -> Result<(), String> {
        stop();
        let program = copy()?;
        // conhost --headless: no window at login
        let line = format!("conhost.exe --headless \"{}\" run", program.display());
        if !quiet("reg", &["add", RUN, "/v", NAME, "/t", "REG_SZ", "/d", &line, "/f"]) {
            return Err("Windows did not let it start with the login".into());
        }
        start(&program)
    }

    pub fn uninstall() -> Result<(), String> {
        stop();
        quiet("reg", &["delete", RUN, "/v", NAME, "/f"]);
        Ok(())
    }

    pub fn restart() {
        if quiet("reg", &["query", RUN, "/v", NAME]) {
            stop();
            let _ = copy().and_then(|p| start(&p));
        }
    }
}

pub fn install() -> Result<(), String> {
    crate::config::Config::load()?;
    if crate::serve::nominal().is_none() {
        eprintln!("nominal was not found on this computer. Install it first: https://github.com/nomfpv/nominal\n");
    }
    system::install()
}

pub fn uninstall() -> Result<(), String> {
    system::uninstall()?;
    println!("nominal-remote is off. The program and its settings are still there.");
    Ok(())
}

pub fn restart() {
    system::restart();
}

#[cfg(test)]
mod tests {
    #[test]
    fn beside_maki_it_stays_where_it_is() {
        let dir = std::env::temp_dir().join(format!("nominal-remote-beside-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        assert!(!super::with_nominal(&dir.join("nominal-remote")));
        std::fs::write(dir.join("maki"), "").unwrap();
        assert!(super::with_nominal(&dir.join("nominal-remote")));
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
