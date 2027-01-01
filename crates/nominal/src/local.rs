//! Models that run on the user's own computer: LM Studio, Ollama, or another server that speaks OpenAI's API. They need no key.
//! ~/.nominal/local holds "off" or the address of a server elsewhere. Without it, nominal looks where the two are by default.

use crate::{Result, sys};
use serde_json::{Value, json};
use std::io::Write;
use std::net::{Ipv6Addr, TcpStream, ToSocketAddrs};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// LM Studio's own name for its token. No model gets it: maki knows it as LOCAL_API_KEY, which it keeps from the commands it runs.
pub const TOKEN: &str = "LM_API_TOKEN";
/// What maki must not get from anywhere else than here. OLLAMA_HOST isn't among them: the user's own commands may need it.
pub const VARS: [&str; 4] = ["NOMINAL_LOCAL", "LOCAL_BASE_URL", "LOCAL_API_KEY", TOKEN];

const V1: &str = "/api/v1/models";
const V0: &str = "/api/v0/models";
const TAGS: &str = "/api/tags";
/// Id, name and list of models, in the order they are asked: LM Studio has the last one too, but tells less there
const APIS: [(&str, &str, &str); 4] =
    [("local", "LM Studio", V1), ("local", "LM Studio", V0), ("ollama", "Ollama", TAGS), ("local", "Local server", "/v1/models")];

/// Below this, nominal's instructions and tools leave no room for work
const SMALL: u64 = 16 * 1024;

pub struct Server {
    /// The provider in /model: `local` or `ollama`
    pub id: &'static str,
    pub name: &'static str,
    pub url: String,
    /// As the plugin gets them, the default one first
    pub models: Vec<Value>,
}

impl Server {
    pub fn place(&self) -> String {
        if is_here(&self.url) { "on this computer".into() } else { format!("at {}", self.url) }
    }
    /// The host of its address, an IPv6 one without the brackets
    pub fn host(&self) -> &str {
        host_port(&self.url).rsplit_once(':').map_or("", |(h, _)| h).trim_matches(['[', ']'])
    }
    pub fn ids(&self) -> impl Iterator<Item = &str> {
        self.models.iter().filter_map(|m| m["id"].as_str())
    }
}

fn file() -> Result<PathBuf> {
    Ok(sys::nominal_dir()?.join("local"))
}

fn setting() -> String {
    let set = file().ok().and_then(|f| std::fs::read_to_string(f).ok()).unwrap_or_default().trim().to_owned();
    if set == "auto" { String::new() } else { set }
}

/// `http://host:port` from what people type or have in OLLAMA_HOST. It ends up in a command and in maki's environment, so nothing
/// else gets through. `port` is for an address without `http://`.
fn address(typed: &str, port: u16) -> Option<String> {
    let typed = typed.trim().to_lowercase();
    let (scheme, rest, port) = match typed.split_once("://") {
        None => ("http", typed.as_str(), port),
        Some(("http", rest)) => ("http", rest, 80),
        Some(("https", rest)) => ("https", rest, 443),
        Some(_) => return None,
    };
    let rest = rest.trim_end_matches('/');
    let rest = rest.strip_suffix("/v1").unwrap_or(rest).trim_end_matches('/');
    // The colons of [::1] are not the one before the port
    let (host, port) = match rest.rsplit_once(':').filter(|(_, p)| !p.contains(']')) {
        Some((host, p)) => (host, p.parse().ok().filter(|p| *p > 0)?),
        None => (rest, port),
    };
    let host = match host {
        // A server listens there on all addresses, but nobody can call it there
        "" | "0.0.0.0" | "[::]" if !rest.is_empty() => "127.0.0.1",
        _ => host,
    };
    let v6 = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).is_some_and(|h| h.parse::<Ipv6Addr>().is_ok());
    let name = host.starts_with(|c: char| c.is_ascii_alphanumeric())
        && host.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'));
    (v6 || name).then(|| format!("{scheme}://{host}:{port}"))
}

fn host_port(url: &str) -> &str {
    url.split_once("://").map_or(url, |(_, h)| h)
}

fn is_here(url: &str) -> bool {
    let h = host_port(url);
    h.starts_with("127.") || h.starts_with("localhost:") || h.starts_with("[::1]:")
}

/// Whether anything listens there. Looking up a name and Windows with a closed port both take their time, so nobody waits for them.
fn listens(url: &str, wait: Duration) -> bool {
    let (send, answer) = mpsc::channel();
    let host = host_port(url).to_owned();
    std::thread::spawn(move || {
        for a in host.to_socket_addrs().into_iter().flatten() {
            let send = send.clone();
            std::thread::spawn(move || TcpStream::connect_timeout(&a, wait).is_ok().then(|| send.send(())));
        }
    });
    answer.recv_timeout(wait).is_ok()
}

