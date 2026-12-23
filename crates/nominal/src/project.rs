//! What nominal knows about the project it is opened in, for every model alike:
//! `_start` finds what a first message is about, so that the model needn't search for it round by round,
//! `_check` runs the fitting checks after a change, and `_learn` remembers which build and test commands work here.
//! Nothing of this asks a model or leaves the computer.

use crate::{Result, sys};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const MOST_FILES: usize = 20_000;
const BIGGEST: u64 = 400_000;
const SEARCH_TIME: Duration = Duration::from_millis(900);
const PLACES: usize = 6;
const LINES_EACH: usize = 5;
const LINE_CHARS: usize = 150;
const MAP_CHARS: usize = 2500;
const ERROR_CHARS: usize = 6000;
/// A command that takes longer isn't run by itself
const QUICK: f64 = 25.0;
const REMEMBERED: usize = 40;

const SKIPPED_DIRS: &[&str] =
    &["node_modules", "target", "dist", "build", "out", "vendor", "__pycache__", "venv", "env", "coverage", "bin", "obj"];
const MANIFESTS: &[&str] = &[
    "Cargo.toml",
    "package.json",
    "pyproject.toml",
    "requirements.txt",
    "go.mod",
    "CMakeLists.txt",
    "Makefile",
    "justfile",
    "pom.xml",
    "build.gradle",
    "build.gradle.kts",
    "tsconfig.json",
    "deno.json",
    "Gemfile",
    "composer.json",
    "build.zig",
    "Package.swift",
    "README.md",
    "CONTRIBUTING.md",
];
const CODE: &[&str] = &[
    "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "c", "h", "cc", "cpp", "hpp", "cxx", "cs", "java", "kt", "swift", "rb",
    "php", "lua", "luau", "zig", "vue", "svelte", "sh", "ps1", "sql", "hlsl", "glsl", "dart", "ex", "exs", "scala", "html", "css", "scss",
];
const TEXT: &[&str] = &["md", "toml", "json", "yml", "yaml", "txt", "ini", "cfg", "xml", "rst"];

// ---- Files

fn ext(path: &str) -> String {
    Path::new(path).extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
}

/// Files that may hold secrets are not read, and nothing in them is shown
fn secret(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path).to_lowercase();
    name.starts_with(".env")
        || name.starts_with("id_")
        || ["secret", "credential", "password"].iter().any(|w| name.contains(w)) && !CODE.contains(&ext(&name).as_str())
        || ["pem", "key", "pfx", "p12", "keystore"].contains(&ext(&name).as_str())
}

fn output(cmd: &mut Command) -> Option<String> {
    sys::no_window(cmd);
    let out = cmd.stdin(Stdio::null()).stderr(Stdio::null()).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Relative paths with "/". Git knows best what belongs to the project, without it folders of tools are left out.
fn files(root: &Path) -> Vec<String> {
    let git = output(Command::new("git").arg("-C").arg(root).args(["ls-files", "-z", "-co", "--exclude-standard"]));
    let mut all: Vec<String> = match git {
        Some(list) if !list.is_empty() => list.split('\0').filter(|f| !f.is_empty()).map(str::to_owned).collect(),
        _ => {
            let (mut found, mut left) = (Vec::new(), vec![(root.to_owned(), 0)]);
            while let Some((dir, depth)) = left.pop() {
                for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
                    let name = e.file_name().to_string_lossy().into_owned();
                    let Ok(kind) = e.file_type() else { continue };
                    if kind.is_dir() && depth < 8 && !name.starts_with('.') && !SKIPPED_DIRS.contains(&name.as_str()) {
                        left.push((e.path(), depth + 1));
                    } else if kind.is_file()
                        && let Ok(path) = e.path().strip_prefix(root)
                    {
                        found.push(path.to_string_lossy().replace('\\', "/"));
                    }
                }
                if found.len() > MOST_FILES {
                    break;
                }
            }
            found
        }
    };
    all.sort_unstable();
    all.dedup();
    all.truncate(MOST_FILES);
    all
}

/// The user's own folder or a whole drive is not a project
fn is_project(root: &Path) -> bool {
    root.parent().is_some() && sys::home().map_or(true, |home| home != root && !home.starts_with(root))
}

// ---- The map

