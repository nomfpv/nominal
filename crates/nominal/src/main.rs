//! nominal: starts maki with nominal's keys, settings and plugins, and everything around it.

mod agent;
mod ask;
mod bridge;
mod cli;
mod install;
mod launch;
mod local;
mod mcp;
mod project;
mod remote;
mod sys;
mod update;
mod usage;

use nominal_keys::{KEYS, Source};
use std::ffi::OsString;
use std::io::{IsTerminal, Read, Write};
use std::process::ExitCode;

pub type Result<T> = std::result::Result<T, String>;

const HELP: &str = "\
Start
  nominal                   in this folder (short: ds). In Windows Terminal it opens its own tab, for the graphics
  nominal here              in this tab, whatever it looks like
  nominal <folder>          in a new window, in that folder
  nominal pop               in a new window, in this folder
  nominal fast              without thinking: faster, fewer tokens

Inside nominal, press F1: a menu with everything it can do.
Ctrl+L or /model switches between DeepSeek, Mistral, GLM, Gemini and Claude, also in the middle of a chat.
The Claude and Antigravity subscriptions are there too, if claude and agy are installed and logged in.
So are the models of LM Studio and Ollama while they run on this computer, without a key.

Set up
  nominal setup             the window for your API keys
  nominal key               the same as text: key set <name>, key remove <name>
  nominal local             models on this computer (LM Studio, Ollama): local <address>, local auto, local off
  nominal mcp               MCP servers: list, add, add-http, remove
  nominal compact <k>       summarize long chats before they reach this many thousand tokens (default 400)
  nominal glow              pictures by the graphics card in Windows Terminal: on, off

Look after it
  nominal remote            the running chats on your phone (leaf, over SSH): on, off
  nominal-remote install    the same in the phone app for Android and iOS, over the local network
  nominal usage             how much Mistral budget is left
  nominal doctor            check that everything works
  nominal update            get the newest version. It also comes by itself: update off, update on
  nominal uninstall         remove nominal; it asks whether your keys, chats and settings go too
  nominal claude            Claude Code itself, with your Claude subscription
  nominal agent             agents of any provider for another agent: run, models, list, show, stop

Everything else goes to miku: nominal -c continues the last chat, nominal -p \"question\" just answers.";

/// What people type, for the hint after a typo
const COMMANDS: [&str; 17] = [
    "fast",
    "claude",
    "claude-api",
    "pop",
    "setup",
    "key",
    "compact",
    "glow",
    "local",
    "usage",
    "remote",
    "mcp",
    "agent",
    "update",
    "doctor",
    "uninstall",
    "help",
];

/// The command somebody probably meant: one letter wrong, missing, too much, or two swapped
fn meant(typed: &str) -> Option<&'static str> {
    let typed = typed.to_lowercase();
    match typed.as_str() {
        "keys" => return Some("key"),
        "login" | "settings" | "config" => return Some("setup"),
        "budget" => return Some("usage"),
        "upgrade" => return Some("update"),
        _ => {}
    }
    let near = |a: &[u8], b: &[u8]| {
        let start = a.iter().zip(b).take_while(|(x, y)| x == y).count();
        let end = a[start..].iter().rev().zip(b[start..].iter().rev()).take_while(|(x, y)| x == y).count();
        let (a, b) = (&a[start..a.len() - end], &b[start..b.len() - end]);
        (a.len() <= 1 && b.len() <= 1) || (a.len() == 2 && b.len() == 2 && a[0] == b[1] && a[1] == b[0])
    };
    COMMANDS.into_iter().find(|c| near(typed.as_bytes(), c.as_bytes()))
}

fn main() -> ExitCode {
    quiet_on_closed_pipe();
    let mut args: Vec<OsString> = std::env::args_os().collect();
    let name = sys::stem(&args.remove(0));
    // nominal-fast, nominal-usage, ... are the same program under another name
    if let Some(sub) = name.strip_prefix("nominal-").filter(|s| !s.is_empty()) {
        args.insert(0, if sub == "here" { "here".into() } else { sub.into() });
    }
    match run(args) {
        Ok(code) => ExitCode::from(code),
        Err(e) => {
            eprintln!("nominal: {e}");
            ExitCode::from(1)
        }
    }
}