fn token() -> Option<String> {
    let t = std::env::var(TOKEN).ok()?.trim().replace(['\\', '"', '\n', '\r'], "");
    (!t.is_empty()).then_some(t)
}

/// A GET, or a POST of `body`
fn get(url: &str, body: Option<&str>, token: Option<String>, wait: Duration) -> Option<Value> {
    let mut cmd = Command::new("curl");
    cmd.args(["-sg", "--noproxy", "*", "--max-filesize", "10000000", "--max-time", &format!("{:.2}", wait.as_secs_f32()), "-K", "-", url]);
    if let Some(body) = body {
        cmd.args(["-H", "content-type: application/json", "-d", body]);
    }
    sys::no_window(&mut cmd);
    let mut curl = cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
    // The token goes in through stdin: other users can see a command line
    if let (Some(mut stdin), Some(t)) = (curl.stdin.take(), token) {
        let _ = writeln!(stdin, "header = \"Authorization: Bearer {t}\"");
    }
    serde_json::from_slice(&curl.wait_with_output().ok()?.stdout).ok()
}

/// Asks for the lists of models until one is there. Another program may use the port, so all of it together takes 2 s at most.
fn look(url: &str, wait: Duration, apis: &[(&'static str, &'static str, &'static str)]) -> Option<Server> {
    if !listens(url, wait) {
        return None;
    }
    let end = Instant::now() + Duration::from_secs(2);
    apis.iter().find_map(|&(id, name, path)| {
        let left = end.checked_duration_since(Instant::now()).filter(|l| l.as_millis() >= 10)?;
        let body = get(&format!("{url}{path}"), None, token().filter(|_| path != TAGS), left)?;
        let mut models = models(path, &body)?;
        // While a model loads, this list has it with a placeholder for its context. Only the old one tells that it isn't done.
        if path == V1 && models.iter().any(|m| m["loaded"] == true) {
            let left = end.saturating_duration_since(Instant::now()).max(Duration::from_millis(50));
            if let Some(v0) = get(&format!("{url}{V0}"), None, token(), left) {
                not_done(&mut models, &v0);
            }
        }
        Some(Server { id, name, url: url.to_owned(), models })
    })
}

/// Of a model that is still loading neither the context nor whether it will be loaded is known
fn not_done(models: &mut [Value], v0: &Value) {
    let loading = |id: &Value| v0["data"].as_array().is_some_and(|d| d.iter().any(|m| m["id"] == *id && m["state"] == "loading"));
    for m in models.iter_mut().filter(|m| loading(&m["id"])) {
        if let Some(m) = m.as_object_mut() {
            m.remove("context");
            m.remove("loaded");
        }
    }
}

/// The models that can chat, best default first. None if this is not the list `path` should give.
fn models(path: &str, body: &Value) -> Option<Vec<Value>> {
    let (list, key) = match path {
        V1 => (&body["models"], "key"),
        // llama.cpp answers there too, but with its other list next to it
        TAGS if body["data"].is_array() => return None,
        TAGS => (&body["models"], "name"),
        _ => (&body["data"], "id"),
    };
    let mut out = Vec::new();
    for m in list.as_array()? {
        let id = m[key].as_str()?;
        let kind = m["type"].as_str().unwrap_or("");
        let chats = if path == V1 || path == V0 {
            matches!(kind, "llm" | "vlm")
        } else {
            // Only the name tells, and with Ollama the family
            !id.to_lowercase().contains("embed") && !m["details"]["family"].as_str().unwrap_or("").contains("bert")
        };
        if !chats || id.chars().any(char::is_control) {
            continue;
        }
        let size = |v: &Value| v.as_u64().filter(|n| *n > 0);
        let running = m["loaded_instances"].as_array();
        let loaded = running.map(|r| !r.is_empty()).or(m["state"].as_str().map(|s| s == "loaded"));
        let context = running
            .and_then(|r| r.iter().filter_map(|i| size(&i["config"]["context_length"])).min())
            .or_else(|| size(&m["loaded_context_length"]))
            .or_else(|| size(&m["meta"]["n_ctx"]))
            .or_else(|| size(&m["max_model_len"]))
            // Not loaded yet: nobody tells what it will get, only what it could take
            .or_else(|| size(&m["max_context_length"]).map(|n| n.min(32768)));
        let can = &m["capabilities"];
        let tools = can["trained_for_tool_use"] == true || can.as_array().is_some_and(|c| c.iter().any(|x| x == "tool_use"));
        let mut model = json!({"id": id});
        // a server that says nothing about tools is not one without them
        if !can.is_null() {
            model["tools"] = tools.into();
        }
        if let Some(n) = context {
            model["context"] = n.into();
        }
        if let Some(l) = loaded {
            model["loaded"] = l.into();
        }
        if let Some(v) = can["vision"].as_bool().or((path == V0).then_some(kind == "vlm")) {
            model["vision"] = v.into();
        }
        if let Some(options) = can["reasoning"]["allowed_options"].as_array() {
            model["thinks"] = options.iter().any(|o| o != "off").into();
            model["efforts"] = options.iter().filter(|o| ["low", "medium", "high"].iter().any(|e| o == e)).cloned().collect();
        }
        out.push(((loaded != Some(true), !tools), model));
    }
    out.sort_by_key(|(order, _)| *order);
    Some(out.into_iter().map(|(_, m)| m).collect())
}

fn find_all() -> Vec<Server> {
    let set = setting();
    if set == "off" {
        return Vec::new();
    }
    if let Some(url) = address(&set, 1234) {
        return look(&url, Duration::from_secs(1), &APIS).into_iter().collect();
    }
    let ollama = std::env::var("OLLAMA_HOST").ok().and_then(|h| address(&h, 11434)).unwrap_or("http://127.0.0.1:11434".into());
    // Everybody waits for this, also without local AI. Here a server answers at once
    let short = Duration::from_millis(50);
    let wait = if is_here(&ollama) { short } else { Duration::from_secs(1) };
    std::thread::scope(|s| {
        let other = s.spawn(|| look(&ollama, wait, &APIS[2..3]));
        let lm = look("http://127.0.0.1:1234", short, &APIS[..2]);
        lm.into_iter().chain(other.join().ok().flatten()).collect()
    })
}

/// The servers with something to chat with, at most one per id
pub fn find() -> Vec<Server> {
    find_all().into_iter().filter(|s| !s.models.is_empty()).collect()
}

/// VARS for these servers
pub fn environment(servers: &[Server]) -> Vec<(&'static str, String)> {
    let mut all = json!({});
    let mut out = Vec::new();
    for s in servers {
        all[s.id] = json!({"name": s.name, "models": s.models});
        if s.id == "ollama" {
            out.push(("OLLAMA_HOST", s.url.clone()));
        } else {
            out.push(("LOCAL_BASE_URL", format!("{}/v1", s.url)));
            // maki wants some key
            out.push(("LOCAL_API_KEY", token().unwrap_or("none".into())));
        }
    }
    if !servers.is_empty() {
        out.push(("NOMINAL_LOCAL", all.to_string()));
    }
    out
}

/// `nominal _local [<model>]`: NOMINAL_LOCAL as it is now, for the plugin. A model that is not loaded gets loaded first, by the
/// smallest of chats. Not with maki.net.request: that gives up after 30 s of silence, and LM Studio stops loading when nobody waits.
pub fn print(args: &[String]) -> Result<u8> {
    let mut servers = find();
    if let Some(model) = args.first()
        && let Some(s) = servers.iter().find(|s| s.id == "local")
        && s.models.iter().any(|m| m["id"] == model.as_str() && m["loaded"] == false)
    {
        let chat = json!({"model": model, "max_tokens": 1, "messages": [{"role": "user", "content": "hi"}]});
        let url = format!("{}/v1/chat/completions", s.url);
        get(&url, Some(&chat.to_string()), token(), Duration::from_secs(600));
        servers = find();
    }
    let env = environment(&servers);
    println!("{}", env.iter().find(|(n, _)| *n == "NOMINAL_LOCAL").map_or("{}", |(_, v)| v));
    Ok(0)
}

/// `nominal local [<address>|auto|off]`
pub fn run(args: &[String]) -> Result<u8> {
    const USAGE: &str = "usage: nominal local [<address> | auto | off], for example nominal local 192.168.1.5:1234";
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args[..] {
        [] => {}
        ["off"] => crate::install::write(&file()?, b"off\n")?,
        ["auto"] => match std::fs::remove_file(file()?) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.to_string()),
            _ => {}
        },
        // A single word is rather a typo than a computer
        [typed] if typed.contains(['.', ':']) || typed == "localhost" => {
            let url = address(typed, 1234).ok_or_else(|| format!("not an address: {typed}\n{USAGE}"))?;
            crate::install::write(&file()?, format!("{url}\n").as_bytes())?;
            println!("Saved: new sessions use the server at {url}.");
        }
        _ => return Err(USAGE.into()),
    }
    show();
    Ok(0)
}

