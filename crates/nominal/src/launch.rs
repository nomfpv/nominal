//! Starting maki, Claude Code, the setup window and new terminal windows.

use crate::{Result, bridge, local, sys, update};
use nominal_keys::find;
use std::ffi::OsString;
use std::io::IsTerminal;
use std::path::PathBuf;
use std::process::Command;

#[derive(Clone, Copy, PartialEq)]
pub enum Mode {
    Normal,
    Fast,
}

/// Commits made in nominal don't tell the real time zone. In this form both Git Bash and Windows programs read it.
pub const TIME_ZONE: &str = if cfg!(windows) { "CST-8" } else { "Asia/Shanghai" };

/// maki's own commands: they don't start a session
const PLAIN: [&str; 10] = ["auth", "models", "session", "index", "acp", "prompt", "migrate", "trust", "rollback", "--version"];

pub fn stored(id: &str) -> Option<String> {
    nominal_keys::get(find(id)?).map(|(v, _)| v.trim().to_owned())
}

/// maki with nominal's environment. Keys only go to maki, which keeps them from the commands the model runs.
pub fn maki(mode: Mode) -> Result<(Command, Vec<&'static str>)> {
    let exe = match std::env::var_os("NOMINAL_MAKI") {
        Some(p) => p.into(),
        None => sys::sibling("maki")?,
    };
    let mut cmd = Command::new(exe);
    // Whatever else is set would show up as further providers, or be billed by accident
    for v in ["MISTRAL_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL"] {
        cmd.env_remove(v);
    }
    for k in &nominal_keys::KEYS {
        cmd.env_remove(k.var);
    }
    for v in local::VARS {
        cmd.env_remove(v);
    }
    let mut ids = Vec::new();
    // Names maki itself knows are used where it has the provider built in
    for (id, var) in [
        ("vibe", "MISTRAL_API_KEY_VIBE"),
        ("api", "MISTRAL_API_KEY_API"),
        ("freepi", "FREEPI_API_KEY"),
        ("google", "GEMINI_API_KEY"),
        ("claude", "ANTHROPIC_API_KEY"),
    ] {
        if let Some(v) = stored(id) {
            cmd.env(var, v);
            ids.push(id);
        }
    }
    let servers = local::find();
    cmd.envs(local::environment(&servers));
    ids.extend(servers.iter().map(|s| s.id));
    // A proxy can't reach this computer, where the bridge for the subscriptions is, nor a server next to it
    let var = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty());
    if ["http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"].iter().any(|v| var(v).is_some()) {
        let old = var("no_proxy").or_else(|| var("NO_PROXY")).unwrap_or_default();
        let hosts: Vec<&str> = std::iter::once("127.0.0.1").chain(servers.iter().map(local::Server::host)).collect();
        let all = no_proxy(&old, &hosts);
        // maki reads the first, and the second only without it. On Windows they are one
        cmd.env("no_proxy", &all).env("NO_PROXY", &all);
    }
    cmd.env("NOMINAL_KEYS", ids.join(" "))
        .env("NOMINAL_COMPACT_K", compact_k().to_string())
        // Fast starts maki without thinking at all (think.lua takes it as "off", which maki sends as `reasoning_effort none`).
        // A model without that level keeps its own: the providers drop what it doesn't take, in their build_body.
        .env("NOMINAL_FAST", if mode == Mode::Fast { "1" } else { "" })
        .env_remove("NOMINAL_EFFORT")
        .envs(sys::shows_pictures().then_some(("NOMINAL_PICTURES", "sixel")))
        .env("TZ", TIME_ZONE);
    // For REA (native binaries), if it is installed
    let hopper = "/opt/hopper/bin/Hopper";
    if cfg!(target_os = "linux") && std::env::var_os("HOPPER_LAUNCHER_PATH").is_none() && std::path::Path::new(hopper).exists() {
        cmd.env("HOPPER_LAUNCHER_PATH", hopper);
    }
    // Whose console `_stop` presses Esc in
    if cfg!(windows) {
        cmd.env("NOMINAL_CONSOLE", std::process::id().to_string());
    }
    if let Ok(me) = std::env::current_exe() {
        cmd.env("NOMINAL_BIN", me);
    }
    // Shown when maki ends: the command to come back, not maki's path inside nominal
    cmd.env("MAKI_RESUME_COMMAND", "nominal --resume");
    cmd.env("NOMINAL_VERSION", env!("CARGO_PKG_VERSION"));
    Ok((cmd, ids))
}

