//! `_bridge`: puts the Claude and Antigravity subscriptions into /model. maki talks to it like to any provider with the OpenAI
//! format, only on 127.0.0.1 and with a password made for this start. `claude` and `agy` do the work, with their own tools in the
//! chat's folder and their own session, so only what is new is sent. Each chat keeps its `claude` open, because starting one with
//! its MCP servers takes seconds; `agy` is started for every message.
//! It ends when nominal does.

use crate::ask::{argument, one_line};
use crate::cli::{self, Job, Kind};
use crate::{Result, sys};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, mpsc};
use std::time::{Duration, Instant};

const MAX_TRANSCRIPT: usize = 200_000;
const MAX_BODY: usize = 512 * 1024 * 1024;
/// How many programs stay open for the next message, and how long
const MAX_OPEN: usize = 3;
const MAX_IDLE: Duration = Duration::from_secs(60 * 60);
/// The plugin wakes the chat with this when claude said something by itself, because a background command ended
const NEWS: &str = "A command in the background has ended.";
/// maki leaves this in the chat after Esc
const CANCELLED: &str = "[Cancelled by user]";

/// Starts it for the maki that is about to run. Returns the subscriptions it offers.
pub fn attach(maki: &mut Command) -> Vec<&'static str> {
    let kinds: Vec<Kind> = [Kind::Claude, Kind::Gemini].into_iter().filter(|k| k.installed()).collect();
    if kinds.is_empty() {
        return Vec::new();
    }
    let password = format!("{:016x}{:016x}", cli::random(), cli::random());
    let Ok(me) = std::env::current_exe() else { return Vec::new() };
    let mut cmd = Command::new(me);
    cmd.arg("_bridge").env("NOMINAL_BRIDGE_KEY", &password);
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
    sys::no_window(&mut cmd);
    // Ctrl+C in the terminal is for maki
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    let Ok(mut child) = cmd.spawn() else { return Vec::new() };
    let mut line = String::new();
    if let Some(out) = child.stdout.take() {
        let _ = BufReader::new(out).read_line(&mut line);
    }
    let Ok(port) = line.trim().parse::<u16>() else { return Vec::new() };
    // On Windows it runs until this pipe closes, which is when we end. Elsewhere it watches who its parent is.
    std::mem::forget(child.stdin.take());
    maki.env("NOMINAL_BRIDGE", format!("http://127.0.0.1:{port}")).env("NOMINAL_BRIDGE_KEY", password);
    kinds.into_iter().map(Kind::slug).collect()
}

pub fn run() -> Result<u8> {
    let password = std::env::var("NOMINAL_BRIDGE_KEY").map_err(|_| "_bridge is only for nominal itself")?;
    let listener = TcpListener::bind(("127.0.0.1", 0)).map_err(|e| e.to_string())?;
    write_models();
    #[cfg(unix)]
    let parent = std::os::unix::process::parent_id();
    println!("{}", listener.local_addr().map_err(|e| e.to_string())?.port());
    #[cfg(windows)]
    {
        // With this process, everything it started ends too
        sys::ends_with_us(&mut Command::new(""));
        std::thread::spawn(|| {
            let _ = std::io::stdin().read_to_end(&mut Vec::new());
            std::process::exit(0);
        });
    }
    #[cfg(unix)]
    std::thread::spawn(move || {
        while std::os::unix::process::parent_id() == parent {
            std::thread::sleep(Duration::from_secs(1));
        }
        std::process::exit(0);
    });
    if Kind::Gemini.installed() {
        std::thread::spawn(|| {
            cli::agy_models(true);
            write_models();
        });
    }
    std::thread::spawn(clean_up);
    std::thread::spawn(|| {
        loop {
            std::thread::sleep(Duration::from_secs(1));
            listen();
            close_idle();
        }
    });
    for stream in listener.incoming().flatten() {
        sys::keep_to_ourselves(&stream);
        let password = password.clone();
        std::thread::spawn(move || {
            let Ok(end) = stream.try_clone() else { return };
            sys::keep_to_ourselves(&end);
            let _ = serve(stream, &password);
            let _ = end.shutdown(std::net::Shutdown::Write);
        });
    }
    Ok(0)
}

fn dir() -> PathBuf {
    let d = sys::nominal_dir().unwrap_or_default().join("bridge");
    let _ = std::fs::create_dir_all(&d);
    d
}

/// Which chat belongs to which session is worth keeping for a while, long prompts and pictures only for the run
fn clean_up() {
    for f in std::fs::read_dir(dir()).into_iter().flatten().flatten() {
        let days = f.metadata().and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).map_or(0, |a| a.as_secs() / 86400);
        let name = f.file_name().to_string_lossy().into_owned();
        if days >= 60 || (days >= 2 && (name.starts_with("prompt-") || name.starts_with("image-") || name.starts_with("old-"))) {
            let _ = std::fs::remove_file(f.path());
        }
    }
}