fn map(root: &Path, files: &[String]) -> String {
    let mut dirs: BTreeMap<String, Vec<&str>> = BTreeMap::new();
    for f in files {
        let (dir, name) = f.rsplit_once('/').unwrap_or(("", f));
        dirs.entry(dir.into()).or_default().push(name);
    }
    let mut out = String::new();
    if files.len() <= 120 {
        for (dir, names) in &dirs {
            out += &format!("{}: {}\n", if dir.is_empty() { "." } else { dir }, names.join(" "));
        }
    }
    if out.is_empty() || out.len() > MAP_CHARS {
        // Too many to name each: how many of what are where
        out.clear();
        let mut parts: BTreeMap<String, BTreeMap<String, usize>> = BTreeMap::new();
        for f in files {
            let dir = f.rsplit_once('/').map_or("", |(d, _)| d);
            let top: Vec<_> = dir.split('/').take(3).collect();
            *parts.entry(top.join("/")).or_default().entry(ext(f)).or_default() += 1;
        }
        let mut sorted: Vec<_> = parts.into_iter().collect();
        if sorted.len() > 45 {
            sorted.sort_by_key(|(_, kinds)| std::cmp::Reverse(kinds.values().sum::<usize>()));
            sorted.truncate(45);
            sorted.sort();
        }
        for (dir, kinds) in sorted {
            let mut kinds: Vec<_> = kinds.into_iter().collect();
            kinds.sort_by_key(|(_, n)| std::cmp::Reverse(*n));
            let kinds: Vec<_> = kinds.iter().take(3).map(|(e, n)| format!("{n} {}", if e.is_empty() { "other" } else { e })).collect();
            out += &format!("{}/ {}\n", if dir.is_empty() { "." } else { &dir }, kinds.join(", "));
        }
        let named: Vec<_> =
            files.iter().filter(|f| MANIFESTS.contains(&f.rsplit('/').next().unwrap_or(f))).take(14).map(String::as_str).collect();
        out += &format!("Main files: {}\n", named.join(" "));
    }
    let scripts = std::fs::read(root.join("package.json")).ok().and_then(|t| serde_json::from_slice::<Value>(&t).ok());
    if let Some(scripts) = scripts.as_ref().and_then(|p| p["scripts"].as_object()) {
        let list: Vec<_> = scripts.iter().take(14).map(|(k, v)| format!("{k} = {}", shorten(v.as_str().unwrap_or(""), 80))).collect();
        out += &format!("Scripts in package.json: {}\n", list.join("; "));
    }
    out
}

fn shorten(text: &str, max: usize) -> String {
    match text.char_indices().nth(max) {
        Some((at, _)) => format!("{}…", &text[..at]),
        None => text.into(),
    }
}

// ---- What the message is about

#[derive(Debug, PartialEq, Clone)]
struct Term {
    text: String,
    weight: f64,
    path: bool,
}

/// Words that say nothing about where to look, in English and German
const COMMON: &str = " about after again also always another anything because been before being below better between both can't cannot \
    change changed changes check code could create didn't different does doesn't doing don't done down each easy else error errors even \
    every everything exactly explain file files find first fixed folder found from give goes going good have haven't help here implement \
    improve inside instead into isn't issue just keep know last later like little look looks made make makes many maybe mean more most much \
    must need needs never next nothing okay only open other over please problem program project really refactor remove right same shall \
    should show simple some someone something sometimes somewhere still sure take tell than thank thanks that that's their them then there \
    these they thing things think this those through told under until update used user uses using very want wants well were what what's when \
    where which while will with without wont won't work working works would write wrong your yours \
    aber alle alles auch bitte dann dass datei dein deine diese dieser dieses doch eine einen einer etwas fehler für geht gibt habe haben \
    hier immer jetzt kann kannst kein keine können mach machen mehr mein meine mich muss nach nicht nichts noch oder ohne schon sein seine \
    sich sind soll sollte über unter viel warum wenn werden wird wieder will wird wurde zeig zwischen ";

fn terms(message: &str) -> Vec<Term> {
    let mut out: Vec<Term> = Vec::new();
    let marked: HashSet<&str> = message.split('`').skip(1).step_by(2).flat_map(str::split_whitespace).collect();
    for raw in message.split(|c: char| c.is_whitespace() || "\"'()[]{}<>,;`*?!=&|".contains(c)) {
        let clean = raw.trim_matches(|c: char| !c.is_alphanumeric() && c != '_').trim_end_matches("()");
        if clean.len() < 3 || clean.len() > 120 || clean.contains("://") {
            continue;
        }
        let slashed = clean.replace('\\', "/");
        // A line behind the name: src/a.rs:12
        let slashed = slashed.split(':').next().unwrap_or("").to_lowercase();
        let e = ext(&slashed);
        if CODE.contains(&e.as_str()) || TEXT.contains(&e.as_str()) || slashed.contains('/') {
            out.push(Term { text: slashed, weight: 8.0, path: true });
            continue;
        }
        for word in clean.split(|c: char| !(c.is_alphanumeric() || c == '_')) {
            let lower = word.to_lowercase();
            let name = word.contains('_') || word.chars().skip(1).any(char::is_uppercase) && word.chars().any(char::is_lowercase);
            if word.len() < 3 || word.chars().all(|c| c.is_ascii_digit()) {
                continue;
            }
            if name || marked.contains(raw.trim_matches('`')) {
                out.push(Term { text: lower, weight: 4.0, path: false });
            } else if word.len() >= 4 && !COMMON.contains(&format!(" {lower} ")) {
                out.push(Term { text: stem(&lower), weight: 1.0, path: false });
            }
        }
    }
    let mut seen = HashSet::new();
    out.retain(|t| seen.insert(t.text.clone()));
    out.truncate(24);
    out
}

