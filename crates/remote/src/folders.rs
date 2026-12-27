//! Looking for a folder on this computer to start nominal in.

use serde_json::{Value, json};
use std::path::PathBuf;

const MOST: usize = 2000;

pub fn answer(what: &str, request: &Value) -> Result<Value, String> {
    match what {
        "ls" => list(request["path"].as_str().unwrap_or_default()),
        "mkdir" => make(request["path"].as_str().unwrap_or_default(), request["name"].as_str().unwrap_or_default()),
        _ => Err("this computer's nominal-remote is too old for that".into()),
    }
}

fn full(path: &str) -> Result<PathBuf, String> {
    let home = crate::config::home()?;
    let path = match path {
        "" | "~" => home,
        p => p.strip_prefix("~/").map_or_else(|| PathBuf::from(p), |rest| home.join(rest)),
    };
    if path.is_absolute() { Ok(path) } else { Err("a full path is needed".into()) }
}

/// The folders in a folder; the hidden ones are marked
fn list(path: &str) -> Result<Value, String> {
    #[cfg(windows)]
    if path == "/" {
        let drives = ('A'..='Z').map(|d| format!("{d}:\\")).filter(|d| std::path::Path::new(d).is_dir());
        return Ok(
            json!({"path": "/", "parent": null, "git": false, "dirs": drives.map(|d| json!({"name": d, "path": d, "git": false, "hidden": false})).collect::<Vec<_>>()}),
        );
    }
    let path = full(path)?;
    let entries = std::fs::read_dir(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut dirs: Vec<(String, PathBuf)> =
        entries.flatten().map(|e| (e.file_name().to_string_lossy().into_owned(), e.path())).filter(|(_, p)| p.is_dir()).collect();
    dirs.sort_by_cached_key(|(name, _)| name.to_lowercase());
    dirs.truncate(MOST);
    let parent = path.parent().map(|p| p.to_string_lossy().into_owned()).or(cfg!(windows).then(|| "/".into()));
    let dirs: Vec<Value> = dirs
        .iter()
        .map(
            |(name, p)| json!({"name": name, "path": p.to_string_lossy(), "git": p.join(".git").exists(), "hidden": name.starts_with('.')}),
        )
        .collect();
    Ok(json!({"path": path.to_string_lossy(), "parent": parent, "git": path.join(".git").exists(), "dirs": dirs}))
}

fn make(path: &str, name: &str) -> Result<Value, String> {
    let name = name.trim();
    if name.is_empty() || name == "." || name == ".." || name.contains(['/', '\\', '\0']) {
        return Err("that is no name for a folder".into());
    }
    let new = full(path)?.join(name);
    std::fs::create_dir(&new).map_err(|e| format!("{}: {e}", new.display()))?;
    Ok(json!({"path": new.to_string_lossy()}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folders_are_made_and_listed_and_files_are_not() {
        let dir = std::env::temp_dir().join(format!("nominal-remote-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("file"), "").unwrap();
        let path = dir.to_str().unwrap();
        make(path, "b").unwrap();
        make(path, ".a").unwrap();
        assert!(make(path, "../x").is_err() && make(path, "b").is_err());
        let found = list(path).unwrap();
        let names: Vec<_> = found["dirs"].as_array().unwrap().iter().map(|d| d["name"].as_str().unwrap()).collect();
        assert_eq!(names, [".a", "b"]);
        assert_eq!(found["dirs"][0]["hidden"], true);
        assert!(list("relative").is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
