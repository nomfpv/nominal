//! Build nominal and maki and put them in place: for the packages (`--destdir`), or for the
//! user who runs it, as a release would install itself.

use crate::{Result, cargo, exe, maki, out_dir, root, sh};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn run(args: &[String]) -> Result {
    let (mut dest, mut prefix, mut desktop) = (None, "/usr".to_string(), true);
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--destdir" => dest = Some(PathBuf::from(it.next().ok_or("--destdir needs a folder")?)),
            "--prefix" => prefix = it.next().ok_or("--prefix needs a folder")?.clone(),
            "--no-desktop" => desktop = false,
            other => return Err(format!("unknown option {other:?}: install [--no-desktop] | install --destdir DIR [--prefix P]")),
        }
    }
    let root = root();
    match dest {
        Some(dest) => package(&root, &std::path::absolute(dest).map_err(|e| e.to_string())?, &prefix),
        None => user(&root, desktop),
    }
}

/// nominal, nominal-setup and nominal-remote, built in release.  Returns the folder they are in.
pub fn nominal(tree: &Path) -> Result<PathBuf> {
    sh(cargo().args(["build", "--release", "--locked", "-p", "nominal", "-p", "nominal-setup", "-p", "nominal-remote"]).current_dir(tree))?;
    Ok(out_dir(tree, "release"))
}

/// The tree of maki to build: vendor/maki in a source archive, else target/maki of the checkout.
pub fn maki_tree(tree: &Path) -> Result<PathBuf> {
    let vendored = tree.join("vendor/maki");
    if vendored.join("Cargo.toml").is_file() { Ok(vendored) } else { maki::prepare(tree) }
}

/// For the one who runs it, from the checkout: like installing a release, and `nominal update`
/// later pulls and runs this again.
fn user(root: &Path, desktop: bool) -> Result {
    let built = nominal(root)?;
    let maki = maki::build(&maki_tree(root)?, "fast")?;
    let mut install = Command::new(built.join(exe("nominal")));
    install.arg("install").arg("--source").arg(root).env("NOMINAL_MAKI_BUILT", &maki);
    if !desktop {
        install.arg("--no-desktop");
    }
    sh(&mut install)
}

/// The layout of a package under `dest`: the programs in PREFIX/lib/nominal with the file
/// "packaged", which tells nominal to set up each user at the first start, and PREFIX/bin/nominal.
/// The commands, all of them nominal under another name
const COMMANDS: &[&str] = &[
    "nominal",
    "ds",
    "miku",
    "nominal-here",
    "nominal-fast",
    "nominal-usage",
    "nominal-mcp",
    "nominal-update",
    "nominal-claude",
    "nominal-claude-api",
    "nominal-agent",
];

/// The app launcher of a Linux package (desktop/linux.sh writes it with the paths of an install of its own)
const LAUNCHER: &str = "[Desktop Entry]
Type=Application
Name=Nominal
Comment=AI coding agent in the terminal
Exec=konsole --separate --profile Nominal
Icon=nominal
Terminal=false
Categories=Development;
Actions=setup;

[Desktop Action setup]
Name=API keys
Exec=/usr/bin/nominal-setup
";

