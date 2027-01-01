//! `nominal agent`: runs an agent without a window for another one: nominal itself (Mistral, DeepSeek, ...), Claude or Gemini.
//! Claude Code, Antigravity and nominal all use this command, so each can give work to the others.
//! State per agent in ~/.nominal/agents: <id>.json, its steps in <id>.log. While it runs it holds a lock on <id>.lock, so a
//! crashed one is never mistaken for a running one. An agent of a chat (NOMINAL_CHAT) also leaves its id in chat-<chat>, which is
//! where the chat finds its workers. Each one is a process of its own, so there is no limit to how many run. `stop` leaves a <id>.stop file, which works the same on every system.

use crate::ask::{argument, one_line};
use crate::cli::{self, Job, Kind, kill};
use crate::launch::{self, Mode};
use crate::{Result, local, sys};
use serde_json::{Value, json};
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const USAGE: &str = "\
nominal agent run [options] [task]   run an agent (task as argument or on stdin)
  --agent mistral|claude|gemini  --model <model>  --effort low|medium|high|xhigh|max|off
  --name <text>  --cwd <dir>  --read-only  --worktree  --fast  --timeout <min>  --resume <id>
  --claude-agent <id>            an agent of Claude Code goes on, with all it did (id from its chat)
nominal agent models                 the models of every agent
nominal agent list                   agents of the last day
nominal agent show <id>              steps so far and the report
nominal agent stop <id>              stop a running agent";

/// No delegating further (Claude -> nominal -> Claude -> ...), nothing that waits for a human
const NEVER: &str = "task,workers,question,goal_set,goal_done,live_log,notify_user";
const WRITES: &str = ",bash,write,edit,multiedit,edit_lines,insert_lines,code_execution,memory";

struct Store(PathBuf);

impl Store {
    fn open() -> Result<Self> {
        let dir = match std::env::var_os("NOMINAL_AGENTS_DIR") {
            Some(d) => d.into(),
            None => sys::nominal_dir()?.join("agents"),
        };
        fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        Ok(Self(dir))
    }
    fn file(&self, id: &str, ext: &str) -> PathBuf {
        self.0.join(format!("{id}.{ext}"))
    }
    fn save(&self, a: &Value) {
        let id = a["id"].as_str().unwrap_or_default();
        let _ = crate::install::write(&self.file(id, "json"), format!("{a:#}").as_bytes());
    }
    /// So the chat that wanted it can show it
    fn belongs(&self, id: &str, chat: &str) {
        let dir = self.0.join(format!("chat-{chat}"));
        let _ = fs::create_dir_all(&dir).and_then(|()| fs::write(dir.join(id), ""));
    }
    fn running(&self, id: &str) -> bool {
        File::open(self.file(id, "lock")).is_ok_and(|f| f.try_lock_shared().is_err())
    }
    fn load(&self, id: &str) -> Result<Value> {
        if !is_id(id) {
            return Err(format!("not an agent id: {id}"));
        }
        let text = fs::read(self.file(id, "json")).map_err(|_| format!("no agent {id}"))?;
        let mut a: Value = serde_json::from_slice(&text).map_err(|_| format!("agent {id} is damaged"))?;
        if a["status"] == "running" && !self.running(id) {
            a["status"] = "died".into();
        }
        Ok(a)
    }
}

