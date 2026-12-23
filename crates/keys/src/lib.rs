//! The API keys nominal knows and where they are stored.
//!
//! Windows: files in `%LOCALAPPDATA%\\nominal\\keys`, encrypted for the user (DPAPI). Not the Credential Manager: Windows
//! doesn't give it to programs started with administrator rights by a scheduled task. Linux and macOS: `~/.config/nominal/env`, mode 0600, the file older
//! versions used, so existing keys keep working. This is the only place where the systems differ for keys.

use std::io;

pub struct Key {
    /// Name in `nominal key set <id>`
    pub id: &'static str,
    pub label: &'static str,
    pub hint: &'static str,
    pub url: &'static str,
    /// Name in the store, and the variable the provider plugin reads
    pub var: &'static str,
}

pub const KEYS: [Key; 6] = [
    Key {
        id: "vibe",
        label: "Mistral Vibe",
        hint: "Uses your monthly Vibe budget. The usual choice.",
        url: "https://console.mistral.ai/codestral/cli",
        var: "MISTRAL_API_KEY_VIBE",
    },
    Key {
        id: "api",
        label: "Mistral API",
        hint: "Uses your API budget. Also unlocks GLM 5.4.",
        url: "https://console.mistral.ai/api-keys",
        var: "MISTRAL_API_KEY_API",
    },
    Key {
        id: "freepi",
        label: "freepi.ai",
        hint: "Free DeepSeek V4.1 Flash, with ads.",
        url: "https://freepi.ai/dashboard/api",
        var: "FREEPI_API_KEY",
    },
    Key {
        id: "google",
        label: "Google Gemini",
        hint: "Gemini models from Google AI Studio.",
        url: "https://aistudio.google.com/apikey",
        var: "NOMINAL_GOOGLE_KEY",
    },
    Key {
        id: "claude",
        label: "Claude API",
        hint: "Claude in /model, next to all the others.",
        url: "https://console.anthropic.com/settings/keys",
        var: "NOMINAL_CLAUDE_API_KEY",
    },
    Key {
        id: "claude-token",
        label: "Claude subscription",
        hint: "Token from: claude setup-token. nominal claude then starts Claude Code with it.",
        url: "https://code.claude.com/docs/en/authentication",
        var: "NOMINAL_CLAUDE_OAUTH_TOKEN",
    },
];

/// Older installs had a single Mistral key under this name. It counts as the Vibe key.
const LEGACY: &str = "MISTRAL_API_KEY";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Source {
    Stored,
    /// From an environment variable; nominal can use it but not delete it
    Env,
}

pub fn find(id: &str) -> Option<&'static Key> {
    KEYS.iter().find(|k| k.id == id)
}

/// Stored key first, then the environment variable older installs used.
pub fn get(key: &Key) -> Option<(String, Source)> {
    if let Some(v) = store::read(key.var) {
        return Some((v, Source::Stored));
    }
    let env = |name: &str| std::env::var(name).ok().filter(|v| !v.trim().is_empty());
    if let Some(v) = env(key.var).or_else(|| store::of_user(key.var)) {
        return Some((v, Source::Env));
    }
    // Also next to a separate API key: the request says which budget pays, not the key
    if key.id != "vibe" {
        return None;
    }
    store::read(LEGACY).map(|v| (v, Source::Stored)).or_else(|| env(LEGACY).or_else(|| store::of_user(LEGACY)).map(|v| (v, Source::Env)))
}

/// What is wrong with a pasted key, if anything. Never contains the key itself.
pub fn check(key: &Key, value: &str) -> Result<(), &'static str> {
    if value.is_empty() {
        return Err("The key is empty.");
    }
    if value.len() > 1024 || !value.bytes().all(|b| b.is_ascii_graphic()) {
        return Err("This doesn't look like a key: it contains spaces or special characters.");
    }
    let token = value.starts_with("sk-ant-oat");
    match key.id {
        "claude" if token => return Err("This is a subscription token. It belongs in the Claude subscription field."),
        "claude" if !value.starts_with("sk-ant-") => return Err("Claude API keys start with sk-ant-."),
        "claude-token" if !token => return Err("Subscription tokens start with sk-ant-oat. Get one with: claude setup-token"),
        "claude" | "claude-token" => {}
        _ if value.starts_with("sk-ant-") => return Err("This is a Claude key. It belongs in a Claude field."),
        _ => {}
    }
    if key.id != "google" && value.starts_with("AIza") {
        return Err("This is a Google key. It belongs in the Google Gemini field.");
    }
    Ok(())
}

pub fn set(key: &Key, value: &str) -> io::Result<()> {
    store::write(key.var, value.trim())
}

/// Removes the stored key. One from an environment variable stays.
pub fn remove(key: &Key) -> io::Result<()> {
    store::delete(key.var)?;
    if key.id == "vibe" { store::delete(LEGACY) } else { Ok(()) }
}

