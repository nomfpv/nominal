"""End to end: maki with nominal's plugins in a hidden terminal, against the mock API (tests/mock.py).

    NOMINAL_MAKI=/path/to/maki python tests/e2e.py [part of a test name ...]

Needs pyte, on Windows also pywinpty. NOMINAL_BIN defaults to target/debug/nominal (cargo build -p nominal).
Every run has its own temporary folders and fake keys; nothing of the real setup or the network is used.
The tests don't depend on each other and run at the same time, each in its own process (NOMINAL_E2E_JOBS, default: half
the processors, at most 8).
"""

import re
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import pyte

from mock import Mock, reply  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
WINDOWS = os.name == "nt"
COLS, ROWS = 140, 40

ESC, ENTER, BACKSPACE = "\x1b", "\r", "\x7f"
CTRL_S, CTRL_X, CTRL_C = "\x13", "\x18", "\x03"


def alt(char):
    return ESC + char


class Terminal:
    def __init__(self, argv, env, cwd):
        self.screen = pyte.Screen(COLS, ROWS)
        self.screen.write_process_input = self.write  # answers the terminal queries
        self.stream = pyte.Stream(self.screen)
        self.lock = threading.Lock()
        self.alive = True
        self.raw = []
        if WINDOWS:
            from winpty import PtyProcess

            self.proc = PtyProcess.spawn(argv, cwd=str(cwd), env=env, dimensions=(ROWS, COLS))
        else:
            import fcntl
            import pty
            import struct
            import subprocess
            import termios

            self.fd, slave = pty.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))

            def own_terminal():
                os.setsid()
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)

            self.proc = subprocess.Popen(argv, cwd=str(cwd), env=env, stdin=slave, stdout=slave, stderr=slave,
                                         preexec_fn=own_terminal)
            os.close(slave)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        import codecs

        decode = codecs.getincrementaldecoder("utf-8")("replace").decode
        while True:
            try:
                if WINDOWS:
                    data = self.proc.read(65536)
                else:
                    data = decode(os.read(self.fd, 65536))
            except (EOFError, OSError):
                break
            with self.lock:
                self.raw.append(data)
                try:
                    self.stream.feed(data)
                except Exception:  # pyte doesn't know every sequence
                    pass
        self.alive = False

    def write(self, data):
        try:
            if WINDOWS:
                self.proc.write(data)
            else:
                os.write(self.fd, data.encode())
        except (EOFError, OSError):
            pass

    def lines(self):
        with self.lock:
            return list(self.screen.display)

    def running(self):
        return self.proc.isalive() if WINDOWS else self.proc.poll() is None

    def kill(self):
        try:
            if WINDOWS:
                if self.proc.isalive():
                    # /T takes the commands maki started along
                    os.system("taskkill /F /T /PID %d >nul 2>&1" % self.proc.pid)
                    self.proc.terminate(force=True)
            else:
                import signal

                os.killpg(self.proc.pid, signal.SIGKILL)
                self.proc.wait(5)
        except Exception:
            pass


def maki_path():
    path = os.environ.get("NOMINAL_MAKI") or shutil.which("maki")
    if not path:
        sys.exit("set NOMINAL_MAKI to the maki program")
    return str(Path(path).resolve())


def nominal_path():
    return os.environ.get("NOMINAL_BIN") or str(ROOT / "target" / "debug" / ("nominal.exe" if WINDOWS else "nominal"))


KEY_VARS = {"vibe": "MISTRAL_API_KEY_VIBE", "api": "MISTRAL_API_KEY_API", "freepi": "FREEPI_API_KEY",
            "google": "GEMINI_API_KEY", "claude": "ANTHROPIC_API_KEY"}
SECRET = ("KEY", "TOKEN", "MISTRAL", "ANTHROPIC", "CLAUDE", "GEMINI", "GOOGLE", "FREEPI", "NOMINAL", "OPENAI")


class Box:
    """The folders of one installation: config, state, home and a project."""

    def __init__(self, files=None):
        self.root = Path(tempfile.mkdtemp(prefix="nominal-e2e-"))
        self.home = self.root / "home"
        self.work = self.root / "work"
        self.bin = self.root / "bin"
        if WINDOWS:
            self.appdata = self.home / "AppData" / "Roaming"
            self.config = self.appdata / "maki"
        else:
            self.config = self.home / ".config" / "maki"
        for d in (self.home, self.work, self.bin):
            d.mkdir(parents=True)
        shutil.copytree(ROOT / "maki", self.config)
        # a fresh model catalog, or maki asks models.dev for one and warns when it can't
        cache = self.home / ("AppData/Local" if WINDOWS else ".cache") / "maki"
        cache.mkdir(parents=True)
        catalog = {n: {"id": n, "name": n, "env": ["UNSET"], "npm": "@ai-sdk/openai-compatible", "api": "http://127.0.0.1:9",
                       "models": {}} for n in ("opencode", "opencode-go")}
        (cache / "models-dev-catalog.json").write_text(json.dumps(catalog), "utf-8")
        for name, text in (files or {}).items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            if isinstance(text, bytes):
                path.write_bytes(text)
            else:
                path.write_text(text, "utf-8")

    def env(self):
        env = {k: v for k, v in os.environ.items() if not any(s in k.upper() for s in SECRET) and k != "TZ"}
        env["PATH"] = str(self.bin) + os.pathsep + env.get("PATH", env.get("Path", ""))
        env.pop("Path", None)
        for k in ("SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT"):
            env.pop(k, None)
        if WINDOWS:
            env["USERPROFILE"] = env["HOME"] = str(self.home)
            env["APPDATA"] = str(self.appdata)
            env["LOCALAPPDATA"] = str(self.home / "AppData" / "Local")
            Path(env["LOCALAPPDATA"]).mkdir(parents=True, exist_ok=True)
        else:
            env["HOME"] = str(self.home)
            for var, sub in (("XDG_CONFIG_HOME", ".config"), ("XDG_DATA_HOME", ".local/share"),
                             ("XDG_STATE_HOME", ".local/state"), ("XDG_CACHE_HOME", ".cache")):
                env[var] = str(self.home / sub)
            env["TERM"] = "xterm-256color"
            env["COLORTERM"] = "truecolor"
        # nothing but the mock is reachable
        env["HTTP_PROXY"] = env["HTTPS_PROXY"] = env["ALL_PROXY"] = "http://127.0.0.1:9"
        env["NO_PROXY"] = "127.0.0.1,localhost"
        env["NOMINAL_KEY_STORE"] = str(self.root / "keys")
        return env

    def program(self, name, code):
        """A program in bin/ (first on PATH) that runs Python code."""
        script = self.bin / (name + ".py")
        script.write_text(code, "utf-8")
        if WINDOWS:
            path = self.bin / (name + ".cmd")
            path.write_text('@"%s" "%s" %%*\n' % (sys.executable, script), "utf-8")
        else:
            path = self.bin / name
            path.write_text('#!/bin/sh\nexec "%s" "%s" "$@"\n' % (sys.executable, script), "utf-8")
            path.chmod(0o755)
        return path

    def logs(self):
        return "".join(p.read_text("utf-8", "replace") for p in self.root.rglob("*.log*") if "maki" in p.name)

    def remove(self):
        for _ in range(20):
            shutil.rmtree(self.root, ignore_errors=True)
            if not self.root.exists():
                return
            time.sleep(0.1)


class Maki:
    def __init__(self, script=None, keys=("vibe",), env=None, args=(), box=None, files=None, launcher=False):
        self.mock = Mock(script)
        self.own_box = box is None
        self.box = box or Box(files)
        e = self.box.env()
        for k in keys:
            e[KEY_VARS[k]] = "fake-%s-key-for-tests" % k
        e.update(NOMINAL_KEYS=" ".join(keys), NOMINAL_COMPACT_K="400", NOMINAL_FAST="", MAKI_DISABLE_UPDATE="1",
                 NOMINAL_BIN=nominal_path(), TZ="CST-8" if WINDOWS else "Asia/Shanghai",
                 MISTRAL_VIBE_BASE_URL=self.mock.url, MISTRAL_API_BASE_URL=self.mock.url, FREEPI_BASE_URL=self.mock.url,
                 # nothing of the built-in providers may reach the network either
                 ANTHROPIC_BASE_URL=self.mock.url[: -len("/v1")], GEMINI_BASE_URL=self.mock.url, GOOGLE_BASE_URL=self.mock.url)
        e.update(env or {})
        e = {k: v for k, v in e.items() if v != ""}
        if launcher:  # nominal itself, which starts maki and the bridge
            e.pop("NOMINAL_KEYS", None)
            e["NOMINAL_MAKI"] = maki_path()
        self.term = Terminal([nominal_path() if launcher else maki_path(), *args], e, self.box.work)

    def screen(self):
        return "\n".join(self.term.lines())

    def wait(self, what, timeout=15):
        """what: text on the screen, or a function. Returns whether it came."""
        test = what if callable(what) else lambda: what in self.screen()
        end = time.time() + timeout
        while time.time() < end:
            if test():
                return True
            time.sleep(0.05)
        return bool(test())

    def gone(self, text, timeout=10):
        return self.wait(lambda: text not in self.screen(), timeout)

    def ready(self):
        ok = self.wait(lambda: "[BUILD]" in self.screen(), 30)
        time.sleep(0.6)  # keys bound after the start
        return ok

    def key(self, key, pause=0.15):
        self.term.write(key)
        time.sleep(pause)

    def type(self, text):
        for i in range(0, len(text), 16):
            self.term.write(text[i : i + 16])
            time.sleep(0.03)
        time.sleep(0.25)

    def send(self, text):
        """Types a message or command and presses Enter."""
        self.type(text)
        self.key(ENTER)

    def clear_input(self):
        for _ in range(12):
            self.term.write(BACKSPACE * 8)
        time.sleep(0.3)

    def input_line(self):
        for line in reversed(self.term.lines()):
            if line.startswith("\u276f"):
                return line[1:].strip()
        return ""

    def problems(self):
        """Warnings and errors in maki.log that are not to be expected."""
        expected = ("failed to create provider", "keyboard enhancement", '"keymap shadowed by plugin","key":"<C-x>"',
                    "catalog", "failed to list models")
        return [l for l in self.box.logs().split("\n")
                if ('"level":"WARN"' in l or '"level":"ERROR"' in l) and not any(e in l for e in expected)]

    def esc_esc(self):
        self.key(ESC, 0.25)
        self.key(ESC, 0.25)

    def main_chats(self):
        """The chat requests of agents: those with tools. Titles and summaries have none."""
        return [r for r in self.mock.chats() if r["body"].get("tools")]

    def wait_chats(self, n, timeout=15, main=True):
        get = self.main_chats if main else self.mock.chats
        return self.wait(lambda: len(get()) >= n, timeout)

    def close(self):
        self.term.kill()
        self.mock.close()
        if self.own_box:
            self.box.remove()


