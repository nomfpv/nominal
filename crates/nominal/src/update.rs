//! Looks for a new release on GitHub once a day, in the background: starting nominal never waits for it. What was installed
//! from a release is replaced by the new one, for the next start. Installed from a repository it is only told, because that
//! folder may hold somebody's work. `nominal update off` ends all of it.

use crate::{Result, install, sys};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

const LATEST: &str = "https://github.com/nomfpv/nominal/releases/latest";
const EVERY: Duration = Duration::from_secs(24 * 60 * 60);

/// What is known, for the plugin too: { version, state: "installed" | "available" }. Its age is the time of the last look.
fn known() -> Result<PathBuf> {
    Ok(sys::nominal_dir()?.join("update.json"))
}
fn switch() -> Result<PathBuf> {
    Ok(sys::nominal_dir()?.join("auto-update"))
}

fn off() -> bool {
    switch().is_ok_and(|f| std::fs::read_to_string(f).is_ok_and(|t| t.trim() == "off"))
}

pub fn run(args: &[String]) -> Result<u8> {
    match args.first().map(String::as_str) {
        None => {
            let code = install::update()?;
            let _ = std::fs::remove_file(known()?);
            Ok(code)
        }
        Some(s @ ("on" | "off")) => {
            install::write(&switch()?, s.as_bytes())?;
            println!("nominal {} new versions by itself", if s == "on" { "looks for" } else { "no longer looks for" });
            Ok(0)
        }
        _ => Err("usage: nominal update [on|off]".into()),
    }
}

/// Called at every start. Only the installed program does it, not one that was just built or is being tested.
pub fn look() {
    let installed = || {
        let me = std::env::current_exe().ok()?.canonicalize().ok()?;
        (me.parent()? == sys::bin_dir().ok()?.canonicalize().ok()?).then_some(me)
    };
    let fresh = |f: PathBuf| {
        let age = f.metadata().and_then(|m| m.modified()).ok().and_then(|t| SystemTime::now().duration_since(t).ok());
        age.is_some_and(|a| a < EVERY)
    };
    if off() || known().is_ok_and(fresh) {
        return;
    }
    if let Some(me) = installed() {
        let _ = sys::detach(Command::new(me).arg("_update"));
    }
}

/// `_update`: the look itself
pub fn check() -> Result<u8> {
    let file = known()?;
    let before: Value = std::fs::read(&file).ok().and_then(|t| serde_json::from_slice(&t).ok()).unwrap_or(json!({}));
    let note = |v: &Value| install::write(&file, v.to_string().as_bytes());
    note(&before)?; // so that a second window doesn't look too
    let mut curl = Command::new("curl");
    curl.args(["-sSI", "--proto", "=https", "--max-time", "20", "-w", "\n%{redirect_url}", LATEST]).stdin(Stdio::null());
    let out = curl.output().map_err(|e| format!("could not start curl: {e}"))?;
    let text = String::from_utf8_lossy(&out.stdout);
    let Some(version) = newer(text.lines().last().unwrap_or(""), env!("CARGO_PKG_VERSION")) else {
        return Ok(0);
    };
    if before["version"] == version && before["state"] == "installed" {
        return Ok(0); // the next start has it
    }
    let state = if !install::from_repository() && install::update_from_release().is_ok() { "installed" } else { "available" };
    note(&json!({"version": version, "state": state}))?;
    Ok(0)
}

/// The version at the end of ".../releases/tag/v2.1.0", if it is newer than ours
fn newer(url: &str, ours: &str) -> Option<String> {
    let numbers = |v: &str| {
        let n: Vec<u32> = v.split('.').map(str::parse).collect::<std::result::Result<_, _>>().ok()?;
        (n.len() == 3).then_some(n)
    };
    let version = url.trim().rsplit_once("/tag/v")?.1;
    (numbers(version)? > numbers(ours)?).then(|| version.to_owned())
}

#[cfg(test)]
mod tests {
    #[test]
    fn only_newer_versions() {
        let new = |v: &str| super::newer(&format!("https://github.com/nomfpv/nominal/releases/tag/{v}"), "2.0.9");
        assert_eq!(new("v2.0.10").as_deref(), Some("2.0.10"));
        assert_eq!(new("v3.0.0\r\n").as_deref(), Some("3.0.0"));
        for no in ["v2.0.9", "v1.9.9", "v2.1.0-beta", "v2.1", "nightly", ""] {
            assert_eq!(new(no), None, "{no}");
        }
        assert_eq!(super::newer("", "2.0.9"), None);
    }
}