fn show() {
    let set = setting();
    if set == "off" {
        println!("Local AI is off. Turn it on with: nominal local auto");
        return;
    }
    let servers = find_all();
    for s in &servers {
        print!("{}", describe(s));
    }
    if !servers.is_empty() {
        return;
    }
    if let Some(url) = address(&set, 1234) {
        println!("No LM Studio, Ollama or other OpenAI-compatible server answers at {url} now.");
        println!("  It has to run and, on another computer, be open to the network (LM Studio: Developer tab, Serve on Local Network).");
        println!("  Look on this computer again: nominal local auto");
    } else {
        println!("No LM Studio or Ollama is running on this computer.");
        println!("  LM Studio: Developer tab, Start Server. Or: lms server start");
        println!("  Ollama: start the app. Or: ollama serve");
        println!("  On another computer or port: nominal local <address>");
    }
    println!("  If the server wants a token, set the environment variable LM_API_TOKEN.");
}

fn describe(s: &Server) -> String {
    let mut out = format!("{} at {}\n", s.name, s.url);
    if s.models.is_empty() {
        out += "  It has no model to chat with yet. Download one there first.\n";
    }
    let width = s.ids().map(|i| i.chars().count()).max().unwrap_or(0);
    let mut hints = String::new();
    for m in &s.models {
        let (id, context) = (m["id"].as_str().unwrap_or(""), m["context"].as_u64());
        let k = context.map_or(String::new(), |c| format!("{}k", c / 1024));
        let loaded = m["loaded"].as_bool();
        let state = loaded.map_or("", |l| if l { "loaded" } else { "not loaded" });
        out += format!("  {id:<width$}  {k:>5}  {state}").trim_end();
        out += "\n";
        if context.is_none_or(|c| c >= SMALL) {
            continue;
        }
        hints += &format!("\n{id} has a context of only {k}: nominal's instructions and tools need more.\n");
        hints += &match (loaded, s.name) {
            (Some(false), _) => "  It can't take more, so choose another model.\n".into(),
            (_, "LM Studio") => format!(
                "  Unload it, then load it with at least 32k: the model's Context Length setting in LM Studio, or\n  lms load {id} --context-length 32768\n"
            ),
            _ => "  Start its server with a context of at least 32k.\n".into(),
        };
    }
    out + &hints
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ids(models: &[Value]) -> Vec<&str> {
        models.iter().map(|m| m["id"].as_str().unwrap()).collect()
    }

    #[test]
    fn lm_studio_v1() {
        let body = json!({"models": [
            {"type": "embedding", "key": "nomic", "loaded_instances": [], "max_context_length": 2048},
            {"type": "llm", "key": "plain", "loaded_instances": [], "max_context_length": null},
            {"type": "llm", "key": "google/gemma", "loaded_instances": [], "max_context_length": 262144,
             "capabilities": {"vision": true, "trained_for_tool_use": true, "reasoning": {"allowed_options": ["off", "on"], "default": "on"}}},
            {"type": "llm", "key": "openai/gpt-oss", "loaded_instances": [{"id": "x", "config": {"context_length": 4096}}],
             "max_context_length": 131072, "capabilities": {"vision": false, "trained_for_tool_use": true,
             "reasoning": {"allowed_options": ["low", "medium", "high"], "default": "low"}}}]});
        let m = models(V1, &body).unwrap();
        assert_eq!(
            m,
            [
                json!({"id": "openai/gpt-oss", "context": 4096, "loaded": true, "vision": false, "tools": true, "thinks": true, "efforts": ["low", "medium", "high"]}),
                json!({"id": "google/gemma", "context": 32768, "loaded": false, "vision": true, "tools": true, "thinks": true, "efforts": []}),
                json!({"id": "plain", "loaded": false}),
            ]
        );
    }

    #[test]
    fn lm_studio_v0() {
        let body = json!({"object": "list", "data": [
            {"id": "embed", "type": "embeddings", "state": "loaded", "max_context_length": 2048},
            {"id": "small", "type": "llm", "state": "not-loaded", "max_context_length": 8192},
            {"id": "tools", "type": "llm", "state": "not-loaded", "max_context_length": 131072, "capabilities": ["tool_use"]},
            {"id": "sees", "type": "vlm", "state": "loaded", "max_context_length": 32768, "loaded_context_length": 16000}]});
        let m = models(V0, &body).unwrap();
        assert_eq!(ids(&m), ["sees", "tools", "small"]);
        assert_eq!(m[0], json!({"id": "sees", "context": 16000, "loaded": true, "vision": true}));
        assert_eq!(m[1]["tools"], json!(true), "the one that says tool_use");
        assert!(m[2]["tools"].is_null(), "and none where the server says nothing");
        assert_eq!((&m[1]["context"], &m[2]["context"]), (&json!(32768), &json!(8192)));
    }

    #[test]
    fn still_loading() {
        let mut m = vec![json!({"id": "a", "context": 16384, "loaded": true}), json!({"id": "b", "context": 8192, "loaded": true})];
        not_done(&mut m, &json!({"data": [{"id": "a", "state": "loading"}, {"id": "b", "state": "loaded"}]}));
        assert_eq!(m, [json!({"id": "a"}), json!({"id": "b", "context": 8192, "loaded": true})]);
    }

    #[test]
    fn the_other_servers() {
        let body = json!({"data": [{"id": "text-embedding-nomic"}, {"id": "a.gguf", "meta": {"n_ctx": 65536}}, {"id": "b", "max_model_len": 40960}, {"id": "c"}]});
        let want = [json!({"id": "a.gguf", "context": 65536}), json!({"id": "b", "context": 40960}), json!({"id": "c"})];
        assert_eq!(models("/v1/models", &body).unwrap(), want);
        let body = json!({"models": [{"name": "all-minilm:latest", "details": {"family": "bert"}}, {"name": "qwen3:8b"}]});
        assert_eq!(models(TAGS, &body).unwrap(), [json!({"id": "qwen3:8b"})]);
        let llama_cpp = json!({"models": [{"name": "a.gguf"}], "data": [{"id": "a.gguf"}]});
        assert_eq!(models(TAGS, &llama_cpp), None);
    }

    #[test]
    fn not_a_list_of_models() {
        for (_, _, path) in APIS {
            for body in [
                json!({"error": "Unexpected endpoint"}),
                json!([]),
                json!({"data": {}, "models": "x"}),
                json!({"data": [1], "models": [{}]}),
            ] {
                assert_eq!(models(path, &body), None, "{path} {body}");
            }
            assert_eq!(models(path, &if path == TAGS { json!({"models": []}) } else { json!({"data": [], "models": []}) }), Some(vec![]));
        }
    }

    #[test]
    fn addresses() {
        for (typed, want) in [
            ("192.168.1.5:1234", "http://192.168.1.5:1234"),
            ("192.168.1.5", "http://192.168.1.5:1234"),
            (" http://host:1234/\r\n", "http://host:1234"),
            ("http://host:1234/v1/", "http://host:1234"),
            ("HTTPS://AI.example.com/v1", "https://ai.example.com:443"),
            ("0.0.0.0", "http://127.0.0.1:1234"),
            (":8080", "http://127.0.0.1:8080"),
            ("[::1]:1234", "http://[::1]:1234"),
            ("[fe80::1]", "http://[fe80::1]:1234"),
        ] {
            assert_eq!(address(typed, 1234).as_deref(), Some(want), "{typed}");
        }
        for bad in [
            "",
            "http://",
            "ftp://host",
            "file:///etc/passwd",
            "host:0",
            "host:99999",
            "host:x",
            "host/path",
            "user@host",
            "a b",
            "::1",
            "[x]:1",
            "-K",
            "host\"\nurl=x",
            "host?x",
            "host#x",
        ] {
            assert_eq!(address(bad, 1234), None, "{bad}");
        }
    }

    #[test]
    fn what_maki_gets() {
        let one = |id, url: &str| Server { id, name: "X", url: url.into(), models: vec![json!({"id": "m"})] };
        let env = environment(&[one("local", "http://127.0.0.1:1234"), one("ollama", "http://127.0.0.1:11434")]);
        let get = |k| env.iter().find(|(n, _)| *n == k).unwrap().1.as_str();
        assert_eq!(get("LOCAL_BASE_URL"), "http://127.0.0.1:1234/v1");
        assert_eq!(get("OLLAMA_HOST"), "http://127.0.0.1:11434");
        let all: Value = serde_json::from_str(get("NOMINAL_LOCAL")).unwrap();
        assert_eq!(all["ollama"], json!({"name": "X", "models": [{"id": "m"}]}));
        assert!(env.iter().all(|(n, _)| VARS.contains(n) || *n == "OLLAMA_HOST"));
        assert!(environment(&[]).is_empty());
    }
}