fn is_id(id: &str) -> bool {
    id.len() == 7 && id.starts_with('n') && id[1..].bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn run(args: &[String]) -> Result<u8> {
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    let store = Store::open()?;
    match words[..] {
        ["run", ref rest @ ..] => start(&store, rest),
        ["list"] => {
            list(&store);
            Ok(0)
        }
        ["models"] => {
            models();
            Ok(0)
        }
        ["show", id] => show(&store, id),
        ["stop", id] => {
            let a = store.load(id)?;
            if a["status"] == "running" {
                fs::write(store.file(id, "stop"), "").map_err(|e| e.to_string())?;
                println!("Stopping agent {id}.");
            } else {
                println!("Agent {id} is not running ({}).", a["status"].as_str().unwrap_or("?"));
            }
            Ok(0)
        }
        _ => {
            println!("{USAGE}");
            Ok(if matches!(words.first(), None | Some(&"help" | &"--help" | &"-h")) { 0 } else { 2 })
        }
    }
}

/// Provider and models as nominal's own agents take them. Also what the plugins tell the model.
const OWN: [(&str, &str, &str); 5] = [
    (
        "vibe",
        "mistral-vibe/",
        "deepseek-v4-1-flash-1017 mistral-5-flash mistral-5-nano zai-glm-5-3 zai-glm-5-3-flash mistral-large-4 mistral-medium-3-5 mistral-small-2603 mistral-large-2512 codestral-2508 ministral-14b-2512 ministral-8b-2512 ministral-3b-2512",
    ),
    (
        "api",
        "mistral-api/",
        "deepseek-v4-1-flash-1017 mistral-5-flash mistral-5-nano zai-glm-5-3 zai-glm-5-3-flash zai-glm-5-4 mistral-large-4 mistral-medium-3-5 mistral-small-2603 mistral-large-2512 codestral-2508 ministral-14b-2512 ministral-8b-2512 ministral-3b-2512",
    ),
    ("freepi", "freepi/", "deepseek-v4.1-flash"),
    ("google", "google/", "gemini-4-neon gemini-4-carbon gemini-4-hydrogen gemini-3.8-flash"),
    ("claude", "anthropic/", "claude-opus-5-6 claude-sonnet-5-6 claude-haiku-5-5"),
];

fn models() {
    println!("--agent mistral (the default; the first model unless --model says otherwise)");
    for (id, provider, models) in OWN {
        if launch::stored(id).is_some() {
            models.split(' ').for_each(|m| println!("  {provider}{m}"));
        }
    }
    for s in local::find() {
        s.ids().for_each(|m| println!("  {}/{m}   runs {}, in {}", s.id, s.place(), s.name));
    }
    if Kind::Claude.installed() {
        println!("--agent claude (the user's Claude subscription)");
        cli::CLAUDE_MODELS.iter().for_each(|m| println!("  {m}"));
    }
    if Kind::Gemini.installed() {
        println!("--agent gemini (the user's Antigravity subscription)");
        for (m, efforts) in cli::agy_models(true) {
            println!("  {m}{}", if efforts.is_empty() { String::new() } else { format!("   effort: {}", efforts.join(", ")) });
        }
    }
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64
}

fn meta(a: &Value) -> String {
    let s = a["ended"].as_u64().unwrap_or_else(now).saturating_sub(a["started"].as_u64().unwrap_or(0)) / 1000;
    let mut parts = vec![format!("agent {}", a["id"].as_str().unwrap_or("?"))];
    parts.extend(a["name"].as_str().map(|n| one_line(n, 40)));
    parts.extend(a["agent"].as_str().map(|k| format!("{k} {}", a["model"].as_str().unwrap_or("")).trim().to_owned()));
    parts.push(a["status"].as_str().unwrap_or("?").into());
    if a["read_only"] == true {
        parts.push("read-only".into());
    }
    parts.push(format!("{} turns · {} tools · ${:.3}", a["turns"], a["tools"], a["cost"].as_f64().unwrap_or(0.0)));
    let k = |k: &str| a[k].as_u64().map_or("?".into(), |n| if n < 1000 { n.to_string() } else { format!("{:.1}k", n as f64 / 1000.0) });
    if a["read"].as_u64().unwrap_or(0) > 0 {
        parts.push(format!("{}↑ {}↓", k("read"), k("written")));
    }
    parts.push(if s < 60 { format!("{s}s") } else { format!("{}m{:02}s", s / 60, s % 60) });
    parts.join(" · ")
}

fn list(store: &Store) {
    let mut all: Vec<Value> = fs::read_dir(&store.0)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| store.load(e.file_name().to_str()?.strip_suffix(".json")?).ok())
        .filter(|a| a["status"] == "running" || now() - a["started"].as_u64().unwrap_or(0) < 86_400_000)
        .collect();
    all.sort_by_key(|a| std::cmp::Reverse(a["started"].as_u64()));
    if all.is_empty() {
        println!("No agents in the last day.");
    }
    for a in all {
        let text = if a["status"] == "running" { &a["step"] } else { &a["task"] };
        println!("{}\n    {}", meta(&a), one_line(text.as_str().unwrap_or(""), 120));
    }
}

fn show(store: &Store, id: &str) -> Result<u8> {
    let a = store.load(id)?;
    let text = |k: &str| a[k].as_str().unwrap_or("").to_owned();
    println!("[{}]\ncwd: {}\ntask: {}\n", meta(&a), text("cwd"), text("task"));
    let log = fs::read_to_string(store.file(id, "log")).unwrap_or_default();
    let lines: Vec<&str> = log.lines().collect();
    println!("{}", lines[lines.len().saturating_sub(40)..].join("\n"));
    if !text("error").is_empty() {
        println!("\nError: {}", text("error"));
    }
    if a["status"] != "running" {
        println!("\n{}", if text("report").is_empty() { "(no report)".into() } else { text("report") });
    }
    Ok(0)
}

fn git(dir: &Path, args: &[&str]) -> std::result::Result<String, String> {
    let o = Command::new("git").arg("-C").arg(dir).args(args).stdin(Stdio::null()).output().map_err(|e| format!("git: {e}"))?;
    let text = |b: &[u8]| String::from_utf8_lossy(b).trim().to_owned();
    if o.status.success() { Ok(text(&o.stdout)) } else { Err(text(&o.stderr)) }
}

