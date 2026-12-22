//! Everything that differs between Windows and Linux, apart from the key store and the desktop scripts.

use crate::Result;
use std::env;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub const EXE: &str = env::consts::EXE_SUFFIX;

fn var(name: &str) -> Option<PathBuf> {
    env::var_os(name).filter(|v| !v.is_empty()).map(PathBuf::from)
}

pub fn home() -> Result<PathBuf> {
    var(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).ok_or_else(|| "no home folder".into())
}

/// `~/.nominal`: AGENTS.md, agents, settings of nominal itself
pub fn nominal_dir() -> Result<PathBuf> {
    let dir = home()?.join(".nominal");
    std::fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    Ok(dir)
}

/// The folder maki reads its config from. It can't be told to use another one.
pub fn maki_config() -> Result<PathBuf> {
    if cfg!(windows) {
        return Ok(var("APPDATA").ok_or("APPDATA is not set")?.join("maki"));
    }
    Ok(var("XDG_CONFIG_HOME").map_or_else(|| home().map(|h| h.join(".config")), Ok)?.join("maki"))
}

/// Where the programs are installed
pub fn bin_dir() -> Result<PathBuf> {
    if cfg!(windows) {
        return Ok(var("LOCALAPPDATA").ok_or("LOCALAPPDATA is not set")?.join("nominal").join("bin"));
    }
    Ok(var("XDG_DATA_HOME").map_or_else(|| home().map(|h| h.join(".local/share")), Ok)?.join("nominal/bin"))
}

/// A program that comes with nominal: next to this one, else in the install folder
pub fn sibling(name: &str) -> Result<PathBuf> {
    let file = format!("{name}{EXE}");
    let own = env::current_exe().ok().and_then(|p| p.canonicalize().ok()).and_then(|p| Some(p.parent()?.join(&file)));
    own.into_iter()
        .chain(bin_dir().ok().map(|d| d.join(&file)))
        .find(|p| p.is_file())
        .ok_or_else(|| format!("{file} is missing. Run the nominal installer again."))
}

pub fn stem(arg0: &OsStr) -> String {
    Path::new(arg0).file_stem().unwrap_or_default().to_string_lossy().to_lowercase()
}

pub fn strings(args: Vec<OsString>) -> Result<Vec<String>> {
    args.into_iter().map(|a| a.into_string().map_err(|_| "an argument is not valid text".to_owned())).collect()
}

/// Finds a program on PATH. On Windows also `.cmd` files, which is what npm installs.
pub fn which(name: &str) -> Option<PathBuf> {
    let exts: &[&str] = if cfg!(windows) { &[".exe", ".cmd", ".bat"] } else { &[""] };
    env::split_paths(&env::var_os("PATH")?)
        .filter(|d| d.is_absolute())
        .flat_map(|d| exts.iter().map(move |e| d.join(format!("{name}{e}"))))
        .find(|p| p.is_file())
}

/// Runs a program in this terminal and returns its exit code. On Linux it replaces this process.
#[cfg(unix)]
pub fn hand_over(cmd: &mut Command) -> Result<u8> {
    use std::os::unix::process::CommandExt;
    let e = cmd.exec();
    Err(format!("could not start {}: {e}", cmd.get_program().to_string_lossy()))
}

#[cfg(windows)]
pub fn hand_over(cmd: &mut Command) -> Result<u8> {
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn SetConsoleCtrlHandler(handler: Option<unsafe extern "system" fn(u32) -> i32>, add: i32) -> i32;
    }
    /// Ctrl+C is for the program we wait for, not for us
    unsafe extern "system" fn ignore(event: u32) -> i32 {
        (event <= 1) as i32
    }
    // SAFETY: `ignore` lives for the whole program. A handler function, unlike ignoring Ctrl+C, isn't inherited.
    unsafe { SetConsoleCtrlHandler(Some(ignore), 1) };
    let status = cmd.status().map_err(|e| format!("could not start {}: {e}", cmd.get_program().to_string_lossy()))?;
    Ok(status.code().map_or(1, |c| c.clamp(0, 255) as u8))
}