/// "retries" and "retry", "loading" and "load" are the same here
fn stem(word: &str) -> String {
    for (end, least) in [("ing", 4), ("ies", 3), ("ed", 4), ("es", 4), ("s", 4), ("y", 4)] {
        if let Some(rest) = word.strip_suffix(end)
            && rest.len() >= least
            && rest.is_ascii()
        {
            return rest.into();
        }
    }
    word.into()
}

fn defines(line: &str) -> bool {
    let line = line.trim_start();
    let line = ["pub(crate) ", "pub(super) ", "pub ", "export default ", "export ", "async ", "static ", "local ", "public ", "private "]
        .iter()
        .fold(line, |l, p| l.strip_prefix(p).unwrap_or(l));
    ["fn ", "function ", "def ", "class ", "struct ", "enum ", "trait ", "impl ", "interface ", "type ", "const ", "func ", "mod ", "#"]
        .iter()
        .any(|p| line.starts_with(p))
}

struct Hit {
    file: usize,
    /// How often each term is in it
    counts: Vec<usize>,
    lines: Vec<(usize, String, Vec<usize>)>,
    length: usize,
}

fn search(root: &Path, files: &[String], terms: &[Term]) -> Vec<Hit> {
    let end = Instant::now() + SEARCH_TIME;
    let next = std::sync::atomic::AtomicUsize::new(0);
    let look = || {
        let mut hits = Vec::new();
        while Instant::now() < end {
            let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let Some(name) = files.get(i) else { break };
            let kind = ext(name);
            if !(CODE.contains(&kind.as_str()) || TEXT.contains(&kind.as_str())) || secret(name) || name.ends_with("lock.json") {
                continue;
            }
            let path = root.join(name);
            if !std::fs::metadata(&path).is_ok_and(|m| m.is_file() && m.len() <= BIGGEST) {
                continue;
            }
            let Ok(text) = std::fs::read_to_string(&path) else { continue };
            let (mut counts, mut lines, mut length) = (vec![0; terms.len()], Vec::new(), 0);
            for (n, line) in text.lines().enumerate() {
                length = n + 1;
                if line.len() > 600 {
                    continue; // nobody wrote this by hand
                }
                let lower = line.to_lowercase();
                let on: Vec<usize> = (0..terms.len()).filter(|t| !terms[*t].path && lower.contains(&terms[*t].text)).collect();
                if !on.is_empty() {
                    on.iter().for_each(|t| counts[*t] += 1);
                    if lines.len() < 400 {
                        lines.push((n + 1, line.trim().to_owned(), on));
                    }
                }
            }
            let named = terms.iter().any(|t| name.to_lowercase().contains(&t.text));
            if named || !lines.is_empty() {
                hits.push(Hit { file: i, counts, lines, length });
            }
        }
        hits
    };
    let threads = std::thread::available_parallelism().map_or(4, |n| n.get().min(8));
    std::thread::scope(|s| {
        let all: Vec<_> = (0..threads).map(|_| s.spawn(look)).collect();
        all.into_iter().flat_map(|t| t.join().unwrap_or_default()).collect()
    })
}

/// A file, how many lines it has, and its lines that matter
type Place = (String, usize, Vec<(usize, String)>);

/// The files the message is most likely about, with the lines that tell so. Empty if nothing is clear enough.
fn places(root: &Path, files: &[String], message: &str) -> Vec<Place> {
    let terms = terms(message);
    if terms.is_empty() {
        return Vec::new();
    }
    let hits = search(root, files, &terms);
    let n = files.len() as f64;
    let rare: Vec<f64> = (0..terms.len())
        .map(|t| {
            let has = hits.iter().filter(|h| h.counts[t] > 0).count() as f64;
            // A word that is everywhere leads nowhere
            if n > 12.0 && has > n * 0.35 { 0.0 } else { ((n + 1.0) / (has + 1.0)).ln() + 0.3 }
        })
        .collect();
    let mut scored: Vec<(f64, &Hit)> = hits
        .iter()
        .filter_map(|h| {
            let name = files[h.file].to_lowercase();
            let (mut score, mut strong, mut words) = (0.0, false, 0);
            for (t, term) in terms.iter().enumerate() {
                let value = term.weight * rare[t];
                if term.path {
                    if name == term.text || name.ends_with(&format!("/{}", term.text)) {
                        (score, strong) = (score + 60.0, true);
                    } else if name.contains(&term.text) {
                        (score, strong) = (score + 8.0, true);
                    }
                    continue;
                }
                let in_name = name.rsplit('/').next().is_some_and(|f| f.contains(&term.text));
                if in_name {
                    score += term.weight * 2.0 * rare[t].max(1.0);
                    words += 2;
                }
                if h.counts[t] > 0 && value > 0.0 {
                    let defined = h.lines.iter().any(|(_, line, on)| on.contains(&t) && defines(line));
                    score += value * (1.0 + 0.3 * (h.counts[t] as f64).ln()) * if defined { 1.6 } else { 1.0 };
                    strong |= term.weight > 2.0;
                    words += 1;
                }
            }
            let kind = ext(&name);
            if !CODE.contains(&kind.as_str()) && !strong {
                score *= 0.4;
            } else if name.contains("test") && !message.to_lowercase().contains("test") {
                score *= 0.7;
            }
            (strong || words >= 2).then_some((score, h))
        })
        .collect();
    scored.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.file.cmp(&b.1.file)));
    let least = scored.first().map_or(0.0, |s| s.0 * 0.4);
    scored
        .into_iter()
        .take(PLACES)
        .filter(|(score, _)| *score >= least && *score > 2.0)
        .map(|(_, h)| {
            let mut lines: Vec<(f64, &_)> = h
                .lines
                .iter()
                .map(|l| {
                    let value: f64 = l.2.iter().map(|t| terms[*t].weight * rare[*t]).sum();
                    (value * if defines(&l.1) { 2.0 } else { 1.0 }, l)
                })
                .filter(|(value, _)| *value > 0.0)
                .collect();
            lines.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.0.cmp(&b.1.0)));
            let mut best: Vec<_> = lines.into_iter().take(LINES_EACH).map(|(_, l)| (l.0, shorten(&l.1, LINE_CHARS))).collect();
            best.sort();
            (files[h.file].clone(), h.length, best)
        })
        .collect()
}

