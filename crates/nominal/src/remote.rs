//! `nominal remote`: every running nominal opens a pipe (maki's side), and `serve` joins them all into one stream of JSON lines on
//! stdin and stdout, which the phone app reads over SSH. docs/REMOTE.md says which lines there are. The key and the name of a pipe
//! stay in here: they are in no output and no error.

use crate::{Result, launch, sys};
use serde::Deserialize;
use serde::de::IgnoredAny;
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::io::{ErrorKind, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, mpsc};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const PROTO: u32 = 1;
/// The longest line in either direction
const LONGEST: usize = 4 << 20;
const SCAN: Duration = Duration::from_millis(400);
/// A terminal says hello this soon, or it is asked again later
const HELLO: Duration = Duration::from_secs(3);
/// A terminal that takes nothing for this long is hung
const STUCK: Duration = Duration::from_secs(5);
/// A file whose pipe isn't there for this long is left over from a process number that is in use again
const LEFT_OVER: Duration = Duration::from_secs(10);
/// What may wait for one terminal
const WAITING: usize = 3 * LONGEST;
const SPAWN_ANSWER: Duration = Duration::from_secs(5);
const WINDOW_OPENS: Duration = Duration::from_secs(15);
const FOLDERS: usize = 30;
/// Ids of the requests `serve` makes itself
const OWN_IDS: u64 = 1 << 50;

pub fn run(args: &[String]) -> Result<u8> {
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        [] | ["status"] => list(),
        ["serve"] => serve(),
        ["on"] => switch(true),
        ["off"] => switch(false),
        _ => Err("usage: nominal remote [serve | on | off]".into()),
    }
}

fn folder() -> Result<PathBuf> {
    Ok(sys::home()?.join(".nominal").join("remote"))
}

fn switched_off(dir: &Path) -> bool {
    dir.join("off").exists()
}

fn switch(on: bool) -> Result<u8> {
    let dir = folder()?;
    let file = dir.join("off");
    let done = if on {
        match std::fs::remove_file(&file) {
            Err(e) if e.kind() != ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        }
    } else {
        private_folder(&dir).and_then(|()| std::fs::write(&file, ""))
    };
    done.map_err(|e| format!("{}: {e}", file.display()))?;
    println!("{}", if on { "Remote is on." } else { "Remote is off. Running terminals close their channel within a few seconds." });
    Ok(0)
}

fn private_folder(dir: &Path) -> std::io::Result<()> {
    let mut b = std::fs::DirBuilder::new();
    b.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
    b.create(dir)
}

// ---- The files of the terminals

#[derive(Deserialize, Clone, PartialEq)]
struct Info {
    proto: u32,
    pid: u32,
    pipe: String,
    key: String,
    #[serde(default)]
    cwd: String,
    #[serde(default)]
    started: u64,
    #[serde(default)]
    version: String,
}

impl Info {
    /// `<pid>.json`, as far as it makes sense
    fn parse(pid: u32, text: &[u8]) -> Option<Self> {
        let info: Self = serde_json::from_slice(text).ok()?;
        // Nothing but a pipe is ever opened and sent the key
        let pipe = !cfg!(windows) || info.pipe.starts_with(r"\\.\pipe\");
        (info.pid == pid && info.proto == PROTO && pipe).then_some(info)
    }

    /// What the phone learns about a terminal
    fn line(&self) -> Vec<u8> {
        line(&json!({"t": "inst", "inst": self.pid, "on": true, "proto": self.proto, "pid": self.pid, "cwd": self.cwd,
            "started": self.started, "version": self.version}))
    }
}

fn number(path: &Path) -> Option<u32> {
    (path.extension()? == "json").then(|| path.file_stem()?.to_str()?.parse().ok())?
}

/// The terminals that are there. Files of processes that are gone are removed.
fn scan(dir: &Path) -> HashMap<u32, Info> {
    let mut out = HashMap::new();
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let path = entry.path();
        let Some(pid) = number(&path) else { continue };
        if !alive(pid) {
            let _ = std::fs::remove_file(&path);
            continue;
        }
        let mut text = Vec::new();
        let read = std::fs::File::open(&path).and_then(|f| f.take(64 << 10).read_to_end(&mut text));
        if let Some(info) = read.ok().and_then(|_| Info::parse(pid, &text)) {
            out.insert(pid, info);
        }
    }
    out
}

#[cfg(windows)]
fn alive(pid: u32) -> bool {
    use windows_sys::Win32::Foundation::{CloseHandle, ERROR_ACCESS_DENIED, GetLastError, STILL_ACTIVE};
    use windows_sys::Win32::System::Threading::{GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
    // SAFETY: plain calls; the handle is closed
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return GetLastError() == ERROR_ACCESS_DENIED;
        }
        let mut code = 0;
        let known = GetExitCodeProcess(process, &mut code) != 0;
        CloseHandle(process);
        !known || code == STILL_ACTIVE as u32
    }
}