/// Stops the answer in the chat of the launcher that started us: maki has no other way for a plugin to do it
#[cfg(windows)]
pub fn press_esc_twice() -> Result<u8> {
    /// INPUT_RECORD with a KEY_EVENT_RECORD
    #[repr(C)]
    struct Key {
        kind: u16,
        pad: u16,
        down: i32,
        repeat: u16,
        code: u16,
        scan: u16,
        char: u16,
        state: u32,
    }
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn FreeConsole() -> i32;
        fn AttachConsole(process: u32) -> i32;
        fn WriteConsoleInputW(input: *mut std::ffi::c_void, keys: *const Key, count: u32, written: *mut u32) -> i32;
    }
    let process = env::var("NOMINAL_CONSOLE").ok().and_then(|p| p.parse().ok()).ok_or("only for nominal itself")?;
    let esc = |down| Key { kind: 1, pad: 0, down, repeat: 1, code: 0x1b, scan: 1, char: 0x1b, state: 0 };
    let keys = [esc(1), esc(0)];
    // SAFETY: plain calls; `keys` and `written` outlive them, and the handle is open until the end of the function.
    unsafe {
        FreeConsole();
        if AttachConsole(process) == 0 {
            return Err(format!("no console: {}", std::io::Error::last_os_error()));
        }
        let input = std::fs::OpenOptions::new().read(true).write(true).open("CONIN$").map_err(|e| e.to_string())?;
        let handle = std::os::windows::io::AsRawHandle::as_raw_handle(&input);
        for press in 0..2 {
            // Two at the same moment are read as one
            std::thread::sleep(std::time::Duration::from_millis(press * 80));
            let mut written = 0;
            if WriteConsoleInputW(handle, keys.as_ptr(), 2, &mut written) == 0 {
                return Err(std::io::Error::last_os_error().to_string());
            }
        }
    }
    Ok(0)
}

/// Linux doesn't let programs type into a terminal any more
#[cfg(not(windows))]
pub fn press_esc_twice() -> Result<u8> {
    Err("not possible on this system".into())
}

/// Starts a program that lives on without this one
pub fn detach(cmd: &mut Command) -> Result<()> {
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(cmd, 0);
    cmd.spawn().map(drop).map_err(|e| format!("could not start {}: {e}", cmd.get_program().to_string_lossy()))
}

/// The program is ended too when this one is killed. On Windows that goes for everything started from here on.
#[cfg(target_os = "linux")]
pub fn ends_with_us(cmd: &mut Command) {
    use std::os::unix::process::CommandExt;
    unsafe extern "C" {
        fn prctl(option: i32, ...) -> i32;
    }
    const PR_SET_PDEATHSIG: i32 = 1;
    const SIGTERM: std::ffi::c_ulong = 15;
    // SAFETY: a plain system call, allowed between fork and exec
    unsafe {
        cmd.pre_exec(|| {
            prctl(PR_SET_PDEATHSIG, SIGTERM);
            Ok(())
        })
    };
}

#[cfg(windows)]
pub fn ends_with_us(_: &mut Command) {
    use windows_sys::Win32::System::JobObjects::*;
    use windows_sys::Win32::System::Threading::GetCurrentProcess;
    // SAFETY: the structure is plain data of the size given. The handle stays open on purpose: Windows closes it when
    // this program ends, and that ends the job.
    unsafe {
        let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let size = size_of_val(&info) as u32;
        if !job.is_null() && SetInformationJobObject(job, JobObjectExtendedLimitInformation, (&raw const info).cast(), size) != 0 {
            AssignProcessToJobObject(job, GetCurrentProcess());
        }
    }
}

#[cfg(not(any(windows, target_os = "linux")))]
pub fn ends_with_us(_: &mut Command) {}

/// Programs started later don't get this connection too. On Windows they would, and keep it open after we are done with it.
pub fn keep_to_ourselves(_stream: &std::net::TcpStream) {
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        use windows_sys::Win32::Foundation::{HANDLE_FLAG_INHERIT, SetHandleInformation};
        // SAFETY: the socket is open as long as the borrow lasts
        unsafe { SetHandleInformation(_stream.as_raw_socket() as _, HANDLE_FLAG_INHERIT, 0) };
    }
}

pub fn over_ssh() -> bool {
    env::var_os("SSH_CONNECTION").is_some() || env::var_os("SSH_TTY").is_some()
}