fn answer(s: &mut TcpStream, status: &str, body: &Value) -> std::io::Result<()> {
    let body = body.to_string();
    write!(s, "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len())
}

fn serve(mut stream: TcpStream, password: &str) -> std::io::Result<()> {
    stream.set_nodelay(true)?;
    let second = stream.try_clone()?;
    sys::keep_to_ourselves(&second);
    let mut reader = BufReader::new(second);
    let mut line = String::new();
    reader.by_ref().take(8192).read_line(&mut line)?;
    let mut parts = line.split_whitespace();
    let (method, path) = (parts.next().unwrap_or("").to_owned(), parts.next().unwrap_or("").to_owned());
    let mut headers = HashMap::new();
    loop {
        let mut h = String::new();
        if reader.by_ref().take(65536).read_line(&mut h)? == 0 || h.trim().is_empty() || headers.len() > 200 {
            break;
        }
        if let Some((k, v)) = h.split_once(':') {
            headers.insert(k.trim().to_lowercase(), v.trim().to_owned());
        }
    }
    let error = |m: &str| json!({"error": {"message": m}});
    if headers.get("authorization").map(String::as_str) != Some(&format!("Bearer {password}")) {
        return answer(&mut stream, "401 Unauthorized", &error("wrong password"));
    }
    let Some((kind, what)) = path.strip_prefix('/').and_then(|p| p.split_once("/v1/")).and_then(|(k, w)| Some((Kind::parse(k)?, w))) else {
        return answer(&mut stream, "404 Not Found", &error("not found"));
    };
    match (method.as_str(), what) {
        ("POST", "chat/completions") => {
            let length = headers.get("content-length").and_then(|l| l.parse().ok()).unwrap_or(0usize);
            if length > MAX_BODY {
                return answer(&mut stream, "413 Payload Too Large", &error("too large"));
            }
            let mut body = vec![0; length];
            reader.read_exact(&mut body)?;
            match serde_json::from_slice(&body) {
                Ok(b) => chat(&mut stream, kind, &b, headers.get("x-nominal-session").map_or("", String::as_str)),
                Err(e) => answer(&mut stream, "400 Bad Request", &error(&e.to_string())),
            }
        }
        _ => answer(&mut stream, "404 Not Found", &error("not found")),
    }
}

/// For the plugin, which maki doesn't let read anything from 127.0.0.1 itself
fn write_models() {
    let claude: Vec<Value> = cli::CLAUDE_MODELS.iter().map(|m| json!({"id": m, "efforts": cli::EFFORTS})).collect();
    let agy: Vec<Value> = cli::agy_models(false).iter().map(|(m, e)| json!({"id": m, "efforts": e})).collect();
    let all = json!({Kind::Claude.slug(): claude, Kind::Gemini.slug(): agy});
    let _ = crate::install::write(&dir().join("models.json"), all.to_string().as_bytes());
}

/// Text of a message; pictures become files the agent can look at
fn text(m: &Value) -> String {
    let c = &m["content"];
    if let Some(t) = c.as_str() {
        return t.into();
    }
    let part = |p: &Value| {
        if let Some(url) = p["image_url"]["url"].as_str() {
            return picture(url).map_or("[picture]".into(), |f| format!("[Picture, look at this file: {}]", f.display()));
        }
        p["text"].as_str().unwrap_or("").to_owned()
    };
    c.as_array().into_iter().flatten().map(part).filter(|t| !t.is_empty()).collect::<Vec<_>>().join("\n")
}

fn picture(url: &str) -> Option<PathBuf> {
    let (head, data) = url.strip_prefix("data:image/")?.split_once(";base64,")?;
    let bytes = base64(data)?;
    let mut h = DefaultHasher::new();
    bytes.hash(&mut h);
    let ext: String = head.chars().filter(char::is_ascii_alphanumeric).take(5).collect();
    let file = dir().join(format!("image-{:x}.{ext}", h.finish()));
    if !file.exists() {
        std::fs::write(&file, bytes).ok()?;
    }
    Some(file)
}

fn base64(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len() / 4 * 3);
    let (mut bits, mut n) = (0u32, 0);
    for b in s.bytes().filter(|b| *b != b'=' && !b.is_ascii_whitespace()) {
        let v = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        bits = bits << 6 | v as u32;
        n += 6;
        if n >= 8 {
            n -= 8;
            out.push((bits >> n) as u8);
        }
    }
    Some(out)
}

/// What another model said and did, for one that wasn't there
fn transcript(messages: &[&Value]) -> String {
    let mut parts = Vec::new();
    for m in messages {
        let t = text(m);
        match m["role"].as_str() {
            Some("user") => parts.push(format!("## User\n{t}")),
            Some("assistant") => {
                let mut s = format!("## Assistant\n{t}");
                for c in m["tool_calls"].as_array().into_iter().flatten() {
                    let f = &c["function"];
                    s += &format!(
                        "\n[used {}: {}]",
                        f["name"].as_str().unwrap_or("tool"),
                        one_line(f["arguments"].as_str().unwrap_or(""), 1500)
                    );
                }
                parts.push(s);
            }
            Some("tool") => parts.push(format!("[result: {}]", t.chars().take(3000).collect::<String>())),
            _ => {}
        }
    }
    let all = parts.join("\n\n");
    let mut from = all.len().saturating_sub(MAX_TRANSCRIPT);
    while !all.is_char_boundary(from) {
        from += 1;
    }
    if from > 0 { format!("[The beginning is left out.]\n{}", &all[from..]) } else { all }
}

fn digest(messages: &[&Value]) -> String {
    let mut h = DefaultHasher::new();
    for m in messages {
        m["role"].as_str().hash(&mut h);
        let c = &m["content"];
        if let Some(t) = c.as_str() {
            t.hash(&mut h);
        }
        for p in c.as_array().into_iter().flatten() {
            p["text"].as_str().hash(&mut h);
        }
    }
    format!("{:x}", h.finish())
}