/// Canonical without the `\\?\` prefix, which git and cmd don't understand
fn canonical(p: &Path) -> PathBuf {
    let c = p.canonicalize().unwrap_or_else(|_| p.into());
    match c.to_str().and_then(|s| s.strip_prefix(r"\\?\")) {
        Some(s) if !s.starts_with("UNC") => s.into(),
        _ => c,
    }
}

fn add_worktree(store: &Store, a: &mut Value) -> Result<()> {
    let cwd = canonical(Path::new(a["cwd"].as_str().unwrap_or(".")));
    let id = a["id"].as_str().unwrap_or_default().to_owned();
    let top = git(&cwd, &["rev-parse", "--show-toplevel"]).map_err(|_| "--worktree: this folder is not in a git repository")?;
    let top = canonical(Path::new(&top));
    let base = git(&top, &["rev-parse", "HEAD"]).map_err(|_| "--worktree: the repository has no commit yet")?;
    let (dir, branch) = (store.0.join("worktrees").join(&id), format!("nominal/{id}"));
    git(&top, &["worktree", "add", "-b", &branch, &dir.to_string_lossy(), &base]).map_err(|e| format!("--worktree: {e}"))?;
    // Keep the place within the repository
    let sub = cwd.strip_prefix(&top).map(|r| dir.join(r)).ok().filter(|p| p.is_dir()).unwrap_or_else(|| dir.clone());
    a["cwd"] = sub.to_string_lossy().into();
    a["worktree"] = json!({"repo": top.to_string_lossy(), "dir": dir.to_string_lossy(), "branch": branch, "base": base});
    Ok(())
}

/// Removes the worktree if the agent left nothing in it, otherwise says where it is
fn finish_worktree(a: &mut Value) -> Option<String> {
    let w = a["worktree"].clone();
    let (repo, dir, branch, base) = (w["repo"].as_str()?, w["dir"].as_str()?, w["branch"].as_str()?, w["base"].as_str()?);
    let d = Path::new(dir);
    if !d.exists() {
        return None;
    }
    let clean = git(d, &["status", "--porcelain", "--ignored"]).is_ok_and(|s| s.is_empty());
    // Without --force / -D: git itself refuses if there is something to lose
    if clean && git(d, &["rev-parse", "HEAD"]).is_ok_and(|h| h == base) && git(Path::new(repo), &["worktree", "remove", dir]).is_ok() {
        let _ = git(Path::new(repo), &["branch", "-d", branch]);
        a["cwd"] = repo.into();
        a["worktree"] = Value::Null;
        return Some("worktree: no changes, removed".into());
    }
    let commits = git(d, &["rev-list", "--count", &format!("{base}..HEAD")]).unwrap_or_else(|_| "?".into());
    let dirty = git(d, &["status", "--short"]).is_ok_and(|s| !s.is_empty());
    let dirty = if dirty { "uncommitted changes" } else { "nothing uncommitted" };
    Some(format!("worktree: {dir} (branch {branch}, {commits} commits, {dirty})"))
}

fn brief(a: &Value) -> String {
    let mut s = String::from(
        "You are a subagent. Another agent gave you the task below and reads only your final message. \
         Work on your own until it is done; nobody can answer questions, so make sensible assumptions and name them. \
         Stay within the task. End with a concise report: the result, files you changed, how you checked it, and anything left open or failed.",
    );
    if a["read_only"] == true {
        s += " This run is read-only: you have no tools to change files or run commands.";
    }
    if let (Some(dir), Some(branch)) = (a["worktree"]["dir"].as_str(), a["worktree"]["branch"].as_str()) {
        s += &format!(" You work in a separate git worktree on branch {branch}. Change files only inside {dir}.");
    }
    s
}

#[derive(Default)]
struct Options<'a> {
    name: Option<&'a str>,
    id: Option<&'a str>,
    task_file: Option<&'a str>,
    cwd: Option<&'a str>,
    resume: Option<&'a str>,
    claude_agent: Option<&'a str>,
    agent: Option<&'a str>,
    model: Option<&'a str>,
    effort: Option<String>,
    minutes: Option<f64>,
    read_only: bool,
    worktree: bool,
    fast: bool,
    task: Vec<&'a str>,
}

fn options<'a>(args: &[&'a str]) -> Result<Options<'a>> {
    let mut o = Options::default();
    let mut it = args.iter().copied();
    while let Some(a) = it.next() {
        let mut next = || it.next().ok_or(format!("{a} needs a value"));
        match a {
            "--name" => o.name = Some(next()?),
            // Used by nominal's own window
            "--id" => o.id = Some(next()?).filter(|i| is_id(i)),
            "--task-file" => o.task_file = Some(next()?),
            "--cwd" => o.cwd = Some(next()?),
            "--agent" => o.agent = Some(next()?),
            "--model" => o.model = Some(next()?),
            "--effort" => {
                // As in /thinking: "off" is no thinking, and "none" is what Claude Code and the providers call it
                let e = next()?.trim().to_ascii_lowercase();
                let e = if e == "none" { "off".to_owned() } else { e };
                if e != "off" && !cli::EFFORTS.contains(&e.as_str()) {
                    return Err(format!("--effort takes {} (or off: no thinking)", cli::EFFORTS.join(", ")));
                }
                o.effort = Some(e);
            }
            "--resume" => o.resume = Some(next()?),
            "--claude-agent" => o.claude_agent = Some(next()?),
            "--timeout" => {
                let m: f64 = next()?.parse().unwrap_or(0.0);
                if !(m > 0.0 && m <= 10080.0) {
                    return Err("--timeout takes minutes (up to 10080)".into());
                }
                o.minutes = Some(m);
            }
            "--read-only" => o.read_only = true,
            "--worktree" => o.worktree = true,
            "--fast" => o.fast = true,
            "--mcp" => {} // older versions: the servers are always there now, and load only when used
            "--" => o.task.extend(it.by_ref()),
            _ if a.starts_with("--") => return Err(format!("unknown option {a}\n{USAGE}")),
            _ => o.task.push(a),
        }
    }
    // Named as in /model: that says whose it is
    if let Some((provider, m)) = o.model.and_then(|m| m.split_once('/')) {
        let kind = [Kind::Claude, Kind::Gemini].into_iter().find(|k| k.slug() == provider);
        if let Some(k) = kind {
            (o.agent, o.model) = (Some(if k == Kind::Claude { "claude" } else { "gemini" }), Some(m));
        }
    }
    match o.agent {
        None | Some("claude" | "gemini") => {}
        Some("antigravity" | "agy") => o.agent = Some("gemini"),
        Some("nominal" | "mistral" | "deepseek") => o.agent = None,
        Some(a) => return Err(format!("unknown agent {a}. There are: mistral, claude, gemini")),
    }
    if o.claude_agent.is_some() {
        if o.resume.is_some() || o.agent.is_some_and(|a| a != "claude") || o.cwd.is_some() || o.worktree {
            return Err(
                "--claude-agent goes on in Claude Code, in the agent's own folder: no --resume, --cwd, --worktree or other --agent".into(),
            );
        }
        o.agent = Some("claude");
    }
    if o.resume.is_some() && o.agent.is_some() {
        return Err("--resume keeps the agent: no --agent".into());
    }
    if o.effort.as_deref() == Some("off") && o.agent.is_some() {
        return Err("--effort off is for nominal's own models: Claude Code and Antigravity have no level without thinking".into());
    }
    if o.worktree && o.read_only {
        return Err("--worktree and --read-only don't go together".into());
    }
    if o.resume.is_some() && (o.cwd.is_some() || o.worktree || o.read_only) {
        return Err("--resume keeps the agent's folder and mode: no --cwd, --worktree or --read-only".into());
    }
    Ok(o)
}

