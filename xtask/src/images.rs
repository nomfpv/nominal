//! The date of the build images.
//!
//! The compilers and libraries of the package builds stay the same until this date is
//! changed, so that releases find their build cache.  They must not get old either: above all
//! Arch replaces libraries, and a package built against the old ones would not start there.

use crate::{Result, output, read, root};
use std::process::Command;

const FILE: &str = "packaging/build-images";
const DAYS: i64 = 30;

/// The date in packaging/build-images, YYYY-MM-DD.
pub fn date() -> Result<String> {
    Ok(read(&root().join(FILE))?.trim().to_string())
}

fn seconds(date: &str) -> Result<i64> {
    let s = output(Command::new("date").args(["-u", "+%s", "-d", date]))?;
    s.parse().map_err(|_| format!("{FILE}: {date:?} is not a date"))
}

/// What to say about images of this age in days.
fn reminder(date: &str, age: i64) -> Option<String> {
    (age > DAYS).then(|| {
        format!(
            "The build images are from {date}, {age} days old: compilers and libraries need an update. \
             Run `cargo xtask update-images`, commit, and start the Packages workflow once by hand before the next release."
        )
    })
}

/// Say it if the images are old.
pub fn remind() -> Result {
    let date = date()?;
    if let Some(text) = reminder(&date, (seconds("now")? - seconds(&date)?) / 86400) {
        warn(&text);
    }
    Ok(())
}

/// A warning; GitHub shows it at the top of the run.
pub fn warn(text: &str) {
    if std::env::var_os("GITHUB_ACTIONS").is_some() {
        println!("::warning title=Build images::{text}");
    } else {
        eprintln!("warning: {text}");
    }
}

/// `cargo xtask update-images`: the next build makes new images with today's updates.
pub fn update() -> Result {
    let today = output(Command::new("date").args(["-u", "+%F"]))?;
    std::fs::write(root().join(FILE), format!("{today}\n")).map_err(|e| format!("{FILE}: {e}"))?;
    println!("{FILE}: {today}. The next build makes new images and compiles everything once.");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn old_images_are_reported() {
        assert_eq!(reminder("2026-01-01", DAYS), None);
        assert!(reminder("2026-01-01", DAYS + 1).unwrap().contains("update-images"));
        assert_eq!(seconds("2026-03-02").unwrap() - seconds("2026-02-28").unwrap(), 2 * 86400);
        assert!(seconds(&date().unwrap()).is_ok());
    }
}
