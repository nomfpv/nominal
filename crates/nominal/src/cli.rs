//! The other agents' own programs: Claude Code (`claude`) and the Antigravity CLI (`agy`), each on the login the user has there.
//! That is how a subscription can be used at all: its token works only in the provider's program.
//! Both are read as one format, the JSON lines of Claude Code, which maki's -p mode writes too.

use crate::{Result, launch, sys};
use serde_json::{Value, json};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, SystemTime};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind {
    Claude,
    Gemini,
}

pub const CLAUDE_MODELS: [&str; 6] =
    ["claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5", "claude-fable-5-2", "claude-opus-5-5", "claude-sonnet-5-5"];

/// What `agy models` listed when this was written, for the time until it was asked
const AGY_MODELS: &str = "gemini-4-neon:low,medium,high,xhigh gemini-4-carbon:low,medium,high gemini-helium:low,medium,high,xhigh \
gemini-4-hydrogen:low,medium,high,xhigh gemini-pro-orchestrator-neon: gemini-pro-orchestrator: \
claude-opus-5-5:low,medium,high claude-sonnet-5-5:low,medium,high";

pub const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

impl Kind {
    pub fn parse(s: &str) -> Option<Self> {
        match s {
            "claude" => Some(Self::Claude),
            "gemini" | "antigravity" | "agy" => Some(Self::Gemini),
            _ => None,
        }
    }
    pub fn program(self) -> &'static str {
        if self == Self::Claude { "claude" } else { "agy" }
    }
    pub fn label(self) -> &'static str {
        if self == Self::Claude { "Claude Code" } else { "Antigravity" }
    }
    /// Its provider in /model
    pub fn slug(self) -> &'static str {
        if self == Self::Claude { "claude-sub" } else { "antigravity" }
    }
    pub fn default_model(self) -> &'static str {
        if self == Self::Claude { "claude-opus-5-6" } else { "gemini-4-neon" }
    }
    pub fn installed(self) -> bool {
        sys::which(self.program()).is_some()
    }
}

/// Agents of Antigravity: name without the effort, and the efforts there are
pub type Models = Vec<(String, Vec<String>)>;

fn parse_models(text: &str) -> Models {
    let mut out: Models = Vec::new();
    for id in text.lines().filter_map(|l| l.split_once('\t')).map(|(id, _)| id.trim()) {
        let (name, effort) = match id.rsplit_once('-') {
            Some((n, e)) if EFFORTS.contains(&e) => (n, Some(e)),
            _ => (id, None),
        };
        let i = out.iter().position(|(n, _)| n == name).unwrap_or_else(|| {
            out.push((name.into(), Vec::new()));
            out.len() - 1
        });
        out[i].1.extend(effort.map(str::to_owned));
    }
    out
}

/// From the list saved last. `refresh` asks agy when that is older than a day, which takes a few seconds.
pub fn agy_models(refresh: bool) -> Models {
    let file = sys::nominal_dir().map(|d| d.join("agy-models.txt")).unwrap_or_default();
    let age = file.metadata().and_then(|m| m.modified()).ok().and_then(|t| SystemTime::now().duration_since(t).ok());
    if refresh && age.is_none_or(|a| a > Duration::from_secs(86400)) {
        let mut cmd = Command::new(sys::which("agy").unwrap_or_default());
        launch::clean_env(&mut cmd);
        sys::no_window(&mut cmd);
        if let Ok(o) = cmd.arg("models").stdin(Stdio::null()).output() {
            let text = String::from_utf8_lossy(&o.stdout).into_owned();
            if o.status.success() && !parse_models(&text).is_empty() {
                let _ = crate::install::write(&file, text.as_bytes());
            }
        }
    }
    let saved = parse_models(&std::fs::read_to_string(&file).unwrap_or_default());
    if !saved.is_empty() {
        return saved;
    }
    let one = |s: &str| {
        let (name, efforts) = s.split_once(':').unwrap_or((s, ""));
        (name.to_owned(), efforts.split(',').filter(|e| !e.is_empty()).map(str::to_owned).collect())
    };
    AGY_MODELS.split_whitespace().map(one).collect()
}

/// The effort agy will work with: the wanted one, or the nearest one there is
fn agy_effort<'a>(models: &'a Models, model: &str, effort: Option<&str>) -> Option<&'a String> {
    let (_, efforts) = models.iter().find(|(n, _)| n == model)?;
    let rank = |e: &str| EFFORTS.iter().position(|x| *x == e).unwrap_or(2) as i32;
    let want = rank(effort.unwrap_or("high"));
    efforts.iter().min_by_key(|e| (rank(e) - want).abs())
}

/// The full name agy wants: with the effort
fn agy_model(models: &Models, model: &str, effort: Option<&str>) -> String {
    agy_effort(models, model, effort).map_or_else(|| model.into(), |e| format!("{model}-{e}"))
}

