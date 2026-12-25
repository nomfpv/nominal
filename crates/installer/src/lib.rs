//! What nominal-install.exe and nominal-uninstall.exe share: the places nominal uses on Windows,
//! the entry under the installed apps, and the user's PATH.  Plain programs in a console window:
//! they say what they do and wait for Enter at the end, so a double-click shows the result.

use std::io::{BufRead, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};

pub type Result<T = ()> = std::result::Result<T, String>;

/// Where Windows lists nominal under the installed apps
pub const APP_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\nominal";

pub fn var(name: &str) -> Result<PathBuf> {
    std::env::var_os(name).map(PathBuf::from).ok_or_else(|| format!("{name} is not set"))
}

/// %LOCALAPPDATA%\nominal: the programs in bin, the desktop parts, the keys
pub fn base() -> Result<PathBuf> {
    Ok(var("LOCALAPPDATA")?.join("nominal"))
}

pub fn step(text: &str) {
    println!("==> {text}");
}

/// Waits for Enter, so the window stays open after a double-click
pub fn pause(quiet: bool) {
    if !quiet {
        print!("\nPress Enter to close this window.");
        let _ = std::io::stdout().flush();
        let _ = std::io::stdin().lock().read_line(&mut String::new());
    }
}

/// A yes or no; Enter alone is `default`
pub fn ask(question: &str, default: bool) -> bool {
    print!("{question} {} ", if default { "[Y/n]" } else { "[y/N]" });
    let _ = std::io::stdout().flush();
    let mut line = String::new();
    let _ = std::io::stdin().lock().read_line(&mut line);
    match line.trim().to_lowercase().as_str() {
        "" => default,
        a => a.starts_with('y') || a.starts_with('j'),
    }
}

/// reg.exe, quietly; true if it worked
pub fn reg(args: &[&str]) -> bool {
    Command::new("reg").args(args).stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s| s.success())
}

/// A value from the registry, as `reg query` shows it
pub fn reg_value(key: &str, name: &str) -> Option<String> {
    let out = Command::new("reg").args(["query", key, "/v", name]).stderr(Stdio::null()).output().ok()?;
    let text = String::from_utf8_lossy(&out.stdout).into_owned();
    text.lines().find_map(|l| {
        let l = l.trim_start();
        let rest = l.strip_prefix(name)?.trim_start();
        let (_kind, value) = rest.split_once(char::is_whitespace)?;
        Some(value.trim().to_owned())
    })
}

/// %VARIABLES% in a value from the registry, filled in
pub fn expand(text: &str) -> String {
    let (mut out, mut rest) = (String::new(), text);
    while let Some(start) = rest.find('%') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        match after.find('%').map(|end| (&after[..end], end)) {
            Some((name, end)) if !name.is_empty() && std::env::var(name).is_ok() => {
                out.push_str(&std::env::var(name).unwrap_or_default());
                rest = &after[end + 1..];
            }
            _ => {
                out.push('%');
                rest = after;
            }
        }
    }
    out + rest
}

/// A folder of the user's shell: Desktop, Programs (the start menu)
pub fn shell_folder(name: &str) -> Option<PathBuf> {
    let key = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders";
    reg_value(key, name).map(|v| PathBuf::from(expand(&v)))
}

/// The user's PATH without `dir`, or with it at the end
pub fn edit_path(dir: &str, add: bool) {
    let path = reg_value(r"HKCU\Environment", "Path").unwrap_or_default();
    let mut parts: Vec<&str> = path.split(';').filter(|p| !p.is_empty()).collect();
    let had = parts.iter().any(|p| p.eq_ignore_ascii_case(dir));
    if had == add {
        return;
    }
    if add {
        parts.push(dir);
    } else {
        parts.retain(|p| !p.eq_ignore_ascii_case(dir));
    }
    reg(&["add", r"HKCU\Environment", "/v", "Path", "/t", "REG_EXPAND_SZ", "/d", &parts.join(";"), "/f"]);
    environment_changed();
}

/// Tells running programs (Explorer above all) that the environment changed
#[cfg(windows)]
pub fn environment_changed() {
    use windows_sys::Win32::UI::WindowsAndMessaging::{HWND_BROADCAST, SMTO_ABORTIFHUNG, SendMessageTimeoutW, WM_SETTINGCHANGE};
    let what: Vec<u16> = "Environment".encode_utf16().chain([0]).collect();
    let mut result = 0;
    // SAFETY: `what` ends with a zero and lives until the call returns
    unsafe {
        SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0, what.as_ptr() as isize, SMTO_ABORTIFHUNG, 2000, &mut result);
    }
}
#[cfg(not(windows))]
pub fn environment_changed() {}

#[cfg(test)]
mod tests {
    #[test]
    fn variables_are_filled_in() {
        // SAFETY: the only test that sets it
        unsafe { std::env::set_var("NOMINAL_TEST_DIR", r"C:\Users\a") };
        assert_eq!(super::expand(r"%NOMINAL_TEST_DIR%\Desktop"), r"C:\Users\a\Desktop");
        assert_eq!(super::expand("100%"), "100%");
        assert_eq!(super::expand("%NOMINAL_NOT_SET%x"), "%NOMINAL_NOT_SET%x");
    }
}