#[cfg(unix)]
fn alive(pid: u32) -> bool {
    unsafe extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }
    // SAFETY: signal 0 only asks. 0 and negative numbers would mean groups of processes.
    i32::try_from(pid).is_ok_and(|p| p > 0 && (unsafe { kill(p, 0) } == 0 || std::io::Error::last_os_error().raw_os_error() == Some(1)))
}

// ---- The client side of the pipe

/// A named pipe read by one thread while another writes to it. A handle for that has to be opened "overlapped": on an ordinary
/// one Windows makes the write wait for the read.
#[cfg(windows)]
struct Conn {
    pipe: std::fs::File,
    stop: std::os::windows::io::OwnedHandle,
    read_done: std::os::windows::io::OwnedHandle,
    write_done: std::os::windows::io::OwnedHandle,
}

#[cfg(windows)]
impl Conn {
    fn connect(name: &str) -> std::io::Result<Self> {
        use std::os::windows::fs::OpenOptionsExt;
        use std::os::windows::io::{FromRawHandle, OwnedHandle};
        use windows_sys::Win32::Storage::FileSystem::{FILE_FLAG_OVERLAPPED, SECURITY_IDENTIFICATION};
        use windows_sys::Win32::System::Threading::CreateEventW;
        let pipe = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(FILE_FLAG_OVERLAPPED)
            .security_qos_flags(SECURITY_IDENTIFICATION) // the other side may not act as us
            .open(name)?;
        let event = || {
            // SAFETY: a new event that resets by hand, owned by what is returned
            let h = unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) };
            if h.is_null() { Err(std::io::Error::last_os_error()) } else { Ok(unsafe { OwnedHandle::from_raw_handle(h as _) }) }
        };
        Ok(Self { pipe, stop: event()?, read_done: event()?, write_done: event()? })
    }

    /// One read or write, given up after `wait` or when the connection is closed
    fn finish(
        &self,
        done: &std::os::windows::io::OwnedHandle,
        wait: Option<Duration>,
        start: impl FnOnce(windows_sys::Win32::Foundation::HANDLE, *mut windows_sys::Win32::System::IO::OVERLAPPED) -> i32,
    ) -> std::io::Result<usize> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Foundation::{ERROR_IO_PENDING, GetLastError, WAIT_OBJECT_0};
        use windows_sys::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
        use windows_sys::Win32::System::Threading::{INFINITE, WaitForMultipleObjects};
        let pipe = self.pipe.as_raw_handle() as _;
        let events = [done.as_raw_handle() as _, self.stop.as_raw_handle() as _];
        // SAFETY: `overlapped` and the buffer behind `start` live until the operation is over: GetOverlappedResult waits for that,
        // also after it was cancelled. The handles are open as long as `self`.
        unsafe {
            let mut overlapped = OVERLAPPED { hEvent: events[0], ..std::mem::zeroed() };
            if start(pipe, &mut overlapped) == 0 && GetLastError() != ERROR_IO_PENDING {
                return Err(std::io::Error::last_os_error());
            }
            let ms = wait.map_or(INFINITE, |w| w.as_millis().min(u128::from(INFINITE - 1)) as u32);
            if WaitForMultipleObjects(2, events.as_ptr(), 0, ms) != WAIT_OBJECT_0 {
                CancelIoEx(pipe, &overlapped);
            }
            let mut n = 0;
            if GetOverlappedResult(pipe, &overlapped, &mut n, 1) == 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(n as usize)
        }
    }

    fn read(&self, buf: &mut [u8], wait: Option<Duration>) -> std::io::Result<usize> {
        use windows_sys::Win32::Storage::FileSystem::ReadFile;
        let (to, len) = (buf.as_mut_ptr(), buf.len() as u32);
        // SAFETY: see `finish`
        self.finish(&self.read_done, wait, |pipe, o| unsafe { ReadFile(pipe, to, len, std::ptr::null_mut(), o) })
    }

    fn write_all(&self, mut data: &[u8]) -> std::io::Result<()> {
        use windows_sys::Win32::Storage::FileSystem::WriteFile;
        while !data.is_empty() {
            // In pieces, so that a slow reader has the time again for each
            let piece = &data[..data.len().min(64 << 10)];
            // SAFETY: see `finish`
            let n = self.finish(&self.write_done, Some(STUCK), |pipe, o| unsafe {
                WriteFile(pipe, piece.as_ptr(), piece.len() as u32, std::ptr::null_mut(), o)
            })?;
            if n == 0 {
                return Err(ErrorKind::WriteZero.into());
            }
            data = &data[n..];
        }
        Ok(())
    }

    fn close(&self) {
        use std::os::windows::io::AsRawHandle;
        // SAFETY: the event is open as long as `self`
        unsafe { windows_sys::Win32::System::Threading::SetEvent(self.stop.as_raw_handle() as _) };
    }
}