fn package(root: &Path, dest: &Path, prefix: &str) -> Result {
    let tree = fixed_tree(root)?;
    let built = nominal(&tree)?;
    let raw = maki::build(&maki_tree(&tree)?, "release")?;
    let prefix = prefix.trim_start_matches('/');
    let lib = dest.join(prefix).join("lib/nominal");
    let err = |p: &Path, e: std::io::Error| format!("{}: {e}", p.display());
    let _ = fs::remove_dir_all(&lib);
    fs::create_dir_all(&lib).map_err(|e| err(&lib, e))?;
    for name in ["nominal", "nominal-setup", "nominal-remote"] {
        let to = lib.join(name);
        fs::copy(built.join(name), &to).map_err(|e| err(&to, e))?;
    }
    // maki with its name in nominal (and on macOS signed again)
    sh(Command::new(lib.join("nominal")).arg("_miku").arg(&raw).arg(lib.join("maki")))?;
    let version = crate::version::current()?;
    fs::write(lib.join("packaged"), format!("{version}\n")).map_err(|e| err(&lib, e))?;
    // The Claude Code plugin is added from the folder named in "source"
    let installed = Path::new("/").join(prefix).join("lib/nominal");
    fs::write(lib.join("source"), installed.to_string_lossy().as_bytes()).map_err(|e| err(&lib, e))?;
    for dir in [".claude-plugin", "claude-plugin"] {
        copy_dir(&root.join(dir), &lib.join(dir))?;
    }
    // Every command is nominal under another name (desktop/linux.sh makes the same ones for an install of its own)
    let bin = dest.join(prefix).join("bin");
    fs::create_dir_all(&bin).map_err(|e| err(&bin, e))?;
    for name in COMMANDS.iter().chain(&["nominal-setup", "nominal-remote"]) {
        let link = bin.join(name);
        let _ = fs::remove_file(&link);
        let to = if COMMANDS.contains(name) { "nominal" } else { name };
        symlink(&Path::new("../lib/nominal").join(to), &link)?;
    }
    // The launcher, its icon and the Konsole profile: for every user, and gone with the package
    if prefix == "usr" {
        let share = dest.join("usr/share");
        let put = |path: &str, text: &[u8]| -> Result {
            let to = share.join(path);
            fs::create_dir_all(to.parent().unwrap()).map_err(|e| err(&to, e))?;
            fs::write(&to, text).map_err(|e| err(&to, e))
        };
        put("icons/hicolor/256x256/apps/nominal.png", &fs::read(root.join("desktop/nominal.png")).map_err(|e| e.to_string())?)?;
        put("konsole/Nominal.colorscheme", &fs::read(root.join("desktop/Nominal.colorscheme")).map_err(|e| e.to_string())?)?;
        let profile = fs::read_to_string(root.join("desktop/Nominal.profile")).map_err(|e| e.to_string())?;
        put("konsole/Nominal.profile", profile.replace("{{BIN}}", "/usr/lib/nominal").as_bytes())?;
        put("applications/nominal.desktop", LAUNCHER.as_bytes())?;
    }
    let doc = dest.join(prefix).join("share/doc/nominal");
    fs::create_dir_all(&doc).map_err(|e| err(&doc, e))?;
    for f in ["LICENSE", "THIRD_PARTY.md", "README.md", "INSTALL.md", "CHANGELOG.md"] {
        fs::copy(root.join(f), doc.join(f)).map_err(|e| err(&doc.join(f), e))?;
    }
    Ok(())
}

#[cfg(unix)]
fn symlink(to: &Path, link: &Path) -> Result {
    std::os::unix::fs::symlink(to, link).map_err(|e| format!("{}: {e}", link.display()))
}
#[cfg(not(unix))]
fn symlink(_: &Path, link: &Path) -> Result {
    Err(format!("{}: packages with links are made on Linux and macOS", link.display()))
}

fn copy_dir(from: &Path, to: &Path) -> Result {
    fs::create_dir_all(to).map_err(|e| format!("{}: {e}", to.display()))?;
    for e in fs::read_dir(from).map_err(|e| format!("{}: {e}", from.display()))?.flatten() {
        let there = to.join(e.file_name());
        if e.path().is_dir() {
            copy_dir(&e.path(), &there)?;
        } else {
            fs::copy(e.path(), &there).map_err(|e| format!("{}: {e}", there.display()))?;
        }
    }
    Ok(())
}

/// Where to compile.  The package builds unpack the sources into a folder named after the
/// version, and every unpacked file is new to cargo: everything would be compiled again.  With
/// NOMINAL_BUILD_ROOT (set by `cargo xtask package`) the sources go to that fixed place, which
/// is kept: only files whose content changed are copied, so cargo builds again only what changed.
fn fixed_tree(root: &Path) -> Result<PathBuf> {
    let Some(fixed) = std::env::var_os("NOMINAL_BUILD_ROOT").map(PathBuf::from) else { return Ok(root.to_path_buf()) };
    maki::sync(root, &fixed)?;
    Ok(fixed)
}