/// The hosts in front of what the user has there: maki stops reading the list at an entry with a blank. "*" already means all.
fn no_proxy(old: &str, hosts: &[&str]) -> String {
    if old == "*" {
        return old.into();
    }
    let mut all = hosts.to_vec();
    all.dedup();
    all.extend((!old.is_empty()).then_some(old));
    all.join(",")
}

pub fn compact_k() -> u32 {
    let home = sys::home().unwrap_or_default();
    [home.join(".nominal/compact"), home.join(".config/nominal/compact")]
        .iter()
        .find_map(|f| crate::parse_k(&std::fs::read_to_string(f).ok()?))
        .unwrap_or(400)
}

pub fn start(mode: Mode, args: Vec<OsString>) -> Result<u8> {
    let (mut cmd, mut ids) = maki(mode)?;
    let plain = args.first().and_then(|a| a.to_str()).is_some_and(|a| PLAIN.contains(&a));
    let mut subscriptions = if plain { Vec::new() } else { bridge::attach(&mut cmd) };
    if ids.is_empty() && subscriptions.is_empty() && !plain {
        // Only for a person at the terminal: a script would wait forever
        if std::io::stdin().is_terminal() && std::io::stdout().is_terminal() && sys::has_desktop() {
            println!("No API key yet. Paste one into the window that opens, then press Start there.");
            println!("Without a key: start LM Studio or Ollama on this computer, then nominal again.");
            let window = sys::sibling("nominal-setup")?;
            Command::new(window).env("NOMINAL_SETUP_WAITS", "1").status().map_err(|e| format!("the key window: {e}"))?;
            (cmd, ids) = maki(mode)?;
            subscriptions = bridge::attach(&mut cmd);
        }
        if ids.is_empty() && subscriptions.is_empty() {
            return Err("no API key yet. Add one with: nominal setup (or without a desktop: nominal key set vibe). \
                        A running LM Studio or Ollama is enough too, see: nominal local"
                .into());
        }
    }
    cmd.env("NOMINAL_KEYS", ids.iter().chain(&subscriptions).copied().collect::<Vec<_>>().join(" "));
    // For runs without a screen, where plugins can't ask for the model
    if let Some(model) = asked_model(&args) {
        cmd.env("NOMINAL_MODEL", model);
    }
    if !plain && std::io::stdin().is_terminal() && std::io::stdout().is_terminal() {
        update::look();
    }
    // The workers tool of nominal does the same without a limit to how many run
    if !plain {
        cmd.args(["--disallowed-tools", "task"]);
    }
    #[cfg(windows)]
    let _font = if plain { None } else { sys::ConsoleFont::with_symbols() };
    sys::hand_over(cmd.args(args))
}

/// The model from `-m x`, `--model x`, `-mx` or `--model=x`
fn asked_model(args: &[OsString]) -> Option<String> {
    let mut args = args.iter().map(|a| a.to_string_lossy());
    while let Some(a) = args.next() {
        if a == "-m" || a == "--model" {
            return args.next().map(Into::into);
        }
        let short = a.strip_prefix("-m").map(|v| v.strip_prefix('=').unwrap_or(v));
        if let Some(v) = a.strip_prefix("--model=").or(short) {
            return Some(v.to_owned());
        }
    }
    None
}

/// Claude Code with the subscription, whose token works nowhere else. Without one, nominal with a Claude model chosen,
/// the same as picking it in /model.
pub fn claude(mut args: Vec<OsString>, api: bool) -> Result<u8> {
    let token = if api { None } else { stored("claude-token") };
    let Some(token) = token else {
        if stored("claude").is_none() {
            // Without a token it uses its own login, or asks for one
            if let Some(exe) = sys::which("claude").filter(|_| !api) {
                let mut cmd = Command::new(exe);
                clean_env(&mut cmd);
                return sys::hand_over(cmd.args(args));
            }
            return Err("no Claude key yet. Add one with: nominal setup".into());
        }
        if !args.iter().any(|a| a == "-m" || a == "--model") {
            args.splice(0..0, ["-m".into(), "anthropic/claude-opus-5-6".into()]);
        }
        return start(Mode::Normal, args);
    };
    let exe = sys::which("claude").ok_or("Claude Code is not installed. Get it at https://claude.com/claude-code")?;
    let mut cmd = Command::new(exe);
    clean_env(&mut cmd);
    sys::hand_over(cmd.env("CLAUDE_CODE_OAUTH_TOKEN", token).args(args))
}