/// `_start <message>`: prints { summary, text } or nothing
pub fn start(args: &[String]) -> Result<u8> {
    let message = args.join(" ");
    let root = std::env::current_dir().map_err(|e| e.to_string())?;
    if let Some(v) = head_start(&root, &message, &load(&root)) {
        println!("{v}");
    }
    Ok(0)
}

fn head_start(root: &Path, message: &str, learned: &Value) -> Option<Value> {
    // "hi" is about nothing
    if !is_project(root) || message.split_whitespace().count() < 3 && terms(message).is_empty() {
        return None;
    }
    let files = files(root);
    if files.is_empty() {
        return None;
    }
    let places = places(root, &files, message);
    let mut text = format!("The project ({} files):\n{}", files.len(), map(root, &files));
    let known = commands(learned);
    if !known.is_empty() {
        text += &format!("\nCommands that were run here before:\n{known}");
    }
    let mut summary = String::from("Looked up first: the project");
    if !places.is_empty() {
        text += "\nWhere the words of the message are found (a search, it can miss things):\n";
        for (file, length, lines) in &places {
            text += &format!("{file} ({length} lines)\n");
            for (n, line) in lines {
                text += &format!("  {n}: {line}\n");
            }
        }
        let names: Vec<_> = places.iter().take(3).map(|p| p.0.rsplit('/').next().unwrap_or(&p.0)).collect();
        let more = places.len().saturating_sub(3);
        summary += &format!(", {}{}", names.join(", "), if more > 0 { format!(" and {more} more") } else { String::new() });
    }
    text += "\nThis was looked up by nominal, not written by the user. Use it to go straight to the right files, and read them before \
             you change them. If it doesn't fit the message, ignore it.";
    Some(json!({"summary": summary, "text": text}))
}

// ---- What works here

fn store(root: &Path) -> Result<PathBuf> {
    use sha2::{Digest, Sha256};
    let name = root.to_string_lossy().replace('\\', "/");
    let name = if cfg!(windows) { name.to_lowercase() } else { name };
    let hash: String = Sha256::digest(name.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect();
    Ok(sys::nominal_dir()?.join("learned").join(format!("{hash}.json")))
}

fn load(root: &Path) -> Value {
    let read = |f: PathBuf| serde_json::from_slice(&std::fs::read(f).ok()?).ok();
    store(root).ok().and_then(read).filter(|v: &Value| v["commands"].is_array()).unwrap_or_else(|| json!({"commands": []}))
}

/// "test", "build" or "check". None for everything that isn't worth remembering.
fn kind(command: &str) -> Option<&'static str> {
    let words: Vec<&str> = command.split_whitespace().skip_while(|w| w.contains('=') && !w.starts_with('-')).collect();
    let program = words.first()?.rsplit(['/', '\\']).next()?.trim_end_matches(".exe").trim_end_matches(".cmd");
    let rest = &words[1..];
    let first = rest.iter().find(|w| !w.starts_with('-') && !w.starts_with('+')).copied().unwrap_or("");
    let script = |name: &str| match name {
        n if n.contains("test") || n.contains("e2e") => Some("test"),
        n if n.contains("build") || n.contains("compile") => Some("build"),
        n if n.contains("lint") || n.contains("check") || n.contains("type") => Some("check"),
        _ => None,
    };
    match program {
        "cargo" => match first {
            "test" | "nextest" => Some("test"),
            "build" => Some("build"),
            "check" | "clippy" => Some("check"),
            _ => None,
        },
        "npm" | "pnpm" | "yarn" | "bun" => {
            script(if first == "run" { rest.iter().skip_while(|w| **w != "run").nth(1).copied().unwrap_or("") } else { first })
        }
        "npx" | "bunx" => match first {
            "tsc" | "eslint" | "biome" => Some("check"),
            "vitest" | "jest" | "playwright" => Some("test"),
            _ => None,
        },
        "python" | "python3" | "py" | "uv" | "poetry" => {
            let all = rest.join(" ");
            if all.contains("pytest") || all.contains("unittest") || rest.iter().any(|w| w.ends_with(".py") && w.contains("test")) {
                Some("test")
            } else if all.contains("mypy") || all.contains("ruff") {
                Some("check")
            } else {
                None
            }
        }
        "pytest" | "ctest" | "vitest" | "jest" => Some("test"),
        "mypy" | "ruff" | "tsc" | "eslint" | "pyright" => Some("check"),
        "node" if rest.contains(&"--test") => Some("test"),
        "go" | "dotnet" | "swift" | "zig" | "mvn" | "gradle" | "gradlew" | "make" | "just" | "deno" => match first {
            "vet" => Some("check"),
            "" if program == "make" => Some("build"),
            other => script(other),
        },
        "cmake" if rest.contains(&"--build") => Some("build"),
        "msbuild" | "ninja" => Some("build"),
        _ => None,
    }
}