/// What agy is started with, as `claude_runs_on` tells it
pub fn agy_runs_on(model: &str, effort: Option<&str>) -> Value {
    let model = if model.is_empty() { Kind::Gemini.default_model() } else { model };
    json!({"model": model, "effort": agy_effort(&agy_models(false), model, effort)})
}

/// The model and effort a claude really works with, or one of its subagents. The effort stands nowhere but in its own notes.
pub fn claude_runs_on(session: &str, subagent: Option<&str>) -> Option<Value> {
    runs_on(&sys::home().ok()?.join(".claude").join("projects"), session, subagent)
}

fn runs_on(projects: &Path, session: &str, subagent: Option<&str>) -> Option<Value> {
    let plain = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if !plain(session) || !subagent.is_none_or(plain) {
        return None;
    }
    let file = match subagent {
        Some(id) => format!("{session}/subagents/agent-{id}.jsonl"),
        None => format!("{session}.jsonl"),
    };
    let mut f = std::fs::read_dir(projects).ok()?.flatten().find_map(|d| std::fs::File::open(d.path().join(&file)).ok())?;
    // The newest is at the end, and a long chat has many MB
    let from = f.metadata().ok()?.len().saturating_sub(256 * 1024);
    let mut end = Vec::new();
    f.seek(SeekFrom::Start(from)).ok()?;
    f.read_to_end(&mut end).ok()?;
    end.split(|b| *b == b'\n').rev().filter_map(|l| serde_json::from_slice::<Value>(l).ok()).find_map(|e| {
        let model = e["message"]["model"].as_str().filter(|m| e["type"] == "assistant" && !m.starts_with('<'))?;
        Some(json!({"model": model, "effort": e["effort"].as_str()}))
    })
}

#[derive(Default)]
pub struct Job<'a> {
    pub model: &'a str,
    pub effort: Option<&'a str>,
    pub prompt: &'a str,
    /// Added to the program's own system prompt. One line: it is an argument.
    pub system: &'a str,
    pub resume: Option<&'a str>,
    pub cwd: Option<&'a Path>,
    pub read_only: bool,
    /// Works for another agent: no agents of its own
    pub worker: bool,
    /// Text as it is written, not only whole messages
    pub partial: bool,
    /// Just an answer: no tools, nothing saved
    pub plain: bool,
    /// Stays open for more messages, which go to its stdin (only claude)
    pub open: bool,
}

/// One message for a claude that stays open
pub fn message(text: &str) -> String {
    json!({"type": "user", "message": {"role": "user", "content": plain_tags(text)}}).to_string() + "\n"
}

/// claude takes a message with one of these tags for its own notice and doesn't repeat it, so nobody would know when it takes
/// it. A quoted chat has them. A zero width space after the "<" keeps them readable.
pub fn plain_tags(text: &str) -> String {
    ["task-notification>", "bash-stdout>", "bash-stderr>"]
        .iter()
        .fold(text.to_owned(), |t, tag| t.replace(&format!("<{tag}"), &format!("<\u{200b}{tag}")))
}

