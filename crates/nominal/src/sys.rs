//! Everything that differs between Windows, Linux and macOS, apart from the key store and the desktop scripts.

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

/// The system folder a package put nominal in (/usr/lib/nominal), with a file "packaged" next to the program. Then there
/// is no install folder of its own: each user only gets the settings and the desktop part.
pub fn packaged() -> Option<PathBuf> {
    let me = env::current_exe().ok()?.canonicalize().ok()?;
    let dir = me.parent()?;
    dir.join("packaged").is_file().then(|| dir.to_path_buf())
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

/// Runs a program in this terminal and returns its exit code. On Linux and macOS it replaces this process.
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

/// Linux and macOS don't let programs type into a terminal
#[cfg(not(windows))]
pub fn press_esc_twice() -> Result<u8> {
    Err("not possible on this system".into())
}

/// Starts a program that lives on without this one
pub fn detach(cmd: &mut Command) -> Result<()> {
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    // Windows ends a console program together with the window it was started in, unless it has a console of its own
    no_window(cmd);
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(cmd, 0);
    cmd.spawn().map(drop).map_err(|e| format!("could not start {}: {e}", cmd.get_program().to_string_lossy()))
}

/// The program is ended too when this one is killed (on macOS `watch` does that). On Windows that goes for everything
/// started from here on.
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

/// macOS can't tie a program to the one that started it, so a small shell waits for our end and then ends its group.
/// `child` has to lead a process group. On the other systems `ends_with_us` is enough.
pub fn watch(child: &std::process::Child) {
    if !cfg!(target_os = "macos") {
        return;
    }
    const WAIT: &str = r#"while kill -0 "$1"; do kill -0 "$2" || exit 0; sleep 1; done; kill -TERM -- "-$2""#;
    let mut sh = Command::new("/bin/sh");
    sh.args(["-c", WAIT, "sh", &std::process::id().to_string(), &child.id().to_string()]);
    let _ = detach(&mut sh);
}

/// A worker leaves the processor to the window the user types in. What it starts later does the same.
pub fn step_back(child: &std::process::Child) {
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::System::Threading::{BELOW_NORMAL_PRIORITY_CLASS, SetPriorityClass};
        // SAFETY: the handle is open as long as the borrow lasts
        unsafe { SetPriorityClass(child.as_raw_handle() as _, BELOW_NORMAL_PRIORITY_CLASS) };
    }
    #[cfg(unix)]
    {
        unsafe extern "C" {
            fn setpriority(which: i32, who: u32, priority: i32) -> i32;
        }
        // SAFETY: a plain system call. 0: a process
        unsafe { setpriority(0, child.id(), 5) };
    }
}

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
    !over_ssh() && (cfg!(any(windows, target_os = "macos")) || env::var_os("DISPLAY").is_some() || env::var_os("WAYLAND_DISPLAY").is_some())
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
    } else if cfg!(target_os = "macos") {
        // The texts are arguments, so nothing in them can be read as code. macOS decides itself how long it stays.
        let mut c = Command::new("/usr/bin/osascript");
        c.args(["-e", "on run argv", "-e", "display notification (item 2 of argv) with title (item 1 of argv)", "-e", "end run"]);
        c.args(["--", title, message]);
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
const RUNS: &str = " exe com bat cmd ps1 psm1 vbs vbe js jse wsf wsh hta msi msp scr lnk url reg cpl pif jar appimage desktop run sh \
                    app command tool terminal pkg mpkg dmg workflow action prefpane scpt scptd fileloc inetloc webloc mobileconfig ";

/// Would opening this run something? On macOS programs are folders with an ending.
fn runs(path: &Path, folder: bool, executable: bool) -> bool {
    let ext = path.extension().unwrap_or_default().to_string_lossy().to_lowercase();
    let listed = !ext.is_empty() && RUNS.contains(&format!(" {ext} "));
    if folder { listed && cfg!(target_os = "macos") } else { listed || executable }
}

/// "Microsoft.WindowsTerminal_1.25.3521.0_x64__..." in the path of the program: 1.22 was the first that draws pictures
#[cfg(any(windows, test))]
fn terminal_draws(path: &str) -> bool {
    let Some(version) = path.split("WindowsTerminal").find_map(|p| p.strip_prefix('_').or(p.strip_prefix("Preview_"))) else {
        return false;
    };
    let mut numbers = version.split('.').map_while(|n| n.parse::<u32>().ok());
    (numbers.next(), numbers.next()) >= (Some(1), Some(22))
}

/// Whether this runs in a Windows Terminal that draws real pictures. It says so nowhere, only its version tells.
#[cfg(windows)]
pub fn shows_pictures() -> bool {
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::*;
    use windows_sys::Win32::System::Threading::{OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW};
    // Another terminal that was started from there, like the one in VS Code, names itself
    if std::env::var_os("WT_SESSION").is_none() || std::env::var_os("TERM_PROGRAM").is_some() {
        return false;
    }
    let mut paths = Vec::new();
    // SAFETY: plain Win32 calls on structs of their own size; every handle that was opened is closed
    unsafe {
        let all = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if all == INVALID_HANDLE_VALUE {
            return false;
        }
        let mut entry = PROCESSENTRY32W { dwSize: size_of::<PROCESSENTRY32W>() as u32, ..std::mem::zeroed() };
        let mut more = Process32FirstW(all, &mut entry);
        while more != 0 {
            let len = entry.szExeFile.iter().position(|c| *c == 0).unwrap_or(0);
            if String::from_utf16_lossy(&entry.szExeFile[..len]).eq_ignore_ascii_case("WindowsTerminal.exe") {
                let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, entry.th32ProcessID);
                if !process.is_null() {
                    let (mut path, mut size) = ([0u16; 1024], 1024);
                    if QueryFullProcessImageNameW(process, 0, path.as_mut_ptr(), &mut size) != 0 {
                        paths.push(String::from_utf16_lossy(&path[..size as usize]));
                    }
                    CloseHandle(process);
                }
            }
            more = Process32NextW(all, &mut entry);
        }
        CloseHandle(all);
    }
    // With two versions open nobody knows which one this is: then both have to be able to
    !paths.is_empty() && paths.iter().all(|p| terminal_draws(p))
}
/// Konsole has drawn sixel pictures since 22.04, foot always. maki can't tell from TERM, so without this pictures come in coarse
/// blocks. Not inside tmux, screen or zellij: they don't pass the pictures on.
#[cfg(not(windows))]
pub fn shows_pictures() -> bool {
    draws_sixel(|name| env::var(name).ok())
}