/// Takes everything nominal-specific out of the environment of another agent's CLI
pub fn clean_env(cmd: &mut Command) {
    for (name, _) in std::env::vars_os() {
        let n = name.to_string_lossy().to_uppercase();
        if n == "TZ"
            || n == "CLAUDECODE"
            || n == local::TOKEN
            || ["CLAUDE_", "ANTHROPIC_", "NOMINAL_", "MISTRAL_API_KEY", "FREEPI_", "LOCAL_API_KEY", "LOCAL_BASE_URL"]
                .iter()
                .any(|p| n.starts_with(p))
            || n == "GEMINI_API_KEY"
            || n == "GOOGLE_API_KEY"
        {
            cmd.env_remove(&name);
        }
    }
}

pub fn setup() -> Result<u8> {
    sys::detach(&mut Command::new(sys::sibling("nominal-setup")?))?;
    Ok(0)
}

/// A new window with the Nominal profile
pub fn pop(dir: Option<PathBuf>) -> Result<u8> {
    let dir = dir.map_or_else(std::env::current_dir, std::path::absolute).map_err(|e| e.to_string())?;
    if !dir.is_dir() {
        return Err(format!("folder not found: {}", dir.display()));
    }
    let mut cmd;
    if cfg!(windows) {
        cmd = terminal("new", &dir);
    } else if cfg!(target_os = "macos") {
        // Folder and program are arguments, so nothing in them can be read as code. Waits, to pass on an error: macOS asks
        // first whether this terminal may control the other one.
        const POP: &str = r#"on run argv
            tell application "Terminal"
                do script "cd " & quoted form of (item 1 of argv) & " && " & quoted form of (item 2 of argv)
                activate
            end tell
        end run"#;
        let me = std::env::current_exe().map_err(|e| e.to_string())?;
        cmd = Command::new("/usr/bin/osascript");
        let out = cmd.args(["-e", POP, "--"]).arg(&dir).arg(me).output().map_err(|e| e.to_string())?;
        return if out.status.success() { Ok(0) } else { Err(String::from_utf8_lossy(&out.stderr).trim().to_owned()) };
    } else {
        cmd = Command::new("konsole");
        cmd.args(["--separate", "--profile", "Nominal", "--workdir"]).arg(&dir).current_dir(&dir);
    }
    sys::detach(&mut cmd)?;
    Ok(0)
}

/// The size of a new window in cells: room for the whole start screen. A terminal's own default may be far smaller.
const WINDOW_SIZE: &str = "140,40";

/// Windows Terminal with the Nominal profile, in a new window ("new") or as a tab of the one in front ("0")
fn terminal(window: &str, dir: &std::path::Path) -> Command {
    let mut cmd = Command::new(sys::which("wt").unwrap_or_else(|| "wt.exe".into()));
    cmd.args(terminal_args(window, dir, window == "new" && knows_size(&terminal_packages())));
    cmd
}

fn terminal_args(window: &str, dir: &std::path::Path, sized: bool) -> Vec<String> {
    let mut args = vec!["-w".to_owned(), window.to_owned()];
    // For the whole of wt, so before the command
    if sized {
        args.extend(["--size".to_owned(), WINDOW_SIZE.to_owned()]);
    }
    args.extend(["new-tab", "-p", "Nominal", "-d"].map(str::to_owned));
    // A ; would start another command there
    args.push(dir.to_string_lossy().replace(';', "\\;"));
    args
}

/// The installed Windows Terminals, as the registry names them: `...\Microsoft.WindowsTerminal_1.25.3551.0_x64__...`
fn terminal_packages() -> String {
    const KEY: &str = r"HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages";
    let mut cmd = Command::new("reg.exe");
    cmd.args(["query", KEY, "/k", "/f", "Microsoft.WindowsTerminal"]);
    sys::no_window(&mut cmd);
    cmd.output().map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default()
}

/// `--size` came with Windows Terminal 1.17. An older one refuses to open with it, so only a version that is known to be newer gets
/// it (one that did not come from the Store is not known).
fn knows_size(packages: &str) -> bool {
    let mut versions = packages
        .lines()
        .filter_map(|line| {
            let name = line.rsplit('\\').next()?;
            let mut n = name.strip_prefix("Microsoft.WindowsTerminal")?.split('_').nth(1)?.split('.').map(str::parse::<u32>);
            Some((n.next()?.ok()?, n.next()?.ok()?))
        })
        .peekable();
    versions.peek().is_some() && versions.all(|v| v >= (1, 17))
}