#[cfg(unix)]
struct Conn(std::os::unix::net::UnixStream);

#[cfg(unix)]
impl Conn {
    fn connect(name: &str) -> std::io::Result<Self> {
        let s = std::os::unix::net::UnixStream::connect(name)?;
        s.set_write_timeout(Some(STUCK))?;
        Ok(Self(s))
    }
    fn read(&self, buf: &mut [u8], wait: Option<Duration>) -> std::io::Result<usize> {
        self.0.set_read_timeout(wait)?;
        (&self.0).read(buf)
    }
    fn write_all(&self, data: &[u8]) -> std::io::Result<()> {
        (&self.0).write_all(data)
    }
    fn close(&self) {
        let _ = self.0.shutdown(std::net::Shutdown::Both);
    }
}

// ---- Lines

/// Cuts a stream into lines. One that is longer than allowed is left out, as a whole.
#[derive(Default)]
struct Lines {
    held: Vec<u8>,
    skipping: bool,
}

impl Lines {
    /// How many lines were too long
    fn feed(&mut self, mut data: &[u8], mut each: impl FnMut(&[u8])) -> usize {
        let mut dropped = 0;
        while let Some(end) = data.iter().position(|b| *b == b'\n') {
            let (part, rest) = data.split_at(end);
            data = &rest[1..];
            if std::mem::take(&mut self.skipping) {
                continue;
            }
            if self.held.len() + part.len() > LONGEST {
                dropped += 1;
            } else if self.held.is_empty() {
                each(part);
            } else {
                self.held.extend_from_slice(part);
                each(&self.held);
            }
            self.held.clear();
            // Don't keep the room of one big picture for good
            self.held.shrink_to(256 << 10);
        }
        if !self.skipping {
            if self.held.len() + data.len() > LONGEST {
                (self.held, self.skipping) = (Vec::new(), true);
                dropped += 1;
            } else {
                self.held.extend_from_slice(data);
            }
        }
        dropped
    }
}

/// The line with `"inst":pid` added, if it is a JSON object. It is checked but not read into values.
fn tag(line: &[u8], pid: u32, out: &mut Vec<u8>) -> bool {
    let Ok(text) = std::str::from_utf8(line) else { return false };
    let text = text.trim();
    if !text.starts_with('{') || serde_json::from_str::<IgnoredAny>(text).is_err() {
        return false;
    }
    // At the end: there it wins over a field of the same name
    let body = text[..text.len() - 1].trim_end();
    out.extend_from_slice(body.as_bytes());
    if body.len() > 1 {
        out.push(b',');
    }
    let _ = writeln!(out, "\"inst\":{pid}}}");
    true
}

fn line(v: &Value) -> Vec<u8> {
    let mut out = v.to_string().into_bytes();
    out.push(b'\n');
    out
}

fn say(data: &[u8]) {
    let mut out = std::io::stdout().lock();
    if out.write_all(data).and_then(|()| out.flush()).is_err() {
        std::process::exit(0); // nobody listens any more
    }
}

/// The answer to a request
fn answer(id: &Value, inst: Option<u32>, result: Result<Option<Value>>) {
    let mut re = Map::new();
    re.insert("t".into(), "re".into());
    re.insert("id".into(), id.clone());
    re.insert("ok".into(), result.is_ok().into());
    match result {
        Ok(Some(data)) => drop(re.insert("data".into(), data)),
        Ok(None) => {}
        Err(e) => drop(re.insert("error".into(), e.into())),
    }
    if let Some(inst) = inst {
        re.insert("inst".into(), inst.into());
    }
    say(&line(&Value::Object(re)));
}

// ---- One terminal

/// Lines on their way to one terminal, and their size
type Queue = (mpsc::SyncSender<Vec<u8>>, Arc<AtomicUsize>);