/// The way into another folder, and what is done there
fn folder(command: &str) -> (Option<&str>, &str) {
    match command.trim().strip_prefix("cd ").and_then(|c| c.split_once("&&")) {
        Some((dir, rest)) => (Some(dir.trim().trim_matches(['"', '\''])), rest.trim()),
        None => (None, command.trim()),
    }
}

/// The command itself, without the way into the folder and without what only cuts its output. The flag tells whether its exit
/// code was that of the command.
fn plain(command: &str) -> (String, bool) {
    let (_, mut c) = folder(command);
    let mut honest = true;
    if let Some((before, after)) = c.split_once(" | ")
        && ["tail", "head", "grep", "Select-", "select ", "findstr"].iter().any(|p| after.trim_start().starts_with(p))
    {
        (c, honest) = (before.trim(), false);
    }
    (c.trim_end_matches("2>&1").trim().to_owned(), honest)
}

/// Can be started again by itself: one program with plain arguments, nothing that a shell would have to read
fn safe(command: &str) -> bool {
    !command.contains(|c: char| ";|&<>$`\"'\n(){}*?~%^".contains(c)) && !command.contains("--fix") && !command.contains("--write")
}

/// Takes in how a command went. `output` is what it printed, as far as it is known.
fn learned(v: &mut Value, root: &Path, command: &str, ok: bool, secs: f64, output: &str, now: u64) -> bool {
    let dir = folder(command).0;
    let (mut command, honest) = plain(command);
    if command.len() > 200 || command.contains('\n') || command.contains("&&") || command.contains(';') {
        return false;
    }
    let Some(kind) = kind(&command) else { return false };
    if let Some(dir) = dir {
        // Git Bash writes C:\ as /c/
        let mut drive = dir.strip_prefix('/').unwrap_or("").splitn(2, '/');
        let dir = match (drive.next(), drive.next()) {
            (Some(d), Some(rest)) if cfg!(windows) && d.len() == 1 => format!("{d}:/{rest}"),
            _ => dir.to_owned(),
        };
        if std::fs::canonicalize(root.join(&dir)).ok() != std::fs::canonicalize(root).ok() {
            command = format!("cd {dir} && {command}");
        }
    }
    let printed = output.to_lowercase();
    // `… | tail` is always content
    let ok =
        ok && (honest || !["error:", "error[", "failed", "failure"].iter().any(|w| printed.contains(w) && !printed.contains(" 0 failed")));
    let missing = !ok
        && ["command not found", "is not recognized", "no such command", "missing script", "no module named pytest", "no such subcommand"]
            .iter()
            .any(|w| printed.contains(w));
    let Some(list) = v["commands"].as_array_mut() else { return false };
    let mut entry = match list.iter().position(|c| c["command"] == *command) {
        Some(i) => list.remove(i),
        None => json!({"command": command, "kind": kind, "ok": 0, "failed": 0}),
    };
    let key = if ok { "ok" } else { "failed" };
    entry[key] = json!(entry[key].as_u64().unwrap_or(0) + 1);
    if ok {
        let before = entry["secs"].as_f64().unwrap_or(secs);
        entry["secs"] = json!(((before + secs) * 5.0).round() / 10.0);
    }
    entry["missing"] = json!(missing);
    entry["last"] = json!(now);
    list.insert(0, entry);
    list.truncate(REMEMBERED);
    true
}

pub fn learn(root: &Path, command: &str, ok: bool, secs: f64, output: &str) {
    if kind(&plain(command).0).is_none() || !is_project(root) {
        return;
    }
    let mut v = load(root);
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    if learned(&mut v, root, command, ok, secs, output, now)
        && let Ok(file) = store(root)
    {
        v["folder"] = json!(root);
        let _ = crate::install::write(&file, v.to_string().as_bytes());
    }
}

