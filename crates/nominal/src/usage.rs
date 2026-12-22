//! `nominal usage`: the Mistral budgets

use crate::Result;
use serde_json::Value;
use std::io::Write;
use std::process::{Command, Stdio};

pub fn show() -> Result<u8> {
    let key = ["vibe", "api"]
        .iter()
        .find_map(|id| nominal_keys::get(nominal_keys::find(id)?))
        .ok_or("only Mistral has a budget to show, and no Mistral key is stored")?
        .0;
    // The key goes in through stdin: other users can see a command line
    let mut curl = Command::new("curl")
        .args(["-sS", "--max-time", "15", "-K", "-", "https://api.mistral.ai/v1/billing/budget"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|e| format!("could not start curl: {e}"))?;
    if let Some(mut stdin) = curl.stdin.take() {
        let _ = writeln!(stdin, "header = \"Authorization: Bearer {}\"", key.trim().replace(['\\', '"', '\n'], ""));
    }
    let out = curl.wait_with_output().map_err(|e| e.to_string())?;
    let body: Value = serde_json::from_slice(&out.stdout).map_err(|_| "Mistral gave no usable answer")?;
    let mut any = false;
    for (name, label) in [("vibe_budget", "Vibe"), ("api_budget", "API")] {
        if let Some(line) = line(&body[name]) {
            println!("{label:<5} {line}");
            any = true;
        }
    }
    if any {
        return Ok(0);
    }
    let why = body["message"].as_str().or(body["detail"].as_str()).unwrap_or("this key may not read the budget");
    Err(format!("Mistral: {why}"))
}

fn number(v: &Value) -> Option<f64> {
    v.as_f64().or_else(|| v.as_str()?.parse().ok())
}

fn line(b: &Value) -> Option<String> {
    let (total, pct) = (number(&b["initial_budget"])?, number(&b["usage_percentage"])?);
    let full = (pct.clamp(0.0, 100.0) / 5.0).round() as usize;
    let color = if pct >= 85.0 {
        "247;118;142"
    } else if pct >= 60.0 {
        "255;158;100"
    } else {
        "158;206;106"
    };
    Some(format!(
        "\x1b[38;2;{color}m{}\x1b[38;2;65;72;104m{}\x1b[0m {pct:.1}%  {:.2} of {total} {}, resets {}",
        "▰".repeat(full),
        "▱".repeat(20 - full),
        total * pct / 100.0,
        b["currency"].as_str().unwrap_or(""),
        b["reset_at"].as_str().unwrap_or("?").split('T').next().unwrap_or(""),
    ))
}

#[cfg(test)]
mod tests {
    #[test]
    fn budget_line() {
        let b =
            serde_json::json!({"initial_budget": 50, "usage_percentage": "25.0", "currency": "EUR", "reset_at": "2026-12-01T00:00:00Z"});
        let l = super::line(&b).unwrap();
        assert!(l.contains("25.0%  12.50 of 50 EUR, resets 2026-12-01"), "{l}");
        assert!(super::line(&serde_json::Value::Null).is_none());
    }
}