struct Term {
    pid: u32,
    info: Mutex<Info>,
    gone: AtomicBool,
    conn: Mutex<Option<Arc<Conn>>>,
    queue: Mutex<Option<Queue>>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Term {
    fn new(info: Info) -> Self {
        Self { pid: info.pid, info: Mutex::new(info), gone: false.into(), conn: Mutex::default(), queue: Mutex::default() }
    }

    fn close(&self) {
        if let Some(c) = &*lock(&self.conn) {
            c.close();
        }
    }

    /// Never waits
    fn send(&self, mut data: Vec<u8>) -> bool {
        data.push(b'\n');
        let queue = lock(&self.queue);
        let Some((send, size)) = &*queue else { return false };
        let len = data.len();
        if size.load(Ordering::Relaxed) + len > WAITING {
            return false;
        }
        size.fetch_add(len, Ordering::Relaxed);
        let sent = send.try_send(data).is_ok();
        if !sent {
            size.fetch_sub(len, Ordering::Relaxed);
        }
        sent
    }
}

/// A request `serve` made to a terminal
struct Asked {
    pid: u32,
    to: mpsc::Sender<bool>,
}

#[derive(Default)]
struct Hub {
    dir: PathBuf,
    terms: Mutex<HashMap<u32, Arc<Term>>>,
    asked: Mutex<HashMap<u64, Asked>>,
    ids: AtomicU64,
    /// stdin is closed
    ending: AtomicBool,
    /// Held while something is being started that has to be tidied up
    starting: Mutex<()>,
}

#[derive(Deserialize)]
struct Re {
    t: String,
    id: u64,
    ok: bool,
}

impl Hub {
    /// Whether this line answers a request of our own, which the phone doesn't see
    fn ours(&self, pid: u32, data: &[u8]) -> bool {
        let mut asked = lock(&self.asked);
        if asked.is_empty() || data.len() > 64 << 10 {
            return false;
        }
        let Ok(re) = serde_json::from_slice::<Re>(data) else { return false };
        if re.t != "re" || asked.get(&re.id).is_none_or(|a| a.pid != pid) {
            return false;
        }
        if let Some(a) = asked.remove(&re.id) {
            let _ = a.to.send(re.ok);
        }
        true
    }

    /// Connects to a terminal, again and again, until its file is gone
    fn follow(&self, term: &Arc<Term>) {
        let mut pause = Duration::from_millis(100);
        let mut missing: Option<Instant> = None;
        while !term.gone.load(Ordering::SeqCst) {
            let info = lock(&term.info).clone();
            match Conn::connect(&info.pipe) {
                Ok(conn) => {
                    missing = None;
                    if self.talk(term, Arc::new(conn), &info) {
                        pause = Duration::from_millis(100);
                    }
                }
                Err(e) if matches!(e.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused) => {
                    if missing.get_or_insert_with(Instant::now).elapsed() > LEFT_OVER {
                        let _ = std::fs::remove_file(self.dir.join(format!("{}.json", term.pid)));
                    }
                }
                Err(_) => missing = None,
            }
            let until = Instant::now() + pause;
            while Instant::now() < until && !term.gone.load(Ordering::SeqCst) {
                std::thread::sleep(Duration::from_millis(50));
            }
            pause = (pause * 2).min(Duration::from_secs(2));
        }
    }

    /// One connection from the hello to its end. True: the terminal answered.
    fn talk(&self, term: &Arc<Term>, conn: Arc<Conn>, info: &Info) -> bool {
        {
            let mut held = lock(&term.conn);
            if term.gone.load(Ordering::SeqCst) || *lock(&term.info) != *info {
                return false;
            }
            *held = Some(conn.clone());
        }
        let mut on = false;
        let mut hello = json!({"hello": PROTO, "key": info.key}).to_string();
        hello.push('\n');
        if conn.write_all(hello.as_bytes()).is_ok() {
            let deadline = Instant::now() + HELLO;
            let mut lines = Lines::default();
            let mut buf = vec![0; 64 << 10];
            let mut out = Vec::new();
            loop {
                let wait = (!on).then(|| deadline.saturating_duration_since(Instant::now()));
                if wait == Some(Duration::ZERO) {
                    break;
                }
                let n = match conn.read(&mut buf, wait) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                out.clear();
                lines.feed(&buf[..n], |l| {
                    if !self.ours(term.pid, l) {
                        tag(l, term.pid, &mut out);
                    }
                });
                if out.is_empty() {
                    continue;
                }
                if !on {
                    on = true;
                    self.open_queue(term, &conn);
                    let info = lock(&term.info).line();
                    say(&info);
                }
                say(&out);
                if out.capacity() > 1 << 20 {
                    out = Vec::new();
                }
            }
        }
        conn.close();
        *lock(&term.queue) = None;
        *lock(&term.conn) = None;
        // Who waits for an answer from here gets none
        lock(&self.asked).retain(|_, a| a.pid != term.pid);
        if on {
            say(&line(&json!({"t": "inst", "inst": term.pid, "on": false})));
        }
        on
    }

    fn open_queue(&self, term: &Term, conn: &Arc<Conn>) {
        let (send, lines) = mpsc::sync_channel::<Vec<u8>>(256);
        let size = Arc::new(AtomicUsize::new(0));
        *lock(&term.queue) = Some((send, size.clone()));
        let conn = conn.clone();
        std::thread::spawn(move || {
            for data in lines {
                if conn.write_all(&data).is_err() {
                    conn.close(); // hung or gone: connect anew
                    break;
                }
                size.fetch_sub(data.len(), Ordering::Relaxed);
            }
        });
    }

