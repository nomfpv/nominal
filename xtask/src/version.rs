//! The version is written down once, in Cargo.toml.  The package files get it when they are
//! built; CHANGELOG.md needs a part for it, which becomes the notes of the release.

use crate::{Result, read, root};

/// First line starting with `key`, without it and without quotes.
fn field(text: &str, key: &str) -> Option<String> {
    let line = text.lines().find_map(|l| l.strip_prefix(key))?;
    Some(line.trim().trim_matches('"').to_string())
}

pub fn current() -> Result<String> {
    field(&read(&root().join("Cargo.toml"))?, "version = ").ok_or_else(|| "no version in Cargo.toml".into())
}

/// The version, checked against `want` (a tag like v2.2.0) and CHANGELOG.md.
pub fn check(want: Option<&str>) -> Result<String> {
    let version = current()?;
    if let Some(want) = want.map(|w| w.trim_start_matches('v'))
        && want != version
    {
        return Err(format!("the tag is {want}, Cargo.toml has {version}"));
    }
    if want.is_some() && !read(&root().join("CHANGELOG.md"))?.lines().any(|l| l == format!("## {version}")) {
        return Err(format!("CHANGELOG.md has no part \"## {version}\" for the notes of the release"));
    }
    Ok(version)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn versions_are_found() {
        assert_eq!(field("version = \"1.2.3\"", "version = ").as_deref(), Some("1.2.3"));
        assert!(check(None).is_ok());
        assert!(check(Some("v99.0.0")).is_err());
    }
}