/// The session to go on with, if this chat has one that saw the beginning of `messages`, and what to send
fn plan(state: &Value, messages: &[&Value], cwd: &str) -> (Option<String>, String) {
    let n = state["count"].as_u64().unwrap_or(0) as usize;
    let known = n > 0 && n <= messages.len() && state["cwd"] == cwd && state["digest"] == digest(&messages[..n]).as_str();
    if let (true, Some(session)) = (known, state["session"].as_str()) {
        let mut rest = &messages[n..];
        // Its own answer, or how far it got
        if (state["answered"] == true || state["stopped"] == true)
            && rest.first().is_some_and(|m| m["role"] == "assistant" && m["tool_calls"].is_null())
        {
            rest = &rest[1..];
        }
        let rest: Vec<&Value> = rest.iter().copied().filter(|m| text(m).trim() != CANCELLED).collect();
        let prompt = if rest.is_empty() {
            "Continue where you stopped.".into()
        } else if rest.iter().all(|m| m["role"] == "user") {
            rest.iter().map(|m| text(m)).collect::<Vec<_>>().join("\n\n")
        } else {
            format!(
                "Meanwhile another model went on with this conversation. Here is what you missed, ending with the message to answer now:\n\n{}",
                transcript(&rest)
            )
        };
        return (Some(session.into()), prompt);
    }
    let prompt = if messages.iter().all(|m| m["role"] == "user") {
        messages.iter().map(|m| text(m)).collect::<Vec<_>>().join("\n\n")
    } else {
        format!(
            "Another model had the conversation below with the user in this folder. You take over: answer the last message.\n\n{}",
            transcript(messages)
        )
    };
    (None, prompt)
}

/// maki tells about plan mode in the messages, the last word counts
fn planning(messages: &[&Value]) -> bool {
    let last = |what: &str| messages.iter().rposition(|m| text(m).contains(what));
    match (last("Plan mode ACTIVE"), last("Plan mode ended.")) {
        (Some(on), Some(off)) => on > off,
        (on, _) => on.is_some(),
    }
}

/// How to give work to the other providers, and the user's own instructions
fn system(kind: Kind) -> String {
    let me = std::env::current_exe().unwrap_or_default().to_string_lossy().replace('\\', "/");
    let mut s = format!(
        "You run inside nominal, a terminal chat: the user sees your text as Markdown. You can give work to agents of other providers \
         on the user's own subscriptions, in the shell: \"{me}\" agent run --agent claude|gemini|mistral [--model <model>] \
         [--read-only] [--name <short name>] \"<the whole task>\". It waits for the agent and prints its report. Run several at the same \
         time as background commands, or give them a long timeout. The agents see nothing of this conversation. \"{me}\" agent models \
         lists the models. Use them when the user asks for another model, an agent or a worker, or for a second opinion."
    );
    if kind == Kind::Claude {
        s += " Run commands that take long (servers, watchers, big builds, downloads) in the background: you stay open between the \
              messages, so they go on, and you hear when one ends. The user can move a running command there with Ctrl+B.";
    }
    let file = if kind == Kind::Claude { "CLAUDE.md" } else { "AGENTS.md" };
    let own = sys::nominal_dir().and_then(|d| std::fs::read_to_string(d.join(file)).map_err(|e| e.to_string())).unwrap_or_default();
    if !own.trim().is_empty() {
        s += &format!(" The user's standing instructions: {}", one_line(&own, 8000));
    }
    s
}

struct Out<'a> {
    stream: &'a mut TcpStream,
    model: String,
    wrote: bool,
}

impl Out<'_> {
    fn send(&mut self, v: &Value) -> std::io::Result<()> {
        write!(self.stream, "data: {v}\n\n")
    }
    fn end(&mut self, usage: &Value) -> std::io::Result<()> {
        self.delta(json!({}), Some("stop"))?;
        self.send(&json!({"choices": [], "usage": usage}))?;
        write!(self.stream, "data: [DONE]\n\n")
    }
    fn delta(&mut self, delta: Value, finish: Option<&str>) -> std::io::Result<()> {
        let v = json!({"id": "nominal", "object": "chat.completion.chunk", "model": self.model,
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]});
        self.send(&v)
    }
    fn text(&mut self, t: &str) -> std::io::Result<()> {
        self.wrote |= !t.is_empty();
        self.delta(json!({"content": t}), None)
    }
}

/// What a chat has used and what it does right now, in a file for the plugin that shows it
#[derive(Default)]
struct Spent {
    chat: String,
    /// What the step going on has read
    input: u64,
    /// What this answer wrote, over all its steps
    written: u64,
    /// Messages of subagents already counted: each comes once per block
    counted: HashSet<String>,
    calls: usize,
    /// What each tool was started with, and the tool behind each background command
    commands: HashMap<String, String>,
    tasks: HashMap<String, String>,
    /// For maki
    usage: Value,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64)
}

impl Spent {
    fn new(chat: &str) -> Spent {
        Spent { chat: chat.into(), usage: json!({}), ..Default::default() }
    }

