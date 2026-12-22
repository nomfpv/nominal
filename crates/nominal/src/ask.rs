//! `_ask claude|gemini --prompt-file <file> [--model <m>]`: gives a task to another agent's CLI, on its own login.
//! Progress goes to stderr, only the final answer to stdout. Used by the ask_agent tool.

use crate::Result;
use crate::cli::{self, Job, Kind};
use serde_json::Value;
use std::io::{BufRead, BufReader, Write};
use std::process::Stdio;

const BRIEF: &str = "You are a subagent of another coding agent. Work the task through on your own, using your available tools. \
Your final message is returned to that agent, so make it self-contained: what you found or changed (with file paths), and anything left open.";

pub fn run(args: &[String]) -> Result<u8> {
    let (mut agent, mut file, mut model) = (None, None, None);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--prompt-file" => file = it.next(),
            "--model" => model = it.next().filter(|m| !m.is_empty()),
            _ => agent = Some(a.as_str()),
        }
    }
    let file = file.ok_or("_ask: --prompt-file is missing")?;
    let task = std::fs::read_to_string(file).map_err(|e| format!("{file}: {e}"))?;
    let kind = agent.and_then(Kind::parse).ok_or("_ask: claude or gemini")?;
    let model = model.map_or("", String::as_str);
    let job = Job { model, prompt: &task, system: BRIEF, worker: true, partial: true, ..Default::default() };
    ask(kind, &job)
}

pub fn one_line(s: &str, max: usize) -> String {
    let s = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if s.chars().count() <= max { s } else { s.chars().take(max - 1).chain(['…']).collect() }
}

/// The argument of a tool call worth showing
pub fn argument(input: &Value) -> String {
    const NAMES: [&str; 16] = [
        "command",
        "CommandLine",
        "file_path",
        "path",
        "Path",
        "AbsolutePath",
        "TargetFile",
        "DirectoryPath",
        "SearchPath",
        "pattern",
        "Pattern",
        "query",
        "Query",
        "url",
        "Url",
        "description",
    ];
    NAMES.iter().find_map(|n| input[*n].as_str().filter(|s| !s.is_empty())).map(|s| one_line(s, 100)).unwrap_or_default()
}

fn ask(kind: Kind, job: &Job) -> Result<u8> {
    let (mut cmd, input) = cli::command(kind, job)?;
    let mut child = cmd.stderr(Stdio::inherit()).spawn().map_err(|e| format!("could not start {}: {e}", kind.program()))?;
    let (stdin, stdout) = (child.stdin.take(), child.stdout.take().ok_or("no output")?);
    let (mut answer, mut error, mut reader) = (String::new(), None, cli::Reader::default());
    std::thread::scope(|s| {
        // On its own thread: a long task must not block on a program that already writes
        s.spawn(move || stdin.map(|mut i| i.write_all(input.as_bytes())));
        for line in BufReader::new(stdout).split(b'\n').map_while(std::result::Result::ok) {
            let Ok(v) = serde_json::from_slice(&line) else { continue };
            for e in reader.read(kind, v) {
                match e["type"].as_str() {
                    Some("stream_event") => eprint!("{}", e["event"]["delta"]["text"].as_str().unwrap_or("")),
                    Some("assistant") => {
                        for c in e["message"]["content"].as_array().into_iter().flatten().filter(|c| c["type"] == "tool_use") {
                            eprintln!("\n▸ {} {}", c["name"].as_str().unwrap_or("tool"), argument(&c["input"]));
                        }
                    }
                    Some("result") => {
                        let text = e["result"].as_str().unwrap_or_default();
                        if e["is_error"] == true {
                            let why = if text.is_empty() { e["subtype"].as_str().unwrap_or("error") } else { text };
                            error = Some(format!("{}: {why}", kind.label()));
                        } else {
                            answer = text.to_owned();
                        }
                    }
                    _ => {}
                }
            }
        }
    });
    eprintln!();
    let status = child.wait().map_err(|e| e.to_string())?;
    let code = status.code().map_or(1, |c| c.clamp(0, 255) as u8);
    if !answer.trim().is_empty() {
        println!("{}", answer.trim_end());
    }
    match error {
        Some(e) => Err(e),
        None if code == 0 && answer.trim().is_empty() => Err("it ended without an answer".into()),
        None => Ok(code),
    }
}