#[cfg(windows)]
mod store {
    use std::path::PathBuf;
    use std::{fs, io, ptr, slice};
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData};
    use windows_sys::Win32::System::Registry::{HKEY_CURRENT_USER, RRF_RT_REG_SZ, RegGetValueW};

    /// One file per key. `NOMINAL_KEY_STORE` keeps the tests away from the real keys.
    fn file(var: &str) -> Option<PathBuf> {
        let dir = match std::env::var_os("NOMINAL_KEY_STORE") {
            Some(p) => p.into(),
            None => PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("nominal").join("keys"),
        };
        Some(dir.join(var))
    }

    /// Encrypts for this Windows user, or decrypts what was encrypted that way
    fn crypt(data: &[u8], encrypt: bool) -> io::Result<Vec<u8>> {
        let input = CRYPT_INTEGER_BLOB { cbData: data.len() as u32, pbData: data.as_ptr().cast_mut() };
        let mut out = CRYPT_INTEGER_BLOB { cbData: 0, pbData: ptr::null_mut() };
        let (none, flags) = (ptr::null(), CRYPTPROTECT_UI_FORBIDDEN);
        // SAFETY: the input outlives the call and is only read; on success `out` is valid until LocalFree.
        unsafe {
            let ok = if encrypt {
                CryptProtectData(&input, none, ptr::null(), ptr::null(), ptr::null(), flags, &mut out)
            } else {
                CryptUnprotectData(&input, ptr::null_mut(), ptr::null(), ptr::null(), ptr::null(), flags, &mut out)
            };
            if ok == 0 {
                return Err(io::Error::last_os_error());
            }
            let result = slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec();
            LocalFree(out.pbData.cast());
            Ok(result)
        }
    }

    /// A variable from the user's settings in Windows. An agent started inside another one does not get the keys any more,
    /// because they are kept from everything a model runs.
    pub fn of_user(var: &str) -> Option<String> {
        if std::env::var_os("NOMINAL_KEY_STORE").is_some() {
            return None;
        }
        let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<u16>>();
        let (key, name, mut text, mut size) = (wide("Environment"), wide(var), [0u16; 2048], 4096u32);
        // SAFETY: both names end with a zero, and `size` is the size of `text` in bytes.
        let failed = unsafe {
            RegGetValueW(
                HKEY_CURRENT_USER,
                key.as_ptr(),
                name.as_ptr(),
                RRF_RT_REG_SZ,
                ptr::null_mut(),
                text.as_mut_ptr().cast(),
                &mut size,
            )
        };
        let end = text.iter().position(|c| *c == 0)?;
        (failed == 0).then(|| String::from_utf16_lossy(&text[..end])).filter(|v| !v.trim().is_empty())
    }

    pub fn read(var: &str) -> Option<String> {
        let plain = crypt(&fs::read(file(var)?).ok()?, false).ok()?;
        String::from_utf8(plain).ok().filter(|v| !v.is_empty())
    }

    /// Replaces the file in one step, so a crash never leaves half of it
    pub fn write(var: &str, value: &str) -> io::Result<()> {
        let file = file(var).ok_or_else(|| io::Error::other("LOCALAPPDATA is not set"))?;
        if let Some(dir) = file.parent() {
            fs::create_dir_all(dir)?;
        }
        let tmp = file.with_extension(format!("tmp{}", std::process::id()));
        fs::write(&tmp, crypt(value.as_bytes(), true)?)?;
        fs::rename(&tmp, &file).inspect_err(|_| drop(fs::remove_file(&tmp)))
    }

    pub fn delete(var: &str) -> io::Result<()> {
        match file(var).map(fs::remove_file) {
            Some(Err(e)) if e.kind() != io::ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        }
    }
}

#[cfg(not(windows))]
mod store {
    use std::fs;
    use std::io::{self, Write};
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

    /// Only Windows keeps such variables where they can be looked up
    pub fn of_user(_: &str) -> Option<String> {
        None
    }
    use std::path::PathBuf;

    fn file() -> Option<PathBuf> {
        if let Some(p) = std::env::var_os("NOMINAL_KEY_STORE") {
            return Some(p.into());
        }
        Some(PathBuf::from(std::env::var_os("HOME")?).join(".config/nominal/env"))
    }

    pub fn read(var: &str) -> Option<String> {
        let text = fs::read_to_string(file()?).ok()?;
        super::lookup(&text, var)
    }

