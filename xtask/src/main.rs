//! Build and packaging commands: `cargo xtask help`.
//!
//! Only the standard library, so it starts quickly and needs nothing but cargo.

mod images;
mod install;
mod maki;
mod native;
mod package;
mod version;

use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};

pub type Result<T = ()> = std::result::Result<T, String>;

const HELP: &str = "\
cargo xtask <command>

  install [--no-desktop]             build nominal and maki and install them for you, as a release would
  package [--ref REF] [KIND ...]     build the packages of this system and test-install them
                                     on Linux: arch, debian, fedora in containers (default: all three)
                                     on Windows: the installer and the zip; on macOS: the .pkg
  package --local [--ref REF]        Linux: this system's own package, without a container
                                     (Fedora, Debian, Arch and distributions based on them)
  maki [install | diff]              maki with patches/ in target/maki, fast to build again
                                     install: with nominal; diff: what changed by hand, as a patch
  check-version [VERSION]            the tag fits the version in Cargo.toml; reminds of old build images
  update-images                      renew the compilers and libraries of the Linux package builds
  install --destdir DIR [--prefix P] build everything and lay it out there (used by the packages)
  debian-changelog                   debian/changelog for this version (used by the Debian package)

Containers need podman or docker.  Packages land in dist/.";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (cmd, rest) = match args.split_first() {
        Some((c, r)) => (c.as_str(), r),
        None => ("help", &[][..]),
    };
    let done = match cmd {
        "package" => package::run(rest),
        "check-version" => version::check(rest.first().map(String::as_str)).and_then(|v| {
            println!("version {v}");
            images::remind()
        }),
        "update-images" => images::update(),
        "install" => install::run(rest),
        "maki" => maki::run(rest),
        "debian-changelog" => version::current().map(|v| print!("{}", package::debian_changelog(&v))),
        "help" | "-h" | "--help" => {
            println!("{HELP}");
            Ok(())
        }
        other => Err(format!("unknown command {other:?}\n\n{HELP}")),
    };
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("error: {e}");
            ExitCode::FAILURE
        }
    }
}

/// Repository root.  Found at run time so that a moved checkout keeps working.
pub fn root() -> PathBuf {
    let cwd = std::env::current_dir().unwrap_or_default();
    cwd.ancestors()
        .find(|d| d.join("xtask/Cargo.toml").is_file())
        .map_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join(".."), Path::to_path_buf)
}

/// Run a command and fail unless it succeeds.
pub fn sh(cmd: &mut Command) -> Result {
    let name = cmd.get_program().to_string_lossy().into_owned();
    match cmd.status() {
        Ok(s) if s.success() => Ok(()),
        Ok(s) => Err(format!("{name} failed ({s})")),
        Err(e) => Err(format!("cannot run {name}: {e}")),
    }
}

/// Run a command and return its trimmed standard output.
pub fn output(cmd: &mut Command) -> Result<String> {
    let name = cmd.get_program().to_string_lossy().into_owned();
    let out = cmd.stderr(Stdio::inherit()).output().map_err(|e| format!("cannot run {name}: {e}"))?;
    if !out.status.success() {
        return Err(format!("{name} failed ({})", out.status));
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

/// `podman` if there is one, else `docker`.
pub fn container_runtime() -> Result<&'static str> {
    ["podman", "docker"]
        .into_iter()
        .find(|rt| Command::new(rt).arg("--version").stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s| s.success()))
        .ok_or_else(|| "podman or docker is needed".into())
}

/// `cargo`, with sccache in front of the compilers if it is installed: it recognises unchanged
/// code by its content, so a fresh source tree does not start from zero.  And with a fixed
/// SOURCE_DATE_EPOCH (the time of maki's commit): rpmbuild, makepkg and dpkg give every build a
/// new one, and build scripts that look at it (cc, so aws-lc and more) compile everything again.
pub fn cargo() -> Command {
    let mut c = Command::new("cargo");
    let installed = || Command::new("sccache").arg("--version").output().is_ok_and(|o| o.status.success());
    if std::env::var_os("RUSTC_WRAPPER").is_none() && installed() {
        c.env("RUSTC_WRAPPER", "sccache");
    }
    c.env("SOURCE_DATE_EPOCH", maki::COMMIT_TIME);
    c
}

/// Where cargo puts what it builds: CARGO_TARGET_DIR, else `target` of the workspace `dir`.
pub fn target_dir(dir: &Path) -> PathBuf {
    std::env::var_os("CARGO_TARGET_DIR").map_or_else(|| dir.join("target"), PathBuf::from)
}

/// The programs of `profile`, also when built for another system (CARGO_BUILD_TARGET).
pub fn out_dir(dir: &Path, profile: &str) -> PathBuf {
    let target = target_dir(dir);
    match std::env::var_os("CARGO_BUILD_TARGET") {
        Some(triple) => target.join(triple).join(profile),
        None => target.join(profile),
    }
}

pub fn read(path: &Path) -> Result<String> {
    std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))
}

pub fn exe(name: &str) -> String {
    format!("{name}{}", std::env::consts::EXE_SUFFIX)
}
