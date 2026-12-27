//! The port and the code, in one file only the user can read; and how a phone learns them.

use qrcode::{EcLevel, QrCode, render::unicode};
use serde_json::{Value, json};
use std::hash::{BuildHasher, Hasher};
use std::net::{IpAddr, UdpSocket};
use std::path::PathBuf;

pub const PORT: u16 = 7717;

pub struct Config {
    pub port: u16,
    pub code: String,
}

pub fn home() -> Result<PathBuf, String> {
    std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).map(PathBuf::from).ok_or("no home folder".into())
}

fn file() -> Result<PathBuf, String> {
    let dir = if cfg!(windows) {
        std::env::var_os("APPDATA").map(PathBuf::from).ok_or("APPDATA is not set")?
    } else {
        std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .map_or_else(|| home().map(|h| h.join(".config")), Ok)?
    };
    Ok(dir.join("nominal-remote").join("config.json"))
}

/// Ten letters and digits that can't be mistaken for each other when typed
pub fn new_code() -> String {
    const LETTERS: &[u8] = b"ABCDEFGHJKMNPQRSTVWXYZ23456789";
    let mut out = String::new();
    while out.len() < 10 {
        // Every RandomState is seeded by the system
        let n = std::collections::hash_map::RandomState::new().build_hasher().finish();
        out.push(LETTERS[(n % LETTERS.len() as u64) as usize] as char);
    }
    out
}

/// As it is compared: typed by hand it may have spaces, dashes and small letters
pub fn plain(code: &str) -> String {
    code.chars().filter(char::is_ascii_alphanumeric).collect::<String>().to_uppercase()
}

impl Config {
    pub fn load() -> Result<Self, String> {
        let file = file()?;
        let text = match std::fs::read_to_string(&file) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let new = Self { port: PORT, code: new_code() };
                new.save()?;
                return Ok(new);
            }
            Err(e) => return Err(format!("{}: {e}", file.display())),
        };
        let v: Value = serde_json::from_str(&text).map_err(|e| format!("{}: {e}", file.display()))?;
        let code = plain(v["code"].as_str().unwrap_or_default());
        if code.len() < 6 {
            return Err(format!(
                "{}: the code is missing or too short. `nominal-remote new-code` can't help here: delete the file.",
                file.display()
            ));
        }
        Ok(Self { port: v["port"].as_u64().and_then(|p| p.try_into().ok()).unwrap_or(PORT), code })
    }

    pub fn save(&self) -> Result<(), String> {
        use std::io::Write;
        let file = file()?;
        let dir = file.parent().ok_or("no folder")?;
        std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        let part = file.with_extension("part");
        let _ = std::fs::remove_file(&part);
        let mut open = std::fs::OpenOptions::new();
        open.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut open, 0o600);
        open.open(&part)
            .and_then(|mut f| f.write_all(json!({"port": self.port, "code": self.code}).to_string().as_bytes()))
            .and_then(|()| std::fs::rename(&part, &file))
            .map_err(|e| format!("{}: {e}", file.display()))
    }

    pub fn show(&self) {
        let hosts: Vec<String> = addresses().iter().map(ToString::to_string).collect();
        let encode = |s: &str| {
            s.bytes().map(|b| if b.is_ascii_alphanumeric() { (b as char).to_string() } else { format!("%{b:02X}") }).collect::<String>()
        };
        let link = format!("nominal://pair?h={}&p={}&c={}&n={}", hosts.join(","), self.port, self.code, encode(&name()));
        if let Ok(qr) = QrCode::with_error_correction_level(&link, EcLevel::L) {
            // Dark on light also in a dark terminal: some cameras don't read it the other way round
            let picture =
                qr.render::<unicode::Dense1x2>().dark_color(unicode::Dense1x2::Light).light_color(unicode::Dense1x2::Dark).build();
            for line in picture.lines() {
                println!("\x1b[97;40m{line}\x1b[0m");
            }
        }
        println!("\nScan this with the nominal remote app, or type it in:\n");
        println!("  address  {}", hosts.first().map_or("(no network)", String::as_str));
        for other in hosts.iter().skip(1) {
            println!("           {other}");
        }
        println!("  port     {}", self.port);
        println!("  code     {}-{}", &self.code[..self.code.len() / 2], &self.code[self.code.len() / 2..]);
    }
}

pub fn name() -> String {
    std::env::var("COMPUTERNAME")
        .ok()
        .or_else(|| std::fs::read_to_string("/etc/hostname").ok())
        .or_else(|| std::process::Command::new("hostname").output().ok().and_then(|o| String::from_utf8(o.stdout).ok()))
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "PC".into())
}

/// Where this computer can be reached, the usual network first. The app tries them all, so that one code works at home and
/// through a VPN.
fn addresses() -> Vec<IpAddr> {
    // Sends nothing: only asks which way it would go
    let usual = UdpSocket::bind("0.0.0.0:0").and_then(|s| s.connect("192.0.2.1:9").and_then(|()| s.local_addr())).map(|a| a.ip()).ok();
    let mut out: Vec<IpAddr> = usual.into_iter().filter(|ip| !ip.is_loopback() && !ip.is_unspecified()).collect();
    for i in if_addrs::get_if_addrs().unwrap_or_default() {
        let inside = ["docker", "br-", "veth", "virbr", "vEthernet", "lxc"].iter().any(|p| i.name.starts_with(p));
        if let IpAddr::V4(ip) = i.ip()
            && !ip.is_loopback()
            && !ip.is_link_local()
            && !inside
            && !out.contains(&i.ip())
            && out.len() < 6
        {
            out.push(i.ip());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_code_survives_typing() {
        let code = new_code();
        assert_eq!(code.len(), 10);
        assert_eq!(plain(&format!(" {}-{} ", code[..5].to_lowercase(), &code[5..])), code);
        assert_ne!(new_code(), new_code());
    }
}
