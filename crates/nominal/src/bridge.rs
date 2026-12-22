//! `_bridge`: puts the Claude and Antigravity subscriptions into /model. maki talks to it like to any provider with the OpenAI
//! format, only on 127.0.0.1 and with a password made for this start. Every request becomes a run of `claude` or `agy`, which
//! work with their own tools in the chat's folder and keep their own session, so only what is new is sent.
//! It ends when nominal does.

use crate::ask::{argument, one_line};
use crate::cli::{self, Job, Kind};
use crate::{Result, sys};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

const MAX_TRANSCRIPT: usize = 200_000;
const MAX_BODY: usize = 512 * 1024 * 1024;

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
    // On Windows it runs until this pipe closes, which is when we end. On Linux it watches who its parent is.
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
        if days >= 60 || (days >= 2 && (name.starts_with("prompt-") || name.starts_with("image-"))) {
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
        // Its own answer
        if state["answered"] == true && rest.first().is_some_and(|m| m["role"] == "assistant" && m["tool_calls"].is_null()) {
            rest = &rest[1..];
        }
        let prompt = if rest.is_empty() {
            "Continue where you stopped.".into()
        } else if rest.iter().all(|m| m["role"] == "user") {
            rest.iter().map(|m| text(m)).collect::<Vec<_>>().join("\n\n")
        } else {
            format!(
                "Meanwhile another model went on with this conversation. Here is what you missed, ending with the message to answer now:\n\n{}",
                transcript(rest)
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
        ..Default::default()
    };
    write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n")?;
    let mut out = Out { stream, model: model.clone(), wrote: false };
    let fail = |out: &mut Out, e: &str| out.send(&json!({"error": {"message": format!("{}: {e}", kind.label()), "code": 400}}));

    let (mut cmd, input) = match cli::command(kind, &job) {
        Ok(c) => c,
        Err(e) => return fail(&mut out, &e),
    };
    #[cfg(unix)]
    sys::ends_with_us(&mut cmd);
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => return fail(&mut out, &e.to_string()),
    };
    if let Some(mut stdin) = child.stdin.take() {
        std::thread::spawn(move || stdin.write_all(input.as_bytes()));
    }
    let (send, lines) = mpsc::channel();
    let mut errors = child.stderr.take();
    let said = std::thread::spawn(move || {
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
    state = json!({"count": messages.len(), "digest": digest(&messages), "cwd": cwd, "answered": false});
    let save = |state: &Value| {
        if let (Some(f), true) = (&file, state["session"].is_string()) {
            let _ = crate::install::write(f, state.to_string().as_bytes());
        }
    };
    let r = follow(&mut out, kind, &lines, &mut state, &save);
    if r.is_err() {
        cli::kill(&mut child); // maki hung up: the user stopped it
    }
    let code = child.wait().ok().and_then(|s| s.code());
    let (ended, usage) = r?;
    match ended {
        Some(Ok(())) => {
            state["answered"] = true.into();
            save(&state);
            out.delta(json!({}), Some("stop"))?;
            out.send(&json!({"choices": [], "usage": usage}))?;
            write!(out.stream, "data: [DONE]\n\n")
        }
        Some(Err(e)) => fail(&mut out, &e),
        None => {
            let e = said.join().unwrap_or_default();
            // A session that is gone would fail every time
            if let Some(f) = file.filter(|_| resume.is_some()) {
                let _ = std::fs::remove_file(f);
            }
            fail(&mut out, &if e.is_empty() { format!("ended with code {code:?} and no answer") } else { one_line(&e, 600) })
        }
    }
}

type Ended = (Option<std::result::Result<(), String>>, Value);

/// Passes the run on as it happens. An error means that nobody listens any more.
fn follow(out: &mut Out, kind: Kind, lines: &mpsc::Receiver<Value>, state: &mut Value, save: &dyn Fn(&Value)) -> std::io::Result<Ended> {
    let (mut reader, mut ended, mut usage) = (cli::Reader::default(), None, json!({}));
    let mut gap = false; // a new block of text starts its own paragraph
    out.delta(json!({"role": "assistant", "content": ""}), None)?;
    loop {
        let e = match lines.recv_timeout(Duration::from_secs(2)) {
            Ok(e) => e,
            Err(mpsc::RecvTimeoutError::Timeout) => {
                out.stream.write_all(b": still working\n\n")?; // also finds out whether maki is still there
                continue;
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => return Ok((ended, usage)),
        };
        for e in reader.read(kind, e) {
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
                    } else if let Some(t) = d["thinking"].as_str() {
                        out.delta(json!({"reasoning_content": t}), None)?;
                    }
                }
                Some("assistant") => {
                    for c in e["message"]["content"].as_array().into_iter().flatten().filter(|c| c["type"] == "tool_use") {
                        let (name, arg) = (c["name"].as_str().unwrap_or("tool"), argument(&c["input"]).replace('`', "'"));
                        let line = if arg.is_empty() { format!("▸ {name}") } else { format!("▸ {name} `{arg}`") };
                        out.text(&format!("{}{}{line}", if out.wrote { "\n\n" } else { "" }, if inner { "  " } else { "" }))?;
                    }
                    gap = true;
                    let u = &e["message"]["usage"];
                    let n = |k: &str| u[k].as_u64().unwrap_or(0);
                    if !inner && u.is_object() {
                        let cached = n("cache_read_input_tokens");
                        let written = usage["completion_tokens"].as_u64().unwrap_or(0) + n("output_tokens");
                        usage = json!({"prompt_tokens": n("input_tokens") + n("cache_creation_input_tokens") + cached,
                            "completion_tokens": written, "prompt_tokens_details": {"cached_tokens": cached}});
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