fn claude_projects() -> Result<PathBuf> {
    match std::env::var_os("CLAUDE_CONFIG_DIR").filter(|d| !d.is_empty()) {
        Some(d) => Ok(PathBuf::from(d).join("projects")),
        None => Ok(sys::home()?.join(".claude").join("projects")),
    }
}

/// An agent of Claude Code keeps its steps beside its chat, in <project>/<chat>/subagents/agent-<id>.jsonl, marked as a side
/// chat. `claude --resume` only opens chats, so the steps become one of its own in the same project: a new session that
/// goes on where the agent stopped. Returns that session and the folder the agent worked in.
fn claude_agent_session(projects: &Path, agent: &str) -> Result<(String, String)> {
    let agent = agent.trim().trim_start_matches("agent-");
    if agent.is_empty() || !agent.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Err(format!("not an id of an agent of Claude Code: {agent}"));
    }
    let name = format!("agent-{agent}.jsonl");
    let file = fs::read_dir(projects)
        .map_err(|e| format!("{}: {e}", projects.display()))?
        .flatten()
        .flat_map(|p| fs::read_dir(p.path()).into_iter().flatten().flatten())
        .map(|chat| chat.path().join("subagents").join(&name))
        .find(|f| f.is_file())
        .ok_or_else(|| format!("Claude Code has no agent {agent}"))?;
    let project = file.ancestors().nth(3).ok_or("no project folder")?;
    let mut seed = [0u8; 16];
    for (i, half) in seed.chunks_mut(8).enumerate() {
        half.copy_from_slice(&std::hash::BuildHasher::hash_one(&std::hash::RandomState::new(), (now(), i)).to_le_bytes());
    }
    let h: String = seed.iter().map(|b| format!("{b:02x}")).collect();
    let session = format!("{}-{}-4{}-a{}-{}", &h[..8], &h[8..12], &h[13..16], &h[17..20], &h[20..32]);
    let mut cwd = None;
    let mut out = String::new();
    for line in fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?.lines() {
        let Ok(mut e) = serde_json::from_str::<Value>(line) else { continue };
        if let Some(o) = e.as_object_mut() {
            if o.contains_key("isSidechain") {
                o.insert("isSidechain".into(), false.into());
            }
            if o.contains_key("sessionId") {
                o.insert("sessionId".into(), session.clone().into());
            }
            o.remove("agentId");
            // A worker's chat, not one of the user's: Claude Code and nominal don't list it, like what `claude -p` began
            if o.contains_key("entrypoint") {
                o.insert("entrypoint".into(), "sdk-cli".into());
            }
            if cwd.is_none() {
                cwd = o.get("cwd").and_then(Value::as_str).map(str::to_owned);
            }
        }
        out += &e.to_string();
        out.push('\n');
    }
    let cwd = cwd.ok_or_else(|| format!("{} does not say where the agent worked", file.display()))?;
    if !Path::new(&cwd).is_dir() {
        return Err(format!("the folder of agent {agent} is gone: {cwd}"));
    }
    fs::write(project.join(format!("{session}.jsonl")), out).map_err(|e| e.to_string())?;
    Ok((session, cwd))
}

/// The model with its provider in front. Without one it is the first that has it, also for names with a / of their own like
/// LM Studio's qwen/qwen3-8b.
fn whole(m: &str, ids: &[&str], servers: &[local::Server]) -> Option<String> {
    let own = OWN.iter().filter(|(id, ..)| ids.contains(id)).find(|(_, _, all)| all.split(' ').any(|x| x == m));
    own.map(|(_, provider, _)| format!("{provider}{m}"))
        .or_else(|| servers.iter().find(|s| s.ids().any(|x| x == m)).map(|s| format!("{}/{m}", s.id)))
        .or_else(|| m.contains('/').then(|| m.to_owned()))
}