/// The command, and what goes to its stdin
pub fn command(kind: Kind, job: &Job) -> Result<(Command, String)> {
    let exe = sys::which(kind.program()).ok_or_else(|| format!("{} ({}) is not installed here", kind.label(), kind.program()))?;
    // Installed by npm on Windows it is a script, and those can't be given more than one line
    let script = exe.extension().is_some_and(|e| e.eq_ignore_ascii_case("cmd") || e.eq_ignore_ascii_case("bat"));
    let mut cmd = Command::new(exe);
    launch::clean_env(&mut cmd);
    if job.worker {
        cmd.env("NOMINAL_AGENT", if job.read_only { "read-only" } else { "full" });
    }
    if let Some(d) = job.cwd {
        cmd.current_dir(d);
    }
    let model = if job.model.is_empty() { kind.default_model() } else { job.model };
    let mut input = job.prompt.to_owned();
    if kind == Kind::Claude {
        // Stored in nominal: a token for computers where Claude Code itself has no login
        if let Some(t) = launch::stored("claude-token") {
            cmd.env("CLAUDE_CODE_OAUTH_TOKEN", t);
        }
        // As many subagents at once as it wants; its own default is 64, and 16 in a workflow
        cmd.env("CLAUDE_CODE_MAX_CONCURRENT_SUBAGENTS", "100000").env("CLAUDE_CODE_WORKFLOW_MAX_CONCURRENT_AGENTS", "256");
        cmd.args(["-p", "--verbose", "--output-format", "stream-json", "--model", model]);
        if job.partial {
            cmd.arg("--include-partial-messages");
        }
        if job.open {
            cmd.args(["--input-format", "stream-json", "--replay-user-messages"]);
            input = message(job.prompt);
        }
        if let Some(e) = job.effort {
            cmd.args(["--effort", e]);
        }
        if !job.system.is_empty() {
            cmd.args(["--append-system-prompt", job.system]);
        }
        if let Some(r) = job.resume {
            cmd.args(["--resume", r]);
        }
        if job.plain {
            cmd.args(["--tools", "", "--strict-mcp-config", "--no-session-persistence"]);
            // a copy: the session it reads stays as it is
            if job.resume.is_some() {
                cmd.arg("--fork-session");
            }
        } else {
            // Like everything in nominal it doesn't ask before commands, and nobody could answer
            let mut never = String::from("AskUserQuestion");
            if job.worker {
                never += ",Task,Agent";
            }
            if job.read_only {
                never += ",Bash,PowerShell,Edit,Write,MultiEdit,NotebookEdit";
            }
            cmd.args(["--permission-mode", "bypassPermissions", "--disallowedTools", &never]);
            if job.read_only {
                cmd.arg("--strict-mcp-config");
            }
        }
    } else {
        cmd.args(["--model", &agy_model(&agy_models(false), model, job.effort), "--output-format", "stream-json"]);
        // Its plan mode is a slash command inside, so it needs those
        if job.read_only || job.plain {
            cmd.args(["--mode", "plan"]);
        } else {
            cmd.args(["--mode", "auto", "--disable-slash-commands"]);
        }
        // Without it, what would need a yes (reading .git say) is turned down, as nobody can answer, and it gives up. Plan mode
        // still changes nothing with it
        cmd.arg("--dangerously-skip-permissions");
        if let Some(r) = job.resume {
            cmd.args(["--conversation", r]);
        }
        let mut prompt = String::new();
        if job.resume.is_none() && !job.system.is_empty() {
            prompt = format!("{}\n\n", job.system);
        }
        if job.read_only {
            prompt += "This is read-only: change no files and run no commands that change anything.\n\n";
        }
        if job.plain {
            prompt += "Answer directly, without any tools.\n\n";
        }
        prompt += job.prompt;
        // agy takes the prompt only as an argument, and those are limited: 32,000 characters on Windows, 128 KB on Linux
        let limit = if script {
            6_000
        } else if cfg!(windows) {
            24_000
        } else {
            100_000
        };
        if prompt.len() > limit || (script && prompt.contains(['\n', '\r'])) {
            let dir = sys::nominal_dir()?.join("bridge");
            std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
            let file = dir.join(format!("prompt-{}-{:x}.md", std::process::id(), random()));
            crate::install::write(&file, prompt.as_bytes())?;
            prompt = format!("Read all of the file {} first. It is my message to you, do what it says.", file.display());
        }
        cmd.arg(format!("--print={prompt}"));
        input = String::new();
    }
    cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped());
    sys::no_window(&mut cmd);
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
    Ok((cmd, input))
}

pub fn random() -> u64 {
    // Every RandomState has its own random seed
    std::hash::BuildHasher::hash_one(&std::hash::RandomState::new(), std::process::id())
}

/// Reads agy's events as Claude Code's
#[derive(Default)]
pub struct Reader {
    text: String,
    seen: Option<u64>,
}

impl Reader {
    pub fn read(&mut self, kind: Kind, e: Value) -> Vec<Value> {
        if kind == Kind::Claude {
            return vec![e];
        }
        let mut out = Vec::new();
        if let Some(id) = e["conversation_id"].as_str() {
            out.push(json!({"type": "system", "session_id": id}));
        }
        let u = &e["step_update"];
        if u["step_type"] == "tool" && u["state"] == "ACTIVE" && u["step_index"].as_u64() != self.seen {
            self.seen = u["step_index"].as_u64();
            let content = json!([{"type": "tool_use", "name": u["tool_name"], "input": u["tool_info"]["parameters"]}]);
            out.push(json!({"type": "assistant", "message": {"content": content}}));
        } else if u["step_type"] == "agent_response" {
            if let Some(t) = u["text_delta"].as_str() {
                self.text += t;
                out.push(json!({"type": "stream_event", "event": {"delta": {"type": "text_delta", "text": t}}}));
            }
            if u["state"] == "DONE" {
                let text = std::mem::take(&mut self.text);
                let content = if text.trim().is_empty() { json!([]) } else { json!([{"type": "text", "text": text}]) };
                let n = |k: &str| u["usage"][k].as_u64().unwrap_or(0);
                let usage = json!({"input_tokens": n("input_tokens"), "cache_read_input_tokens": n("cache_read_tokens"),
                    "output_tokens": n("output_tokens")});
                out.push(json!({"type": "assistant", "message": {"content": content, "usage": usage}}));
            }
        }
        let r = &e["result"];
        if r.is_object() {
            let failed = r["status"].as_str().is_some_and(|s| s != "SUCCESS");
            let text = if failed { r["error"].as_str().filter(|t| !t.is_empty()).or(r["status"].as_str()) } else { r["response"].as_str() };
            out.push(json!({"type": "result", "is_error": failed, "result": text.unwrap_or("").trim()}));
        }
        out
    }
}