pub fn has_desktop() -> bool {
    !over_ssh() && (cfg!(windows) || env::var_os("DISPLAY").is_some() || env::var_os("WAYLAND_DISPLAY").is_some())
}

pub fn powershell() -> Command {
    let mut c = Command::new("powershell.exe");
    c.args(["-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"]);
    no_window(&mut c);
    c
}

/// No console window flashing up when a program without one starts a console program
pub fn no_window(_cmd: &mut Command) {
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(_cmd, 0x0800_0000);
}

/// `_notify <title> <message> [stay]`: a desktop notification
pub fn notify(args: &[String]) -> Result<u8> {
    let [title, message, rest @ ..] = args else { return Err("usage: _notify <title> <message> [stay]".into()) };
    let stay = !rest.is_empty();
    let mut cmd = if cfg!(windows) {
        let mut c = powershell();
        // The texts go through the environment, so nothing in them can be read as code
        c.env("NOMINAL_TITLE", title).env("NOMINAL_TEXT", message).env("NOMINAL_STAY", if stay { "1" } else { "" });
        c.args(["-Command", include_str!("../../../desktop/notify.ps1")]);
        c
    } else {
        let mut c = Command::new("notify-send");
        c.args(["--app-name=nominal", if stay { "--urgency=critical" } else { "--urgency=normal" }, "--", title, message]);
        c
    };
    let out = cmd.output().map_err(|e| format!("no notification program: {e}"))?;
    if out.status.success() { Ok(0) } else { Err(String::from_utf8_lossy(&out.stderr).trim().to_owned()) }
}

/// Opening these would run them
const RUNS: &str = " exe com bat cmd ps1 psm1 vbs vbe js jse wsf wsh hta msi msp scr lnk url reg cpl pif jar appimage desktop run sh ";

/// `_open <path>`: with the app the desktop uses for it. Programs and scripts are shown in their folder instead.
pub fn open(args: &[String]) -> Result<u8> {
    let path = Path::new(args.first().ok_or("usage: _open <path>")?);
    let path = std::path::absolute(path).map_err(|e| e.to_string())?;
    if !has_desktop() {
        return Err("no desktop here (SSH)".into());
    }
    let meta = path.metadata().map_err(|_| format!("not found: {}", path.display()))?;
    #[cfg(unix)]
    let executable = std::os::unix::fs::PermissionsExt::mode(&meta.permissions()) & 0o111 != 0;
    #[cfg(not(unix))]
    let executable = false;
    let ext = path.extension().unwrap_or_default().to_string_lossy().to_lowercase();
    let runs = meta.is_file() && (executable || (!ext.is_empty() && RUNS.contains(&format!(" {ext} "))));
    let shown = if runs { path.parent().unwrap_or(&path) } else { &path };
    detach(Command::new(if cfg!(windows) { "explorer.exe" } else { "xdg-open" }).arg(shown))?;
    Ok(0)
}

/// Reads a line without showing it
#[cfg(unix)]
pub fn read_hidden() -> std::io::Result<String> {
    let stty = |arg| Command::new("stty").arg(arg).status();
    stty("-echo")?;
    let mut line = String::new();
    let r = std::io::stdin().read_line(&mut line);
    stty("echo")?;
    r.map(|_| line)
}

#[cfg(windows)]
pub fn read_hidden() -> std::io::Result<String> {
    use std::os::windows::io::AsRawHandle;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn GetConsoleMode(h: *mut core::ffi::c_void, mode: *mut u32) -> i32;
        fn SetConsoleMode(h: *mut core::ffi::c_void, mode: u32) -> i32;
    }
    let stdin = std::io::stdin();
    let (h, mut mode) = (stdin.as_raw_handle(), 0);
    // SAFETY: the handle belongs to stdin, which outlives both calls.
    if unsafe { GetConsoleMode(h, &mut mode) == 0 || SetConsoleMode(h, mode & !4) == 0 } {
        return Err(std::io::Error::last_os_error());
    }
    let mut line = String::new();
    let r = stdin.read_line(&mut line);
    // SAFETY: as above.
    unsafe { SetConsoleMode(h, mode) };
    r.map(|_| line)
}