/// nominal itself, without a window
fn own(a: &Value, fast: bool) -> Result<Command> {
    let (mut cmd, ids) = launch::maki(if fast { Mode::Fast } else { Mode::Normal })?;
    if ids.is_empty() {
        return Err("no API key yet. Add one with: nominal setup. A running LM Studio or Ollama is enough too, see: nominal local".into());
    }
    if let Some(m) = a["model"].as_str() {
        let servers = if ids.iter().any(|i| ["local", "ollama"].contains(i)) { local::find() } else { Vec::new() };
        let m = whole(m, &ids, &servers).ok_or_else(|| format!("nothing here has the model {m}. See: nominal agent models"))?;
        cmd.args(["-m", &m]).env("NOMINAL_MODEL", &m);
    }
    let never = format!("{NEVER}{}", if a["read_only"] == true { WRITES } else { "" });
    cmd.args(["-p", "--verbose", "--output-format", "stream-json", "--disallowed-tools", &never]);
    cmd.args(["--append-system-prompt", &brief(a)]);
    if let Some(s) = a["session"].as_str() {
        cmd.args(["-r", s]);
    }
    // An effort that was asked for wins over --fast, as it does for Claude and Antigravity: --fast is only "no thinking" when
    // nothing else was asked (maki starts without thinking on NOMINAL_FAST). A model that can't leave thinking out drops it.
    if let Some(e) = a["effort"].as_str() {
        cmd.env("NOMINAL_EFFORT", e).env_remove("NOMINAL_FAST");
    }
    // The user's standing instructions are for chats with the user, here they would only color the report
    cmd.env("NOMINAL_AGENT", if a["read_only"] == true { "read-only" } else { "full" });
    cmd.env_remove("NOMINAL_CHAT");
    cmd.env("NOMINAL_NO_AGENTS_MD", "1").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    Ok(cmd)
}

/// The task, from the arguments, a file or stdin
fn task_of(o: &Options) -> Result<String> {
    let mut task = o.task.join(" ");
    if let Some(f) = o.task_file {
        task = fs::read_to_string(f).map_err(|e| format!("{f}: {e}"))?;
    }
    if task.is_empty() && !std::io::stdin().is_terminal() {
        std::io::stdin().read_to_string(&mut task).map_err(|e| e.to_string())?;
    }
    Ok(task)
}

/// The agent works in a program of its own that nothing else ends: the chat that started it may end, or the shell of
/// Claude that ran this command, and it goes on. Only a stop file ends it (`stop`, its ✕ or interrupt). This one
/// passes on what that program says and ends with it.
fn detached(store: &Store, args: &[&str]) -> Result<u8> {
    let o = options(args)?;
    let task = task_of(&o)?;
    let name = format!("run-{}-{:x}", std::process::id(), cli::random());
    let file = |ext: &str| store.0.join(format!("{name}.{ext}"));
    crate::install::write(&file("task"), task.as_bytes())?;
    let (out, err) = (File::create(file("out")).map_err(|e| e.to_string())?, File::create(file("err")).map_err(|e| e.to_string())?);
    let mut cmd = Command::new(std::env::current_exe().map_err(|e| e.to_string())?);
    cmd.arg("agent").arg("run").args(args).env("NOMINAL_AGENT_DETACHED", file("task"));
    sys::no_window(&mut cmd);
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    let mut child = match cmd.stdin(Stdio::null()).stdout(out).stderr(err).spawn() {
        Ok(c) => c,
        Err(e) => {
            let _ = [file("task"), file("out"), file("err")].map(fs::remove_file);
            return Err(format!("could not start the agent: {e}"));
        }
    };
    // What it says, as it says it. Nobody may listen any more: that is no reason to stop it.
    let (mut from_out, mut from_err) = (File::open(file("out")).ok(), File::open(file("err")).ok());
    let pass = |from: &mut Option<File>, to: &mut dyn Write| {
        let mut text = Vec::new();
        if let Some(f) = from.as_mut() {
            let _ = f.read_to_end(&mut text);
        }
        let _ = to.write_all(&text).and_then(|()| to.flush());
    };
    let code = loop {
        let ended = child.try_wait().map_err(|e| e.to_string())?;
        pass(&mut from_out, &mut std::io::stdout());
        pass(&mut from_err, &mut std::io::stderr());
        if let Some(status) = ended {
            break status.code().unwrap_or(1);
        }
        std::thread::sleep(Duration::from_millis(200));
    };
    let _ = [file("out"), file("err")].map(fs::remove_file);
    Ok(u8::try_from(code).unwrap_or(1))
}