    /// Keeps the list of terminals as the folder has it
    fn watch(self: Arc<Self>, mut on: bool) {
        loop {
            let now_on = !switched_off(&self.dir);
            if now_on != on {
                on = now_on;
                say(&serve_line(on));
            }
            let found = if on { scan(&self.dir) } else { HashMap::new() };
            // Said after the list is free again: a slow reader must not hold up what comes in
            let mut news = Vec::new();
            let mut terms = lock(&self.terms);
            terms.retain(|pid, term| {
                let stays = found.contains_key(pid);
                if !stays {
                    term.gone.store(true, Ordering::SeqCst);
                    term.close();
                }
                stays
            });
            for (pid, info) in found {
                if let Some(term) = terms.get(&pid) {
                    let mut held = lock(&term.info);
                    if *held != info {
                        let reconnect = (&held.pipe, &held.key) != (&info.pipe, &info.key);
                        *held = info;
                        let changed = held.line();
                        drop(held);
                        if reconnect {
                            term.close();
                        } else if lock(&term.queue).is_some() {
                            news.extend(changed);
                        }
                    }
                    continue;
                }
                let term = Arc::new(Term::new(info));
                terms.insert(pid, term.clone());
                let hub = self.clone();
                std::thread::spawn(move || hub.follow(&term));
            }
            drop(terms);
            if !news.is_empty() {
                say(&news);
            }
            std::thread::sleep(SCAN);
        }
    }

    // ---- What the phone asks for

    fn request(self: &Arc<Self>, data: &[u8]) {
        #[derive(Deserialize)]
        struct Request {
            inst: Option<u32>,
            #[serde(default)]
            id: Value,
            #[serde(default, rename = "do")]
            what: Value,
            #[serde(default)]
            cwd: Value,
        }
        let Ok(r) = serde_json::from_slice::<Request>(data) else { return };
        if let Some(pid) = r.inst {
            let term = lock(&self.terms).get(&pid).cloned();
            match term {
                Some(t) if t.send(data.to_vec()) => {}
                Some(_) => answer(&r.id, r.inst, Err("that terminal doesn't answer".into())),
                None => answer(&r.id, r.inst, Err("that terminal is gone".into())),
            }
            return;
        }
        let what = r.what.as_str().unwrap_or("");
        if !matches!(what, "spawn" | "recent") {
            return answer(&r.id, None, Err("this needs the number of a terminal (inst)".into()));
        }
        if switched_off(&self.dir) {
            return answer(&r.id, None, Err("nominal remote is off on the PC".into()));
        }
        let hub = self.clone();
        let (spawn, id) = (what == "spawn", r.id);
        let cwd = r.cwd.as_str().map(str::to_owned);
        // Both may take a moment, and the lines after them must not wait
        std::thread::spawn(move || {
            let result = if spawn { hub.spawn(cwd.as_deref()).map(|()| None) } else { Ok(Some(json!(hub.recent()))) };
            answer(&id, None, result);
        });
    }

    fn recent(&self) -> Vec<String> {
        let running: Vec<String> = lock(&self.terms).values().map(|t| lock(&t.info).cwd.clone()).collect();
        recent(&session_folders(), running)
    }

    fn spawn(&self, cwd: Option<&str>) -> Result<()> {
        let cwd = cwd.ok_or("which folder?")?;
        let dir = Path::new(cwd);
        if !dir.is_absolute() || !dir.is_dir() {
            return Err(format!("folder not found: {cwd}"));
        }
        // A running nominal can open the window itself, if it is on the desktop
        let terms: Vec<_> = lock(&self.terms).values().filter(|t| on_desktop(t.pid)).cloned().collect();
        for term in terms {
            let id = OWN_IDS + self.ids.fetch_add(1, Ordering::Relaxed);
            let (to, ok) = mpsc::channel();
            lock(&self.asked).insert(id, Asked { pid: term.pid, to });
            let sent = term.send(json!({"id": id, "do": "spawn", "cwd": cwd}).to_string().into_bytes());
            let ok = sent.then(|| ok.recv_timeout(SPAWN_ANSWER));
            lock(&self.asked).remove(&id);
            if let Some(Ok(true)) = ok {
                return Ok(());
            }
        }
        let _starting = lock(&self.starting);
        open_window(&self.dir, cwd, &self.ending)
    }
}

fn serve_line(on: bool) -> Vec<u8> {
    line(&json!({"t": "serve", "proto": PROTO, "version": env!("CARGO_PKG_VERSION"), "on": on}))
}

fn serve() -> Result<u8> {
    keep_streams();
    let hub = Arc::new(Hub { dir: folder()?, ..Hub::default() });
    let on = !switched_off(&hub.dir);
    say(&serve_line(on));
    let watcher = hub.clone();
    std::thread::spawn(move || watcher.watch(on));
    let mut stdin = std::io::stdin().lock();
    let mut lines = Lines::default();
    let mut buf = vec![0; 64 << 10];
    loop {
        let n = match stdin.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => break,
        };
        for _ in 0..lines.feed(&buf[..n], |l| hub.request(l)) {
            answer(&Value::Null, None, Err("a line over 4 MB was dropped".into()));
        }
    }
    hub.ending.store(true, Ordering::SeqCst);
    let _tidied = lock(&hub.starting);
    // Ends the threads too
    std::process::exit(0)
}

