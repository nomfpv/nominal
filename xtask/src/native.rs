//! The packages of Windows and macOS.  macOS is built on macOS; Windows on Windows, or on Linux
//! in a container with MinGW (package.rs), for x86_64-pc-windows-gnu and linked statically.
//!
//! Windows: nominal-install.exe, one file with everything in it, which also puts an uninstaller
//! in place and lists nominal under the installed apps; and the same programs as a zip.
//! macOS: a .pkg that puts nominal in /usr/local, set up for each user at the first start.

use crate::{Result, cargo, install, maki, out_dir, sh};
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

/// On Linux: Windows programs with MinGW, everything linked in, so they need no DLL of it.
fn cross_to_windows() {
    if cfg!(windows) {
        return;
    }
    let vars = [
        ("CARGO_BUILD_TARGET", "x86_64-pc-windows-gnu"),
        ("CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER", "x86_64-w64-mingw32-gcc"),
        ("CARGO_TARGET_X86_64_PC_WINDOWS_GNU_RUSTFLAGS", "-C target-feature=+crt-static -C link-arg=-static"),
        ("CC_x86_64_pc_windows_gnu", "x86_64-w64-mingw32-gcc"),
        ("CXX_x86_64_pc_windows_gnu", "x86_64-w64-mingw32-g++"),
        ("AR_x86_64_pc_windows_gnu", "x86_64-w64-mingw32-ar"),
        // C++ of maki's dependencies (luau of mlua, cc): libstdc++ inside, not as a DLL of MinGW
        ("CXXSTDLIB_x86_64_pc_windows_gnu", "static:-bundle=stdc++"),
    ];
    for (k, v) in vars {
        // SAFETY: before any thread is started
        unsafe { std::env::set_var(k, v) };
    }
}

pub fn windows(root: &Path, dist: &Path) -> Result {
    cache_target()?;
    cross_to_windows();
    if cfg!(windows) {
        // maki links wasmtime in statically. Without these its headers declare every function an import from a DLL, and
        // the linker warns about each one tree-sitter calls (LNK4217); wasmtime.h asks for them
        // SAFETY: before any thread is started
        unsafe { std::env::set_var("CFLAGS_x86_64_pc_windows_msvc", "-DWASM_API_EXTERN= -DWASI_API_EXTERN=") };
    }
    println!("== windows");
    let built = install::nominal(root)?;
    let raw = maki::build(&install::maki_tree(root)?, "release")?;
    let release = out_dir(root, "release");
    sh(cargo().args(["build", "--release", "--locked", "-p", "nominal-installer", "--bin", "nominal-uninstall"]).current_dir(root))?;

    // What the installer carries: build.rs of nominal-installer takes it from here
    let payload = root.join("target/package/windows/payload");
    let _ = fs::remove_dir_all(&payload);
    fs::create_dir_all(&payload).map_err(|e| e.to_string())?;
    let copy = |from: &Path, to: &Path| fs::copy(from, to).map(|_| ()).map_err(|e| format!("{}: {e}", from.display()));
    for name in ["nominal.exe", "nominal-setup.exe", "nominal-remote.exe"] {
        copy(&built.join(name), &payload.join(name))?;
    }
    copy(&raw, &payload.join("maki.exe"))?;
    copy(&release.join("nominal-uninstall.exe"), &payload.join("nominal-uninstall.exe"))?;
    sh(cargo()
        .args(["build", "--release", "--locked", "-p", "nominal-installer", "--bin", "nominal-install"])
        .env("NOMINAL_PAYLOAD", &payload)
        .current_dir(root))?;
    copy(&release.join("nominal-install.exe"), &dist.join("nominal-install-windows-x86_64.exe"))?;

    // The zip: what older versions download for `nominal update`, and for those without an installer
    let pack = root.join("target/package/windows/zip");
    let _ = fs::remove_dir_all(&pack);
    fs::create_dir_all(pack.join("nominal")).map_err(|e| e.to_string())?;
    for f in ["nominal.exe", "nominal-setup.exe", "nominal-remote.exe", "maki.exe"] {
        copy(&payload.join(f), &pack.join("nominal").join(f))?;
    }
    for f in ["LICENSE", "THIRD_PARTY.md", "INSTALL.md"] {
        copy(&root.join(f), &pack.join("nominal").join(f))?;
    }
    let zip = dist.join("nominal-windows-x86_64.zip");
    let _ = fs::remove_file(&zip);
    if cfg!(windows) {
        // the tar of Windows makes zips
        let tar = std::env::var_os("SystemRoot").map_or("tar".into(), |r| Path::new(&r).join("System32/tar.exe"));
        sh(Command::new(tar).arg("-a").arg("-cf").arg(&zip).arg("nominal").current_dir(&pack))
    } else {
        sh(Command::new("zip").arg("-qr").arg(&zip).arg("nominal").current_dir(&pack))
    }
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
    if set_up.split_whitespace().next() != Some(ver) {
        return Err(format!("the first start did not set up nominal {ver}"));
    }

    // The same programs without a package, for install.sh: `nominal install` puts them in the home
    // folder, and `nominal update` takes the next one of these
    let built = install::nominal(root)?;
    let raw = maki::build(&install::maki_tree(root)?, "release")?;
    let pack = root.join("target/package/macos/tar");
    let _ = fs::remove_dir_all(&pack);
    fs::create_dir_all(pack.join("nominal")).map_err(|e| e.to_string())?;
    let copy = |from: &Path, to: &Path| fs::copy(from, to).map(|_| ()).map_err(|e| format!("{}: {e}", from.display()));
    for name in ["nominal", "nominal-setup", "nominal-remote"] {
        copy(&built.join(name), &pack.join("nominal").join(name))?;
    }
    copy(&raw, &pack.join("nominal/maki"))?;
    for f in ["LICENSE", "THIRD_PARTY.md", "INSTALL.md"] {
        copy(&root.join(f), &pack.join("nominal").join(f))?;
    }
    let tar = dist.join(format!("nominal-macos-{arch}.tar.gz"));
    sh(Command::new("tar").arg("-czf").arg(&tar).arg("nominal").current_dir(&pack))
}