    fn change(&self, f: impl FnOnce(&mut Value)) {
        static ALL: Mutex<Option<HashMap<String, Value>>> = Mutex::new(None);
        if self.chat.is_empty() {
            return;
        }
        let file = dir().join(format!("spent-{}.json", self.chat));
        let mut all = lock(&ALL);
        let v = all.get_or_insert_default().entry(self.chat.clone()).or_insert_with(|| {
            let old: Value = std::fs::read(&file).ok().and_then(|t| serde_json::from_slice(&t).ok()).unwrap_or_default();
            json!({"read": old["read"].as_u64().unwrap_or(0), "written": old["written"].as_u64().unwrap_or(0),
                "started": 0, "steps": [], "changed": [], "running": {}, "background": [], "ended": {}, "news": 0})
        });
        f(v);
        let _ = crate::install::write(&file, v.to_string().as_bytes());
    }

    fn begin(&mut self) {
        self.written = 0;
        self.counted.clear();
        self.change(|v| {
            v["started"] = now_ms().into();
            v["steps"] = json!([]);
            v["changed"] = json!([]);
            v["running"] = json!({});
        });
    }

    fn set(&self, key: &str, value: Value) {
        self.change(|v| v[key] = value);
    }

    fn step(&mut self, read: u64, written: u64, cached: u64, main: bool) {
        if main {
            self.written += written;
            // How full the context is: the last step read all steps before it. maki counts only the prompt for that.
            self.usage = json!({"prompt_tokens": read + written, "completion_tokens": self.written,
                "prompt_tokens_details": {"cached_tokens": cached}});
        }
        self.change(|v| {
            v["read"] = (v["read"].as_u64().unwrap_or(0) + read).into();
            v["written"] = (v["written"].as_u64().unwrap_or(0) + written).into();
            if main {
                v["context"] = (read + written).into();
            }
        });
    }

    /// id: one tool, or all that run
    fn finish(&self, id: Option<&str>, size: usize, failed: bool) {
        self.change(|v| {
            let ids: Vec<String> = v["running"].as_object().into_iter().flatten().map(|(k, _)| k.clone()).collect();
            for k in ids.into_iter().filter(|k| id.is_none_or(|i| i == k)) {
                let Some(t) = v["running"].as_object_mut().and_then(|r| r.remove(&k)) else { continue };
                let ms = now_ms().saturating_sub(t["at"].as_u64().unwrap_or(0));
                if let Some(steps) = v["steps"].as_array_mut().filter(|s| s.len() < 300) {
                    steps.push(json!({"id": k, "name": t["name"], "what": t["what"], "ms": ms, "tokens": size / 4, "failed": failed}));
                }
            }
        });
    }

    /// A file claude has edited, with what was in it before: for /undo and /diff
    fn edited(&self, r: &Value) {
        let (Some(path), true) = (r["filePath"].as_str(), r["structuredPatch"].is_array()) else { return };
        self.change(|v| {
            let Some(all) = v["changed"].as_array_mut().filter(|a| !a.iter().any(|f| f["path"] == path)) else { return };
            let mut f = json!({"path": path});
            if let Some(old) = r["originalFile"].as_str() {
                // claude tells it with plain line ends
                let windows = !old.contains('\r') && std::fs::read(path).is_ok_and(|b| b.windows(2).any(|w| w == b"\r\n"));
                let old = if windows { old.replace('\n', "\r\n") } else { old.to_owned() };
                let copy = dir().join(format!("old-{:016x}", cli::random()));
                if std::fs::write(&copy, old).is_ok() {
                    f["copy"] = copy.to_string_lossy().into();
                }
            } else if r["type"] == "create" {
                f["missing"] = true.into();
            }
            all.push(f);
        });
    }

    fn note(&mut self, kind: Kind, e: &Value) {
        let n = |u: &Value, k: &str| u[k].as_u64().unwrap_or(0);
        let read = |u: &Value| n(u, "input_tokens") + n(u, "cache_creation_input_tokens") + n(u, "cache_read_input_tokens");
        let main = !e["parent_tool_use_id"].is_string();
        let running = self.calls > 0;
        match e["type"].as_str() {
            // How much a step wrote is only known at its end
            Some("stream_event") if main && e["event"]["type"] == "message_delta" => {
                let u = &e["event"]["usage"];
                let all = if read(u) > 0 { read(u) } else { self.input };
                self.step(all, n(u, "output_tokens"), n(u, "cache_read_input_tokens"), true);
            }
            // agy doesn't tell when a tool is done, but then it goes on
            Some("stream_event") if kind == Kind::Gemini && running => {
                self.calls = 0;
                self.finish(None, 0, false);
            }
            Some("assistant") => {
                let u = &e["message"]["usage"];
                let id = e["message"]["id"].as_str().unwrap_or("");
                if main && kind == Kind::Claude {
                    self.input = read(u);
                } else if read(u) > 0 && (main || self.counted.insert(id.into())) {
                    self.step(read(u), n(u, "output_tokens"), n(u, "cache_read_input_tokens"), main);
                }
                for c in e["message"]["content"].as_array().into_iter().flatten().filter(|c| c["type"] == "tool_use") {
                    if kind == Kind::Gemini && running {
                        self.finish(None, 0, false);
                    }
                    self.calls += 1;
                    let id = c["id"].as_str().map_or_else(|| format!("call-{}", self.calls), str::to_owned);
                    let what = one_line(&argument(&c["input"]), 200);
                    self.commands.insert(id.clone(), what.clone());
                    self.change(|v| v["running"][id] = json!({"name": c["name"], "what": what, "at": now_ms()}));
                }
            }
            Some("user") => {
                self.edited(&e["tool_use_result"]);
                for c in e["message"]["content"].as_array().into_iter().flatten().filter(|c| c["type"] == "tool_result") {
                    let size = c["content"].as_str().map_or_else(
                        || c["content"].as_array().into_iter().flatten().filter_map(|p| p["text"].as_str()).map(str::len).sum(),
                        str::len,
                    );
                    self.finish(c["tool_use_id"].as_str(), size, c["is_error"] == true);
                }
            }
            Some("system") if e["subtype"] == "task_started" => {
                if let (Some(task), Some(id)) = (e["task_id"].as_str(), e["tool_use_id"].as_str()) {
                    self.tasks.insert(task.into(), id.into());
                }
            }
            Some("system") if e["subtype"] == "task_notification" => {
                if let Some(id) = e["tool_use_id"].as_str() {
                    self.change(|v| v["ended"][id] = e["status"].clone());
                }
            }
            Some("system") if e["subtype"] == "background_tasks_changed" => {
                let one = |t: &Value| {
                    let id = t["task_id"].as_str().and_then(|t| self.tasks.get(t));
                    json!({"name": t["description"], "at": t["start_time"], "id": id, "what": id.and_then(|i| self.commands.get(i))})
                };
                let all: Value = e["tasks"].as_array().into_iter().flatten().map(one).collect();
                self.set("background", all);
            }
            _ => {}
        }
    }
}

