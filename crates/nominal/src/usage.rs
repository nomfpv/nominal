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
        let Some(b) = body.get(name).filter(|b| b.is_object()) else {
            continue;
        };
        // The windows inside the month first, the Vibe week among them: it runs out before the budget does
        if let Some(windows) = b["windows"].as_array() {
            for w in windows {
                let Some(wname) = w["name"].as_str() else { continue };
                if matches!(wname, "month" | "seat_month") {
                    continue;
                }
                if let Some(line) = window_line(w, b["currency"].as_str().unwrap_or("")) {
                    println!("{label} {wname:<6} {line}");
                    any = true;
                }
            }
        }
        if let Some(line) = line(b) {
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

fn meter(pct: f64) -> String {
    let full = (pct.clamp(0.0, 100.0) / 5.0).round() as usize;
    let color = if pct >= 85.0 {
        "247;118;142"
    } else if pct >= 60.0 {
        "255;158;100"
    } else {
        "158;206;106"
    };
    format!("\x1b[38;2;{color}m{}\x1b[38;2;65;72;104m{}\x1b[0m", "▰".repeat(full), "▱".repeat(20 - full),)
}

fn line(b: &Value) -> Option<String> {
    let (total, pct) = (number(&b["initial_budget"])?, number(&b["usage_percentage"])?);
    Some(format!(
        "{} {pct:.1}%  {:.2} of {total} {}, resets {}",
        meter(pct),
        total * pct / 100.0,
        b["currency"].as_str().unwrap_or(""),
        b["reset_at"].as_str().unwrap_or("?").split('T').next().unwrap_or(""),
    ))
}

/// A window inside the billing period, the Vibe budget's week: what it pays at most there
fn window_line(w: &Value, currency: &str) -> Option<String> {
    let (amount, pct) = (number(&w["amount"])?, number(&w["usage_percentage"])?);
    let used = number(&w["used"]).unwrap_or_else(|| amount * pct / 100.0);
    Some(format!(
        "{} {pct:.1}%  {:.2} of {amount} {currency}, resets {}",
        meter(pct),
        used,
        w["resets_at"].as_str().unwrap_or("?").split('T').next().unwrap_or(""),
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

    #[test]
    fn window_line() {
        let w = serde_json::json!({"name": "week", "amount": 10, "used": 4.5, "usage_percentage": 45.0,
            "counts_for": "user", "resets_at": "2026-12-28T09:00:00Z"});
        let l = super::window_line(&w, "EUR").unwrap();
        assert!(l.contains("45.0%  4.50 of 10 EUR, resets 2026-12-28"), "{l}");
        assert!(super::window_line(&serde_json::Value::Null, "").is_none());
    }
}