#[cfg(not(windows))]
fn draws_sixel(get: impl Fn(&str) -> Option<String>) -> bool {
    if ["TMUX", "STY", "ZELLIJ"].iter().any(|v| get(v).is_some_and(|v| !v.is_empty())) {
        return false;
    }
    let konsole = get("KONSOLE_VERSION").and_then(|v| v.parse::<u32>().ok()).is_some_and(|v| v >= 220400);
    konsole || get("TERM").is_some_and(|t| t == "foot" || t.starts_with("foot-"))
}

#[cfg(all(test, not(windows)))]
mod sixel_tests {
    use super::draws_sixel;

    fn with(vars: &[(&str, &str)]) -> bool {
        draws_sixel(|name| vars.iter().find(|(n, _)| *n == name).map(|(_, v)| v.to_string()))
    }

    #[test]
    fn sixel_in_konsole_and_foot_only() {
        assert!(with(&[("KONSOLE_VERSION", "261200"), ("TERM", "xterm-256color")]));
        assert!(!with(&[("KONSOLE_VERSION", "211200")]));
        assert!(!with(&[("KONSOLE_VERSION", "261200"), ("TMUX", "/tmp/tmux-1000/default,1,0")]));
        assert!(with(&[("TERM", "foot")]));
        assert!(!with(&[("TERM", "xterm-256color")]));
    }
}

/// The classic console window (PowerShell without Windows Terminal) takes hardly any symbol from another font, and its Consolas has
/// neither the mark of the input nor the cursor: boxes stand there instead. As long as this lives, such a window has the font of
/// Windows Terminal. A font that has the symbols stays.
#[cfg(windows)]
pub struct ConsoleFont(std::fs::File, windows_sys::Win32::System::Console::CONSOLE_FONT_INFOEX);

