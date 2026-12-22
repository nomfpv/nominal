//! Asks a provider for its model list, to see whether it takes a key. Costs nothing.

use std::io::Write;
use std::process::{Command, Stdio};

const NONE: [&str; 0] = [];

fn request(id: &str) -> Option<(&'static str, &'static str, &'static [&'static str])> {
    Some(match id {
        "vibe" | "api" => ("https://api.mistral.ai/v1/models", "Authorization: Bearer ", &NONE),
        // Its model list is there for any key. An empty request is refused either way: 401 for a wrong key, else 400 or 422.
        "freepi" => ("https://inference.freepi.ai/v1/chat/completions", "Authorization: Bearer ", &["Content-Type: application/json"]),
        "google" => ("https://generativelanguage.googleapis.com/v1beta/models", "x-goog-api-key: ", &NONE),
        "claude" => ("https://api.anthropic.com/v1/models", "x-api-key: ", &["anthropic-version: 2023-06-01"]),
        _ => return None,
    })
}

/// A subscription token can only be tried in Claude Code
pub fn possible(id: &str) -> bool {
    request(id).is_some()
}

pub fn no_window(_cmd: &mut Command) {
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(_cmd, 0x0800_0000);
}

pub fn run(id: &str, key: &str) -> Result<String, String> {
    let (url, header, more) = request(id).ok_or("This key can't be tested.")?;
    if cfg!(test) {
        return verdict(if key.contains("good") { "200" } else { "401" }); // no network in tests
    }
    let mut cmd = Command::new("curl");
    // Output: only the status code. The key goes in through stdin, a command line could be seen by others.
    cmd.args(["-s", "--max-time", "15", "-o", if cfg!(windows) { "NUL" } else { "/dev/null" }, "-w", "%{http_code}", "-K", "-", url]);
    for h in more {
        cmd.args(["-H", h]);
    }
    if id == "freepi" {
        cmd.args(["-d", "{}"]);
    }
    no_window(&mut cmd);
    let mut child =
        cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().map_err(|_| "Can't test it: curl is missing.")?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = writeln!(stdin, "header = \"{header}{}\"", key.replace(['\\', '"', '\n'], ""));
    }
    let out = child.wait_with_output().map_err(|e| e.to_string())?;
    match String::from_utf8_lossy(&out.stdout).trim() {
        "400" | "422" if id == "freepi" => verdict("200"),
        code => verdict(code),
    }
}

fn verdict(code: &str) -> Result<String, String> {
    match code {
        "200" => Ok("The key works.".into()),
        "400" | "401" | "403" => Err("The provider does not accept this key. Check it, or create a new one.".into()),
        "402" => Err("The key is right, but there is no budget left.".into()),
        "429" => Ok("The key works, but its limit is reached right now.".into()),
        "000" | "" => Err("No connection to the provider. Are you online?".into()),
        c => Err(format!("The provider answered with error {c}. Try again later.")),
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn verdicts() {
        assert!(super::verdict("200").is_ok());
        assert!(super::verdict("401").unwrap_err().contains("not accept"));
        assert!(super::verdict("000").unwrap_err().contains("online"));
        assert!(super::possible("vibe") && !super::possible("claude-token"));
    }
}