def messages(request):
    return request["body"]["messages"]


def system_text(body):
    if "system" in body:
        return "\n".join(b.get("text", "") for b in body["system"])
    return content_text(body["messages"][0])


def history_text(body):
    """Everything but the system prompt, as one string."""
    return json.dumps([m for m in body["messages"] if m["role"] != "system"])


def content_text(message):
    c = message.get("content")
    if isinstance(c, str):
        return c
    return "\n".join(p.get("text", "") for p in c or [] if isinstance(p, dict))


def last_user(body):
    for m in reversed(body["messages"]):
        if m["role"] == "user":
            return content_text(m)
    return ""


def tool_results(body):
    return [content_text(m) for m in body["messages"] if m["role"] == "tool"]


class Checks:
    def __init__(self, name):
        self.name, self.results, self.makis = name, [], []

    def __call__(self, ok, what, detail=""):
        self.results.append((bool(ok), what, "" if ok else str(detail)))
        return bool(ok)

    def maki(self, *args, **kwargs):
        m = Maki(*args, **kwargs)
        self.makis.append(m)
        return m


TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


def run_one(fn):
    check = Checks(fn.__name__)
    start = time.time()
    try:
        fn(check)
    except Exception:
        check(False, "test crashed", traceback.format_exc())
    finally:
        if any(not ok for ok, _, _ in check.results):
            for m in check.makis:
                dump = os.environ.get("NOMINAL_E2E_DUMP")
                if dump:
                    Path(dump, "%s-%d.txt" % (check.name, check.makis.index(m))).write_text(
                        m.screen() + "\n\n" + m.box.logs()[-6000:], "utf-8")
        for m in check.makis:
            m.close()
    return check.name, check.results, time.time() - start


def run_named(name):
    """In a worker process: a function can't be sent there, its name can."""
    return run_one(next(t for t in TESTS if t.__name__ == name))


SLOW_FIRST = ("menu_entries", "move_commands", "instructions", "live_panel", "undo", "menu", "finds_logs", "goal_pause", "start")