#[cfg(windows)]
impl ConsoleFont {
    pub fn with_symbols() -> Option<Self> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::System::Console::*;
        use windows_sys::Win32::UI::WindowsAndMessaging::{GetClassNameW, IsWindowVisible};
        let screen = std::fs::OpenOptions::new().read(true).write(true).open("CONOUT$").ok()?;
        // SAFETY: plain Win32 calls on structs of their own size; the handle is open as long as `screen` lives
        unsafe {
            // In every other terminal this is a hidden window of another class
            let (window, mut class) = (GetConsoleWindow(), [0u16; 32]);
            let len = GetClassNameW(window, class.as_mut_ptr(), class.len() as i32).max(0) as usize;
            if IsWindowVisible(window) == 0 || String::from_utf16_lossy(&class[..len]) != "ConsoleWindowClass" {
                return None;
            }
            let mut old = CONSOLE_FONT_INFOEX { cbSize: size_of::<CONSOLE_FONT_INFOEX>() as u32, ..std::mem::zeroed() };
            let (mut new, face) = (old, wide("Cascadia Mono"));
            if GetCurrentConsoleFontEx(screen.as_raw_handle() as _, 0, &mut old) == 0 || has_symbols(&old.FaceName) || !has_symbols(&face) {
                return None;
            }
            // Its letters are smaller in a line of the same height: 19 for 16 is also what Windows Terminal has. The width follows
            // from it. 54: a TrueType font with letters of one width
            (new.FaceName, new.FontFamily, new.FontWeight, new.dwFontSize.Y) = (face, 54, 400, (old.dwFontSize.Y * 19 + 8) / 16);
            (SetCurrentConsoleFontEx(screen.as_raw_handle() as _, 0, &new) != 0).then_some(Self(screen, old))
        }
    }
}

#[cfg(windows)]
impl Drop for ConsoleFont {
    fn drop(&mut self) {
        // SAFETY: the handle is open as long as the file lives
        unsafe {
            windows_sys::Win32::System::Console::SetCurrentConsoleFontEx(
                std::os::windows::io::AsRawHandle::as_raw_handle(&self.0) as _,
                0,
                &self.1,
            )
        };
    }
}

/// The name of a font, as Windows takes it
#[cfg(windows)]
fn wide(name: &str) -> [u16; 32] {
    let mut out = [0; 32];
    out.iter_mut().zip(name.encode_utf16().take(31)).for_each(|(o, c)| *o = c);
    out
}

/// A font that isn't installed has none: Windows takes another one for it
#[cfg(windows)]
fn has_symbols(face: &[u16; 32]) -> bool {
    use windows_sys::Win32::Graphics::Gdi::*;
    let (symbols, mut found) = ("❯▏✓◆".encode_utf16().collect::<Vec<_>>(), [0xffff_u16; 4]);
    // SAFETY: `face` ends with a 0, `found` has a place for every symbol, and all that is made here is deleted
    unsafe {
        let dc = CreateCompatibleDC(std::ptr::null_mut());
        let font = CreateFontW(16, 0, 0, 0, 400, 0, 0, 0, u32::from(DEFAULT_CHARSET), 0, 0, 0, 0, face.as_ptr());
        let before = SelectObject(dc, font);
        GetGlyphIndicesW(dc, symbols.as_ptr(), symbols.len() as i32, found.as_mut_ptr(), GGI_MARK_NONEXISTING_GLYPHS);
        SelectObject(dc, before);
        DeleteObject(font);
        DeleteDC(dc);
    }
    found.iter().all(|g| *g != 0xffff)
}

/// `_open [--no-programs | --edit] <path>`: with the app the desktop uses for it. Programs and scripts are shown in their
/// folder instead, or with `--no-programs` not at all: then it says "a program" and the caller shows it itself. With `--edit`
/// a script opens in the desktop's text editor, where it is read and not run; other programs say "a program" too.
pub fn open(args: &[String]) -> Result<u8> {
    let edit = args.first().is_some_and(|a| a == "--edit");
    let no_programs = edit || args.first().is_some_and(|a| a == "--no-programs");
    let args = if no_programs { &args[1..] } else { args };
    let path = Path::new(args.first().ok_or("usage: _open [--no-programs | --edit] <path>")?);
    let mut path = std::path::absolute(path).map_err(|e| e.to_string())?;
    if cfg!(target_os = "macos") {
        path = path.canonicalize().unwrap_or(path); // a link to a program has another ending
    }
    if !has_desktop() {
        return Err("no desktop here (SSH)".into());
    }
    let meta = path.metadata().map_err(|_| format!("not found: {}", path.display()))?;
    #[cfg(unix)]
    let executable = std::os::unix::fs::PermissionsExt::mode(&meta.permissions()) & 0o111 != 0;
    #[cfg(not(unix))]
    let executable = false;
    let program = runs(&path, meta.is_dir(), executable);
    if program && edit && meta.is_file() && is_text(&path) {
        return edit_text(&path);
    }
    if program && no_programs {
        return Err("a program".into());
    }
    let shown = if program { path.parent().unwrap_or(&path) } else { &path };
    #[cfg(target_os = "linux")]
    if shown.is_dir() && dolphin_tab(shown) {
        return Ok(0);
    }
    let opener = if cfg!(windows) {
        "explorer.exe"
    } else if cfg!(target_os = "macos") {
        "/usr/bin/open"
    } else {
        "xdg-open"
    };
    detach(Command::new(opener).arg(shown))?;
    Ok(0)
}