/// `_learn <ok|failed> <seconds> <command>`
pub fn learn_from(args: &[String]) -> Result<u8> {
    let [how, secs, command] = args else { return Err("_learn is only for nominal itself".into()) };
    let root = std::env::current_dir().map_err(|e| e.to_string())?;
    learn(&root, command, how == "ok", secs.parse().unwrap_or(0.0), "");
    Ok(0)
}

fn commands(v: &Value) -> String {
    let mut out = String::new();
    let list = v["commands"].as_array().map(Vec::as_slice).unwrap_or_default();
    for want in ["check", "build", "test"] {
        for c in list.iter().filter(|c| c["kind"] == want && c["ok"].as_u64() > Some(0) && c["missing"] != true).take(3) {
            let secs = c["secs"].as_f64().unwrap_or(0.0);
            out += &format!("- {} (worked, takes about {secs:.0}s)\n", c["command"].as_str().unwrap_or(""));
        }
    }
    for c in list.iter().filter(|c| c["missing"] == true).take(3) {
        out += &format!("- {} (doesn't exist here)\n", c["command"].as_str().unwrap_or(""));
    }
    out
}

// ---- Checks after a change

#[derive(Debug, PartialEq)]
struct Check {
    /// What the user reads
    name: String,
    program: String,
    args: Vec<String>,
    dir: PathBuf,
}

/// The nearest folder above the file that has one of these, inside the project
fn above(root: &Path, file: &Path, names: &[&str]) -> Option<PathBuf> {
    file.ancestors().skip(1).take_while(|d| d.starts_with(root)).find(|d| names.iter().any(|n| d.join(n).is_file())).map(Path::to_owned)
}

/// `ran`: what the model has started with success since its last change. That needn't run twice.
fn checks(root: &Path, changed: &[PathBuf], learned: &Value, ran: &[&str], has: &dyn Fn(&str) -> Option<String>) -> Vec<Check> {
    let ran: Vec<(String, &str)> = ran.iter().map(|c| plain(c).0).filter_map(|c| kind(&c).map(|k| (c, k))).collect();
    let tested = ran.iter().any(|(_, kind)| *kind == "test");
    let mut out: Vec<Check> = Vec::new();
    let mut add = |name: String, program: String, args: &[&str], dir: PathBuf| {
        let check = Check { name, program, args: args.iter().map(|a| (*a).to_owned()).collect(), dir };
        if !out.contains(&check) {
            out.push(check);
        }
    };
    let mut python = Vec::new();
    for file in changed {
        let path = file.to_string_lossy().into_owned();
        let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        match ext(&path).as_str() {
            "rs" => {
                if ran.iter().any(|(c, _)| c.starts_with("cargo ")) {
                    continue;
                }
                if let (Some(dir), Some(cargo)) = (above(root, file, &["Cargo.toml"]), has("cargo")) {
                    add("cargo check".into(), cargo, &["check", "--quiet", "--tests", "--message-format=short"], dir);
                }
            }
            "ts" | "tsx" | "mts" | "cts" => {
                if let (Some(dir), Some(node)) = (above(root, file, &["tsconfig.json"]), has("node")) {
                    // The project's own compiler, nothing is downloaded
                    let tsc = dir.ancestors().map(|d| d.join("node_modules/typescript/bin/tsc")).find(|f| f.is_file());
                    if let Some(tsc) = tsc {
                        add("tsc".into(), node, &[&tsc.to_string_lossy(), "--noEmit", "--pretty", "false", "-p", "."], dir);
                    }
                }
            }
            "mjs" | "cjs" | "js" => {
                // Other things than plain JavaScript are written into .js too
                let text = std::fs::read_to_string(file).unwrap_or_default();
                let mixed = text.contains("/>") || text.contains("</") || text.contains("@flow");
                if let (false, Some(node)) = (mixed, has("node")) {
                    add(format!("node --check {name}"), node, &["--check", &path], root.to_owned());
                }
            }
            "py" => python.push(path),
            "go" => {
                if let (Some(_), Some(go), Some(dir)) = (above(root, file, &["go.mod"]), has("go"), file.parent()) {
                    add("go vet".into(), go, &["vet", "."], dir.to_owned());
                }
            }
            "sh" if !cfg!(windows) => {
                if let Some(bash) = has("bash") {
                    add(format!("bash -n {name}"), bash, &["-n", &path], root.to_owned());
                }
            }
            _ => {}
        }
    }
    if !python.is_empty() {
        let files: Vec<&str> = python.iter().map(String::as_str).collect();
        if let Some(ruff) = has("ruff") {
            // Only what is broken for certain: syntax and names that don't exist
            let args = [&["check", "--no-cache", "--quiet", "--output-format=concise", "--select", "E9,F63,F7,F82"], &files[..]].concat();
            add("ruff".into(), ruff, &args, root.to_owned());
        } else if let Some(py) = has("python").or_else(|| has("python3")) {
            const READ: &str = "import sys\nbad=0\nfor f in sys.argv[1:]:\n try: compile(open(f,'rb').read(),f,'exec')\n except SyntaxError as e: bad=1; print(f'{f}:{e.lineno}: {e.msg}')\nsys.exit(bad)";
            add("python syntax".into(), py, &[&["-I", "-c", READ], &files[..]].concat(), root.to_owned());
        }
    }
    // The tests that worked here before, if they are quick. A build where nothing better is known.
    let code = changed.iter().any(|f| CODE.contains(&ext(&f.to_string_lossy()).as_str()));
    let known = learned["commands"].as_array().map(Vec::as_slice).unwrap_or_default();
    for want in ["build", "test"] {
        if !code || tested || want == "build" && !(out.is_empty() && ran.is_empty()) {
            continue;
        }
        let found = known.iter().find(|c| {
            let command = c["command"].as_str().unwrap_or("");
            c["kind"] == want && c["missing"] != true && c["ok"].as_u64() > Some(0) && c["secs"].as_f64() < Some(QUICK) && safe(command)
        });
        if let Some(command) = found.and_then(|c| c["command"].as_str()) {
            let mut words = command.split_whitespace();
            if let Some(program) = words.next().and_then(has) {
                out.push(Check { name: command.into(), program, args: words.map(str::to_owned).collect(), dir: root.to_owned() });
            }
        }
    }
    out
}