def main():
    maki_path()
    wanted = sys.argv[1:]
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    tests = [t for t in TESTS if not wanted or any(w in t.__name__ for w in wanted)]
    start, passed, failed = time.time(), 0, 0
    # The long ones first, so that none of them is left running alone at the end
    names = [t.__name__ for t in tests]
    names.sort(key=lambda n: next((i for i, s in enumerate(SLOW_FIRST) if n.startswith(s)), len(SLOW_FIRST)))
    jobs = int(os.environ.get("NOMINAL_E2E_JOBS") or max(1, min(8, (os.cpu_count() or 2) // 2)))
    with ProcessPoolExecutor(jobs) as pool:
        for name, results, seconds in pool.map(run_named, names):
            for ok, what, detail in results:
                passed, failed = passed + ok, failed + (not ok)
                print("%s %s: %s" % ("PASS" if ok else "FAIL", name, what))
                if detail:
                    print("     " + detail[-1500:].replace("\n", "\n     "))
            print("     (%s took %.1f s)" % (name, seconds), flush=True)
    print("\n%d passed, %d failed, %.0f s" % (passed, failed, time.time() - start))
    sys.exit(1 if failed or not passed else 0)


# ---------------------------------------------------------------- tests

LOGO = "\u2588\u2588\u2584\u2580\u2580\u2588\u2588\u2584"
BACK, DOWN, UP, F1 = BACKSPACE, ESC + "[B", ESC + "[A", ESC + "OP"


def answering(rules):
    """A script: rules maps a word of the newest user message to a reply or a list of tool calls. After a tool result
    the answer is "done tool"."""

    def script(body):
        if not body.get("tools"):
            return reply("A summary.")
        last = body["messages"][-1]
        if last["role"] == "tool" or "tool_result" in json.dumps(last):
            return reply("done tool")
        text = last_user(body)
        for word, r in rules.items():
            if word in text:
                return reply(tools=r) if isinstance(r, list) else r
        return None

    return script


def bash(command):
    return [("bash", {"command": command})]


def stream(seconds=15.0):
    return reply(chunks=["partial%d " % i for i in range(int(seconds * 4))], chunk_delay=0.25)


@test
def side_column(check):
    global COLS
    old, COLS = COLS, 178
    try:
        code = "fn main() {}\n"
        rules = {
            "change": [("write", {"path": "new.rs", "content": code})],
            "run": bash("echo fine"),
            "invent": reply("See `src/ghost.rs:12`, `real.txt`, `sub/real.py` and `https://example.org/a.js`."),
        }
        m = check.maki(answering(rules), files={"work/sub/real.py": "x = 1\n", "work/real.txt": "x"})
        m.ready()
        check("You asked" not in m.screen(), "not on the start screen", m.screen())
        m.send("change it")
        check(m.wait("miku>") and "maki" not in m.screen().lower(), "answers come from miku", m.screen())
        check(m.wait("You asked") and m.wait("Changed files") and m.wait("Done in"), "questions, files and state", m.screen())
        check("new.rs" in m.screen().split("Changed files")[1], "the changed file is listed", m.screen())
        check(m.wait("1.0k of"), "tokens in the chat", m.screen())
        check(m.wait("code changed, nothing run since"), "says when a change was not tried", m.screen())
        m.send("run it")
        check(m.gone("nothing run since"), "running something clears it", m.screen())
        m.send("invent something")
        check(m.wait("not on disk: src/ghost.rs"), "a made-up file is noticed", m.screen())
        check("not on disk: sub/real.py" not in m.screen() and "not on disk: https" not in m.screen(), "real ones and links are fine", m.screen())
        time.sleep(1.5)
        before = len(m.term.raw)
        time.sleep(2)
        quiet = "".join(m.term.raw[before:])
        import re
        drawn = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", quiet).strip()
        # maki itself sends about ten empty frames a second while a window is docked
        check(not drawn, "nothing is drawn while nothing happens", repr(quiet[:300]))
        m.key(alt("b"), 0.5)
        check(m.gone("You asked"), "Alt+B hides it", m.screen())
        m.key(alt("b"), 0.5)
        check(m.wait("You asked"), "and brings it back", m.screen())
        system = system_text(m.main_chats()[0]["body"])
        check("Facts before claims" in system, "the model is asked for proof", system[-1500:])
        check(not m.problems(), "no warnings", m.problems())
    finally:
        COLS = old


@test
def times(check):
    """How long everything takes and what it needs, and commands in the background of an open claude"""
    global COLS
    old, COLS = COLS, 178
    box = Box({})
    box.program("claude", FAKE_CLI)
    try:
        m = check.maki(box=box, keys=(), launcher=True)
        m.ready()
        # Titles are asked for without tools
        turns = lambda: [c for c in cli_calls(box) if "--input-format" in c["args"]]
        answers = lambda n: m.wait(lambda: m.screen().count("Claude answers") >= n, 15)
        m.send("do steps")
        check(m.wait("Claude answers") and m.wait("Done in"), "answered", m.screen())
        side = lambda: "\n".join(l[118:] for l in m.term.lines())
        check(m.wait(lambda: re.search(r"Done in \d[\d.]*s  60\.0k\u2191 7\.0k\u2193", side())), "time and tokens of the answer", side())
        check(m.wait(lambda: re.search(r"\u2713 Bash count sheep +1\.\ds  ~2\.0k", side())), "time and size of a tool", side())
        check(m.wait(lambda: re.search(r"do steps +\d[\d.]*s", side())), "time next to the question", side())
        m.send("holdtool")
        check(m.wait(lambda: re.search(r"running +Bash sleep long +[1-9]s +Ctrl\+B background", m.screen())), "a running tool counts up, with the key for it", m.screen())
        check(re.search(r"working +holdtool .*[1-9]s +Esc Esc stop", m.screen()), "above it the answer it belongs to", m.screen())
        m.key("\x02", 0.1)
        check(m.wait("Moved to the background"), "Ctrl+B says what it did", m.screen())
        check(answers(2) and m.wait(lambda: re.search(r"in the background +sleep long +[1-9]s", m.screen())), "the answer goes on and the line says where the command is", m.screen())
        check("goes on in the background" in m.screen(), "the chat says it next to the command", m.screen())
        check(m.wait(lambda: re.search(r"done +sleep long", m.screen()), 15), "the line says that it is done", m.screen())
        check(m.wait("Long sleep is over.", 15), "its end is told without asking", m.screen())
        calls = turns()
        check(len(calls) == 2, "and that asks claude for nothing", len(calls))
        m.send("do steps again")
        check(answers(3), "the next message works", m.screen())
        c = turns()[-1]
        check(c["prompt"].strip() == "do steps again" and c["pid"] == calls[0]["pid"], "in the same claude, with only the new message", c)
        check(m.wait(lambda: re.search(r"Whole chat \d[\d.]*s  180\.0k\u2191 21\.0k\u2193", side())), "the whole chat is added up", side())
        check(not m.problems(), "no warnings", m.problems())
    finally:
        COLS = old


@test
def strip(check):
    """The lines above the input: what goes on and in which state"""
    def script(body):
        if body["messages"][-1]["role"] == "tool":
            return reply(chunks=["w "] * 12, chunk_delay=0.5)
        return reply(tools=bash("sleep 6; echo finished")) if "slowcmd" in last_user(body) else reply("fine")

    m = check.maki(script)
    m.ready()
    line = lambda state, text: m.wait(lambda: re.search(r"%s +%s" % (state, text), m.screen()), 12)
    check("working" not in m.screen(), "no line while nothing goes on", m.screen())
    m.send("slowcmd")
    check(line("running", r"bash sleep 6; echo finished +[1-9]s +Ctrl\+B background"), "a running command, its time and key", m.screen())
    m.key("\x02", 0.1)
    check(line("in the background", r"bash sleep 6; echo finished +[1-9]s"), "Ctrl+B: the same line says in the background, the time goes on", m.screen())
    m.send("next one")
    check(line("waiting", "your message, until the answer is done"), "a waiting message", m.screen())
    check(line("done", "bash sleep 6; echo finished"), "the command is done", m.screen())
    check(m.wait(lambda: "working" not in m.screen() and "done  " not in m.screen(), 25), "the lines go when all is done", m.screen())
    m.key("\t", 0.1)
    check(line("plan mode", "only reads and plans"), "plan mode is said for as long as it is on", m.screen())
    m.key("\t", 0.1)
    check(m.gone("only reads and plans"), "and no longer", m.screen())
    check(not m.problems(), "no warnings", m.problems())


@test
def inside_claude(check):
    """What claude does with its own tools counts like what maki's do: changed files, /undo, /goal"""
    global COLS
    old, COLS = COLS, 178
    box, before = Box({"work/old.py": ""}), b"old = 1\r\n"
    (box.root / "work/old.py").write_bytes(before)
    box.program("claude", FAKE_CLI)
    try:
        m = check.maki(box=box, keys=(), launcher=True)
        m.ready()
        m.send("editfile")
        check(m.wait("Changed files") and "old.py" in m.screen() and "made.py" in m.screen(), "changed files are listed", m.screen())
        check(m.wait("code changed, nothing run since"), "says that it was not tried", m.screen())
        time.sleep(1)
        m.send("/undo")
        check(m.wait("before which message"), "/undo knows the message", m.screen())
        m.key("\r", 0.5)
        check(m.wait(lambda: (box.root / "work/old.py").read_bytes() == before), "/undo restores the file, with its line ends",
              (box.root / "work/old.py").read_bytes())
        check(not (box.root / "work/made.py").exists(), "and removes the new one")
        m.send("/goal build a thing")
        check(m.wait("What colour?") and m.wait("clarifying goal"), "/goal asks in the answer", m.screen())
        time.sleep(1)
        m.send("the colour is red")
        check(m.wait("goal, round 1", 15), "the goal in the answer starts the work", m.screen())
        check(m.wait("GOAL DONE", 15), "it goes on by itself until it is done", m.screen())
        time.sleep(2)
        rounds = [c for c in cli_calls(box) if "[/goal, round" in c["prompt"] and "--input-format" in c["args"]]
        check(len(rounds) == 2 and "Build a red thing" in rounds[0]["prompt"], "and then stops", len(rounds))
        check(not m.problems(), "no warnings", m.problems())
    finally:
        COLS = old


@test
def start(check):
    m = check.maki()
    check(m.ready(), "maki starts", m.screen())
    check(m.wait(LOGO), "start screen with the logo", m.screen())
    check("F1       menu" in m.screen() and "Ctrl+L   model" in m.screen(), "key hints lead to F1", m.screen())
    check("Ask miku to" in m.screen() and "maki" not in m.screen().lower(), "the assistant is called miku", m.screen())
    check(m.wait("vibe \u25b0"), "budget bar in the status bar", m.screen())
    colors = {c.fg for y in range(ROWS) for c in m.term.screen.buffer[y].values() if c.data.strip()}
    check({"ffffff", "ff8a47", "a0a0a0"} <= colors, "theme nominal is active and the entrance is over", colors)
    m.type("/")
    # maki shuffles plugin commands, and there are a few more than rows
    listed = lambda: sum(l.strip().startswith("/") for l in m.term.lines())
    check(m.wait(lambda: listed() >= 30 and "/model" in m.screen()), "command palette opens over the start screen, with all the room", m.screen())
    m.type("und")
    check(m.wait("/undo "), "typing finds a command", m.screen())
    for _ in "und":
        m.key(BACKSPACE, 0.05)
    m.key(BACKSPACE, 0.4)
    check(m.wait(LOGO), "the logo comes back after it", m.screen())
    m.send("/usage")
    check(m.wait("Vibe budget") and "API budget" in m.screen() and "11.70 / 50.00" in m.screen(),
          "/usage shows both budgets, over the start screen", m.screen())
    m.key(ESC, 0.5)
    m.key("\x0c", 0.3)
    check(m.wait("Models"), "the model picker opens over the start screen", m.screen())
    m.key(ESC, 0.5)
    for i in range(6):
        m.type("line %d" % i)
        m.key("\n", 0.05)
    check(m.wait(lambda: all("line %d" % i in m.screen() for i in range(6)), 5), "a long message has room", m.screen())
    for _ in range(6):
        m.term.write(BACKSPACE * 7)
    time.sleep(0.5)
    m.send("hello there")
    check(m.wait("Mock answer."), "answer is shown", m.screen())
    check(m.gone(LOGO), "start screen is gone once the chat begins", m.screen())
    request = m.main_chats()[0]
    body = request["body"]
    check(body["model"] == "deepseek-v4-1-flash-1017", "default model", body["model"])
    check(body.get("reasoning_effort") == "high", "thinking high is sent", body.get("reasoning_effort"))
    check(body.get("metadata", {}).get("call_source") == "vibe_code", "vibe request is billed to Vibe", body.get("metadata"))
    m.send("/clear")
    check(m.wait(LOGO), "/clear starts a new chat", m.screen())
    m.send("/effort low")
    time.sleep(0.5)
    m.send("second chat")
    check(m.wait_chats(2), "request after /clear")
    body = m.main_chats()[-1]["body"]
    check(len(body["messages"]) == 2, "the new chat has no history", len(body["messages"]))
    check(body.get("reasoning_effort") == "low", "/effort low", body.get("reasoning_effort"))
    time.sleep(0.5)
    check(not m.problems(), "no warnings or errors in maki.log", "\n".join(m.problems())[:900])
    check("error" not in m.screen().lower(), "no error on screen", m.screen())
    m.send("/quit")
    check(m.wait(lambda: not m.term.running(), 8), "/quit quits")


@test
def side_requests(check):
    task = [("task", {"description": "look around", "prompt": "subwork here"})]
    for keys, env, source in ((("vibe",), {"NOMINAL_FAST": "1"}, "vibe_code"), (("api",), {}, None)):
        name = keys[0]
        m = check.maki(answering({"delegate": task}), keys=keys, env=env)
        m.ready()
        m.send("please delegate")
        check(m.wait("done tool", 20), name + ": a subagent ran", m.screen())
        m.send("/compact")
        check(m.wait(lambda: any(not r["body"].get("tools") for r in m.mock.chats())), name + ": compaction request")
        chats = m.mock.chats()
        check(len(chats) >= 4, name + ": main, subagent and summary requests", len(chats))
        sources = [r["body"].get("metadata", {}).get("call_source") for r in chats]
        check(all(s == source for s in sources), name + ": call_source of all requests is %s" % source, sources)
        if env:
            efforts = [r["body"].get("reasoning_effort") for r in chats]
            check(all(e == "none" for e in efforts), "NOMINAL_FAST sends reasoning_effort none", efforts)


@test
def keys_and_shell(check):
    m = check.maki(answering({"runenv": bash("env | cut -d= -f1; echo TZ=$TZ")}), keys=("vibe", "freepi", "google", "claude"))
    m.ready()
    m.send("runenv")
    check(m.wait("done tool", 20), "bash ran", m.screen())
    names = tool_results(m.main_chats()[-1]["body"])[-1].split("\n")
    leaked = [k for k in KEY_VARS.values() if k in names]
    check(not leaked, "the model's shell doesn't see the keys", leaked)
    check(any(n.startswith("TZ=") and len(n) > 3 for n in names), "TZ is there", names[-3:])
    m.send("/model")
    m.wait("Models")
    screen = m.screen()
    check("Mistral Vibe" in screen and "freepi" in screen and "Mistral API" not in screen,
          "the picker has the models of the stored keys only", screen)


@test
def last_model(check):
    box = Box()
    try:
        first = check.maki(keys=("vibe", "api"), box=box)
        first.ready()
        first.send("/model")
        first.wait("Models")
        first.type("glm-5-4")
        first.key(ENTER, 0.8)
        first.send("remember")
        check(first.wait("Mock answer."), "chat with another model", first.screen())
        first.send("/quit")
        first.wait(lambda: not first.term.running(), 8)
        again = check.maki(keys=("vibe", "api"), box=box)
        again.ready()
        again.send("hi")
        again.wait_chats(1)
        check(again.main_chats()[0]["body"]["model"] == "zai-glm-5-4", "the last used model is taken again")
        again.send("/quit")
        again.wait(lambda: not again.term.running(), 8)
        gone = check.maki(keys=("vibe",), box=box)
        gone.ready()
        gone.send("hi")
        check(gone.wait_chats(1), "starts without the key of the last model", gone.screen())
        check(gone.main_chats()[0]["body"]["model"] == "deepseek-v4-1-flash-1017", "and takes the default")
    finally:
        for maki in check.makis:
            maki.term.kill()
        box.remove()


@test
def compaction(check):
    size = {"now": 78000}
    m = check.maki(lambda b: reply("ok%d" % len(b["messages"]), prompt_tokens=size["now"]) if b.get("tools") else reply("Summary."),
                   env={"NOMINAL_COMPACT_K": "100"})
    m.ready()

    def summaries():
        return [r for r in m.mock.chats() if not r["body"].get("tools")]

    for text in ("one", "two"):
        m.send(text)
        check(m.wait_chats(1 if text == "one" else 2), "request " + text)
        time.sleep(0.5)
    check(not summaries(), "78k tokens with a 100k window: no compaction")
    size["now"] = 105000
    m.send("three")
    m.wait_chats(3)
    time.sleep(0.5)
    size["now"] = 1000
    m.send("four")
    check(m.wait(lambda: summaries(), 10), "105k tokens: compacts (the models themselves have 1M)", m.screen())
    check("/100.0k" in m.screen().replace(" ", ""), "the window shown is the number that was set", m.screen())


@test
def continue_and_queue(check):
    m = check.maki(answering({"stream": stream()}))
    m.ready()
    m.send("stream one")
    m.wait("partial3")
    m.send("queued words")
    time.sleep(0.3)
    m.esc_esc()
    check(m.wait("Cancelled."), "Esc Esc stops the answer", m.screen())
    time.sleep(0.8)
    check(len(m.main_chats()) == 1, "the queued message is not sent")
    m.key(UP, 0.5)
    check(m.input_line() == "queued words", "Up brings the queued message back", m.screen())
    m.clear_input()
    m.send("/go and more")
    check(m.wait_chats(2), "/go sends a request", m.screen())
    body = m.main_chats()[-1]["body"]
    check("partial3" in history_text(body), "the partial answer is kept", history_text(body)[-600:])
    check("Continue exactly where you stopped" in history_text(body) and "and more" in history_text(body), "/go text")
    m.wait("Mock answer.")
    time.sleep(0.5)
    m.key(alt("g"), 0.5)
    check(m.wait_chats(3), "Alt+G continues too", m.screen())


@test
def move_commands(check):
    slow = bash("sleep 12; echo finished")
    writing = reply(chunks=["w "] * 6, chunk_delay=0.4, tools=slow)

    def script(body):
        last = body["messages"][-1]
        text = last_user(body)
        if last["role"] == "tool":
            return reply("done tool")
        if "hurry" in text:
            return reply("Got: hurry")
        if "slowcmd" in text:
            return reply(tools=slow)
        if "writing" in text:
            return writing
        return reply("Got: " + text.split("\n")[-1][:40])

    def moved(m):
        return "background" in m.screen() and "\u2197" in m.screen()

    m = check.maki(script)
    m.ready()
    m.send("slowcmd")
    time.sleep(3.5)
    check(not moved(m), "a command is not moved when nobody sent anything", m.screen())
    m.send("are you there")
    check(m.wait("Got:", 7) and "are you there" in history_text(m.main_chats()[-1]["body"]),
          "Enter moves the running command and the model answers", m.screen())

    for name, keys in (("Alt+S", [alt("s")]), ("Ctrl+X Ctrl+S", [CTRL_X, CTRL_S])):
        m = check.maki(script)
        m.ready()
        m.send("slowcmd")
        m.wait("sleep 12")
        time.sleep(0.4)
        m.type("hurry")
        for k in keys:
            m.key(k, 0.1)
        check(m.wait("Got: hurry", 6), name + " moves it at once", m.screen())

    m = check.maki(script)
    m.ready()
    m.send("writing")
    m.wait("w w")
    m.send("also this")
    check(m.wait("\u2197", 8) and m.wait("also this"), "sent while the model writes: the command is moved", m.screen())

    m = check.maki()
    m.ready()
    m.type("a draft")
    m.key(CTRL_X, 0.1)
    check(m.wait("Tasks"), "Ctrl+X alone opens the tasks", m.screen())
    m.key(ESC, 0.6)
    m.clear_input()
    m.key(CTRL_X, 0.1)
    check(m.wait("Tasks"), "Ctrl+X with an empty input too", m.screen())
    m.key(ESC, 0.6)
    m.key(CTRL_S, 0.3)
    check(m.wait("Nothing to pick") or "Files" in m.screen(), "Ctrl+S alone opens the file picker", m.screen())


@test
def force_send(check):
    """Ctrl+X Ctrl+S while the model writes: the answer is stopped and the message goes out"""
    if not WINDOWS:
        return

    def script(body):
        text = last_user(body)
        if "long" in text and "hurry" not in text:
            return reply(chunks=["w%d " % i for i in range(80)], chunk_delay=0.25)
        return reply("Got: " + " + ".join(text.split()))

    for name, keys, enter in (
        ("Ctrl+X Ctrl+S", [CTRL_X, CTRL_S], False),
        ("Alt+S", [alt("s")], False),
        ("Ctrl+X Ctrl+S after Enter", [CTRL_X, CTRL_S], True),
    ):
        m = check.maki(script, launcher=True)
        m.ready()
        m.send("long story")
        check(m.wait("w3 "), "the model writes", m.screen())
        m.type("hurry up")
        if enter:
            m.key(ENTER, 0.4)
        for k in keys:
            m.key(k, 0.2)
        check(m.wait("Got: hurry + up", 5), name + " stops the answer and sends", m.screen())
        check("w79" not in m.screen() and m.input_line() == "", name + ": nothing is left over", m.screen())
        check("w3" in history_text(m.main_chats()[-1]["body"]), name + ": the model still knows what it wrote")

    box = Box()
    box.program("claude", FAKE_CLI)
    try:
        m = check.maki(box=box, keys=(), launcher=True)
        m.ready()
        m.send("slowly")
        check(m.wait("part3 ", 20), "a subscription writes", m.screen())
        m.type("hurry up")
        m.key(CTRL_X, 0.2)
        m.key(CTRL_S, 0.2)
        check(m.wait("Claude answers", 10), "the same with a subscription", m.screen())
        check(cli_calls(box)[-1]["prompt"].strip().endswith("hurry up"), "it gets the message", cli_calls(box)[-1]["prompt"][-300:])
    finally:
        m.close()
        box.remove()


GOAL = {"goal": "Make it", "requirements": ["a"], "not_acceptable": ["b"], "done_when": ["c"]}


@test
def goal_rounds(check):
    def script(body):
        text = last_user(body)
        if not body.get("tools"):
            return reply("x")
        if body["messages"][-1]["role"] == "tool":
            return reply("done tool")
        if "[/goal] The user" in text:
            return reply(tools=[("goal_set", GOAL)])
        if "[/goal, round 5]" in text:
            return reply(tools=[("goal_done", {"summary": "all verified"})])
        return reply("working on it")

    m = check.maki(script)
    m.ready()
    m.send("/goal build a thing")
    check(m.wait("Goal finished after 5 rounds", 30), "goal_set, five rounds on its own, goal_done", m.screen())
    time.sleep(2)
    count = len(m.main_chats())
    time.sleep(1.5)
    check(len(m.main_chats()) == count, "goal_done stops the loop")


@test
def goal_pause_and_retry(check):
    mode = {"m": "stream"}

    def script(body):
        text = last_user(body)
        if body["messages"][-1]["role"] == "tool":
            return reply("done tool")
        if "[/goal] The user" in text:
            return reply(tools=[("goal_set", GOAL)])
        if "[/goal, round" in text or "Continue exactly" in text:
            if mode["m"] == "error":
                mode["m"] = "stream"
                return reply(status=400, error="budget gone")
            return stream()
        return None

    m = check.maki(script, env={"NOMINAL_TEST_RETRY": "1"})
    m.ready()
    m.send("/goal build a thing")
    m.wait("partial3")
    m.esc_esc()
    check(m.wait("Goal paused"), "Esc Esc pauses the goal", m.screen())
    n = len(m.main_chats())
    time.sleep(1.5)
    check(len(m.main_chats()) == n, "a paused goal is not sent on")
    mode["m"] = "error"
    m.send("/goal r")
    check(m.wait("budget gone", 8), "a provider error is shown", m.screen())
    check(m.wait_chats(n + 2, 10), "and it is retried", m.screen())
    m.wait("partial2")
    m.esc_esc()
    m.wait("Goal paused")
    m.send("/goal r")
    check(m.wait("goal \u00b7 round"), "/goal r resumes", m.screen())
    m.term.kill()
    again = check.maki(script, box=m.box, args=("-c",))
    again.ready()
    check(again.wait("goal paused"), "after a restart the goal is paused", again.screen())
    time.sleep(1)
    check(not again.mock.chats(), "and nothing is sent on its own")


@test
def live_panel(check):
    command = ("/bg for i in 1 2 3; do echo \"line $i\"; printf '\\033[31mred %s\\033[0m\\n' $i; "
               "printf 'p 10%%\\rp 90%%\\rp done %s\\n' $i; sleep 1; done; printf 'caf\\351\\n'; sleep 30")
    m = check.maki(answering({"livelog": [("live_log", {"path": "tool.log", "title": "Tool build"})]}))
    m.ready()
    m.send(command)
    check(m.wait("Live output") and m.wait("line 3", 10), "/bg output appears in the panel", m.screen())
    check(m.gone(LOGO), "the start screen makes way for a command", m.screen())
    screen = m.screen()
    check("red 2" in screen and "[31m" not in screen.split("Live output")[1], "colour codes are removed", screen)
    check("p done 2" in screen and "p 90%\u2502" not in screen, "progress bars show their last state", screen)
    check(m.wait("caf\ufffd"), "a log that isn't UTF-8 is shown", m.screen())
    m.key(alt("l"), 0.8)
    check("\u25c2 1" in m.screen(), "Alt+L folds", m.screen())
    m.key(alt("l"), 0.8)
    check("line 3" in m.screen(), "and unfolds", m.screen())
    m.send("/logs off")
    check(m.gone("Live output"), "/logs off closes", m.screen())
    m.send("livelog")
    check(m.wait("Waiting for"), "live_log opens the panel before the file exists", m.screen())
    log = m.box.work / "tool.log"
    log.write_bytes(b"first\nsecond\n")
    check(m.wait("second", 4), "and follows it", m.screen())
    with open(log, "ab") as f:
        f.write(b"noise noise noise\n" * 400000 + b"the end\n")
    check(m.wait("the end", 6), "a fast growing log skips ahead", m.screen())
    begin = time.time()
    m.type("typing still works")
    check(m.wait("typing still works", 3) and time.time() - begin < 2, "the UI is not frozen", m.screen())
    m.clear_input()
    m.send("/logs off")
    log.write_bytes(b"linked\n")
    m.send("/logs tool.log")
    check(m.wait("linked"), "/logs <file>", m.screen())
    (m.box.work / "other.log").write_text("".join("other %d\n" % i for i in range(300)), "utf-8")
    m.send("/logs other.log")
    check(m.wait("other 299"), "a second log", m.screen())
    m.key(alt("r"), 0.8)
    check("other 299" in m.screen() and "fold in the panel" in m.screen(), "Alt+R opens the newest log", m.screen())
    m.key("\t", 0.8)
    check("linked" in m.screen() and "other 270" not in m.screen(), "Tab goes to the next one", m.screen())
    m.key("f", 0.8)
    check("linked" not in m.screen() and "\u25b8 tool.log" in m.screen() and "other 299" in m.screen(), "f folds that log", m.screen())
    m.key(alt("r"), 0.8)
    m.key(ESC + "[5~", 0.5)
    check("other 250" in m.screen() and "other 299" not in m.screen(), "PageUp scrolls back", m.screen())
    m.key(ESC + "[H", 0.5)
    check("other 0 " in m.screen(), "Home goes to the start", m.screen())
    with open(m.box.work / "other.log", "a") as f:
        f.write("newest line\n")
    time.sleep(1)
    check("other 0 " in m.screen(), "new lines don't move what is being read", m.screen())
    m.key(ESC + "[F", 0.5)
    check("newest line" in m.screen(), "End shows the newest", m.screen())
    m.key("x", 0.8)
    check("newest line" not in m.screen() and "\u25b8 tool.log" in m.screen(), "x takes it out of the panel", m.screen())
    check(not m.problems(), "no warnings or errors", "\n".join(m.problems())[:900])


@test
def finds_logs(check):
    slow = "echo starting > %s; for i in 1 2 3 4 5 6 7; do echo step $i >> %s; sleep 1; done; echo finished"
    m = check.maki(answering({
        "redirect": bash(slow % ("build.log", "build.log")),
        "piped": bash("(for i in 1 2 3 4 5 6 7; do echo piece $i; sleep 1; done) 2>&1 | tee sub/piped.txt"),
        "quick": bash("echo quick > quick.log")}), files={"work/sub/x": ""})
    m.ready()
    m.send("quick one")
    m.wait("done tool")
    m.send("redirect it")
    check(m.wait("Live output", 8) and m.wait("step 4", 8), "the file of a slow command is found", m.screen())
    check("\u25be quick.log" not in m.screen(), "one that ended at once is not shown")
    m.wait(lambda: m.screen().count("done tool") > 1, 15)
    m.send("/logs off")
    m.gone("Live output")
    m.send("piped one")
    check(m.wait("Live output", 8) and m.wait("piped.txt"), "a file behind tee too", m.screen())
    check(not m.problems(), "no warnings or errors", "\n".join(m.problems())[:900])


def png():
    import struct
    import zlib

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    rows = b"".join(b"\0" + b"".join(bytes((x * 8, y * 8, 200)) for x in range(32)) for y in range(32))
    head = struct.pack(">IIBBBBB", 32, 32, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", head) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


@test
def viewer(check):
    files = {"work/notes.txt": "alpha\nbeta\ngamma\n", "work/pic.png": png(), "work/sub/b.py": "def f():\n    return 1\n",
             "work/bin.dat": b"\0\1\2"}
    m = check.maki(answering({"mention": reply("See notes.txt:2 and `sub/b.py`.")}), files=files)
    m.ready()
    m.send("/view notes.txt")
    check(m.wait("2  beta"), "/view of a text file, with line numbers", m.screen())
    m.key(ENTER, 0.5)
    check(m.gone("2  beta"), "Enter closes it", m.screen())
    m.send("/view sub")
    check(m.wait("b.py") and "../" in m.screen(), "/view of a folder", m.screen())
    m.key(DOWN, 0.2)
    m.key(ENTER, 0.6)
    check(m.wait("return 1"), "arrows and Enter open a file", m.screen())
    m.key(BACKSPACE, 0.6)
    check(m.wait("../"), "Backspace goes back to the folder", m.screen())
    m.key(ESC, 0.6)
    m.send("/view pic.png")
    check(m.wait("\u2580\u2580\u2580"), "/view of a PNG", m.screen())
    m.key(ESC, 0.6)
    m.send("/view bin.dat")
    check(m.wait("not a text file"), "a binary file says so", m.screen())
    m.key(ESC, 0.6)
    m.send("mention")
    m.wait("See notes.txt")
    m.send("/view")
    check(m.wait("Files in this chat") and m.wait("notes.txt") and "b.py" in m.screen(),
          "/view lists the files of the chat", m.screen())
    m.key(ESC, 0.6)
    m.key(alt("v"), 0.5)
    check(m.wait("Files in this chat"), "Alt+V", m.screen())


@test
def ask_agent(check):
    fake = r"""import json, os, sys
sys.stdin.read()
json.dump(sorted(os.environ), open(os.path.join(os.path.dirname(__file__), "env.json"), "w"))
for e in ({"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Read", "input": {"file_path": "x.txt"}}]}},
          {"type": "result", "result": "Fake Claude says hi", "is_error": False}):
    print(json.dumps(e), flush=True)
"""
    box = Box()
    box.program("claude", fake)
    box.program("agy", "raise SystemExit(1)")
    try:
        ask = [("ask_agent", {"agent": "claude", "prompt": "say hi", "description": "greet"})]
        m = check.maki(answering({"askit": ask}), box=box)
        m.ready()
        m.send("askit")
        check(m.wait("done tool", 20), "ask_agent ran", m.screen())
        result = tool_results(m.main_chats()[-1]["body"])[-1]
        check("Fake Claude says hi" in result, "its answer goes to the model", result)
        check("Read x.txt" in m.screen(), "its progress is shown", m.screen())
        names = json.loads((box.bin / "env.json").read_text())
        check("NOMINAL_AGENT" in names, "the other agent is told that it is one", names)
        bad = [n for n in names if n == "TZ" or (n.startswith("NOMINAL_") and n != "NOMINAL_AGENT") or n in KEY_VARS.values()]
        check(not bad, "the other agent gets no keys and no TZ", bad)
    finally:
        for maki in check.makis:
            maki.term.kill()
        box.remove()


# Stand-ins for `claude` and `agy`. Every call is noted in calls.jsonl. What they do depends on a word in the prompt.
FAKE_CLI = r"""import json, os, queue, sys, threading, time
sys.stdout.reconfigure(encoding="utf-8"); sys.stdin.reconfigure(encoding="utf-8")
here, args, agy = os.path.dirname(os.path.abspath(__file__)), sys.argv[1:], "agy" in os.path.basename(__file__)
def out(e): print(json.dumps(e), flush=True)
def option(name): return args[args.index(name) + 1] if name in args else None
if agy and args == ["models"]:
    print("Fetching available models...\ngemini-4-neon-low\tNeon\ngemini-4-neon-high\tNeon\ngemini-test-only\tT"); sys.exit()
resume = option("--conversation" if agy else "--resume")
session = resume or "%s-%d" % ("agy" if agy else "cla", os.getpid())
stays, inbox, count = "--input-format" in args, queue.Queue(), 0
def text(t):
    if agy: out({"conversation_id": session, "event": "step_update", "step_update": {"step_index": 3, "state": "ACTIVE", "step_type": "agent_response", "text_delta": t}})
    else: out({"type": "stream_event", "session_id": session, "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": t}}})
def answer(prompt):
    global count
    if prompt.startswith("Read all of the file "):
        prompt = open(prompt[21:].split(" first. ")[0], encoding="utf-8").read()
    with open(os.path.join(here, "calls.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps({"agy": agy, "args": args, "prompt": prompt, "cwd": os.getcwd(), "pid": os.getpid(), "resume": session if count else resume,
                            "model": option("--model"), "env": sorted(os.environ), "agent": os.environ.get("NOMINAL_AGENT")}) + "\n")
    count += 1
    if agy: out({"event": "init", "conversation_id": session})
    else: out({"type": "system", "subtype": "init", "session_id": session})
    if stays: out({"type": "user", "session_id": session, "isReplay": True, "message": {"role": "user", "content": prompt}})
    last = prompt[-300:]
    if "breaks" in last:
        if agy: out({"event": "result", "result": {"status": "ERROR", "error": "quota is used up"}})
        else: out({"type": "result", "is_error": True, "result": "limit reached"})
        os._exit(1)
    if "slowly" in last:
        for i in range(200):
            text("part%d " % i); time.sleep(0.1)
            if not inbox.empty() and inbox.queue[0]["type"] == "control_request":
                inbox.get()
                out({"type": "control_response"})
                return out({"type": "result", "session_id": session, "is_error": True, "subtype": "error_during_execution"})
    def use(id, command): out({"type": "assistant", "session_id": session, "message": {"content": [{"type": "tool_use", "id": id, "name": "Bash", "input": {"command": command}}]}})
    def used(id, text): out({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": id, "content": text}]}})
    def background(*names): out({"type": "system", "subtype": "background_tasks_changed", "tasks": [{"task_id": "t1", "description": n, "start_time": int(time.time() * 1000)} for n in names]})
    if "steps" in last:
        use("s1", "count sheep"); time.sleep(1.2); used("s1", "x" * 8000)
    if "editfile" in last:
        for name, new in (("old.py", "new = 2\r\n"), ("made.py", "x")):
            path = os.path.join(os.getcwd(), name)
            old = open(path, newline="").read() if os.path.exists(path) else None
            open(path, "w", newline="").write(new)
            out({"type": "assistant", "session_id": session, "message": {"content": [{"type": "tool_use", "id": name, "name": "Write", "input": {"file_path": path}}]}})
            out({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": name, "content": "ok"}]},
                 "tool_use_result": {"type": "create" if old is None else "update", "filePath": path, "structuredPatch": [], "originalFile": old and old.replace("\r\n", "\n")}})
    if "holdtool" in last:
        use("h1", "sleep long")
        out({"type": "system", "subtype": "task_started", "task_id": "t1", "tool_use_id": "h1"})
        while inbox.empty(): time.sleep(0.05)
        asked = inbox.get()["request"]["subtype"]
        background("sleep long")
        out({"type": "user", "session_id": session, "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "h1", "content": "moved by " + asked}]}, "tool_use_result": {"backgroundTaskId": "t1"}})
        threading.Timer(4, lambda: inbox.put({"type": "news"})).start()
    if "usetool" in last:
        if agy: out({"conversation_id": session, "event": "step_update", "step_update": {"step_index": 2, "state": "ACTIVE", "step_type": "tool", "tool_name": "run_command", "tool_info": {"parameters": {"CommandLine": "make it"}}}})
        else: out({"type": "assistant", "session_id": session, "message": {"content": [{"type": "tool_use", "name": "Bash", "input": {"command": "make it"}}]}})
    says = "%s answers call %d" % ("Gemini" if agy else "Claude", sum(1 for _ in open(os.path.join(here, "calls.jsonl"), encoding="utf-8")))
    if "[/goal] The user" in prompt: says += ". What colour?"
    if "colour is red" in last: says += "\n\n```goal\nBuild a red thing\n```"
    if "[/goal, round 2]" in prompt: says += "\n\nGOAL DONE: it is red"
    text(says[:6]); text(says[6:])
    if agy:
        out({"conversation_id": session, "event": "step_update", "step_update": {"step_index": 3, "state": "DONE", "step_type": "agent_response", "usage": {"input_tokens": 10, "output_tokens": 5}}})
        out({"event": "result", "result": {"conversation_id": session, "status": "SUCCESS", "response": says}})
    else:
        for _ in range(2):  # one for every block, each with the same early count
            out({"type": "assistant", "session_id": session, "message": {"content": [{"type": "text", "text": says}], "usage": {"input_tokens": 2, "cache_read_input_tokens": 60000, "output_tokens": 5}}})
        out({"type": "stream_event", "session_id": session, "event": {"type": "message_delta", "delta": {}, "usage": {"input_tokens": 2, "cache_read_input_tokens": 60000, "output_tokens": 7000}}})
        out({"type": "rate_limit_event", "session_id": session, "rate_limit_info": {"unifiedWindows": {"five_hour": {"utilization": 0.37, "resetsAt": 1900000000}, "seven_day": {"utilization": 0.12, "resetsAt": 1900000000}}}})
        out({"type": "result", "session_id": session, "is_error": False, "result": says})
if stays:
    def listen():
        for line in sys.stdin: inbox.put(json.loads(line))
        inbox.put({"type": "end"})
    threading.Thread(target=listen, daemon=True).start()
    while True:
        m = inbox.get()
        if m["type"] == "end": break
        if m["type"] == "news":
            out({"type": "system", "subtype": "task_notification", "task_id": "t1", "tool_use_id": "h1", "status": "completed"})
            out({"type": "system", "subtype": "background_tasks_changed", "tasks": []})
            out({"type": "system", "subtype": "init", "session_id": session})
            out({"type": "assistant", "session_id": session, "message": {"content": [{"type": "text", "text": "Long sleep is over."}]}})
            out({"type": "result", "session_id": session, "is_error": False, "result": "Long sleep is over."})
        if m["type"] == "user": answer(m["message"]["content"])
else:
    answer(next((a[8:] for a in args if a.startswith("--print=")), "") if agy else sys.stdin.read())
"""


def cli_calls(box):
    f = box.bin / "calls.jsonl"
    return [json.loads(l) for l in f.read_text("utf-8").splitlines()] if f.exists() else []


def alive(pid):
    if WINDOWS:
        out = subprocess.run(["tasklist", "/FI", "PID eq %d" % pid, "/NH"], capture_output=True).stdout.decode("utf-8", "replace")
        return str(pid) in out
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


@test
def subscriptions(check):
    box = Box({"home/.nominal/CLAUDE.md": "MARK-CLAUDE", "home/.nominal/AGENTS.md": "MARK-AGENTS"})
    box.program("claude", FAKE_CLI)
    box.program("agy", FAKE_CLI)
    try:
        m = check.maki(box=box, keys=(), launcher=True)
        check(m.ready(), "starts without any API key", m.screen())

        def turn(text, expect):
            # Titles are asked for without tools (--tools "" or plan mode); the turns of the chat are the rest
            n = len(turns())
            m.send(text)
            check(m.wait(lambda: len(turns()) > n, 20), "sent: " + text, m.screen())
            check(m.wait(expect, 15), "answer to: " + text, m.screen())
            time.sleep(1)
            return turns()[-1]

        def turns():
            return [c for c in cli_calls(box) if "bypassPermissions" in c["args"] or "auto" in c["args"]]

        c = turn("first usetool", "Claude answers")
        check(c["model"] == "claude-opus-5-6" and not c["resume"], "Claude is the first choice", c["args"])
        check(Path(c["cwd"]).resolve() == box.work.resolve(), "it works in the chat's folder", c["cwd"])
        check("Bash make it" in m.screen().replace("`", ""), "its tools are shown", m.screen())
        system = " ".join(c["args"])
        check("MARK-CLAUDE" in system and "MARK-AGENTS" not in system and "agent run" in system, "gets CLAUDE.md and the workers", system)
        bad = [n for n in c["env"] if n.startswith(("NOMINAL_", "ANTHROPIC_")) or n == "TZ"]
        check(not bad, "gets nothing of nominal's environment", bad)
        session, first = "cla-%d" % c["pid"], c["pid"]
        check(m.wait("67.0k/400.0k"), "the context is what the last step read and wrote, of the size that was set", m.screen())
        c = turn("second", "Claude answers")
        check(c["resume"] == session and c["prompt"].strip().endswith("second") and "first" not in c["prompt"],
              "the next turn goes on in its session with only the new message", c)
        check(c["pid"] == first, "the same claude answers, none is started for it")

        switch(m, "gemini-4-neon")
        c = turn("third", "Gemini answers")
        check(c["agy"] and c["model"].startswith("gemini-4-neon-") and "first usetool" in c["prompt"] and "Claude answers" in c["prompt"],
              "Gemini takes over with the conversation so far", c)
        check("MARK-AGENTS" in c["prompt"] and "MARK-CLAUDE" not in c["prompt"], "gets AGENTS.md", c["prompt"][:900])
        switch(m, "claude-sonnet-5-6")
        c = turn("fourth", lambda: m.screen().count("Claude answers") >= 1)
        check(c["model"] == "claude-sonnet-5-6" and c["resume"] == session and "third" in c["prompt"] and "first usetool" not in c["prompt"],
              "back at Claude it hears only what it missed", c)
        check(m.wait(lambda: not alive(first), 10), "the claude with the other model has ended")

        n = len(turns())
        m.send("slowly")
        check(m.wait("part5", 20), "text appears as it is written", m.screen())
        pid = turns()[-1]["pid"]
        m.esc_esc()
        time.sleep(0.5)
        c = turn("after the stop", "Claude answers")
        check(len(turns()) == n + 2 and c["pid"] == pid, "Esc Esc ends the answer, the program goes on", c)
        check(c["prompt"].strip() == "after the stop", "and gets only the new message", c["prompt"])
        m.send("breaks")
        check(m.wait("limit reached", 15), "its error is shown", m.screen())
        c = turn("and again", "Claude answers")
        check(c["pid"] != pid and c["resume"] == session, "a claude that ended is started again in its session", c)
        m.send("/usage")
        check(m.wait("37%", 10), "/usage shows how much of the subscription is used", m.screen())
        m.key(ESC, 0.5)
        problems = [p for p in m.problems() if "limit reached" not in p]
        check(not problems, "no warnings", "\n".join(problems)[:900])
        bridge = [p for p in (box.home / ".nominal" / "bridge").iterdir() if p.name.startswith("claude-")]
        check(len(bridge) == 1, "one chat is noted for Claude", bridge)
    finally:
        for maki in check.makis:
            maki.term.kill()
        box.remove()


@test
def images(check):
    files = {"work/i%d.png" % i: png() for i in range(25)}
    calls = [("view_image", {"path": "i%d.png" % i}) for i in range(25)]
    m = check.maki(answering({"look": calls}), files=files)
    m.ready()
    m.send("look at them")
    check(m.wait("Mock answer.", 30), "25 images were looked at", m.screen())
    body = m.main_chats()[-1]["body"]
    text = json.dumps(body)
    count = text.count('"type": "image_url"')
    check(0 < count <= 20, "at most 20 images go along", count)
    check("Older image removed" in text, "older ones are replaced by a note")


@test
def user_lua(check):
    config = "home/AppData/Roaming/maki" if WINDOWS else "home/.config/maki"
    m = check.maki(files={config + "/lua/user.lua": "error('boom')\n"})
    check(m.ready(), "starts with a broken user.lua", m.screen())
    check(m.wait("user.lua has an error"), "and says so", m.screen())
    m.send("hi")
    check(m.wait("Mock answer."), "and works", m.screen())
    remote = check.maki(answering({"ping": [("notify_user", {"message": "plug it in"})]}), env={"SSH_CONNECTION": "1 2 3 4"})
    remote.ready()
    remote.send("ping")
    check(remote.wait("plug it in") and remote.wait("done tool"), "notify_user over SSH shows in the terminal", remote.screen())


def switch(m, name):
    m.send("/model")
    m.wait("Models")
    m.type(name)
    m.key(ENTER, 1.0)


def instruction_tools(check):
    def script(body):
        last = body["messages"][-1]
        if "usetool" in json.dumps(last) and "tool_result" not in json.dumps(last) and last["role"] == "user":
            return reply(reasoning="think hard", tools=bash("echo k=${ANTHROPIC_API_KEY-unset}"))
        return reply("answer %d" % len(body["messages"]), reasoning="some thought")

    def marks(m):
        body = m.main_chats()[-1]["body"]
        return [w for w in ("MARK-AGENTS", "MARK-CLAUDE") if w in system_text(body) + history_text(body)]

    def turn(m, text):
        n = len(m.main_chats())
        m.send(text)
        check(m.wait_chats(n + (2 if "usetool" in text else 1), 15), "turn " + text, m.screen())
        time.sleep(1)

    return script, marks, turn


@test
def instructions(check):
    script, marks, turn = instruction_tools(check)
    files = {"home/.nominal/AGENTS.md": "MARK-AGENTS", "home/.nominal/CLAUDE.md": "MARK-CLAUDE"}
    m = check.maki(script, keys=("vibe", "claude"), files=files)
    m.ready()
    turn(m, "usetool one")
    check(marks(m) == ["MARK-AGENTS"], "Mistral gets AGENTS.md only", marks(m))
    switch(m, "claude-opus-5-6")
    turn(m, "usetool two")
    request = m.main_chats()[-1]
    check(request["path"].startswith("/v1/messages"), "switched to anthropic", request["path"])
    check(marks(m) == ["MARK-CLAUDE"], "Claude gets CLAUDE.md only", marks(m))
    history = history_text(request["body"])
    check("usetool one" in history and '"tool_use"' in history and "k=unset" in history,
          "tool calls survive the switch to Claude; ANTHROPIC_API_KEY is hidden", history[:900])
    switch(m, "deepseek")
    turn(m, "back again")
    body = m.main_chats()[-1]["body"]
    history = history_text(body)
    check(marks(m) == ["MARK-AGENTS"], "back on Mistral: AGENTS.md only", marks(m))
    check(history.count('"tool_call_id"') == 2 and "think hard" in history, "tool calls and reasoning survive the way back",
          history[:900])

    # A second chat with another model, then back to the first
    m.key("\x10", 0.8)  # Ctrl+P: earlier chats
    m.key("\x0e", 1.0)  # Ctrl+N: a new one
    switch(m, "claude-opus-5-6")
    turn(m, "second chat")
    check(marks(m) == ["MARK-CLAUDE"], "second chat on Claude: CLAUDE.md", marks(m))
    m.key("\x10", 0.8)
    m.type("usetool one")
    m.key(ENTER, 1.2)
    turn(m, "first chat")
    body = m.main_chats()[-1]["body"]
    check("usetool one" in history_text(body) and marks(m) == ["MARK-AGENTS"], "first chat still gets AGENTS.md",
          (body["model"], marks(m)))


@test
def instructions_off(check):
    script, marks, turn = instruction_tools(check)
    files = {"home/.nominal/AGENTS.md": "MARK-AGENTS", "home/.nominal/CLAUDE.md": "MARK-CLAUDE"}
    bare = check.maki(script, keys=("vibe", "claude"))
    bare.ready()
    turn(bare, "no files")
    check(marks(bare) == [] and not bare.problems(), "both files missing is fine", bare.problems())
    off = check.maki(script, keys=("vibe", "claude"), files=files, env={"NOMINAL_NO_AGENTS_MD": "1"})
    off.ready()
    turn(off, "none please")
    check(marks(off) == [], "NOMINAL_NO_AGENTS_MD=1 leaves both out", marks(off))
    switch(off, "claude-opus-5-6")
    turn(off, "still none")
    check(marks(off) == [], "for Claude too", marks(off))


BOM = b"\xef\xbb\xbf"
ORIGINAL = {
    "crlf.txt": BOM + b"one\r\ntwo\r\nthree\r\n",
    "bin.dat": bytes(range(256)) * 8,
    "b.txt": b"x\ny\n",
    "c.txt": b"sub\n",
    "d.txt": b"d original\n",
    "e.txt": b"e original\n",
}


def read_all(work):
    return {p.relative_to(work).as_posix(): p.read_bytes() for p in work.rglob("*") if p.is_file() and ".git" not in p.parts}


def pick(m, downs=0):
    m.send("/undo")
    ok = m.wait("Files back to before which message?")
    for _ in range(downs):
        m.key(DOWN, 0.15)
    m.key(ENTER, 1.2)
    return ok


@test
def undo(check):
    box = Box({"work/" + n: data for n, data in ORIGINAL.items()})
    work = box.work
    (work / "folder").mkdir()

    def path(n):
        return str(work / n)

    def edit(n, old, new):
        return {"path": path(n), "old_string": old, "new_string": new}

    first = [("write", {"path": path("new.txt"), "content": "made by the model\n"}),
             ("edit", edit("crlf.txt", "two", "2")),
             ("multiedit", {"path": path("b.txt"), "edits": [{"old_string": "x", "new_string": "X"}]}),
             ("write", {"path": path("bin.dat"), "content": "no longer binary\n"})]
    second = [("batch", {"tool_calls": [{"tool": "edit", "parameters": edit("d.txt", "original", "changed")},
                                        {"tool": "edit", "parameters": edit("crlf.txt", "one", "1")}]}),
              ("edit", edit("crlf.txt", "three", "3")),
              ("task", {"description": "edit c", "prompt": "subwork", "subagent_type": "general"}),
              ("edit", edit("e.txt", "not there", "x")),
              ("edit", edit("folder", "a", "b")),
              ("edit", edit("missing.txt", "a", "b"))]

    def script(body):
        if not body.get("tools"):
            return reply("x")
        last = body["messages"][-1]
        text = last_user(body)
        if "subwork" in content_text(body["messages"][1]):
            return reply("sub done") if last["role"] == "tool" else reply(tools=[("edit", edit("c.txt", "sub", "SUB"))])
        if last["role"] == "tool":
            return reply("finished " + ("one" if "message one" in text else "two"))
        if "message one" in text:
            return reply(tools=first)
        if "message two" in text:
            return reply(tools=second)
        if "slowly" in text:
            return stream()
        return None

    try:
        original = read_all(work)
        m = check.maki(script, box=box)
        m.ready()
        m.send("/undo")
        check(m.wait("Nothing to undo"), "nothing to undo in a new chat", m.screen())
        m.send("message one")
        check(m.wait("finished one", 20), "first changes", m.screen())
        one = read_all(work)
        m.send("message two")
        check(m.wait("finished two", 30), "batch, subagent and refused edits run", m.screen())
        two = read_all(work)
        check(two["c.txt"] == b"SUB\n" and two["d.txt"] == b"d changed\n" and two["e.txt"] == b"e original\n",
              "the edits happened", {k: two.get(k) for k in ("c.txt", "d.txt", "e.txt")})
        check(one != original and two != one and "missing.txt" not in two, "files changed")
        time.sleep(0.5)
        check(pick(m), "/undo lists the messages", m.screen())
        check(read_all(work) == one, "undo to before message two is byte identical", diff_of(read_all(work), one))
        m.send("after undo")
        m.wait("Mock answer.")
        check("These files are as they were earlier" in history_text(m.main_chats()[-1]["body"]),
              "the model is told about the restored files")
        pick(m)  # the newest entry is the undo itself
        check(read_all(work) == two, "undoing the undo brings everything back", diff_of(read_all(work), two))
        pick(m, downs=3)
        check(read_all(work) == original, "undo to before message one: byte identical, the new file is gone",
              diff_of(read_all(work), original))
        m.send("slowly now")
        m.wait("partial2")
        m.send("/undo")
        check(m.wait("still working") and "Files back to" not in m.screen(), "/undo while the model works only says so", m.screen())
        m.esc_esc()
        m.wait("Cancelled.")
        m.send("/quit")
        m.wait(lambda: not m.term.running(), 8)
        session = next(p.stem for p in box.root.rglob("*.jsonl") if p.parent.name == "sessions")
        again = check.maki(script, box=box, args=("-r", session))
        again.ready()
        again.send("/undo")
        check(again.wait("Files back to before which message?") and "message two" in again.screen(),
              "after a restart the steps are still there", again.screen())
        again.key(ESC, 0.6)
        # A file whose present state can't be copied (too large) must be left alone
        (work / "e.txt").write_bytes(b"e original\n")
        big = b"z" * (21 * 1024 * 1024)
        (work / "bin.dat").write_bytes(big)
        pick(again, downs=again_index(again))
        check((work / "bin.dat").read_bytes() == big, "a file that can't be copied first is left alone")
        check(again.wait("Could not restore"), "and it says so", again.screen())
        check(not [p for p in again.problems() if "undo" in p], "no undo warnings", again.problems())
    finally:
        for maki in check.makis:
            maki.term.kill()
        box.remove()


def again_index(m):
    """How far down the entry of "message one" is in the open undo list, which is then closed."""
    m.send("/undo")
    m.wait("Files back to before which message?")
    rows = [l for l in m.term.lines() if "\u00b7" in l and "\u2502" in l]
    m.key(ESC, 0.6)
    return next((i for i, l in enumerate(rows) if "message one" in l), 0)


def diff_of(a, b):
    return {k: (a.get(k, b"(gone)")[:40], b.get(k, b"(gone)")[:40]) for k in set(a) | set(b) if a.get(k) != b.get(k)}


@test
def diff_commits(check):
    diff(check, "commits")


@test
def diff_no_commits(check):
    diff(check, "no commits")


@test
def diff_no_git(check):
    diff(check, "no git")


def diff(check, *kinds):
    import subprocess

    for kind in kinds:
        box = Box({"work/old.txt": "before\n"})
        if kind != "no git":
            git = ["git", "-C", str(box.work), "-c", "user.name=t", "-c", "user.email=t@t"]
            subprocess.run(git + ["init", "-q"], check=True, env=box.env())
            if kind == "commits":
                subprocess.run(git + ["add", "."], check=True, env=box.env())
                subprocess.run(git + ["commit", "-qm", "first"], check=True, env=box.env())
        calls = [("edit", {"path": str(box.work / "old.txt"), "old_string": "before", "new_string": "after"}),
                 ("write", {"path": str(box.work / "fresh.txt"), "content": "brand new\n"}),
                 ("write", {"path": str(box.work / "zlong.txt"), "content": "".join("row %d\n" % i for i in range(80))})]
        try:
            m = check.maki(answering({"change": calls}), box=box)
            m.ready()
            if kind != "no commits":
                m.send("/diff")
                check(m.wait("No changes."), kind + ": nothing changed", m.screen())
            m.send("change it")
            m.wait("done tool", 20)
            m.send("/diff")
            ok = m.wait("+after") and "-before" in m.screen()
            check(ok and "fresh.txt" in m.screen(), kind + ": /diff shows changed and new files", m.screen())
            if kind == "no git":  # git repos only name new files
                screen = m.screen()
                check(screen.find("fresh.txt") < screen.find("old.txt"), "the files are sorted", screen)
                m.key(ESC + "[F", 0.5)
                check(m.wait("+row 79"), "and a long diff is whole", m.screen())
        finally:
            for maki in check.makis:
                maki.term.kill()
            box.remove()


FAKE_NOMINAL = r"""import os, sys
with open(os.path.join(os.path.dirname(__file__), "calls.txt"), "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
"""


def menu_with_draft(check, m, open_menu, choose):
    check(open_menu(), "F1 opens the menu", m.screen())
    m.key(ESC, 0.5)
    check(m.gone("type to search"), "Esc closes it", m.screen())
    m.type("my draft")
    check(open_menu(), "F1 with a draft", m.screen())
    m.key(ESC, 0.5)
    check(m.input_line() == "my draft", "the draft stays", m.input_line())
    for label, command in (("Ask a quick side question", "/btw"), ("Work on a goal", "/goal"),
                           ("Rename this chat", "/rename"), ("show a log file", "/logs"),
                           ("Run a command", "/bg"), ("Change the folder", "/cd")):
        m.clear_input()
        m.type("my draft")
        choose(label)
        check(m.wait(command + " my draft", 3), "menu: %s puts %s before the draft" % (label, command), m.input_line())
        m.type("!")
        check(m.wait(command + " my draft!", 3), "menu: %s leaves the cursor at the end" % label, m.input_line())
        m.clear_input()


@test
def menu_drafts(check):
    menu(check, "drafts")


@test
def menu_entries(check):
    menu(check, "entries")


@test
def menu_actions(check):
    menu(check, "actions")


def menu_actions_of(check, m, box, calls, choose, entry):
    choose("API keys")
    check(m.wait(lambda: "setup" in calls()), "menu: API keys starts nominal setup", calls())
    for label, name in (("Instructions for DeepSeek", "AGENTS.md"), ("Instructions for Claude", "CLAUDE.md")):
        choose(label)
        check(m.wait(lambda: "_open" in calls() and name in calls()), "menu: %s opens %s" % (label, name), calls())
        check((box.home / ".nominal" / name).exists(), "menu: %s creates the file" % name)
    m.send("hello")
    m.wait("Mock answer.")
    entry("Copy this chat", "hello", None)
    time.sleep(0.8)
    entry("Continue after", "continue", None)
    check(m.wait_chats(2), "menu: continue sends a request", m.screen())
    time.sleep(0.8)
    n = len(m.mock.chats())
    choose("Summarize this chat")
    check(m.wait(lambda: len(m.mock.chats()) > n), "menu: compact", m.screen())
    time.sleep(1.0)
    entry("New chat", LOGO, None)
    check(not m.problems(), "no warnings or errors after all entries", "\n".join(m.problems())[:900])
    m.send("/menu")
    check(m.wait("type to search"), "/menu works too", m.screen())
    m.type("Quit")
    m.key(ENTER, 0.3)
    check(m.wait(lambda: not m.term.running(), 8), "menu: Quit", m.screen())


def menu(check, part):
    box = Box()
    fake = box.program("fake-nominal", FAKE_NOMINAL)

    def calls():
        f = box.bin / "calls.txt"
        return f.read_text() if f.exists() else ""

    try:
        m = check.maki(box=box, env={"NOMINAL_BIN": str(fake)})
        m.ready()

        def open_menu():
            m.key(F1, 0.2)
            return m.wait("type to search", 5)

        def choose(label):
            open_menu()
            m.type(label)
            m.key(ENTER, 0.3)

        if part == "drafts":
            return menu_with_draft(check, m, open_menu, choose)

        def entry(label, expect, close=ESC):
            choose(label)
            check(m.wait(expect, 6), "menu: " + label, m.screen())
            if close:
                m.key(close, 0.7)

        if part == "actions":
            return menu_actions_of(check, m, box, calls, choose, entry)
        entry("Goal: show", "No goal.", None)
        entry("Goal: pause", "No goal.", None)
        entry("Goal: resume", "No goal.", None)
        entry("Goal: end", "No goal.", None)
        entry("Stop the model", "Press Esc twice", None)
        entry("Continue after", "Nothing to continue", None)
        entry("Search in this chat", "Search")
        entry("Choose the model", "Models")
        entry("how long it thinks", "xhigh" if False else "Thinking")
        entry("Budget and tokens", "Token usage")
        entry("Look at files", "../")
        entry("Browse this folder", "../")
        entry("Insert a file", "Nothing to pick", None)
        entry("fold or unfold", "No live output", None)
        entry("read all of it", "No live output", None)
        entry("close it", LOGO, None)
        entry("running command to the background", "No command is running", None)
        entry("What is running", "Tasks")
        entry("See what changed", "No changes.", None)
        entry("Take back changes", "Nothing to undo", None)
        entry("MCP servers", "MCP")
        entry("What it remembers", "No memories", None)
        entry("Colors", "Themes")
        entry("All shortcuts", "Keybindings")
        entry("Earlier chats", "Sessions")
        check(not m.problems(), "no warnings or errors after all entries", "\n".join(m.problems())[:900])
    finally:
        for maki in check.makis:
            maki.term.kill()
        box.remove()


if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).parent))
    main()
