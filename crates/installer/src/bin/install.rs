//! nominal-install.exe: puts nominal on this Windows, for this user, without admin rights.
//! Run it again to update or repair.  `--quiet` asks nothing and doesn't wait at the end,
//! `--no-desktop` leaves out the terminal profile, shortcuts and PATH (as `nominal install --no-desktop`).

use nominal_installer::{APP_KEY, Result, base, pause, reg, step};
use std::fs;
use std::process::Command;

const NOMINAL: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nominal.exe"));
const SETUP: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nominal-setup.exe"));
const REMOTE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nominal-remote.exe"));
const MAKI: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/maki.exe"));
const UNINSTALL: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/nominal-uninstall.exe"));
const VERSION: &str = env!("CARGO_PKG_VERSION");

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let quiet = args.iter().any(|a| a == "--quiet" || a == "/S");
    let desktop = !args.iter().any(|a| a == "--no-desktop");
    println!("nominal {VERSION}\n");
    let code = match install(quiet, desktop) {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("\nThe installation did not finish: {e}");
            1
        }
    };
    pause(quiet);
    std::process::exit(code);
}

fn install(quiet: bool, desktop: bool) -> Result {
    if NOMINAL.is_empty() || MAKI.is_empty() {
        return Err("this installer was built without its programs: build it with cargo xtask package windows".into());
    }
    // The programs, in a new folder of their own. `nominal install` takes maki from next to itself.
    let tmp = std::env::temp_dir().join(format!("nominal-install-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).map_err(|e| format!("{}: {e}", tmp.display()))?;
    let result = (|| {
        for (name, data) in [("nominal.exe", NOMINAL), ("nominal-setup.exe", SETUP), ("nominal-remote.exe", REMOTE), ("maki.exe", MAKI)] {
            fs::write(tmp.join(name), data).map_err(|e| format!("{name}: {e}"))?;
        }
        let mut install = Command::new(tmp.join("nominal.exe"));
        install.arg("install");
        if !desktop {
            install.arg("--no-desktop");
        }
        let done = install.status().map_err(|e| e.to_string())?;
        if done.success() { Ok(()) } else { Err(format!("nominal install failed ({done})")) }
    })();
    let _ = fs::remove_dir_all(&tmp);
    result?;

    step("Listing nominal under the installed apps");
    let base = base()?;
    let uninstaller = base.join("nominal-uninstall.exe");
    fs::write(&uninstaller, UNINSTALL).map_err(|e| format!("{}: {e}", uninstaller.display()))?;
    let (base_text, icon) = (base.to_string_lossy().into_owned(), base.join("desktop").join("nominal.ico"));
    let size = (NOMINAL.len() + SETUP.len() + REMOTE.len() + MAKI.len() + UNINSTALL.len()) / 1024;
    let uninstall = format!("\"{}\"", uninstaller.display());
    let values: [(&str, &str, &str); 9] = [
        ("DisplayName", "REG_SZ", "nominal"),
        ("DisplayVersion", "REG_SZ", VERSION),
        ("Publisher", "REG_SZ", "nomfpv"),
        ("DisplayIcon", "REG_SZ", &icon.to_string_lossy()),
        ("InstallLocation", "REG_SZ", &base_text),
        ("UninstallString", "REG_SZ", &uninstall),
        ("EstimatedSize", "REG_DWORD", &size.to_string()),
        ("NoModify", "REG_DWORD", "1"),
        ("NoRepair", "REG_DWORD", "1"),
    ];
    for (name, kind, value) in values {
        if !reg(&["add", APP_KEY, "/v", name, "/t", kind, "/d", value, "/f"]) {
            println!("  could not write {name}");
        }
    }

    // No key yet: open the window for it
    let bin = base.join("bin");
    let keys = Command::new(bin.join("nominal.exe")).arg("key").output();
    let none = keys.is_ok_and(|o| String::from_utf8_lossy(&o.stdout).lines().all(|l| l.trim_end().ends_with("missing")));
    if none && !quiet {
        step("No API key stored yet: opening the setup window");
        let _ = Command::new(bin.join("nominal-setup.exe")).spawn();
    }
    println!("\nnominal is installed. Open Windows Terminal (or the Nominal shortcut) and type: nominal");
    Ok(())
}
