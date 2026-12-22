//! `nominal mcp`: edits maki's mcp.toml and keeps comments and everything else in it as they are.

use crate::{Result, launch, sys};
use serde_json::Value as Json;
use std::ffi::OsString;
use std::path::Path;
use toml_edit::{Array, DocumentMut, InlineTable, Item, Table, value};

const USAGE: &str = "\
nominal mcp                                        list the servers
nominal mcp add <name> [--env K=V] -- <command>    add a server that runs as a program
nominal mcp add-http <name> <url> [--header K=V]   add a server on the web
nominal mcp remove <name>                          remove one
nominal mcp enable|disable <name>                  switch one on or off
nominal mcp auth|logout ...                        log in to a server (maki)
With -l after \"mcp\" it is about this project only (.maki/mcp.toml), like: nominal mcp -l list";

pub fn run(args: Vec<OsString>) -> Result<u8> {
    let words = sys::strings(args.clone())?;
    let mut words: Vec<&str> = words.iter().map(String::as_str).collect();
    // Only before the server's own command: a -l there belongs to it
    let end = words.iter().position(|w| *w == "--").unwrap_or(words.len());
    let local = words[..end].iter().position(|w| *w == "-l" || *w == "--local");
    let file = if let Some(i) = local {
        words.remove(i);
        project_file()?
    } else {
        sys::maki_config()?.join("mcp.toml")
    };
    match words[..] {
        [] | ["list"] => {
            let doc = load(&file)?;
            let servers = doc.get("mcp").and_then(Item::as_table_like);
            if servers.is_none_or(|s| s.is_empty()) {
                println!("No MCP servers. Add one with: nominal mcp add <name> -- <command>");
            }
            for (name, s) in servers.into_iter().flat_map(|s| s.iter()) {
                println!("  {name:<16} {}", describe(s));
            }
            println!("In a session, /mcp shows whether they are connected.");
        }
        ["add", name, ref rest @ ..] => {
            let at = rest.iter().position(|a| *a == "--").ok_or(USAGE)?;
            let command = &rest[at + 1..];
            if command.is_empty() {
                return Err(USAGE.into());
            }
            let mut t = Table::new();
            t["command"] = value(command.iter().copied().collect::<Array>());
            pairs(&mut t, "environment", "--env", &rest[..at])?;
            add(&file, name, t)?;
        }
        ["add-http", name, url, ref rest @ ..] => {
            if !url.starts_with("https://") && !url.starts_with("http://") {
                return Err("the address must start with https:// or http://".into());
            }
            let mut t = Table::new();
            t["url"] = value(url);
            pairs(&mut t, "headers", "--header", rest)?;
            add(&file, name, t)?;
        }
        ["remove", name] => {
            let mut doc = load(&file)?;
            let gone = doc.get_mut("mcp").and_then(Item::as_table_like_mut).and_then(|s| s.remove(name));
            gone.ok_or_else(|| format!("no MCP server named {name}"))?;
            save(&file, &doc)?;
            println!("{name} removed.");
        }
        [word @ ("enable" | "disable"), name] => {
            let mut doc = load(&file)?;
            let s = doc.get_mut("mcp").and_then(|s| s.get_mut(name)).ok_or_else(|| format!("no MCP server named {name}"))?;
            s["enabled"] = value(word == "enable");
            save(&file, &doc)?;
            println!("{name} {word}d, for newly started sessions.");
        }
        ["auth" | "logout", ..] => {
            return sys::hand_over(launch::maki(launch::Mode::Normal)?.0.arg("mcp").args(args));
        }
        _ => return Err(format!("usage:\n{USAGE}")),
    }
    Ok(0)
}

/// Where maki looks for a project's servers: the top of the git checkout, otherwise this folder
fn project_file() -> Result<std::path::PathBuf> {
    let here = std::env::current_dir().map_err(|e| e.to_string())?;
    let top = here.ancestors().find(|d| d.join(".git").exists()).unwrap_or(&here);
    Ok(top.join(".maki").join("mcp.toml"))
}