/// Text, by its beginning: no zero byte, and UTF-8 where it isn't cut off
fn is_text(path: &Path) -> bool {
    use std::io::Read;
    let mut head = Vec::new();
    let read = std::fs::File::open(path).and_then(|f| f.take(8192).read_to_end(&mut head));
    read.is_ok() && !head.contains(&0) && std::str::from_utf8(&head).map_or_else(|e| e.error_len().is_none(), |_| true)
}

/// A script in the desktop's text editor: the app it opens plain text with
fn edit_text(path: &Path) -> Result<u8> {
    if cfg!(windows) {
        detach(Command::new("notepad.exe").arg(path))?;
    } else if cfg!(target_os = "macos") {
        detach(Command::new("/usr/bin/open").arg("-t").arg(path))?;
    } else {
        let mut cmd = text_editor(path).ok_or("no app for text on this desktop")?;
        detach(&mut cmd)?;
    }
    Ok(0)
}

/// What `xdg-mime` names as the app for text/plain, started the way its .desktop file says
#[cfg(not(any(windows, target_os = "macos")))]
fn text_editor(path: &Path) -> Option<Command> {
    let out = Command::new("xdg-mime").args(["query", "default", "text/plain"]).output().ok()?;
    let desktop = String::from_utf8_lossy(&out.stdout).trim().to_owned();
    if desktop.is_empty() || desktop.contains(['/', '\\']) {
        return None;
    }
    let home = home().ok().map(|h| h.join(".local/share"));
    let data = env::var_os("XDG_DATA_HOME").map(PathBuf::from).or(home);
    let dirs = env::var("XDG_DATA_DIRS").unwrap_or_else(|_| "/usr/local/share:/usr/share".into());
    let text = data
        .into_iter()
        .chain(dirs.split(':').filter(|d| !d.is_empty()).map(PathBuf::from))
        .find_map(|d| std::fs::read_to_string(d.join("applications").join(&desktop)).ok())?;
    let exec = desktop_exec(&text)?;
    let mut words = exec_words(&exec, path);
    if words.is_empty() {
        return None;
    }
    let mut cmd = Command::new(words.remove(0));
    cmd.args(words);
    Some(cmd)
}

#[cfg(any(windows, target_os = "macos"))]
fn text_editor(_: &Path) -> Option<Command> {
    None
}

/// The Exec line of the [Desktop Entry] group
#[cfg(any(not(any(windows, target_os = "macos")), test))]
fn desktop_exec(text: &str) -> Option<String> {
    let mut entry = false;
    for line in text.lines().map(str::trim) {
        if line.starts_with('[') {
            entry = line == "[Desktop Entry]";
        } else if entry && let Some(exec) = line.strip_prefix("Exec=") {
            return Some(exec.to_owned());
        }
    }
    None
}

/// The words of an Exec line, quotes taken off, the file in place of %f %F %u %U and without the other field codes. With none
/// of those the file comes last.
#[cfg(any(not(any(windows, target_os = "macos")), test))]
fn exec_words(exec: &str, path: &Path) -> Vec<String> {
    let (mut words, mut word, mut quoted, mut any) = (Vec::new(), String::new(), false, false);
    let mut chars = exec.chars().peekable();
    let mut placed = false;
    while let Some(c) = chars.next() {
        match c {
            '"' => {
                quoted = !quoted;
                any = true;
            }
            '\\' if quoted => word.extend(chars.next()),
            '%' => match chars.next() {
                Some('f' | 'F' | 'u' | 'U') => {
                    word += &path.to_string_lossy();
                    placed = true;
                    any = true;
                }
                Some('%') => word.push('%'),
                _ => {}
            },
            c if c.is_whitespace() && !quoted => {
                if any || !word.is_empty() {
                    words.push(std::mem::take(&mut word));
                }
                any = false;
            }
            c => word.push(c),
        }
    }
    if any || !word.is_empty() {
        words.push(word);
    }
    words.retain(|w| !w.is_empty());
    if !placed {
        words.push(path.to_string_lossy().into_owned());
    }
    words
}