fn start(store: &Store, args: &[&str]) -> Result<u8> {
    // Otherwise Claude -> nominal -> Claude -> ... without end
    if std::env::var_os("NOMINAL_AGENT").is_some_and(|v| !v.is_empty()) {
        return Err("you are an agent yourself and can't start others. Do the task on your own.".into());
    }
    let Some(given) = std::env::var_os("NOMINAL_AGENT_DETACHED").filter(|v| !v.is_empty()) else {
        return detached(store, args);
    };
    let o = options(args)?;
    let task = fs::read_to_string(&given).map_err(|e| e.to_string())?;
    let _ = fs::remove_file(&given);
    let task = task.trim();
    if task.is_empty() {
        return Err(format!("no task given\n{USAGE}"));
    }

    let mut a = if let Some(id) = o.resume {
        let a = store.load(id)?;
        if a["status"] == "running" {
            return Err(format!("agent {id} is still running"));
        }
        a
    } else {
        let cwd = std::path::absolute(o.cwd.unwrap_or(".")).map_err(|e| e.to_string())?;
        if !cwd.is_dir() {
            return Err(format!("no such folder: {}", cwd.display()));
        }
        let mut seed = [0u8; 8];
        // Every RandomState has its own random seed
        seed.copy_from_slice(&std::hash::BuildHasher::hash_one(&std::hash::RandomState::new(), now()).to_le_bytes());
        let id = o.id.map_or_else(|| format!("n{:02x}{:02x}{:02x}", seed[0], seed[1], seed[2]), str::to_owned);
        let mut a = json!({"id": id, "cwd": cwd.to_string_lossy(), "read_only": o.read_only, "agent": o.agent});
        if let Some(agent) = o.claude_agent {
            let (session, cwd) = claude_agent_session(&claude_projects()?, agent)?;
            a["session"] = session.into();
            a["cwd"] = cwd.into();
        }
        a
    };
    let id = a["id"].as_str().unwrap_or_default().to_owned();
    let lock = OpenOptions::new().create(true).truncate(false).write(true).open(store.file(&id, "lock")).map_err(|e| e.to_string())?;
    lock.try_lock().map_err(|_| format!("agent {id} is still running"))?;
    let _ = fs::remove_file(store.file(&id, "stop"));
    if o.worktree {
        add_worktree(store, &mut a)?;
    }
    let cwd = PathBuf::from(a["cwd"].as_str().unwrap_or("."));
    if !cwd.is_dir() {
        return Err(format!("the agent's folder is gone: {}", cwd.display()));
    }
    for (k, v) in [("model", o.model), ("effort", o.effort.as_deref())] {
        if let Some(v) = v {
            a[k] = v.into();
        }
    }
    if let Some(n) = o.name {
        a["name"] = n.into();
    }
    for (k, v) in [
        ("task", json!(task)),
        ("status", json!("running")),
        ("started", json!(now())),
        ("ended", Value::Null),
        ("error", Value::Null),
        ("turns", json!(0)),
        ("tools", json!(0)),
        ("cost", json!(0.0)),
        ("report", json!("")),
        ("read", json!(0)),
        ("written", json!(0)),
        ("context", json!(0)),
        ("step", json!("starting")),
        ("runs_on", Value::Null),
    ] {
        a[k] = v;
    }

    let kind = a["agent"].as_str().and_then(Kind::parse);
    let (mut cmd, input) = match kind {
        Some(k) => {
            let system = brief(&a);
            cli::command(
                k,
                &Job {
                    model: a["model"].as_str().unwrap_or(""),
                    effort: a["effort"].as_str().or(o.fast.then_some("low")),
                    prompt: task,
                    system: &system,
                    resume: a["session"].as_str(),
                    cwd: Some(&cwd),
                    read_only: a["read_only"] == true,
                    worker: true,
                    ..Default::default()
                },
            )?
        }
        None => (own(&a, o.fast)?, format!("Task:\n{task}\n")),
    };
    // The model and effort it really works with: maki may have to take another effort than the wanted one, and writes it here
    let tells = store.file(&id, "on");
    let _ = fs::remove_file(&tells);
    match kind {
        None => drop(cmd.env("NOMINAL_RUNS_ON", &tells)),
        Some(Kind::Gemini) => {
            a["runs_on"] = cli::agy_runs_on(a["model"].as_str().unwrap_or(""), a["effort"].as_str().or(o.fast.then_some("low")))
        }
        Some(Kind::Claude) => {}
    }
    let runs_on = |a: &Value| match kind {
        None => fs::read(&tells).ok().and_then(|t| serde_json::from_slice(&t).ok()),
        Some(Kind::Claude) => cli::claude_runs_on(a["session"].as_str().unwrap_or(""), None),
        Some(Kind::Gemini) => None,
    };
    sys::ends_with_us(&mut cmd);
    cmd.env_remove("NOMINAL_AGENT_DETACHED");
    let mut log = OpenOptions::new().create(true).append(true).open(store.file(&id, "log")).map_err(|e| e.to_string())?;
    let mut child = cmd.spawn().map_err(|e| format!("could not start the agent: {e}"))?;
    sys::watch(&child);
    a["seen"] = now().into();
    store.save(&a);
    let chat: String = std::env::var("NOMINAL_CHAT").unwrap_or_default();
    if !chat.is_empty() && chat.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
        store.belongs(&id, &chat);
        sys::step_back(&child);
    }
    println!("agent {id} started in {}", cwd.display());

    if let Some(mut stdin) = child.stdin.take() {
        std::thread::spawn(move || stdin.write_all(input.as_bytes()));
    }
    let stderr = Arc::new(Mutex::new(String::new()));
    if let Some(e) = child.stderr.take() {
        let stderr = stderr.clone();
        std::thread::spawn(move || {
            for line in BufReader::new(e).split(b'\n').map_while(std::result::Result::ok) {
                if let Ok(mut s) = stderr.lock() {
                    *s = one_line(&format!("{} {}", String::from_utf8_lossy(&line), s), 2000);
                }
            }
        });
    }
    let (send, events) = mpsc::channel::<Value>();
    if let Some(out) = child.stdout.take() {
        std::thread::spawn(move || {
            for line in BufReader::new(out).split(b'\n').map_while(std::result::Result::ok) {
                if serde_json::from_slice(&line).is_ok_and(|v| send.send(v).is_err()) {
                    break;
                }
            }
        });
    }

    let deadline = Instant::now() + Duration::from_secs_f64(o.minutes.unwrap_or(60.0) * 60.0);
    let mut stopped = None;
    let mut done = false;
    let mut reader = cli::Reader::default();
    loop {
        // A sign of life for those who can't look at the lock
        if now() - a["seen"].as_u64().unwrap_or(0) > 4000 {
            a["seen"] = now().into();
            store.save(&a);
        }
        match events.recv_timeout(Duration::from_millis(500)) {
            Ok(e) => {
                let said = matches!(e["type"].as_str(), Some("assistant" | "result"));
                let events = reader.read(kind.unwrap_or(Kind::Claude), e);
                for step in events.iter().flat_map(|e| event(&mut a, e, &mut done)).collect::<Vec<_>>() {
                    a["step"] = one_line(&step, 160).into();
                    let _ =
                        writeln!(log, "{:>5}s {}", (now() - a["started"].as_u64().unwrap_or(0)) / 1000, a["step"].as_str().unwrap_or(""));
                }
                if let Some(on) = said.then(|| runs_on(&a)).flatten() {
                    a["runs_on"] = on;
                }
                store.save(&a);
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
        stopped = if store.file(&id, "stop").exists() {
            Some("stopped")
        } else if Instant::now() > deadline {
            Some("timeout")
        } else {
            None
        };
        if stopped.is_some() {
            kill(&mut child);
            break;
        }
    }
    let code = child.wait().ok().and_then(|s| s.code()).unwrap_or(-1);
    let _ = fs::remove_file(store.file(&id, "stop"));
    if let Some(on) = runs_on(&a) {
        a["runs_on"] = on;
    }
    let _ = fs::remove_file(&tells);

    let status = stopped.unwrap_or(if done && a["error"].is_null() { "done" } else { "error" });
    if status == "error" && a["error"].is_null() {
        let e = stderr.lock().map(|s| s.clone()).unwrap_or_default();
        a["error"] = if e.is_empty() { format!("it ended with code {code}") } else { e }.into();
    }
    a["status"] = status.into();
    a["ended"] = now().into();
    let tree = finish_worktree(&mut a);
    store.save(&a);
    let _ = writeln!(log, "{status}");

    let report = a["report"].as_str().filter(|r| !r.trim().is_empty()).unwrap_or("(no report)");
    println!("\n{report}\n");
    if status == "error" {
        println!("Error: {}", a["error"].as_str().unwrap_or("?"));
    }
    if let Some(t) = tree {
        println!("{t}");
    }
    println!("[{}]", meta(&a));
    if status != "done" && a["session"].is_string() {
        println!("Continue with: nominal agent run --resume {id}");
    }
    Ok(match status {
        "done" => 0,
        "timeout" => 124,
        "stopped" => 143,
        _ => 1,
    })
}

/// Takes one line of maki's output into the agent's state. Returns the steps to log.
fn event(a: &mut Value, e: &Value, done: &mut bool) -> Vec<String> {
    let mut steps = Vec::new();
    if let Some(s) = e["session_id"].as_str() {
        a["session"] = s.into();
    }
    let count = |a: &mut Value, k: &str| a[k] = (a[k].as_u64().unwrap_or(0) + 1).into();
    let n = |u: &Value, k: &str| u[k].as_u64().unwrap_or(0);
    let read = |u: &Value| n(u, "input_tokens") + n(u, "cache_creation_input_tokens") + n(u, "cache_read_input_tokens");
    match e["type"].as_str() {
        Some("assistant") => {
            count(a, "turns");
            // agy tells only what each step used, the others the whole at the end
            let u = &e["message"]["usage"];
            if e["message"]["id"].is_null() && read(u) > 0 {
                a["read"] = (n(a, "read") + read(u)).into();
                a["written"] = (n(a, "written") + n(u, "output_tokens")).into();
            }
            // How full its context is: known while it works, for all of them
            if read(u) > 0 {
                a["context"] = (read(u) + n(u, "output_tokens")).into();
            }
            for c in e["message"]["content"].as_array().into_iter().flatten() {
                if c["type"] == "tool_use" {
                    count(a, "tools");
                    steps.push(format!("▸ {} {}", c["name"].as_str().unwrap_or("tool"), argument(&c["input"])));
                } else if let Some(t) = c["text"].as_str().filter(|t| !t.trim().is_empty()) {
                    a["report"] = t.trim().into();
                    steps.push(t.to_owned());
                }
            }
        }
        Some("result") => {
            *done = true;
            if read(&e["usage"]) > 0 {
                a["read"] = read(&e["usage"]).into();
                a["written"] = n(&e["usage"], "output_tokens").into();
            }
            a["cost"] = e["total_cost_usd"].as_f64().unwrap_or(0.0).into();
            let text = e["result"].as_str().unwrap_or("").trim();
            if e["is_error"] == true {
                a["error"] = if text.is_empty() { e["subtype"].as_str().unwrap_or("error") } else { text }.into();
            } else if !text.is_empty() {
                a["report"] = text.into();
            }
        }
        _ => {}
    }
    steps
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn follows_the_stream() {
        let (mut a, mut done) = (json!({}), false);
        let call = json!({"type": "assistant", "session_id": "s1", "message": {"content": [
            {"type": "text", "text": "Looking."}, {"type": "tool_use", "name": "read", "input": {"path": "a.rs"}}]}});
        assert_eq!(event(&mut a, &call, &mut done), ["Looking.", "▸ read a.rs"]);
        event(&mut a, &json!({"type": "result", "result": "All good", "total_cost_usd": 0.25}), &mut done);
        assert!(done && a["report"] == "All good" && a["session"] == "s1" && a["tools"] == 1 && a["error"].is_null());
        event(&mut a, &json!({"type": "result", "is_error": true, "result": "Budget exhausted"}), &mut done);
        assert_eq!(a["error"], "Budget exhausted");
        assert_eq!(a["report"], "All good");
    }

    #[test]
    fn finds_the_provider() {
        let one = |id, m: &str| local::Server { id, name: "", url: String::new(), models: vec![json!({"id": m})] };
        let servers = [one("local", "qwen/qwen3-8b"), one("ollama", "qwen3:8b")];
        for (m, want) in [
            ("qwen/qwen3-8b", Some("local/qwen/qwen3-8b")),
            ("local/qwen/qwen3-8b", Some("local/qwen/qwen3-8b")),
            ("qwen3:8b", Some("ollama/qwen3:8b")),
            ("mistral-large-4", Some("mistral-api/mistral-large-4")),
            ("google/gemini-4-neon", Some("google/gemini-4-neon")),
            ("deepseek-v4.1-flash", None),
        ] {
            assert_eq!(whole(m, &["api", "local", "ollama"], &servers).as_deref(), want, "{m}");
        }
    }

    #[test]
    fn a_claude_agent_becomes_a_chat_of_its_own() {
        let root = std::env::temp_dir().join(format!("nominal-claude-agent-{}", std::process::id()));
        let work = root.join("work");
        let sub = root.join("projects/-work/chat1/subagents");
        fs::create_dir_all(&sub).unwrap();
        fs::create_dir_all(&work).unwrap();
        let line = |u: &str, p: Value| {
            json!({"parentUuid": p, "isSidechain": true, "agentId": "a1b2", "sessionId": "chat1", "uuid": u, "type": "user",
                   "entrypoint": "cli", "cwd": work.to_string_lossy(), "message": {"role": "user", "content": "go"}})
            .to_string()
        };
        fs::write(sub.join("agent-a1b2.jsonl"), format!("{}\n{}\n", line("x1", Value::Null), line("x2", json!("x1")))).unwrap();
        let (session, cwd) = claude_agent_session(&root.join("projects"), "a1b2").unwrap();
        assert_eq!(cwd, work.to_string_lossy());
        let text = fs::read_to_string(root.join("projects/-work").join(format!("{session}.jsonl"))).unwrap();
        let lines: Vec<Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
        assert!(lines.len() == 2 && lines.iter().all(|l| l["isSidechain"] == false && l["sessionId"] == session && l["agentId"].is_null()));
        // Not one of the user's chats in Claude Code's /resume, nor in nominal's
        assert!(lines.iter().all(|l| l["entrypoint"] == "sdk-cli"));
        assert!(claude_agent_session(&root.join("projects"), "nothere").is_err());
        assert!(claude_agent_session(&root.join("projects"), "../x").is_err());
        assert!(options(&["--claude-agent", "a1", "--cwd", "."]).is_err());
        assert_eq!(options(&["--claude-agent", "a1"]).unwrap().agent, Some("claude"));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn the_effort_is_one_a_model_knows() {
        // Claude Code and maki join it as they get it: a value both refuse must not get through
        assert_eq!(options(&["--effort", "HIGH", "t"]).unwrap().effort.as_deref(), Some("high"));
        assert_eq!(options(&["--effort", "off", "t"]).unwrap().effort.as_deref(), Some("off"));
        assert_eq!(options(&["--effort", "none", "t"]).unwrap().effort.as_deref(), Some("off"), "Claude Code's word for it");
        for bad in ["nonee", "", "lots", "maximal", "very high"] {
            assert!(options(&["--effort", bad, "t"]).is_err(), "{bad}");
        }
        assert!(options(&["--effort", "t"]).is_err(), "no value at all");
        // An agent of Claude Code or Antigravity has no level without thinking
        assert!(options(&["--agent", "claude", "--effort", "off", "t"]).is_err());
        assert!(options(&["--agent", "gemini", "--effort", "off", "t"]).is_err());
        assert_eq!(options(&["--agent", "claude", "--effort", "xhigh", "t"]).unwrap().effort.as_deref(), Some("xhigh"));
    }

    #[test]
    fn option_rules() {
        let o = options(&["--name", "x", "--fast", "do", "it"]).unwrap();
        assert!(o.fast && o.task == ["do", "it"] && o.name == Some("x"));
        assert!(options(&["--read-only", "--worktree", "t"]).is_err());
        assert!(options(&["--resume", "n123456", "--cwd", "."]).is_err());
        assert!(options(&["--timeout", "0", "t"]).is_err());
        assert!(options(&["--what", "t"]).is_err());
    }
}