/// A program started from here doesn't get our streams: it would keep the SSH channel open
fn keep_streams() {
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Foundation::{HANDLE_FLAG_INHERIT, SetHandleInformation};
        for h in [std::io::stdin().as_raw_handle(), std::io::stdout().as_raw_handle(), std::io::stderr().as_raw_handle()] {
            // SAFETY: the standard handles stay open
            unsafe { SetHandleInformation(h as _, HANDLE_FLAG_INHERIT, 0) };
        }
    }
}

// ---- Folders used lately

/// Where maki keeps its chats
fn session_folders() -> Vec<PathBuf> {
    let mut out = Vec::new();
    if cfg!(windows) {
        out.extend(sys::maki_config().map(|d| d.join("sessions")));
    } else {
        let state = std::env::var_os("XDG_STATE_HOME").map(PathBuf::from).filter(|p| p.is_absolute());
        out.extend(state.or_else(|| sys::home().ok().map(|h| h.join(".local/state"))).map(|d| d.join("maki/sessions")));
    }
    out.extend(sys::home().ok().map(|h| h.join(".maki/sessions")));
    out
}

/// The folders of the running terminals, then those of the chats, the latest first. maki notes the last chat of every folder in
/// `cwd_latest.json`, and the time of that file says when it was. No chat is read.
fn recent(sessions: &[PathBuf], running: Vec<String>) -> Vec<String> {
    let mut past: Vec<(SystemTime, String)> = Vec::new();
    for dir in sessions {
        let index = std::fs::read(dir.join("cwd_latest.json")).ok();
        let index: HashMap<String, String> = index.and_then(|t| serde_json::from_slice(&t).ok()).unwrap_or_default();
        for (cwd, id) in index {
            let time = std::fs::metadata(dir.join(format!("{id}.jsonl"))).and_then(|m| m.modified());
            past.push((time.unwrap_or(UNIX_EPOCH), cwd));
        }
    }
    past.sort_by(|a, b| b.cmp(a));
    let mut out: Vec<String> = Vec::new();
    for cwd in running.into_iter().chain(past.into_iter().map(|(_, c)| c)) {
        if out.len() < FOLDERS && !out.contains(&cwd) && Path::new(&cwd).is_absolute() && Path::new(&cwd).is_dir() {
            out.push(cwd);
        }
    }
    out
}

// ---- A new window on the desktop

/// Over SSH, Windows runs programs where nobody sees them (session 0)
#[cfg(windows)]
fn on_desktop(pid: u32) -> bool {
    let mut session = 0;
    // SAFETY: `session` outlives the call
    unsafe { windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId(pid, &mut session) != 0 && session != 0 }
}

#[cfg(not(windows))]
fn on_desktop(_: u32) -> bool {
    true
}

fn random() -> u64 {
    use std::hash::{BuildHasher, Hasher};
    std::collections::hash_map::RandomState::new().build_hasher().finish()
}

fn quiet(cmd: &mut Command) -> bool {
    sys::no_window(cmd);
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status().is_ok_and(|s| s.success())
}

