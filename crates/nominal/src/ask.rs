//! How the steps of an agent are told in one line

use serde_json::Value;

pub fn one_line(s: &str, max: usize) -> String {
    let s = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if s.chars().count() <= max { s } else { s.chars().take(max - 1).chain(['…']).collect() }
}

/// A path inside the folder of the chat without that folder, which everybody knows
pub fn near(path: &str, cwd: &str) -> String {
    let same =
        |a: char, b: char| a == b || (matches!(a, '/' | '\\') && matches!(b, '/' | '\\')) || (cfg!(windows) && a.eq_ignore_ascii_case(&b));
    let cwd = cwd.trim_end_matches(['/', '\\']);
    let mut rest = path.chars();
    if cwd.is_empty() || !cwd.chars().all(|c| rest.next().is_some_and(|p| same(p, c))) || !matches!(rest.next(), Some('/' | '\\')) {
        return path.into();
    }
    rest.as_str().replace('\\', "/")
}

/// `argument`, with paths as seen from the folder of the chat
pub fn argument_in(input: &Value, cwd: &str) -> String {
    let mut input = input.clone();
    for n in ["file_path", "notebook_path", "path", "Path", "AbsolutePath", "TargetFile", "DirectoryPath", "SearchPath"] {
        if let Some(p) = input[n].as_str() {
            input[n] = near(p, cwd).into();
        }
    }
    argument(&input)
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
    // A search is known by what it looks for
    if let Some(p) = ["pattern", "Pattern"].iter().find_map(|n| input[*n].as_str().filter(|s| !s.is_empty())) {
        let place = ["path", "Path", "SearchPath", "glob"].iter().find_map(|n| input[*n].as_str().filter(|s| !s.is_empty()));
        return one_line(&place.map_or_else(|| p.to_owned(), |d| format!("{p} in {d}")), 100);
    }
    NAMES.iter().find_map(|n| input[*n].as_str().filter(|s| !s.is_empty())).map(|s| one_line(s, 100)).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn paths_from_the_folder() {
        assert_eq!(near("/home/me/shop/src/a.rs", "/home/me/shop"), "src/a.rs");
        assert_eq!(near("C:\\work\\shop\\src\\a.rs", "C:/work/shop/"), "src/a.rs");
        assert_eq!(near("/home/me/shopping/a.rs", "/home/me/shop"), "/home/me/shopping/a.rs");
        assert_eq!(near("/x", ""), "/x");
        assert_eq!(argument_in(&json!({"pattern": "fn", "path": "/w/src"}), "/w"), "fn in src");
        assert_eq!(argument_in(&json!({"command": "ls /w/src"}), "/w"), "ls /w/src");
    }
}
