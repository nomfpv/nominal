//! The packages of Windows and macOS, built on that system itself.
//!
//! Windows: nominal-install.exe, one file with everything in it, which also puts an uninstaller
//! in place and lists nominal under the installed apps; and the same programs as a zip.
//! macOS: a .pkg that puts nominal in /usr/local, set up for each user at the first start.

use crate::{Result, cargo, exe, install, maki, sh, target_dir};
use std::fs;
use std::path::Path;
use std::process::Command;

/// With NOMINAL_CACHE (the GitHub workflow sets it) cargo builds into that folder, which is kept.
fn cache_target() -> Result {
    if let Ok(dir) = std::env::var("NOMINAL_CACHE") {
        let dir = std::path::absolute(dir).map_err(|e| e.to_string())?.join("target");
        // SAFETY: before any thread is started
        unsafe { std::env::set_var("CARGO_TARGET_DIR", dir) };
    }
    Ok(())
}

pub fn windows(root: &Path, dist: &Path) -> Result {
    if cfg!(not(windows)) {
        return Err("the Windows installer is built on Windows".into());
    }
    cache_target()?;
    println!("== windows");
    let built = install::nominal(root)?;
    let raw = maki::build(&install::maki_tree(root)?, "release")?;
    let target = target_dir(root);
    sh(cargo().args(["build", "--release", "--locked", "-p", "nominal-installer", "--bin", "nominal-uninstall"]).current_dir(root))?;

    // What the installer carries: build.rs of nominal-installer takes it from here
    let payload = root.join("target/package/windows/payload");
    let _ = fs::remove_dir_all(&payload);
    fs::create_dir_all(&payload).map_err(|e| e.to_string())?;
    let copy = |from: &Path, to: &Path| fs::copy(from, to).map(|_| ()).map_err(|e| format!("{}: {e}", from.display()));
    for name in ["nominal", "nominal-setup"] {
        copy(&built.join(exe(name)), &payload.join(exe(name)))?;
    }
    copy(&raw, &payload.join("maki.exe"))?;
    copy(&target.join("release/nominal-uninstall.exe"), &payload.join("nominal-uninstall.exe"))?;
    sh(cargo()
        .args(["build", "--release", "--locked", "-p", "nominal-installer", "--bin", "nominal-install"])
        .env("NOMINAL_PAYLOAD", &payload)
        .current_dir(root))?;
    copy(&target.join("release/nominal-install.exe"), &dist.join("nominal-install-windows-x86_64.exe"))?;

    // The zip: what older versions download for `nominal update`, and for those without an installer
    let pack = root.join("target/package/windows/zip");
    let _ = fs::remove_dir_all(&pack);
    fs::create_dir_all(pack.join("nominal")).map_err(|e| e.to_string())?;
    for f in ["nominal.exe", "nominal-setup.exe", "maki.exe"] {
        copy(&payload.join(f), &pack.join("nominal").join(f))?;
    }
    for f in ["LICENSE", "THIRD_PARTY.md", "INSTALL.md"] {
        copy(&root.join(f), &pack.join("nominal").join(f))?;
    }
    let zip = dist.join("nominal-windows-x86_64.zip");
    let _ = fs::remove_file(&zip);
    // the tar of Windows makes zips
    let tar = std::env::var_os("SystemRoot").map_or("tar".into(), |r| Path::new(&r).join("System32/tar.exe"));
    sh(Command::new(tar).arg("-a").arg("-cf").arg(&zip).arg("nominal").current_dir(&pack))
}

pub fn macos(root: &Path, dist: &Path, ver: &str) -> Result {
    if cfg!(not(target_os = "macos")) {
        return Err("the macOS package is built on macOS".into());
    }
    cache_target()?;
    println!("== macos");
    let pkgroot = root.join("target/package/macos/root");
    let _ = fs::remove_dir_all(&pkgroot);
    let dest = pkgroot.to_string_lossy().into_owned();
    install::run(&["--destdir".into(), dest, "--prefix".into(), "/usr/local".into()])?;
    let arch = if cfg!(target_arch = "aarch64") { "aarch64" } else { "x86_64" };
    let pkg = dist.join(format!("nominal-macos-{arch}.pkg"));
    sh(Command::new("pkgbuild")
        .arg("--root")
        .arg(&pkgroot)
        .args(["--identifier", "io.github.nomfpv.nominal", "--version", ver, "--install-location", "/"])
        .arg(&pkg))?;
    // Installed, it starts, and the first start sets up a new user
    let lib = pkgroot.join("usr/local/lib/nominal");
    sh(Command::new(lib.join("maki")).arg("--version"))?;
    let home = root.join("target/package/macos/home");
    let _ = fs::remove_dir_all(&home);
    fs::create_dir_all(&home).map_err(|e| e.to_string())?;
    sh(Command::new(lib.join("nominal")).arg("mcp").env("HOME", &home).env("NOMINAL_NO_DESKTOP", "1"))?;
    let set_up = fs::read_to_string(home.join(".nominal/set-up")).unwrap_or_default();
    if set_up.trim() != ver {
        return Err(format!("the first start did not set up nominal {ver}"));
    }
    Ok(())
}