/// A running claude or agy
struct Program {
    child: Child,
    stdin: Option<ChildStdin>,
    lines: mpsc::Receiver<Value>,
    errors: std::thread::JoinHandle<String>,
    /// What it was started with: another model or folder needs another one
    look: String,
    session: Value,
    used: Instant,
    spent: Spent,
    /// What it said while nobody listened
    news: Vec<String>,
    /// How many commands it runs in the background
    background: usize,
}

impl Program {
    fn start(
        #[cfg_attr(windows, allow(unused_mut))] mut cmd: Command,
        input: String,
        look: String,
        open: bool,
        chat: &str,
    ) -> std::io::Result<Program> {
        #[cfg(unix)]
        sys::ends_with_us(&mut cmd);
        let mut child = spawn(cmd)?;
        sys::watch(&child);
        let mut stdin = child.stdin.take();
        if open {
            stdin.as_mut().map_or(Ok(()), |s| s.write_all(input.as_bytes()))?;
        } else if let Some(mut s) = stdin.take() {
            std::thread::spawn(move || s.write_all(input.as_bytes()));
        }
        let (send, lines) = mpsc::channel();
        let mut errors = child.stderr.take();
        let errors = std::thread::spawn(move || {
            let mut b = Vec::new();
            let _ = errors.as_mut().map(|e| e.read_to_end(&mut b));
            String::from_utf8_lossy(&b).trim().to_owned()
        });
        if let Some(o) = child.stdout.take() {
            std::thread::spawn(move || {
                for line in BufReader::new(o).split(b'\n').map_while(std::result::Result::ok) {
                    if serde_json::from_slice::<Value>(&line).is_ok_and(|v| send.send(v).is_err()) {
                        break;
                    }
                }
            });
        }
        Ok(Program {
            child,
            stdin,
            lines,
            errors,
            look,
            session: Value::Null,
            used: Instant::now(),
            spent: Spent::new(chat),
            news: Vec::new(),
            background: 0,
        })
    }

    /// Everything it says goes through here
    fn note(&mut self, e: &Value) {
        self.spent.note(Kind::Claude, e);
        if e["subtype"] == "background_tasks_changed" {
            self.background = e["tasks"].as_array().map_or(0, Vec::len);
        }
    }

    /// Said by itself, not as an answer
    fn hear(&mut self, e: &Value) {
        self.note(e);
        if e["type"] == "assistant" && !e["parent_tool_use_id"].is_string() {
            let parts = e["message"]["content"].as_array().into_iter().flatten().filter_map(|c| c["text"].as_str());
            self.news.extend(parts.filter(|t| !t.trim().is_empty()).map(str::to_owned));
        } else if e["type"] == "result" && !self.news.is_empty() {
            self.spent.set("news", 1.into());
        }
    }

    fn write(&mut self, line: &str) -> bool {
        self.stdin.as_mut().is_some_and(|s| s.write_all(line.as_bytes()).is_ok())
    }

    /// Ends the answer but not the program. False if it doesn't listen.
    fn interrupt(&mut self) -> bool {
        let stop = json!({"type": "control_request", "request_id": "stop", "request": {"subtype": "interrupt"}});
        let until = Instant::now() + Duration::from_secs(5);
        self.write(&format!("{stop}\n"))
            && loop {
                match self.lines.recv_timeout(until.saturating_duration_since(Instant::now())) {
                    Ok(e) if e["type"] == "result" => break true,
                    Ok(e) => self.note(&e),
                    Err(_) => break false,
                }
            }
    }