    /// Replaces the file in one step, so a crash never leaves half of it
    fn save(var: &str, value: Option<&str>) -> io::Result<()> {
        let file = file().ok_or_else(|| io::Error::other("HOME is not set"))?;
        let old = match fs::read_to_string(&file) {
            Ok(t) => t,
            Err(e) if e.kind() == io::ErrorKind::NotFound => String::new(),
            Err(e) => return Err(e),
        };
        if value.is_none() && super::lookup(&old, var).is_none() {
            return Ok(());
        }
        if let Some(dir) = file.parent() {
            fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
        }
        let tmp = file.with_extension(format!("tmp{}", std::process::id()));
        let _ = fs::remove_file(&tmp);
        let mut f = fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
        f.write_all(super::replace(&old, var, value).as_bytes())?;
        f.sync_all()?;
        fs::rename(&tmp, &file)
    }

    pub fn write(var: &str, value: &str) -> io::Result<()> {
        save(var, Some(value))
    }
    pub fn delete(var: &str) -> io::Result<()> {
        save(var, None)
    }
}

/// The variable a line of the env file sets
#[cfg(any(not(windows), test))]
fn name_of(line: &str) -> Option<&str> {
    let line = line.trim_start();
    Some(line.strip_prefix("export ").unwrap_or(line).split_once('=')?.0.trim())
}

#[cfg(any(not(windows), test))]
fn lookup(text: &str, var: &str) -> Option<String> {
    let line = text.lines().rfind(|l| name_of(l) == Some(var))?;
    let raw = line.split_once('=')?.1.trim();
    // Older versions wrote keys with bash's %q, which escapes with backslashes
    let value = match raw.strip_prefix('\'').and_then(|r| r.strip_suffix('\'')) {
        Some(quoted) => quoted.replace("'\\''", "'"),
        None => raw.trim_matches('"').replace('\\', ""),
    };
    Some(value).filter(|v| !v.is_empty())
}

#[cfg(any(not(windows), test))]
fn replace(text: &str, var: &str, value: Option<&str>) -> String {
    let mut out: String = text.lines().filter(|l| name_of(l) != Some(var)).flat_map(|l| [l, "\n"]).collect();
    if let Some(v) = value {
        out += &format!("export {var}='{}'\n", v.replace('\'', "'\\''"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn env_file_round_trip() {
        let old = "# mine\nexport MISTRAL_API_KEY_VIBE=abc\\=1\nexport OTHER=\"x\"\n";
        assert_eq!(lookup(old, "MISTRAL_API_KEY_VIBE").as_deref(), Some("abc=1"));
        assert_eq!(lookup(old, "MISTRAL_API_KEY"), None);
        let new = replace(old, "MISTRAL_API_KEY_VIBE", Some("a'b$c"));
        assert_eq!(lookup(&new, "MISTRAL_API_KEY_VIBE").as_deref(), Some("a'b$c"));
        assert_eq!(lookup(&new, "OTHER").as_deref(), Some("x"));
        assert!(new.starts_with("# mine\n"));
        assert_eq!(lookup(&replace(&new, "OTHER", None), "OTHER"), None);
    }

    #[test]
    fn keys_in_the_wrong_field() {
        let k = |id| find(id).unwrap();
        assert!(check(k("vibe"), "sk-ant-api03-x").is_err());
        assert!(check(k("claude"), "sk-ant-oat01-x").is_err());
        assert!(check(k("claude"), "sk-ant-api03-x").is_ok());
        assert!(check(k("claude-token"), "sk-ant-api03-x").is_err());
        assert!(check(k("claude-token"), "sk-ant-oat01-x").is_ok());
        assert!(check(k("api"), "AIzaXYZ").is_err());
        assert!(check(k("api"), "two words").is_err());
        assert!(check(k("api"), "abcDEF123").is_ok());
    }

    #[test]
    fn store_round_trip() {
        let place = std::env::temp_dir().join(format!("nominal-test-{}", std::process::id()));
        // SAFETY: no other test reads the environment.
        unsafe { std::env::set_var("NOMINAL_KEY_STORE", &place) };
        let k = find("freepi").unwrap();
        set(k, " secret-1 ").unwrap();
        assert_eq!(store::read(k.var).as_deref(), Some("secret-1"));
        #[cfg(windows)]
        assert!(!String::from_utf8_lossy(&std::fs::read(place.join(k.var)).unwrap()).contains("secret"));
        set(k, "secret-2").unwrap();
        assert_eq!(get(k), Some(("secret-2".into(), Source::Stored)));
        remove(k).unwrap();
        remove(k).unwrap();
        assert_eq!(store::read(k.var), None);
        // The old variable stays the Vibe key when an API key is added
        let (vibe, api) = (find("vibe").unwrap(), find("api").unwrap());
        // SAFETY: as above.
        unsafe {
            std::env::remove_var(vibe.var);
            std::env::set_var(LEGACY, "old-1");
        }
        set(api, "api-1").unwrap();
        assert_eq!(get(vibe), Some(("old-1".into(), Source::Env)));
        assert_eq!(get(api), Some(("api-1".into(), Source::Stored)));
        #[cfg(windows)]
        std::fs::remove_dir_all(&place).unwrap();
        let _ = std::fs::remove_file(&place);
    }
}