/// Errors in the files that hold data need no program
fn broken_data(changed: &[PathBuf]) -> Vec<String> {
    let mut out = Vec::new();
    for file in changed {
        let name = file.file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
        let Ok(text) = std::fs::read_to_string(file) else { continue };
        let text = text.trim_start_matches('\u{feff}');
        let problem = match ext(&name).as_str() {
            // Those of editors and TypeScript may have comments
            "json" if !text.contains("//") && !text.contains("/*") && !name.starts_with("tsconfig") => {
                serde_json::from_str::<serde::de::IgnoredAny>(text).err().map(|e| e.to_string())
            }
            "toml" => text.parse::<toml_edit::DocumentMut>().err().map(|e| e.to_string()),
            _ => None,
        };
        if let Some(problem) = problem {
            out.push(format!("{}: {problem}", file.display()));
        }
    }
    out
}

/// The beginning has the first errors, the end the sums
fn cut(text: &str) -> String {
    let text = text.trim();
    if text.len() <= ERROR_CHARS {
        return text.into();
    }
    let at = |mut i: usize| {
        while !text.is_char_boundary(i) {
            i += 1;
        }
        i
    };
    format!("{}\n[…]\n{}", &text[..at(ERROR_CHARS * 2 / 3)], &text[at(text.len() - ERROR_CHARS / 3)..])
}