fn load(file: &Path) -> Result<DocumentMut> {
    match std::fs::read_to_string(file) {
        Ok(t) => t.parse().map_err(|e| format!("{} is damaged: {e}", file.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(DocumentMut::new()),
        Err(e) => Err(format!("{}: {e}", file.display())),
    }
}

fn save(file: &Path, doc: &DocumentMut) -> Result<()> {
    crate::install::write(file, doc.to_string().as_bytes())
}

fn describe(s: &Item) -> String {
    let text = |k| s.get(k).and_then(Item::as_str);
    let mut out = match s.get("command").and_then(Item::as_array) {
        Some(c) => c.iter().filter_map(|v| v.as_str()).collect::<Vec<_>>().join(" "),
        None => text("url").unwrap_or("?").to_owned(),
    };
    if s.get("enabled").and_then(Item::as_bool) == Some(false) {
        out += "  (disabled)";
    }
    out
}

fn pairs(t: &mut Table, field: &str, flag: &str, args: &[&str]) -> Result<()> {
    let mut map = InlineTable::new();
    for pair in args.chunks(2) {
        let [f, kv] = pair else { return Err(USAGE.into()) };
        let (k, v) = kv.split_once('=').filter(|_| *f == flag).ok_or(USAGE)?;
        map.insert(k, v.into());
    }
    if !map.is_empty() {
        t[field] = value(map);
    }
    Ok(())
}

fn insert(doc: &mut DocumentMut, name: &str, t: Table) -> Result<()> {
    let servers = doc.entry("mcp").or_insert_with(|| {
        let mut t = Table::new();
        t.set_implicit(true);
        Item::Table(t)
    });
    let servers = servers.as_table_mut().ok_or("mcp.toml: [mcp] is not a table")?;
    if servers.contains_key(name) {
        return Err(format!("{name} exists already. Remove it first: nominal mcp remove {name}"));
    }
    servers.insert(name, Item::Table(t));
    Ok(())
}

fn add(file: &Path, name: &str, t: Table) -> Result<()> {
    if name.is_empty() || !name.chars().all(|c| c.is_ascii_alphanumeric() || "-_".contains(c)) {
        return Err("the name may only contain letters, digits, - and _".into());
    }
    let mut doc = load(file)?;
    insert(&mut doc, name, t)?;
    save(file, &doc)?;
    println!("{name} added, for newly started sessions.");
    Ok(())
}

/// The servers from the pi version's mcp.json
fn from_pi(json: &Json) -> DocumentMut {
    let mut doc = DocumentMut::new();
    for (name, s) in json["mcpServers"].as_object().into_iter().flatten() {
        let mut t = Table::new();
        if let Some(c) = s["command"].as_str() {
            let args = s["args"].as_array().into_iter().flatten().filter_map(Json::as_str);
            t["command"] = value(std::iter::once(c).chain(args).collect::<Array>());
        } else if let Some(u) = s["url"].as_str() {
            t["url"] = value(u);
        } else {
            continue;
        }
        for (from, to) in [("env", "environment"), ("headers", "headers")] {
            let map: InlineTable = s[from].as_object().into_iter().flatten().filter_map(|(k, v)| Some((k.as_str(), v.as_str()?))).collect();
            if !map.is_empty() {
                t[to] = value(map);
            }
        }
        if s["disabled"] == true || s["enabled"] == false {
            t["enabled"] = value(false);
        }
        let _ = insert(&mut doc, name, t);
    }
    doc
}

/// First install: take over what the pi version had, and add REA if it is there. Later installs leave the file alone.
pub fn first_setup() -> Result<()> {
    let file = sys::maki_config()?.join("mcp.toml");
    if file.exists() {
        return Ok(());
    }
    let old = std::fs::read(sys::nominal_dir()?.join("pi").join("mcp.json")).ok();
    let mut doc = from_pi(&old.and_then(|t| serde_json::from_slice(&t).ok()).unwrap_or(Json::Null));
    if sys::which("rea").is_some() {
        let mut t = Table::new();
        t["command"] = value(["rea", "mcp"].into_iter().collect::<Array>());
        let _ = insert(&mut doc, "rea", t);
    }
    let n = doc.get("mcp").and_then(Item::as_table).map_or(0, Table::len);
    if n > 0 {
        save(&file, &doc)?;
        println!("  {n} MCP servers set up");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn takes_over_pi_servers() {
        let doc = from_pi(&serde_json::json!({"mcpServers": {
            "a": {"command": "C:\\x\\node.exe", "args": ["s.js"], "env": {"K": "v"}},
            "b": {"url": "http://127.0.0.1:1/mcp", "exposure": "direct"},
            "c": {"disabled": true, "command": "c"}, "d": {}
        }}));
        let t: DocumentMut = doc.to_string().parse().unwrap();
        assert_eq!(t["mcp"]["a"]["command"][0].as_str(), Some("C:\\x\\node.exe"));
        assert_eq!(t["mcp"]["a"]["environment"]["K"].as_str(), Some("v"));
        assert_eq!(t["mcp"]["b"]["url"].as_str(), Some("http://127.0.0.1:1/mcp"));
        assert_eq!(t["mcp"]["c"]["enabled"].as_bool(), Some(false));
        assert!(t["mcp"].get("d").is_none());
    }

    #[test]
    fn keeps_comments_and_refuses_doubles() {
        let mut doc: DocumentMut = "# mine\n[mcp.x]\nurl = \"https://x\" # why\n".parse().unwrap();
        assert!(insert(&mut doc, "x", Table::new()).is_err());
        let mut t = Table::new();
        t["url"] = value("https://y");
        insert(&mut doc, "y", t).unwrap();
        let s = doc.to_string();
        assert!(s.starts_with("# mine\n[mcp.x]\nurl = \"https://x\" # why\n") && s.contains("[mcp.y]"), "{s}");
    }
}