/// Ends the program and everything it started
pub fn kill(child: &mut Child) {
    let pid = child.id().to_string();
    if cfg!(windows) {
        let mut c = Command::new("taskkill");
        sys::no_window(&mut c);
        let _ = c.args(["/T", "/F", "/PID", &pid]).output();
    } else {
        let group = format!("-{pid}");
        let _ = Command::new("kill").args(["-TERM", "--", &group]).output();
        for _ in 0..50 {
            if !matches!(child.try_wait(), Ok(None)) {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let _ = Command::new("kill").args(["-KILL", "--", &group]).output();
    }
    let _ = child.kill();
}

#[cfg(test)]
mod tests {
    #[test]
    fn tags_claude_keeps_for_itself_are_plain_text() {
        let m = super::message("before <task-notification>x</task-notification> <bash-stdout>y</bash-stdout> <b>");
        assert!(!m.contains("<task-notification>") && !m.contains("<bash-stdout>"), "{m}");
        assert!(m.contains("</task-notification>") && m.contains("<b>"), "{m}");
    }

    use super::*;

    #[test]
    fn models_and_efforts() {
        let m =
            parse_models("Fetching available models...\ngemini-4-neon-high\tNeon\ngemini-4-neon-low\tNeon\ngemini-pro-orchestrator\tO\n");
        assert_eq!(m.len(), 2);
        assert_eq!(agy_model(&m, "gemini-4-neon", Some("max")), "gemini-4-neon-high");
        assert_eq!(agy_model(&m, "gemini-4-neon", Some("low")), "gemini-4-neon-low");
        assert_eq!(agy_model(&m, "gemini-pro-orchestrator", Some("low")), "gemini-pro-orchestrator");
        assert_eq!(agy_model(&m, "gemini-4-neon-low", None), "gemini-4-neon-low");
    }

    #[test]
    fn runs_on_what_the_notes_say() {
        let dir = std::env::temp_dir().join(format!("nominal-notes-{:x}", random()));
        let agents = dir.join("C--work").join("s-1").join("subagents");
        std::fs::create_dir_all(&agents).unwrap();
        let line = |model: &str, effort: &str| format!("{}\n", json!({"type": "assistant", "effort": effort, "message": {"model": model}}));
        std::fs::write(dir.join("C--work").join("s-1.jsonl"), line("claude-opus-5-6", "high") + "{\"type\": \"user\"}\n{half").unwrap();
        let notes = line("claude-sonnet-5-6", "high") + &line("claude-sonnet-5-6", "medium") + &line("<synthetic>", "max");
        std::fs::write(agents.join("agent-a1.jsonl"), notes).unwrap();
        assert_eq!(runs_on(&dir, "s-1", None), Some(json!({"model": "claude-opus-5-6", "effort": "high"})));
        assert_eq!(runs_on(&dir, "s-1", Some("a1")), Some(json!({"model": "claude-sonnet-5-6", "effort": "medium"})), "the newest");
        assert_eq!(runs_on(&dir, "s-1", Some("a2")), None);
        assert_eq!(runs_on(&dir, "../s-1", None), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn agy_reads_like_claude() {
        let mut r = Reader::default();
        let tool = json!({"conversation_id": "c1", "step_update": {"step_index": 2, "state": "ACTIVE", "step_type": "tool",
            "tool_name": "run_command", "tool_info": {"parameters": {"CommandLine": "ls"}}}});
        let out = r.read(Kind::Gemini, tool.clone());
        assert_eq!((out[0]["session_id"].as_str(), out[1]["message"]["content"][0]["name"].as_str()), (Some("c1"), Some("run_command")));
        assert_eq!(r.read(Kind::Gemini, tool).len(), 1, "a tool is told once");
        r.read(Kind::Gemini, json!({"step_update": {"state": "ACTIVE", "step_type": "agent_response", "text_delta": "o"}}));
        let out = r.read(Kind::Gemini, json!({"step_update": {"state": "DONE", "step_type": "agent_response", "text_delta": "k"}}));
        assert_eq!(out[1]["message"]["content"][0]["text"], "ok");
        let out = r.read(Kind::Gemini, json!({"result": {"status": "ERROR", "error": "quota"}}));
        assert!(out[0]["is_error"] == true && out[0]["result"] == "quota");
    }
}