/// `_check <files…>`: prints { ran: [{ name, ok, secs }], errors }. Ends all it started when it is ended itself.
pub fn check(args: &[String]) -> Result<u8> {
    let root = std::env::current_dir().map_err(|e| e.to_string())?;
    let (done, args): (Vec<&String>, Vec<&String>) = args.iter().partition(|a| a.starts_with("--ran="));
    let done: Vec<&str> = done.iter().map(|a| &a["--ran=".len()..]).collect();
    let changed: Vec<PathBuf> = args.iter().map(|a| root.join(a)).filter(|f| f.is_file() && f.starts_with(&root)).collect();
    let mut errors: Vec<String> = broken_data(&changed);
    let mut ran = Vec::new();
    if !errors.is_empty() {
        ran.push(json!({"name": "syntax", "ok": false, "secs": 0}));
    }
    let has = |name: &str| sys::which(name).map(|p| p.to_string_lossy().into_owned());
    for (i, c) in checks(&root, &changed, &load(&root), &done, &has).into_iter().enumerate() {
        if !errors.is_empty() && i > 0 {
            break; // tests of something that doesn't compile say nothing new
        }
        let mut cmd = Command::new(&c.program);
        if i == 0 {
            sys::ends_with_us(&mut cmd);
        }
        crate::launch::clean_env(&mut cmd);
        sys::no_window(&mut cmd);
        let began = Instant::now();
        let out = cmd.args(&c.args).current_dir(&c.dir).stdin(Stdio::null()).env("NO_COLOR", "1").env("CI", "1").output();
        // A check that can't run is no error of the model
        let Ok(out) = out else { continue };
        let secs = (began.elapsed().as_secs_f64() * 10.0).round() / 10.0;
        ran.push(json!({"name": c.name, "ok": out.status.success(), "secs": secs}));
        if !out.status.success() {
            let text = format!("{}\n{}", String::from_utf8_lossy(&out.stdout).trim(), String::from_utf8_lossy(&out.stderr).trim());
            errors.push(format!("$ {}\n{}", c.name, cut(&text)));
        }
    }
    println!("{}", json!({"ran": ran, "errors": errors.join("\n\n")}));
    Ok(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A folder of its own, gone afterwards
    struct Folder(PathBuf);
    impl Folder {
        fn new(name: &str, files: &[(&str, &str)]) -> Self {
            let dir = std::env::temp_dir().join(format!("nominal-project-{name}-{}", std::process::id()));
            for (file, text) in files {
                let path = dir.join(file);
                std::fs::create_dir_all(path.parent().unwrap()).unwrap();
                std::fs::write(path, text).unwrap();
            }
            Self(dir)
        }
    }
    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn finds_what_the_message_is_about() {
        let f = Folder::new(
            "places",
            &[
                ("src/retry.rs", "pub fn retry() {\n    let delay = 100;\n}\n"),
                ("src/main.rs", "fn main() {\n    shop();\n}\n"),
                ("src/shop.rs", "fn shop() {}\n// money\n"),
                (".env", "RETRY_DELAY=secret\n"),
                ("README.md", "A shop.\n"),
            ],
        );
        let all = files(&f.0);
        let found = places(&f.0, &all, "the retries have no delay, please fix that");
        assert_eq!(found[0].0, "src/retry.rs");
        assert_eq!(found[0].2, [(1, "pub fn retry() {".into()), (2, "let delay = 100;".into())]);
        assert!(found.iter().all(|p| p.0 != ".env"));
        assert_eq!(places(&f.0, &all, "look at src/shop.rs:1")[0].0, "src/shop.rs");
        assert!(places(&f.0, &all, "hello, how are you?").is_empty());
        assert!(head_start(&f.0, "hi", &json!({"commands": []})).is_none());
        let v = head_start(&f.0, "what is this here", &json!({"commands": []})).unwrap();
        assert!(v["text"].as_str().unwrap().contains("src: main.rs retry.rs shop.rs"), "{v}");
        assert_eq!(v["summary"], "Looked up first: the project");
    }

    #[test]
    fn remembers_what_works() {
        let mut v = json!({"commands": []});
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        assert!(learned(&mut v, root, "cd ../nominal && cargo test 2>&1 | tail -20", true, 4.0, "test result: ok. 3 passed; 0 failed", 1));
        assert!(learned(&mut v, root, "cargo test", true, 6.0, "", 2));
        assert!(!learned(&mut v, root, "ls -la", true, 0.1, "", 3));
        assert!(!learned(&mut v, root, "cargo test; rm -rf x", true, 0.1, "", 3));
        assert!(learned(&mut v, root, "npm run lint", false, 0.1, "npm error Missing script: \"lint\"", 4));
        assert!(learned(&mut v, root, "cargo build | tail -3", true, 1.0, "error[E0308]: mismatched types", 5));
        assert!(learned(&mut v, root, "cd src && make", true, 1.0, "", 6));
        assert_eq!(
            commands(&v),
            "- cd src && make (worked, takes about 1s)\n- cargo test (worked, takes about 5s)\n- npm run lint (doesn't exist here)\n"
        );
    }

    #[test]
    fn knows_kinds() {
        for (command, want) in [
            ("cargo +nightly nextest run", Some("test")),
            ("RUST_LOG=1 cargo clippy", Some("check")),
            ("npm run build", Some("build")),
            ("npm install", None),
            ("npm run deploy", None),
            ("python -m pytest -q", Some("test")),
            ("python tests/e2e.py start", Some("test")),
            ("make", Some("build")),
            ("make install", None),
            ("go test ./...", Some("test")),
            ("git push", None),
        ] {
            assert_eq!(kind(command), want, "{command}");
        }
        assert!(safe("cargo test --lib") && !safe("cargo test && x") && !safe("npx eslint --fix .") && !safe("make test > x"));
    }

    #[test]
    fn picks_the_checks() {
        let f = Folder::new("checks", &[("app/Cargo.toml", ""), ("app/src/a.rs", ""), ("b.py", ""), ("c.md", ""), ("d.json", "{\"a\": }")]);
        let has = |name: &str| (name != "ruff").then(|| name.to_owned());
        let known = json!({"commands": [
            {"command": "cargo test --all", "kind": "test", "ok": 1, "secs": 90.0},
            {"command": "cargo test > x", "kind": "test", "ok": 1, "secs": 1.0},
            {"command": "cargo test", "kind": "test", "ok": 2, "secs": 3.0},
        ]});
        let names = |files: &[&str], ran: &[&str]| -> Vec<String> {
            let changed: Vec<_> = files.iter().map(|n| f.0.join(n)).collect();
            checks(&f.0, &changed, &known, ran, &has).into_iter().map(|c| c.name).collect()
        };
        assert_eq!(names(&["app/src/a.rs", "app/src/a.rs"], &[]), ["cargo check", "cargo test"]);
        assert_eq!(names(&["b.py"], &[]), ["python syntax", "cargo test"]);
        assert!(names(&["c.md"], &[]).is_empty());
        assert!(names(&["app/src/a.rs"], &["cargo test --all 2>&1 | tail -3"]).is_empty());
        assert_eq!(names(&["app/src/a.rs"], &["cargo check"]), ["cargo test"]);
        assert_eq!(broken_data(&[f.0.join("d.json"), f.0.join("c.md")]).len(), 1);
    }
}