/// The folder goes into a file, so that it is never part of a command line. `_window <file>` reads it, on the desktop, and writes
/// next to it how that went.
fn open_window(dir: &Path, cwd: &str, ending: &AtomicBool) -> Result<()> {
    private_folder(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let name = format!("spawn-{:016x}", random());
    let request = dir.join(format!("{name}.req"));
    // For the tests: everything but the window itself
    let dry = std::env::var_os("NOMINAL_REMOTE_DRY").is_some();
    std::fs::write(&request, json!({"cwd": cwd, "dry": dry}).to_string()).map_err(|e| format!("{}: {e}", request.display()))?;
    let done = request.with_extension("done");
    let result = start_on_desktop(&name, &request).and_then(|()| {
        let end = Instant::now() + WINDOW_OPENS;
        while Instant::now() < end && !ending.load(Ordering::SeqCst) {
            // Written under another name first, so it is whole
            if let Ok(error) = std::fs::read_to_string(&done) {
                return if error.is_empty() { Ok(()) } else { Err(error) };
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        Err("no window opened. Is somebody logged in on the PC?".into())
    });
    stop_starting(&name);
    let _ = std::fs::remove_file(&request);
    let _ = std::fs::remove_file(&done);
    result
}

/// `_window <file>`
pub fn window(args: &[String]) -> Result<u8> {
    #[derive(Deserialize)]
    struct Request {
        cwd: PathBuf,
        dry: bool,
    }
    let [file] = args else { return Err("usage: _window <file>".into()) };
    let file = Path::new(file);
    let request: Request = std::fs::read(file).ok().and_then(|t| serde_json::from_slice(&t).ok()).ok_or("no request")?;
    let result = if request.dry { Ok(0) } else { launch::pop(Some(request.cwd)) };
    let part = file.with_extension("part");
    std::fs::write(&part, result.as_ref().err().map_or("", String::as_str))
        .and_then(|()| std::fs::rename(&part, file.with_extension("done")))
        .map_err(|e| e.to_string())?;
    result
}

/// In the session of the desktop this is just a call. From outside (SSH) a task of the Task Scheduler that runs once, as the user
/// who is logged in and with what that user sees.
#[cfg(windows)]
fn start_on_desktop(name: &str, request: &Path) -> Result<()> {
    if !sys::over_ssh() && on_desktop(std::process::id()) {
        return window(&[request.to_string_lossy().into_owned()]).map(drop);
    }
    let me = std::env::current_exe().map_err(|e| e.to_string())?;
    let xml = request.with_extension("xml");
    let utf16: Vec<u8> = std::iter::once(0xfeff_u16).chain(task(&me, request).encode_utf16()).flat_map(u16::to_le_bytes).collect();
    std::fs::write(&xml, utf16).map_err(|e| e.to_string())?;
    let task = format!("nominal-remote-{name}");
    let made = quiet(Command::new("schtasks.exe").args(["/Create", "/F", "/TN", &task, "/XML"]).arg(&xml));
    let _ = std::fs::remove_file(&xml);
    if made && quiet(Command::new("schtasks.exe").args(["/Run", "/TN", &task])) {
        return Ok(());
    }
    Err("Windows did not let nominal open a window (Task Scheduler)".into())
}

/// conhost --headless: no console window flashes up
#[cfg(any(windows, test))]
fn task(program: &Path, request: &Path) -> String {
    let escape = |s: String| s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    // A file name on Windows has no quotes in it
    let arguments = escape(format!("--headless \"{}\" _window \"{}\"", program.display(), request.display()));
    format!(
        r#"<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Principals><Principal id="Author"><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <ExecutionTimeLimit>PT1M</ExecutionTimeLimit>
    <Priority>5</Priority>
  </Settings>
  <Actions Context="Author"><Exec><Command>conhost.exe</Command><Arguments>{arguments}</Arguments></Exec></Actions>
</Task>
"#
    )
}

#[cfg(windows)]
fn stop_starting(name: &str) {
    if sys::over_ssh() || !on_desktop(std::process::id()) {
        quiet(Command::new("schtasks.exe").args(["/Delete", "/F", "/TN", &format!("nominal-remote-{name}")]));
    }
}

/// From outside the desktop (SSH), Linux starts it through the user's systemd, which knows the display
#[cfg(not(windows))]
fn start_on_desktop(name: &str, request: &Path) -> Result<()> {
    if cfg!(target_os = "macos") || sys::has_desktop() {
        return window(&[request.to_string_lossy().into_owned()]).map(drop);
    }
    let shown = Command::new("systemctl").args(["--user", "show-environment"]).stderr(Stdio::null()).output();
    let shown = shown.map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
    if !shown.lines().any(|l| l.starts_with("DISPLAY=") || l.starts_with("WAYLAND_DISPLAY=")) {
        return Err("no desktop is open on the PC".into());
    }
    let me = std::env::current_exe().map_err(|e| e.to_string())?;
    let unit = format!("--unit=nominal-remote-{name}");
    // KillMode=process: the window stays when `_window` is done
    let mut cmd = Command::new("systemd-run");
    cmd.args(["--user", "--collect", "--quiet", "--property=KillMode=process", &unit, "--"]).arg(me).arg("_window").arg(request);
    if quiet(&mut cmd) { Ok(()) } else { Err("could not open a window (systemd-run)".into()) }
}

#[cfg(not(windows))]
fn stop_starting(_: &str) {}

// ---- For people

/// Whether the terminal behind this file answers
fn answers(info: &Info) -> bool {
    let Ok(conn) = Conn::connect(&info.pipe) else { return false };
    let mut hello = json!({"hello": PROTO, "key": info.key}).to_string();
    hello.push('\n');
    conn.write_all(hello.as_bytes()).is_ok() && conn.read(&mut [0; 512], Some(Duration::from_secs(1))).is_ok_and(|n| n > 0)
}

fn ago(started: u64) -> String {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    match now.saturating_sub(started / 1000) / 60 {
        m if m < 60 => format!("{m} min"),
        m if m < 48 * 60 => format!("{} h", m / 60),
        m => format!("{} days", m / 1440),
    }
}

fn list() -> Result<u8> {
    let dir = folder()?;
    if switched_off(&dir) {
        println!("Remote is off. Turn it on with: nominal remote on");
        return Ok(0);
    }
    let mut found: Vec<Info> = scan(&dir).into_values().collect();
    found.sort_by_key(|i| i.started);
    if found.is_empty() {
        println!("Remote is on. No nominal is running. Turn it off with: nominal remote off");
        return Ok(0);
    }
    println!("Remote is on. Turn it off with: nominal remote off");
    for i in found {
        let state = if answers(&i) { "" } else { "  (not answering)" };
        println!("  {:<7} {}  since {}{state}", i.pid, i.cwd, ago(i.started));
    }
    Ok(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(parts: &[&[u8]]) -> (Vec<Vec<u8>>, usize) {
        let (mut l, mut out, mut dropped) = (Lines::default(), Vec::new(), 0);
        for p in parts {
            dropped += l.feed(p, |line| out.push(line.to_vec()));
        }
        (out, dropped)
    }

    #[test]
    fn cuts_lines() {
        let (out, dropped) = lines(&[b"a\nb", b"c", b"\n\nd"]);
        assert_eq!(out, [&b"a"[..], b"bc", b""]);
        assert_eq!(dropped, 0);
    }

    #[test]
    fn leaves_out_lines_that_are_too_long() {
        let long = vec![b'x'; LONGEST];
        let (out, dropped) = lines(&[&long, b"\nok\n"]);
        assert_eq!((out.len(), out[0].len(), dropped), (2, LONGEST, 0));
        let (out, dropped) = lines(&[&long, b"xx", &long, b"\nok\n", &long, b"x\nend\n"]);
        assert_eq!(out, [&b"ok"[..], b"end"]);
        assert_eq!(dropped, 2);
    }

    #[test]
    fn adds_the_terminal() {
        let tagged = |l: &[u8]| {
            let mut out = Vec::new();
            tag(l, 7, &mut out).then(|| String::from_utf8(out).unwrap())
        };
        assert_eq!(tagged(b"{\"t\":\"lost\"}\r").unwrap(), "{\"t\":\"lost\",\"inst\":7}\n");
        assert_eq!(tagged(b" { } ").unwrap(), "{\"inst\":7}\n");
        let v: Value = serde_json::from_str(&tagged(b"{\"inst\":1,\"a\":{}}").unwrap()).unwrap();
        assert_eq!(v["inst"], 7);
        for garbage in [&b""[..], b"hello", b"[1]", b"{", b"{}{}", b"{\"a\":}", b"{\"a\":\"\xff\"}", b"}"] {
            assert_eq!(tagged(garbage), None, "{garbage:?}");
        }
    }

    #[test]
    fn reads_the_files_and_keeps_their_secrets() {
        let pipe = if cfg!(windows) { r"\\.\pipe\nominal-5-abcd" } else { "/tmp/x/nominal-5" };
        let file = |pid: u32, pipe: &str| json!({"proto": 1, "pid": pid, "pipe": pipe, "key": "s3cret", "cwd": "/a"}).to_string();
        let info = Info::parse(5, file(5, pipe).as_bytes()).unwrap();
        let line = String::from_utf8(info.line()).unwrap();
        assert!(line.contains(r#""cwd":"/a""#) && !line.contains("s3cret") && !line.contains("nominal-5"), "{line}");
        assert!(Info::parse(6, file(5, pipe).as_bytes()).is_none());
        assert!(Info::parse(5, b"{").is_none());
        assert_eq!(Info::parse(5, file(5, r"C:\notes.txt").as_bytes()).is_none(), cfg!(windows));
        assert_eq!(number(Path::new("/x/12.json")), Some(12));
        assert_eq!(number(Path::new("/x/12.tmp")).or(number(Path::new("/x/off"))), None);
    }

    #[test]
    fn knows_who_runs() {
        assert!(alive(std::process::id()));
        assert!(!alive(u32::MAX - 3));
    }

    #[test]
    fn folders_used_lately() {
        let root = std::env::temp_dir().join(format!("nominal-recent-{:x}", random()));
        let (old, new, run) = (root.join("old"), root.join("new"), root.join("run"));
        for d in [&old, &new, &run] {
            std::fs::create_dir_all(d).unwrap();
        }
        let text = |p: &Path| p.to_string_lossy().into_owned();
        let index = json!({text(&old): "a", text(&new): "b", text(&root.join("deleted")): "b", "relative": "b"});
        std::fs::write(root.join("cwd_latest.json"), index.to_string()).unwrap();
        for (id, secs) in [("a", 1000), ("b", 2000)] {
            let f = std::fs::File::create(root.join(format!("{id}.jsonl"))).unwrap();
            f.set_modified(UNIX_EPOCH + Duration::from_secs(secs)).unwrap();
        }
        assert_eq!(recent(std::slice::from_ref(&root), vec![text(&run)]), [text(&run), text(&new), text(&old)]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn the_task_holds_only_our_own_names() {
        let xml = task(Path::new(r"C:\A & B\nominal.exe"), Path::new(r"C:\Users\x\spawn-1.req"));
        assert!(xml.contains(r#"--headless "C:\A &amp; B\nominal.exe" _window "C:\Users\x\spawn-1.req""#));
        assert!(xml.contains("InteractiveToken"));
    }
}
