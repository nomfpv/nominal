//! nominal's own maki: the official source at a fixed commit, with everything in patches/.
//!
//! target/maki-src is that source with the patches on it.  target/maki is the tree that is built:
//! only files whose content changed are copied over, so cargo builds again only what really changed.
//! Change maki in target/maki and build with `cargo xtask maki`; the next run puts the tree back to
//! the patches, so first keep a change as a patch of its own:
//!   cargo xtask maki diff > patches/maki-zz-<name>.patch

use crate::{Result, exe, out_dir, output, root, sh};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// maki 0.8.2
pub const COMMIT: &str = "095986693ec8ecf634de71795413889d16191aa0";
/// Its time, as SOURCE_DATE_EPOCH of every build (main.rs cargo)
pub const COMMIT_TIME: &str = "1797942325";
const UPSTREAM: &str = "https://github.com/tontinton/maki";

pub fn run(args: &[String]) -> Result {
    let root = root();
    match args.first().map(String::as_str) {
        Some("diff") => {
            let target = root.join("target");
            // diff exits with 1 when there are differences
            let _ =
                Command::new("diff").args(["-ruN", "--exclude=target", "--exclude=.git", "maki-src", "maki"]).current_dir(&target).status();
            Ok(())
        }
        None | Some("install") => {
            let tree = prepare(&root)?;
            let maki = build(&tree, "fast")?;
            println!("{}", maki.display());
            if args.is_empty() {
                return Ok(());
            }
            sh(Command::new("cargo")
                .args(["run", "-q", "--release", "--locked", "-p", "nominal", "--", "install"])
                .env("NOMINAL_MAKI_BUILT", &maki)
                .current_dir(&root))
        }
        Some(other) => Err(format!("maki {other:?}: install or diff")),
    }
}

/// target/maki-src: the source at COMMIT with the patches on it.
pub fn source(root: &Path) -> Result<PathBuf> {
    source_with(&root.join("target/maki-src"), &root.join("patches"))
}

/// The source at COMMIT in `src`, fetched once, with the patches of the folder `patches` on it.
pub fn source_with(src: &Path, patches: &Path) -> Result<PathBuf> {
    let src = src.to_path_buf();
    let git = |args: &[&str]| -> Command {
        let mut c = Command::new("git");
        c.arg("-C").arg(&src).args(["-c", "core.autocrlf=false"]).args(args);
        c
    };
    let head = if src.join(".git").exists() { output(&mut git(&["rev-parse", "HEAD"])).unwrap_or_default() } else { String::new() };
    if head != COMMIT {
        let _ = fs::remove_dir_all(&src);
        fs::create_dir_all(&src).map_err(|e| format!("{}: {e}", src.display()))?;
        sh(&mut git(&["init", "-q"]))?;
        sh(&mut git(&["fetch", "-q", "--depth", "1", UPSTREAM, COMMIT]))?;
        sh(&mut git(&["checkout", "-q", "FETCH_HEAD"]))?;
    }
    sh(&mut git(&["checkout", "-q", "--", "."]))?;
    sh(&mut git(&["clean", "-qfd"]))?;
    let mut patches: Vec<PathBuf> = fs::read_dir(patches)
        .map_err(|e| e.to_string())?
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "patch"))
        .collect();
    patches.sort();
    for p in patches {
        // without the \r that a checkout on Windows may add
        let text = fs::read(&p).map_err(|e| format!("{}: {e}", p.display()))?;
        let text: Vec<u8> = text.into_iter().filter(|b| *b != b'\r').collect();
        let mut apply = git(&["apply", "-"]).stdin(Stdio::piped()).spawn().map_err(|e| e.to_string())?;
        apply.stdin.take().ok_or("no stdin")?.write_all(&text).map_err(|e| e.to_string())?;
        let done = apply.wait().map_err(|e| e.to_string())?;
        if !done.success() {
            return Err(format!("{} does not apply", p.display()));
        }
    }
    Ok(src)
}

/// target/maki: the patched source, copied over by content.
pub fn prepare(root: &Path) -> Result<PathBuf> {
    let src = source(root)?;
    let tree = root.join("target/maki");
    sync(&src, &tree)?;
    Ok(tree)
}

/// Make `to` the same as `from`, without .git and target, touching only files whose content differs.
pub fn sync(from: &Path, to: &Path) -> Result {
    let err = |p: &Path, e: std::io::Error| format!("{}: {e}", p.display());
    fs::create_dir_all(to).map_err(|e| err(to, e))?;
    let skip = |name: &std::ffi::OsStr| name == ".git" || name == "target";
    for e in fs::read_dir(to).map_err(|e| err(to, e))?.flatten() {
        let (name, there) = (e.file_name(), e.path());
        if skip(&name) {
            continue; // cargo's cache stays
        }
        let source = from.join(&name);
        if !source.exists() || source.is_dir() != there.is_dir() {
            let removed = if there.is_dir() { fs::remove_dir_all(&there) } else { fs::remove_file(&there) };
            removed.map_err(|e| err(&there, e))?;
        }
    }
    for e in fs::read_dir(from).map_err(|e| err(from, e))?.flatten() {
        let name = e.file_name();
        if skip(&name) {
            continue;
        }
        let (source, there) = (e.path(), to.join(&name));
        if source.is_dir() {
            sync(&source, &there)?;
        } else if fs::read(&there).ok() != Some(fs::read(&source).map_err(|e| err(&source, e))?) {
            fs::copy(&source, &there).map_err(|e| err(&source, e))?;
        }
    }
    Ok(())
}

/// Build maki in `tree` with `profile`: "fast" (release without LTO, incremental) or "release"
/// for the packages: thin LTO on all cores, as maki's own releases.  Fat LTO on one core took many
/// minutes longer for a few percent, and maki mostly waits for the network.  Returns the program.
pub fn build(tree: &Path, profile: &str) -> Result<PathBuf> {
    let mut cargo = crate::cargo();
    cargo.args(["build", "--profile", profile, "--locked", "--bin", "maki"]).current_dir(tree);
    if profile == "fast" {
        cargo
            .env("CARGO_PROFILE_FAST_INHERITS", "release")
            .env("CARGO_PROFILE_FAST_LTO", "false")
            .env("CARGO_PROFILE_FAST_INCREMENTAL", "true")
            .env("CARGO_PROFILE_FAST_CODEGEN_UNITS", "256");
    }
    if profile == "release" {
        cargo.env("CARGO_PROFILE_RELEASE_STRIP", "symbols");
    }
    sh(&mut cargo).map_err(|e| format!("building maki: {e}"))?;
    let name = if std::env::var("CARGO_BUILD_TARGET").is_ok_and(|t| t.contains("windows")) { "maki.exe".into() } else { exe("maki") };
    Ok(out_dir(tree, profile).join(name))
}