/// `nominal agent list | head`: once head has read enough, printing fails. Rust panics then, and with panic = "abort" the
/// desktop reports a crash. It ends quietly instead, as other programs do
fn quiet_on_closed_pipe() {
    let before = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let text = info.payload().downcast_ref::<String>().map(String::as_str).or_else(|| info.payload().downcast_ref::<&str>().copied());
        if text.is_some_and(|t| t.starts_with("failed printing to std") && t.contains("Broken pipe")) {
            std::process::exit(141); // as the shell reports one ended by SIGPIPE
        }
        before(info);
    }));
}

fn run(mut args: Vec<OsString>) -> Result<u8> {
    let first = args.first().and_then(|a| a.to_str()).unwrap_or("").to_owned();
    if !first.starts_with('_') && !matches!(first.as_str(), "install" | "uninstall" | "help" | "--help" | "-h" | "--version" | "-V") {
        install::first_start()?;
    }
    let mut rest = || args.split_off(1);
    match first.as_str() {
        "here" => launch::start(launch::Mode::Normal, rest()),
        "fast" => {
            let args = rest();
            if args.is_empty() && launch::moved(launch::Mode::Fast)? {
                return Ok(0);
            }
            launch::start(launch::Mode::Fast, args)
        }
        "claude" => launch::claude(rest(), false),
        "claude-api" => launch::claude(rest(), true),
        "pop" => launch::pop(rest().first().map(Into::into)),
        "setup" => launch::setup(),
        "key" => key(&sys::strings(rest())?),
        "compact" => compact(&sys::strings(rest())?),
        "glow" => install::glow(&sys::strings(rest())?),
        "local" => local::run(&sys::strings(rest())?),
        "usage" => usage::show(),
        "mcp" => mcp::run(rest()),
        "remote" => remote::run(&sys::strings(rest())?),
        "agent" => agent::run(&sys::strings(rest())?),
        "install" => install::run(&sys::strings(rest())?),
        "update" => update::run(&sys::strings(rest())?),
        "doctor" => install::doctor(),
        "uninstall" => install::uninstall(&sys::strings(rest())?),
        "help" | "--help" | "-h" => {
            print!("{}", launch::banner());
            println!("{}", if cfg!(target_os = "macos") { HELP.replace("Ctrl+", "⌃").replace("F1", "fn F1") } else { HELP.into() });
            Ok(0)
        }
        // Used by the plugins
        "_bridge" => bridge::run(),
        "_local" => local::print(&sys::strings(rest())?),
        "_start" => project::start(&sys::strings(rest())?),
        "_check" => project::check(&sys::strings(rest())?),
        "_learn" => project::learn_from(&sys::strings(rest())?),
        "_update" => update::check(),
        "_notify" => sys::notify(&sys::strings(rest())?),
        "_stop" => sys::press_esc_twice(),
        "_window" => remote::window(&sys::strings(rest())?),
        "_pixels" => pixels(&sys::strings(rest())?),
        "_open" => sys::open(&sys::strings(rest())?),
        "_miku" => install::miku(&sys::strings(rest())?),
        _ => {
            if args.is_empty() && launch::moved(launch::Mode::Normal)? {
                return Ok(0);
            }
            if args.len() == 1 && !first.starts_with('-') && std::path::Path::new(&args[0]).is_dir() {
                return launch::pop(Some((&args[0]).into()));
            }
            // A single word is hardly a task: more likely a command with a typo
            if let ([_], Some(c)) = (&args[..], meant(&first)) {
                return Err(format!("there is no command '{first}'. Did you mean: nominal {c}"));
            }
            launch::start(launch::Mode::Normal, args)
        }
    }
}