/// A folder goes into a new tab of the Dolphin window that is open already, and that window comes to the front. Only when
/// Dolphin is the file manager and has a window; otherwise the caller opens a new one.
#[cfg(target_os = "linux")]
fn dolphin_tab(folder: &Path) -> bool {
    let busctl =
        |args: &[&str]| Command::new("busctl").arg("--user").args(args).stderr(Stdio::null()).output().ok().filter(|o| o.status.success());
    let default = Command::new("xdg-mime").args(["query", "default", "inode/directory"]).output();
    if !default.is_ok_and(|o| String::from_utf8_lossy(&o.stdout).contains("dolphin")) {
        return false;
    }
    let Some(names) = busctl(&["list", "--no-legend", "--acquired"]) else {
        return false;
    };
    let names = String::from_utf8_lossy(&names.stdout).into_owned();
    // `dolphin --daemon` has no window; a Dolphin with one answers on /dolphin/Dolphin_1
    let window = names
        .split_whitespace()
        .filter(|n| n.starts_with("org.kde.dolphin-"))
        .find(|name| busctl(&["call", name, "/dolphin/Dolphin_1", "org.kde.dolphin.MainWindow", "isActiveWindow"]).is_some());
    let Some(name) = window else {
        return false;
    };
    let url = format!("file://{}", folder.display());
    if busctl(&["call", name, "/dolphin/Dolphin_1", "org.kde.dolphin.MainWindow", "openDirectories", "asb", "1", &url, "false"]).is_none() {
        return false;
    }
    // Wayland lets no program take the front itself. KWin can give it, with a script of one line.
    let pid = name.trim_start_matches("org.kde.dolphin-");
    if pid.parse::<u32>().is_ok() {
        let script = env::temp_dir().join(format!("nominal-raise-{}.js", std::process::id()));
        let js = format!(
            "for (const w of workspace.windowList()) {{ if (w.pid === {pid} && w.normalWindow) {{ w.minimized = false; workspace.activeWindow = w; break; }} }}"
        );
        if std::fs::write(&script, js).is_ok() {
            let plugin = format!("nominal-raise-{}", std::process::id());
            let loaded = busctl(&[
                "call",
                "org.kde.KWin",
                "/Scripting",
                "org.kde.kwin.Scripting",
                "loadScript",
                "ss",
                &script.to_string_lossy(),
                &plugin,
            ]);
            if let Some(id) = loaded.and_then(|o| String::from_utf8_lossy(&o.stdout).split_whitespace().nth(1).map(str::to_owned)) {
                busctl(&["call", "org.kde.KWin", &format!("/Scripting/Script{id}"), "org.kde.kwin.Script", "run"]);
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
            busctl(&["call", "org.kde.KWin", "/Scripting", "org.kde.kwin.Scripting", "unloadScript", "s", &plugin]);
            let _ = std::fs::remove_file(&script);
        }
    }
    true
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

#[cfg(test)]
mod tests {

    #[test]
    fn a_script_opens_in_the_text_editor_its_desktop_file_names() {
        let entry = "[Desktop Entry]\nName=Kate\nExec=kate -b %U\n[Desktop Action new]\nExec=kate -n\n";
        assert_eq!(super::desktop_exec(entry).as_deref(), Some("kate -b %U"));
        let f = Path::new("/w/my file.py");
        assert_eq!(super::exec_words("kate -b %U", f), ["kate", "-b", "/w/my file.py"]);
        assert_eq!(super::exec_words("gedit", f), ["gedit", "/w/my file.py"]);
        assert_eq!(super::exec_words("\"/opt/my editor/ed\" --x %i %f", f), ["/opt/my editor/ed", "--x", "/w/my file.py"]);
        assert_eq!(super::exec_words("ed 100%% %F", f), ["ed", "100%", "/w/my file.py"]);
    }

    use std::path::Path;

    #[test]
    fn knows_the_terminals_that_draw() {
        let path = |v: &str| format!(r"C:\Program Files\WindowsApps\Microsoft.WindowsTerminal{v}_x64__8wekyb3d8bbwe\WindowsTerminal.exe");
        assert!(super::terminal_draws(&path("_1.25.3521.0")) && super::terminal_draws(&path("Preview_1.22.1.0")));
        assert!(!super::terminal_draws(&path("_1.21.3231.0")) && !super::terminal_draws(r"C:\tools\WindowsTerminal.exe"));
    }

    #[cfg(windows)]
    #[test]
    fn knows_the_fonts_with_symbols() {
        assert!(!super::has_symbols(&super::wide("Consolas")) && !super::has_symbols(&super::wide("No Such Font")));
    }

    #[test]
    fn programs_are_not_opened() {
        let runs = |p, folder, executable| super::runs(Path::new(p), folder, executable);
        assert!(runs("/x/setup.EXE", false, false) && runs("/x/a.command", false, false) && runs("/x/tool", false, true));
        assert!(!runs("/x/notes.txt", false, false) && !runs("/x/folder", true, true));
        assert_eq!(runs("/x/Some.app", true, true), cfg!(target_os = "macos"));
    }
}