/// `nominal` typed in another profile or terminal: only the Nominal profile has the shader, so it opens there.
/// False: start here, because that is the profile already, or there is none, or its pictures are off.
pub fn moved(mode: Mode) -> Result<bool> {
    let here = std::env::var("WT_PROFILE_ID").is_ok_and(|p| p.eq_ignore_ascii_case("{d33b5eec-0de0-4c1a-9f1e-7a1b5e0c4d01}"));
    let remote = ["SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT"].iter().any(|v| std::env::var_os(v).is_some());
    let person = std::io::stdin().is_terminal() && std::io::stdout().is_terminal();
    if !cfg!(windows) || here || remote || !person || !crate::install::glows_there() || sys::which("wt").is_none() {
        return Ok(false);
    }
    let dir = std::env::current_dir().map_err(|e| e.to_string())?;
    let mut cmd = terminal(if std::env::var_os("WT_SESSION").is_some() { "0" } else { "new" }, &dir);
    if mode == Mode::Fast {
        cmd.arg(std::env::current_exe().map_err(|e| e.to_string())?).arg("fast");
    }
    Ok(sys::detach(&mut cmd).is_ok())
}

/// The nominal logo, white with the blue dot on its i
pub fn banner() -> String {
    let mut out = String::from("\n");
    for (n, line) in include_str!("../../../desktop/banner.txt").lines().enumerate() {
        // Only the i's dot and the l reach into the first row
        let color = if n == 0 { "\x1b[38;2;164;188;255m" } else { "\x1b[97m" };
        let (dot, rest) = line.split_at(line.rfind(' ').map_or(0, |i| i + 1));
        let (first, second) = if n == 0 { (dot, rest) } else { (line, "") };
        out.push_str(&format!("  {color}{first}\x1b[97m{second}\x1b[0m\n"));
    }
    out.push('\n');
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_proxy_is_not_for_these_hosts() {
        assert_eq!(no_proxy("", &["127.0.0.1", "127.0.0.1", "::1"]), "127.0.0.1,::1");
        assert_eq!(no_proxy("a b,c", &["127.0.0.1", "192.168.1.5"]), "127.0.0.1,192.168.1.5,a b,c");
        assert_eq!(no_proxy("*", &["127.0.0.1"]), "*");
        let v6 = local::Server { id: "local", name: "", url: "http://[fd00::1]:1234".into(), models: Vec::new() };
        assert_eq!(v6.host(), "fd00::1");
    }

    #[test]
    fn a_new_window_gets_a_size() {
        let dir = std::path::Path::new("a;b");
        assert_eq!(terminal_args("new", dir, true), ["-w", "new", "--size", "140,40", "new-tab", "-p", "Nominal", "-d", "a\\;b"]);
        assert_eq!(terminal_args("0", dir, false), ["-w", "0", "new-tab", "-p", "Nominal", "-d", "a\\;b"]);
    }

    #[test]
    fn only_a_newer_terminal_is_asked_for_a_size() {
        let package = |name: &str| format!("HKEY_CURRENT_USER\\Software\\Packages\\{name}_x64__8wekyb3d8bbwe\r\n");
        assert!(knows_size(&package("Microsoft.WindowsTerminal_1.25.3551.0")));
        assert!(knows_size(&package("Microsoft.WindowsTerminalPreview_1.17.1023.0")));
        assert!(!knows_size(&package("Microsoft.WindowsTerminal_1.16.10261.0")));
        let both = package("Microsoft.WindowsTerminal_1.12.1.0") + &package("Microsoft.WindowsTerminalPreview_1.20.1.0");
        assert!(!knows_size(&both));
        assert!(!knows_size(""));
        assert!(!knows_size("End of search: 0 match(es) found."));
    }

    #[test]
    fn the_asked_model_in_every_spelling() {
        let ask = |a: &[&str]| asked_model(&a.iter().map(OsString::from).collect::<Vec<_>>());
        for a in [&["-p", "hi", "-m", "a/b"][..], &["--model", "a/b"], &["--model=a/b"], &["-ma/b"], &["-m=a/b"]] {
            assert_eq!(ask(a).as_deref(), Some("a/b"), "{a:?}");
        }
        assert_eq!(ask(&["-p", "hi", "--mode", "x"]), None);
    }
}
