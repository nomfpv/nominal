//! The port, and one `nominal remote serve` for each phone on it.

use crate::config::{self, Config};
use crate::folders;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

/// `serve` drops longer ones; a little more is read so that it can say so
const LONGEST: u64 = 5 << 20;
/// The app pings every few seconds, in the background every 30
const SILENT: Duration = Duration::from_secs(100);
const STUCK: Duration = Duration::from_secs(20);
const MOST: usize = 12;

static OPEN: AtomicUsize = AtomicUsize::new(0);

pub fn run(config: &Config) -> Result<(), String> {
    let listener = TcpListener::bind(("0.0.0.0", config.port)).map_err(|e| match e.kind() {
        std::io::ErrorKind::AddrInUse => format!("port {} is in use. Is nominal-remote running already?", config.port),
        _ => format!("port {}: {e}", config.port),
    })?;
    println!("nominal-remote {} on port {}", env!("CARGO_PKG_VERSION"), config.port);
    let code: Arc<str> = config.code.as_str().into();
    for stream in listener.incoming() {
        let Ok(stream) = stream else {
            std::thread::sleep(Duration::from_millis(200)); // out of files, for example
            continue;
        };
        let code = code.clone();
        std::thread::spawn(move || {
            if OPEN.fetch_add(1, Ordering::SeqCst) < MOST {
                let who = stream.peer_addr().map(|a| a.ip().to_string()).unwrap_or_default();
                match phone(&stream, &code) {
                    Ok(()) => println!("{who}: closed"),
                    Err(e) => println!("{who}: {e}"),
                }
            }
            let _ = stream.shutdown(Shutdown::Both);
            OPEN.fetch_sub(1, Ordering::SeqCst);
        });
    }
    Ok(())
}

type Out = Arc<Mutex<TcpStream>>;

fn say(out: &Out, line: &[u8]) -> std::io::Result<()> {
    out.lock().unwrap_or_else(PoisonError::into_inner).write_all(line)
}

fn line(v: &Value) -> Vec<u8> {
    let mut out = v.to_string().into_bytes();
    out.push(b'\n');
    out
}

/// False at the end. A line that is too long ends the connection too: what follows it can't be told apart.
fn next(from: &mut impl BufRead, into: &mut Vec<u8>, longest: u64) -> std::io::Result<bool> {
    into.clear();
    into.shrink_to(1 << 20);
    from.take(longest).read_until(b'\n', into)?;
    Ok(into.last() == Some(&b'\n'))
}