fn key(args: &[String]) -> Result<u8> {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let find = |id: &str| {
        nominal_keys::find(id)
            .ok_or_else(|| format!("unknown key '{id}'. Known: {}", KEYS.iter().map(|k| k.id).collect::<Vec<_>>().join(", ")))
    };
    match args[..] {
        [] | ["status"] => {
            for k in &KEYS {
                let state = match nominal_keys::get(k) {
                    Some((_, Source::Stored)) => "stored",
                    Some((_, Source::Env)) => "from an environment variable",
                    None => "missing",
                };
                println!("  {:<13} {state}", k.id);
            }
        }
        ["set", id] => {
            let k = find(id)?;
            eprintln!("Get it at {}", k.url);
            let mut value = String::new();
            if std::io::stdin().is_terminal() {
                eprint!("Paste the {} key (hidden): ", k.label);
                let _ = std::io::stderr().flush();
                value = sys::read_hidden().map_err(|e| e.to_string())?;
                eprintln!();
            } else {
                std::io::stdin().read_to_string(&mut value).map_err(|e| e.to_string())?;
            }
            nominal_keys::check(k, value.trim())?;
            nominal_keys::set(k, &value).map_err(|e| format!("could not store the key: {e}"))?;
            println!("{} key stored. New sessions offer its models in /model.", k.label);
        }
        ["remove", id] => {
            let k = find(id)?;
            nominal_keys::remove(k).map_err(|e| format!("could not remove the key: {e}"))?;
            println!("{} key removed.", k.label);
            if nominal_keys::get(k).is_some() {
                println!("It is still set in an environment variable, so nominal keeps using that one.");
            }
        }
        _ => return Err("usage: nominal key [set <name> | remove <name>]".into()),
    }
    Ok(0)
}

fn compact(args: &[String]) -> Result<u8> {
    let Some(arg) = args.first() else {
        println!("auto-compact window: {}k (for newly started sessions)", launch::compact_k());
        return Ok(0);
    };
    let k = parse_k(arg).ok_or("usage: nominal compact <k>, for example nominal compact 400 (at least 10)")?;
    if k > 1000 {
        eprintln!("The model's context is 1M tokens, so a larger window never triggers.");
    }
    let file = sys::nominal_dir()?.join("compact");
    std::fs::write(&file, format!("{k}\n")).map_err(|e| format!("{}: {e}", file.display()))?;
    println!("auto-compact window: {k}k (for newly started sessions; running ones keep theirs)");
    Ok(0)
}

/// `_pixels <image> <max width> <max height> <file>`: the picture as raw RGB for the viewer. Prints its size.
fn pixels(args: &[String]) -> Result<u8> {
    let [file, w, h, out] = args else { return Err("usage: _pixels <image> <w> <h> <file>".into()) };
    let (w, h) = (w.parse().map_err(|_| "bad width")?, h.parse().map_err(|_| "bad height")?);
    let mut reader = image::ImageReader::open(file).and_then(|r| r.with_guessed_format()).map_err(|e| e.to_string())?;
    let mut limits = image::Limits::default();
    limits.max_alloc = Some(1 << 30);
    reader.limits(limits);
    let mut img = reader.decode().map_err(|e| e.to_string())?;
    if img.width() > w || img.height() > h {
        img = img.resize(w, h, image::imageops::FilterType::Triangle);
    }
    // Transparent parts show the terminal's dark background
    let rgb: Vec<u8> = img
        .to_rgba8()
        .pixels()
        .flat_map(|p| {
            let a = p[3] as u32;
            [(p[0], 26), (p[1], 27), (p[2], 38)].map(|(c, bg)| ((c as u32 * a + bg * (255 - a)) / 255) as u8)
        })
        .collect();
    std::fs::write(out, rgb).map_err(|e| format!("{out}: {e}"))?;
    println!("{} {}", img.width(), img.height());
    Ok(0)
}

pub fn parse_k(s: &str) -> Option<u32> {
    s.trim().trim_end_matches(['k', 'K']).parse().ok().filter(|k| *k >= 10)
}

#[cfg(test)]
mod tests {
    #[test]
    fn typos() {
        use super::meant;
        for (typed, want) in [("setpu", "setup"), ("doctr", "doctor"), ("usagee", "usage"), ("Keys", "key"), ("updaet", "update")] {
            assert_eq!(meant(typed), Some(want), "{typed}");
        }
        for fine in ["index", "auth", "hello", "models"] {
            assert_eq!(meant(fine), None, "{fine}");
        }
    }

    #[test]
    fn compact_values() {
        assert_eq!(super::parse_k("400"), Some(400));
        assert_eq!(super::parse_k("250k\n"), Some(250));
        assert_eq!(super::parse_k("5"), None);
        assert_eq!(super::parse_k("abc"), None);
    }
}