    /// Lets it end by itself first, so that its MCP servers end too
    fn close(mut self) {
        self.spent.set("background", json!([]));
        drop(self.stdin.take());
        for _ in 0..50 {
            if !matches!(self.child.try_wait(), Ok(None)) {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        cli::kill(&mut self.child);
        let _ = self.child.wait();
    }
}

/// Linux ends a program together with the thread that started it, so one thread that never ends starts them all
fn spawn(cmd: Command) -> std::io::Result<Child> {
    type Order = (Command, mpsc::Sender<std::io::Result<Child>>);
    static STARTER: OnceLock<Mutex<mpsc::Sender<Order>>> = OnceLock::new();
    let starter = STARTER.get_or_init(|| {
        let (send, orders) = mpsc::channel::<Order>();
        std::thread::spawn(move || {
            for (mut cmd, answer) in orders {
                let _ = answer.send(cmd.spawn());
            }
        });
        Mutex::new(send)
    });
    let (send, answer) = mpsc::channel();
    let gone = || std::io::Error::other("the bridge is ending");
    lock(starter).send((cmd, send)).map_err(|_| gone())?;
    answer.recv().map_err(|_| gone())?
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The open program of each chat. The lock of a chat is held for its whole turn.
type Seat = Arc<Mutex<Option<Program>>>;
static OPEN: Mutex<Option<HashMap<String, Seat>>> = Mutex::new(None);

fn seat(chat: &str) -> Seat {
    lock(&OPEN).get_or_insert_default().entry(chat.to_owned()).or_default().clone()
}

/// Takes in what the open ones say between two answers
fn listen() {
    let seats: Vec<Seat> = lock(&OPEN).get_or_insert_default().values().cloned().collect();
    for seat in seats {
        let Ok(mut held) = seat.try_lock() else { continue };
        let Some(p) = held.as_mut() else { continue };
        let ended = loop {
            match p.lines.try_recv() {
                Ok(e) => {
                    p.hear(&e);
                    p.used = Instant::now();
                }
                Err(e) => break e == mpsc::TryRecvError::Disconnected,
            }
        };
        if ended
            && p.news.is_empty()
            && let Some(p) = held.take()
        {
            p.close();
        }
    }
}

/// Closes what waited too long, and the oldest if there are too many
fn close_idle() {
    let mut idle: Vec<(Duration, Program)> = Vec::new();
    {
        let mut open = lock(&OPEN);
        let seats = open.get_or_insert_default();
        let mut ages: Vec<(Duration, String)> = seats
            .iter()
            .filter_map(|(k, s)| {
                let held = s.try_lock().ok()?;
                let p = held.as_ref().filter(|p| p.background == 0 && p.news.is_empty())?;
                Some((p.used.elapsed(), k.clone()))
            })
            .collect();
        ages.sort();
        for (i, (age, k)) in ages.into_iter().enumerate() {
            if i >= MAX_OPEN || age > MAX_IDLE {
                let program = seats.get(&k).and_then(|s| s.try_lock().ok()?.take());
                idle.extend(program.map(|p| (age, p)));
            }
        }
        // A seat somebody is about to use has a second owner
        seats.retain(|_, s| Arc::strong_count(s) > 1 || s.try_lock().map_or(true, |p| p.is_some()));
    }
    for (_, p) in idle {
        std::thread::spawn(|| p.close());
    }
}

fn chat(stream: &mut TcpStream, kind: Kind, body: &Value, session: &str) -> std::io::Result<()> {
    let messages: Vec<&Value> =
        body["messages"].as_array().into_iter().flatten().filter(|m| m["role"] != "system" && m["role"] != "developer").collect();
    let model = body["model"].as_str().unwrap_or("").to_owned();
    // Without tools it is not the chat itself: a summary or a title
    let plain = body["tools"].as_array().is_none_or(Vec::is_empty);
    let cwd = body["nominal_cwd"].as_str().unwrap_or("").to_owned();
    // Subagents of the chat can come with the same name, but not with the same beginning
    let start = messages.first().map_or_else(String::new, |m| digest(&[m]));
    let name: String = session.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(80).collect();
    let file = (!plain && !name.is_empty()).then(|| dir().join(format!("{}-{name}-{start}.json", kind.program())));
    let open = kind == Kind::Claude && file.is_some();
    let seat = seat(&file.as_ref().map_or_else(String::new, |f| f.display().to_string()));
    let mut unused = None;
    let mut held = open.then(|| lock(&seat));
    let program: &mut Option<Program> = held.as_deref_mut().unwrap_or(&mut unused);
    let mut state: Value =
        file.as_ref().and_then(|f| std::fs::read(f).ok()).and_then(|t| serde_json::from_slice(&t).ok()).unwrap_or(json!({}));
    let (resume, prompt) = plan(&state, &messages, &cwd);
    let prompt = if plain {
        let system = body["messages"].as_array().into_iter().flatten().filter(|m| m["role"] == "system").map(text).collect::<Vec<_>>();
        format!("{}\n\n{prompt}", system.join("\n\n"))
    } else {
        prompt
    };
    let system = if plain { String::new() } else { system(kind) };
    let job = Job {
        model: &model,
        effort: body["reasoning_effort"].as_str().filter(|e| *e != "none"),
        prompt: &prompt,
        system: &system,
        resume: resume.as_deref().filter(|_| !plain),
        cwd: Some(Path::new(&cwd)).filter(|d| d.is_dir()),
        read_only: planning(&messages),
        partial: true,
        plain,
        open,
        ..Default::default()
    };
    let look = format!("{:?}", (job.model, job.effort, job.system, job.cwd, job.read_only));
    write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n")?;
    let mut out = Out { stream, model: model.clone(), wrote: false };
    let fail = |out: &mut Out, e: &str| out.send(&json!({"error": {"message": format!("{}: {e}", kind.label()), "code": 400}}));

    state = json!({"count": messages.len(), "digest": digest(&messages), "cwd": cwd, "answered": false});
    let save = |state: &Value| {
        if let (Some(f), true) = (&file, state["session"].is_string()) {
            let _ = crate::install::write(f, state.to_string().as_bytes());
        }
    };
    // Only told that there is news: no need to ask claude
    let mut news = program.as_mut().map(|p| std::mem::take(&mut p.news)).unwrap_or_default();
    if prompt.trim().starts_with(NEWS)
        && prompt.trim().len() < NEWS.len() + 20
        && let Some(p) = program.as_mut().filter(|p| p.session.is_string() && p.session.as_str() == job.resume)
    {
        state["session"] = p.session.clone();
        state["answered"] = true.into();
        save(&state);
        p.spent.set("news", 0.into());
        let text = if news.is_empty() { "Nothing new.".into() } else { news.join("\n\n") };
        out.text(&text)?;
        return out.end(&p.spent.usage);
    }
    // The open one, if it is still the right one and alive
    let fits = program.as_ref().is_some_and(|p| p.look == look && p.session.is_string() && p.session.as_str() == job.resume);
    if !fits && let Some(old) = program.take() {
        old.close(); // before another one goes on in its session
    }
    let mut reused = program.as_mut().is_some_and(|p| p.write(&cli::message(&prompt)));
    if reused {
        state["session"] = json!(job.resume);
        save(&state);
    }
    let (r, mut p) = loop {
        let mut p = match program.take().filter(|_| reused) {
            Some(p) => p,
            None => match cli::command(kind, &job)
                .and_then(|(c, i)| Program::start(c, i, look.clone(), open, if plain { "" } else { &name }).map_err(|e| e.to_string()))
            {
                Ok(p) => p,
                Err(e) => return fail(&mut out, &e),
            },
        };
        p.news.append(&mut news);
        if !plain {
            p.spent.begin();
        }
        let r = follow(&mut out, kind, &mut p, &mut state, &save, open);
        p.spent.finish(None, 0, false);
        if std::mem::take(&mut reused) && !out.wrote && matches!(r, Ok(None)) {
            news = std::mem::take(&mut p.news);
            continue; // it had ended in the meantime: once more with a new one
        }
        break (r, p);
    };
    let ended = match r {
        Ok(r) => r,
        Err(e) => {
            // maki hung up: the user stopped it
            state["stopped"] = true.into();
            save(&state);
            if open && p.interrupt() {
                (p.session, p.used) = (state["session"].clone(), Instant::now());
                *program = Some(p);
            } else {
                cli::kill(&mut p.child);
                let _ = p.child.wait();
                p.spent.set("background", json!([]));
            }
            return Err(e);
        }
    };
    let (mut failed, usage) = (String::new(), p.spent.usage.clone());
    if open && ended.is_some() {
        (p.session, p.used) = (state["session"].clone(), Instant::now());
        *program = Some(p);
    } else {
        drop(p.stdin.take());
        let code = p.child.wait().ok().and_then(|s| s.code());
        if ended.is_none() {
            let e = p.errors.join().unwrap_or_default();
            failed = if e.is_empty() { format!("ended with code {code:?} and no answer") } else { one_line(&e, 600) };
        }
    }
    let r = match ended {
        Some(Ok(())) => {
            state["answered"] = true.into();
            save(&state);
            out.end(&usage)
        }
        Some(Err(e)) => fail(&mut out, &e),
        None => {
            // A session that is gone would fail every time
            if let Some(f) = file.filter(|_| resume.is_some()) {
                let _ = std::fs::remove_file(f);
            }
            fail(&mut out, &failed)
        }
    };
    drop(held);
    drop(seat);
    close_idle();
    r
}

type Ended = Option<std::result::Result<(), String>>;

/// Passes the run on as it happens. An error means that nobody listens any more.
/// open: the program goes on after the answer, and may have said something since the last one.
fn follow(out: &mut Out, kind: Kind, p: &mut Program, state: &mut Value, save: &dyn Fn(&Value), open: bool) -> std::io::Result<Ended> {
    let mut ours = !open;
    let (mut reader, mut ended) = (cli::Reader::default(), None);
    // The plugin leaves this file for Ctrl+B
    let move_it = dir().join(format!("background-{}", p.spent.chat));
    let _ = std::fs::remove_file(&move_it);
    let mut quiet = Instant::now();
    // Tools the answer named and that still run. The last one named gets its result behind it, others on a line of their own.
    let mut named: Vec<(String, String, Instant)> = Vec::new();
    let mut last = String::new();
    let mut gap = false; // a new block of text starts its own paragraph
    out.delta(json!({"role": "assistant", "content": ""}), None)?;
    loop {
        let e = match p.lines.recv_timeout(Duration::from_millis(250)) {
            Ok(e) => e,
            Err(mpsc::RecvTimeoutError::Timeout) => {
                if open && std::fs::remove_file(&move_it).is_ok() {
                    let ask = json!({"type": "control_request", "request_id": "background", "request": {"subtype": "background_tasks"}});
                    p.write(&format!("{ask}\n"));
                }
                if quiet.elapsed() >= Duration::from_secs(2) {
                    quiet = Instant::now();
                    out.stream.write_all(b": still working\n\n")?; // also finds out whether maki is still there
                }
                continue;
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => return Ok(ended),
        };
        if !ours {
            // It repeats our message when it gets to it. It does the same with its own about background commands.
            ours = e["type"] == "user" && e["isReplay"] == true && e["origin"]["kind"] != "task-notification";
            if ours {
                p.spent.set("news", 0.into());
                if !p.news.is_empty() {
                    out.text(&std::mem::take(&mut p.news).join("\n\n"))?;
                    gap = true;
                }
            } else {
                p.hear(&e);
            }
            if e["session_id"].is_string() && state["session"] != e["session_id"] {
                state["session"] = e["session_id"].clone();
                save(state);
            }
            continue;
        }
        if kind == Kind::Claude {
            p.note(&e);
        }
        for e in reader.read(kind, e) {
            if kind == Kind::Gemini {
                p.spent.note(kind, &e);
            }
            if let Some(s) = e["session_id"].as_str().filter(|s| state["session"] != **s) {
                state["session"] = s.into();
                save(state);
            }
            let inner = e["parent_tool_use_id"].is_string();
            match e["type"].as_str() {
                Some("stream_event") if !inner => {
                    let d = &e["event"]["delta"];
                    if let Some(t) = d["text"].as_str().filter(|t| !t.is_empty()) {
                        if std::mem::take(&mut gap) && out.wrote {
                            out.text("\n\n")?;
                        }
                        out.text(t)?;
                        last.clear();
                    } else if let Some(t) = d["thinking"].as_str() {
                        out.delta(json!({"reasoning_content": t}), None)?;
                    }
                }
                Some("assistant") => {
                    for c in e["message"]["content"].as_array().into_iter().flatten().filter(|c| c["type"] == "tool_use") {
                        let (name, arg) = (c["name"].as_str().unwrap_or("tool"), argument(&c["input"]).replace('`', "'"));
                        let line = if arg.is_empty() { format!("▸ {name}") } else { format!("▸ {name} `{arg}`") };
                        out.text(&format!("{}{}{line}", if out.wrote { "\n\n" } else { "" }, if inner { "  " } else { "" }))?;
                        if let Some(id) = c["id"].as_str() {
                            last = id.into();
                            named.push((
                                id.into(),
                                if arg.is_empty() { name.into() } else { format!("`{}`", one_line(&arg, 60)) },
                                Instant::now(),
                            ));
                        }
                    }
                    gap = true;
                }
                Some("user") => {
                    for c in e["message"]["content"].as_array().into_iter().flatten().filter(|c| c["type"] == "tool_result") {
                        let Some(i) = named.iter().position(|(id, ..)| c["tool_use_id"] == **id) else { continue };
                        let (id, what, at) = named.remove(i);
                        let how = if e["tool_use_result"]["backgroundTaskId"].is_string() {
                            "↗ goes on in the background".into()
                        } else {
                            let s = at.elapsed().as_secs_f64();
                            let mark = if c["is_error"] == true { "✗ failed" } else { "✓" };
                            if s < 60.0 { format!("{mark} {s:.1}s") } else { format!("{mark} {}m {:02}s", s as u64 / 60, s as u64 % 60) }
                        };
                        if last == id {
                            out.text(&format!("  {how}"))?;
                        } else {
                            out.text(&format!("\n\n{what}  {how}"))?;
                            last.clear();
                        }
                        gap = true;
                    }
                }
                Some("rate_limit_event") => {
                    let _ =
                        crate::install::write(&dir().join("limits.json"), e["rate_limit_info"]["unifiedWindows"].to_string().as_bytes());
                }
                Some("result") => {
                    let t = e["result"].as_str().unwrap_or("").trim().to_owned();
                    if e["is_error"] == true {
                        ended = Some(Err(if t.is_empty() { e["subtype"].as_str().unwrap_or("error").into() } else { t }));
                    } else {
                        if !out.wrote {
                            out.text(&t)?;
                        }
                        ended = Some(Ok(()));
                    }
                    if open {
                        return Ok(ended);
                    }
                }
                _ => {}
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(role: &str, text: &str) -> Value {
        json!({"role": role, "content": text})
    }

    #[test]
    fn sends_only_what_is_new() {
        let all = [m("user", "one"), m("assistant", "1"), m("user", "two"), m("assistant", "2"), m("user", "three")];
        let v: Vec<&Value> = all.iter().collect();
        assert_eq!(plan(&json!({}), &v[..1], "/a"), (None, "one".into()));
        let state = json!({"session": "s", "count": 1, "digest": digest(&v[..1]), "cwd": "/a", "answered": true});
        assert_eq!(plan(&state, &v[..3], "/a"), (Some("s".into()), "two".into()));
        let (s, p) = plan(&state, &v, "/a");
        assert!(s.is_some() && p.contains("another model") && p.contains("two") && p.contains("three") && !p.contains("one"));
        // Another folder or a changed history: a new session that is told everything
        for (s, p) in [plan(&state, &v, "/b"), plan(&state, &v[1..], "/a")] {
            assert!(s.is_none() && p.contains("You take over") && p.contains("three"));
        }
    }

    #[test]
    fn plan_mode() {
        let (on, off) = (m("user", "CRITICAL: Plan mode ACTIVE."), m("user", "Plan mode ended. You may edit files again."));
        assert!(planning(&[&on]) && !planning(&[&on, &off]) && planning(&[&off, &on]) && !planning(&[]));
    }

    #[test]
    fn decodes_pictures() {
        assert_eq!(base64("aGVsbG8=").unwrap(), b"hello");
        assert_eq!(base64("a*"), None);
    }
}