fn phone(stream: &TcpStream, code: &str) -> Result<(), String> {
    let text = |e: std::io::Error| e.to_string();
    stream.set_nodelay(true).map_err(text)?;
    stream.set_write_timeout(Some(STUCK)).map_err(text)?;
    stream.set_read_timeout(Some(Duration::from_secs(10))).map_err(text)?;
    let out: Out = Arc::new(Mutex::new(stream.try_clone().map_err(text)?));
    let mut from = BufReader::with_capacity(64 << 10, stream);
    let mut buf = Vec::new();

    if !next(&mut from, &mut buf, 4 << 10).map_err(text)? {
        return Err("said no hello".into());
    }
    let hello: Value = serde_json::from_slice(&buf).unwrap_or_default();
    if hello["hello"] != 1 {
        return Err("said no hello".into());
    }
    if config::plain(hello["code"].as_str().unwrap_or_default()) != code {
        std::thread::sleep(Duration::from_secs(1)); // guessing takes too long like this
        let _ = say(&out, &line(&json!({"t": "denied"})));
        return Err("wrong code".into());
    }
    let system = std::env::consts::OS;
    let home = config::home().map(|h| h.to_string_lossy().into_owned()).unwrap_or_default();
    say(&out, &line(&json!({"t": "welcome", "name": config::name(), "os": system, "home": home, "version": env!("CARGO_PKG_VERSION")})))
        .map_err(text)?;
    println!("{}: connected", stream.peer_addr().map(|a| a.ip().to_string()).unwrap_or_default());

    let mut child = match start() {
        Ok(c) => c,
        Err(e) => {
            let _ = say(&out, &line(&json!({"t": "trouble", "error": e})));
            return Err(e);
        }
    };
    let result = join(stream, &mut from, &out, &mut child);
    // `serve` ends by itself when its input closes, after tidying up a window it is just opening
    drop(child.stdin.take());
    std::thread::spawn(move || {
        for _ in 0..200 {
            if !matches!(child.try_wait(), Ok(None)) {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let _ = child.kill();
        let _ = child.wait();
    });
    result
}

fn join(stream: &TcpStream, from: &mut impl BufRead, out: &Out, child: &mut Child) -> Result<(), String> {
    let mut to = child.stdin.take().ok_or("no input")?;
    let lines = child.stdout.take().ok_or("no output")?;
    let (screen, socket) = (out.clone(), stream.try_clone().map_err(|e| e.to_string())?);
    std::thread::spawn(move || {
        let mut lines = BufReader::with_capacity(64 << 10, lines);
        let mut buf = Vec::new();
        let mut any = false;
        while next(&mut lines, &mut buf, LONGEST).unwrap_or(false) {
            any = true;
            if say(&screen, &buf).is_err() {
                break;
            }
        }
        if !any {
            let error = "`nominal remote serve` ended at once. Is nominal 2.3 or newer installed? Run `nominal update`.";
            let _ = say(&screen, &line(&json!({"t": "trouble", "error": error})));
        }
        let _ = socket.shutdown(Shutdown::Both);
    });

    stream.set_read_timeout(Some(SILENT)).map_err(|e| e.to_string())?;
    let mut buf = Vec::new();
    loop {
        match next(from, &mut buf, LONGEST) {
            Ok(true) => {}
            Ok(false) => return Ok(()),
            Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {
                return Err("nothing heard any more".into());
            }
            Err(e) => return Err(e.to_string()),
        }
        // Only ours are read into values: a picture in a prompt is passed on as it is
        if buf.len() < 64 << 10
            && let Ok(request) = serde_json::from_slice::<Value>(&buf)
            && request["pc"] == true
        {
            let out = out.clone();
            let ours = move || {
                let what = request["do"].as_str().unwrap_or_default();
                let answer = match what {
                    "ping" => json!({"t": "pong"}),
                    _ => match folders::answer(what, &request) {
                        Ok(data) => json!({"t": "re", "id": request["id"], "ok": true, "data": data}),
                        Err(e) => json!({"t": "re", "id": request["id"], "ok": false, "error": e}),
                    },
                };
                let _ = say(&out, &line(&answer));
            };
            // A folder on a sleeping disk must not hold up the rest
            std::thread::spawn(ours);
            continue;
        }
        if to.write_all(&buf).and_then(|()| to.flush()).is_err() {
            return Err("nominal remote serve ended".into());
        }
    }
}

fn start() -> Result<Child, String> {
    let program = nominal().ok_or("nominal was not found on this computer")?;
    let mut cmd = Command::new(&program);
    cmd.args(["remote", "serve"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(&mut cmd, 0x0800_0000); // no window
    cmd.spawn().map_err(|e| format!("{}: {e}", program.display()))
}

/// `NOMINAL_BIN`, the one beside this program, where nominal installs itself, or the PATH
pub fn nominal() -> Option<PathBuf> {
    let exe = if cfg!(windows) { "nominal.exe" } else { "nominal" };
    let own = if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA").map(|l| PathBuf::from(l).join("nominal/bin"))
    } else {
        config::home().ok().map(|h| h.join(".local/share/nominal/bin"))
    };
    let beside = std::env::current_exe().and_then(|p| p.canonicalize()).ok().and_then(|p| p.parent().map(PathBuf::from));
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::var_os("NOMINAL_BIN")
        .map(PathBuf::from)
        .into_iter()
        .chain(beside.into_iter().chain(own).chain(std::env::split_paths(&path)).map(|d| d.join(exe)))
        .find(|p| p.is_file())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_are_cut_and_long_ones_end_it() {
        let mut from = BufReader::new(&b"one\ntwo\n1234567890\n"[..]);
        let mut buf = Vec::new();
        assert!(next(&mut from, &mut buf, 8).unwrap());
        assert_eq!(buf, b"one\n");
        assert!(next(&mut from, &mut buf, 8).unwrap());
        assert!(!next(&mut from, &mut buf, 8).unwrap());
    }
}
