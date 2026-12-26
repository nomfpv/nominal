"""`nominal remote` against fake terminals: small pipe servers that follow docs/REMOTE.md, each in its own process.

    python tests/remote_launcher.py [path of nominal]

Standard library only. The default is target/release/nominal, else target/debug/nominal. Everything happens in temporary
home folders; no window is opened (NOMINAL_REMOTE_DRY). On Windows one scheduled task is made, run and removed.
"""

import asyncio
import json
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

WINDOWS = os.name == "nt"
ROOT = Path(__file__).resolve().parent.parent
PROGRAM = "nominal.exe" if WINDOWS else "nominal"
LONGEST = 4 << 20


# ---- The fake terminal (a process of its own, told what to do on its stdin)

def engine(home, mode):
    pid = os.getpid()
    key = os.urandom(16).hex()
    remote = Path(home) / ".nominal" / "remote"
    remote.mkdir(parents=True, exist_ok=True)
    name = rf"\\.\pipe\nominal-{pid}-{os.urandom(4).hex()}" if WINDOWS else str(remote / f"nominal-{pid}.sock")
    clients = []

    def report(**what):
        print(json.dumps(what), flush=True)

    class Client(asyncio.Protocol):
        def connection_made(self, transport):
            self.transport, self.held, self.greeted = transport, b"", False

        def connection_lost(self, exc):
            if self in clients:
                clients.remove(self)
                report(event="left")

        def data_received(self, data):
            self.held += data
            while b"\n" in self.held:
                line, self.held = self.held.split(b"\n", 1)
                self.line(json.loads(line))

        def line(self, message):
            if not self.greeted:
                if message.get("key") != key or message.get("hello") != 1:
                    report(event="refused")
                    self.transport.close()
                    return
                self.greeted = True
                if mode == "mute":
                    return
                clients.append(self)
                self.send({"t": "hello", "proto": 1, "pid": pid, "cwd": home, "version": "0", "cols": 80, "rows": 24})
                report(event="client")
                if mode == "deaf":
                    self.transport.pause_reading()
                return
            if message.get("do") == "spawn":
                report(event="spawn", cwd=message["cwd"])
                self.send({"t": "re", "id": message["id"], "ok": True})
                return
            report(event="got", message=message if len(json.dumps(message)) < 1000 else {"long": len(message["text"])})

        def send(self, message):
            self.transport.write(json.dumps(message).encode() + b"\n")

    def write_file(pipe_key):
        info = {"proto": 1, "pid": pid, "pipe": name, "key": pipe_key, "cwd": home, "started": int(time.time() * 1000), "version": "0"}
        part = remote / f"{pid}.tmp"
        part.write_text(json.dumps(info))
        os.replace(part, remote / f"{pid}.json")

    async def main():
        loop = asyncio.get_running_loop()
        if WINDOWS:
            await loop.start_serving_pipe(Client, name)
        else:
            await loop.create_unix_server(Client, name)
        write_file("0" * 32 if mode == "wrongkey" else key)
        commands = asyncio.Queue()

        def read():
            for line in sys.stdin:
                loop.call_soon_threadsafe(commands.put_nowait, json.loads(line))
            os._exit(0)

        threading.Thread(target=read, daemon=True).start()
        report(event="ready", pid=pid, key=key, pipe=name)
        while True:
            command = await commands.get()
            what = command["do"]
            if what == "send":
                for c in clients:
                    c.send(command["message"])
            elif what == "raw":
                for c in clients:
                    c.transport.write(command["data"].encode("latin-1"))
            elif what == "big":
                for c in clients:
                    c.send({"t": "delta", "id": command["id"], "text": "x" * command["size"]})
            elif what == "stream":
                for n in range(command["count"]):
                    for c in clients:
                        c.send({"t": "delta", "s": "s", "id": "lat", "n": n, "at": time.perf_counter_ns(), "text": "word "})
                    await asyncio.sleep(0.005)
            elif what == "exit":  # the clean way
                (remote / f"{pid}.json").unlink()
                os._exit(0)
            elif what == "die":  # leaves its file behind
                os._exit(1)

    asyncio.run(main())


# ---- The test

class Lines:
    """A process whose stdout is read as JSON lines, with the time each one arrived"""

    def __init__(self, argv, env):
        self.proc = subprocess.Popen(argv, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.new, self.seen, self.raw, self.errors = queue.Queue(), [], [], []

        def out():
            for line in self.proc.stdout:
                at = time.perf_counter_ns()
                self.raw.append(line)
                message = json.loads(line)
                message["_at"] = at
                self.new.put(message)

        def err():
            self.errors.append(self.proc.stderr.read())

        threading.Thread(target=out, daemon=True).start()
        threading.Thread(target=err, daemon=True).start()

    def send(self, message):
        data = message if isinstance(message, bytes) else json.dumps(message).encode() + b"\n"
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def expect(self, wanted, seconds=5.0, what="a line"):
        """The first line that was not taken yet and fits"""
        end = time.monotonic() + seconds
        for i, message in enumerate(self.seen):
            if wanted(message):
                return self.seen.pop(i)
        while True:
            try:
                message = self.new.get(timeout=max(0.0, end - time.monotonic()))
            except queue.Empty:
                raise AssertionError(f"waited in vain for {what}") from None
            if wanted(message):
                return message
            self.seen.append(message)


class Engine(Lines):
    def __init__(self, env, home, mode="normal"):
        super().__init__([sys.executable, str(Path(__file__).resolve()), "--engine", str(home), mode], env)
        ready = self.expect(lambda m: m["event"] == "ready", 15, "a fake terminal")
        self.pid, self.key, self.pipe = ready["pid"], ready["key"], ready["pipe"]

    def do(self, what, **more):
        self.send({"do": what, **more})


def of(pid, **fields):
    return lambda m: m.get("inst") == pid and all(m.get(k) == v for k, v in fields.items())


def re(id):
    return lambda m: m.get("t") == "re" and m.get("id") == id


def main(nominal):
    # Not mkdtemp: from an elevated shell its folder is closed to the task, which runs with the normal rights of the desktop
    root = Path(tempfile.gettempdir()) / f"nominal-remote-test-{os.urandom(6).hex()}"
    root.mkdir()
    home = root / "home"
    env = {k: v for k, v in os.environ.items() if not any(w in k.upper() for w in ("KEY", "TOKEN", "CLAUDE", "NOMINAL", "SSH_", "XDG_"))}
    for name, path in [("USERPROFILE", home), ("HOME", home), ("APPDATA", home / "AppData" / "Roaming"),
                       ("LOCALAPPDATA", home / "AppData" / "Local")]:
        path.mkdir(parents=True, exist_ok=True)
        env[name] = str(path)
    # As over SSH, so that spawn goes the long way; and without opening a window at the end of it
    env.update(SSH_CONNECTION="test", NOMINAL_REMOTE_DRY="1")
    remote = home / ".nominal" / "remote"
    engines, serves = [], []

    def start(mode="normal"):
        engines.append(Engine(env, home, mode))
        return engines[-1]

    def serve():
        serves.append(Lines([nominal, "remote", "serve"], env))
        return serves[-1]

    def cli(*args):
        return subprocess.run([nominal, "remote", *args], env=env, capture_output=True, text=True, timeout=20, check=True).stdout

    def ok(text):
        print("ok  ", text, flush=True)

    try:
        assert "No nominal is running" in cli()

        one, two = start(), start()
        s = serve()
        first = s.expect(lambda m: True)
        assert (first["t"], first["proto"], first["on"]) == ("serve", 1, True) and "inst" not in first, first
        for e in (one, two):
            info = s.expect(of(e.pid, t="inst", on=True))
            assert info["cwd"] == str(home) and "key" not in info and "pipe" not in info, info
            assert s.expect(of(e.pid, t="hello"))["cols"] == 80
        ok("two terminals at once")

        s.send({"inst": two.pid, "id": 7, "do": "stop", "s": "x"})
        assert two.expect(lambda m: m["event"] == "got")["message"]["id"] == 7
        s.send({"inst": one.pid, "id": 8, "do": "prompt", "s": "x", "text": "y" * 3_000_000})
        assert one.expect(lambda m: m["event"] == "got")["message"] == {"long": 3_000_000}
        s.send({"inst": 999999, "id": 9, "do": "stop"})
        assert s.expect(re(9))["ok"] is False
        s.send(b"this is no JSON\n")
        s.send(b"x" * (LONGEST + 5) + b"\n")
        assert "4 MB" in s.expect(re(None))["error"]
        ok("requests reach the right terminal, also 3 MB; bad ones don't stop anything")

        before = time.monotonic()
        later = start()
        s.expect(of(later.pid, t="inst", on=True))
        ok(f"a terminal that appears later is seen after {time.monotonic() - before:.2f} s (with its own start)")

        before = time.perf_counter_ns()
        one.do("big", id="three", size=3_000_000)
        big = s.expect(of(one.pid, id="three"), 10, "the 3 MB line")
        assert len(big["text"]) == 3_000_000
        ok(f"a 3 MB line arrives whole, {(big['_at'] - before) / 1e6:.0f} ms with the fake terminal's share")
        one.do("big", id="huge", size=LONGEST + 100)
        one.do("send", message={"t": "after-huge"})
        s.expect(of(one.pid, t="after-huge"))
        assert not any(m.get("id") == "huge" for m in s.seen)
        ok("a line over 4 MB is dropped")

        one.do("raw", data='nonsense\n{"t":"half\n[1,2]\n\xff\xfe\n{"t":1}{}\n\n{"t":"after-garbage"}\n')
        s.expect(of(one.pid, t="after-garbage"))
        assert not any(m.get("t") == 1 for m in s.seen)
        ok("garbage is skipped")

        wrong, mute = start("wrongkey"), start("mute")
        wrong.expect(lambda m: m["event"] == "refused")
        time.sleep(4)
        two.do("send", message={"t": "still"})
        s.expect(of(two.pid, t="still"), 1)
        assert not any(m.get("inst") in (wrong.pid, mute.pid) for m in s.seen)
        ok("a wrong key and a terminal that never says hello are not listed, the others go on")

        deaf = start("deaf")
        s.expect(of(deaf.pid, t="inst", on=True))
        for n in range(8):
            s.send({"inst": deaf.pid, "id": 100 + n, "do": "prompt", "s": "x", "text": "z" * 3_000_000})
        assert s.expect(re(107), 10)["ok"] is False
        s.send({"inst": one.pid, "id": 10, "do": "stop", "s": "x"})
        assert one.expect(lambda m: m["event"] == "got", 2)["message"]["id"] == 10
        s.expect(of(deaf.pid, t="inst", on=False), 15, "the hung terminal to be let go")
        ok("a terminal that stops reading never stops the others, and is let go")
        deaf.do("exit")

        before = time.monotonic()
        later.do("exit")
        s.expect(of(later.pid, t="inst", on=False), 1)
        ok(f"a terminal that ends is gone after {time.monotonic() - before:.2f} s")
        before = time.monotonic()
        two.do("die")
        s.expect(of(two.pid, t="inst", on=False), 2)
        while (remote / f"{two.pid}.json").exists():
            assert time.monotonic() - before < 2, "the file of a dead process stays"
            time.sleep(0.02)
        ok("a dying terminal is reported and its file removed")

        for e in (wrong, mute):
            e.do("exit")
        count = 400
        one.do("stream", count=count)
        delays = []
        for n in range(count):
            m = s.expect(of(one.pid, id="lat"), 5, f"delta {n}")
            assert m["n"] == n
            delays.append((m["_at"] - m["at"]) / 1e6)
        delays.sort()
        median, p99 = delays[count // 2], delays[count * 99 // 100]
        print(f"ok   delay of a delta, terminal to the reader of serve: median {median:.2f} ms, 99% {p99:.2f} ms, "
              f"most {delays[-1]:.2f} ms ({count} lines)")
        assert median < 5, median

        s.send({"id": 20, "do": "spawn", "cwd": str(home)})
        assert one.expect(lambda m: m["event"] == "spawn")["cwd"] == str(home)
        answer = s.expect(re(20))
        assert answer["ok"] is True and "inst" not in answer, answer
        assert not any(m.get("t") == "re" and (m.get("id") or 0) >= 1 << 50 for m in s.seen)
        s.send({"id": 21, "do": "spawn", "cwd": str(home / "not there")})
        assert "not found" in s.expect(re(21))["error"]
        s.send({"id": 22, "do": "spawn", "cwd": "relative"})
        assert s.expect(re(22))["ok"] is False
        ok("spawn is passed to a running terminal; a folder that isn't there is refused")

        projects = [home / "it's a & b; $(x)", home / "older"]
        sessions = (home / "AppData/Roaming/maki" if WINDOWS else home / ".local/state/maki") / "sessions"
        sessions.mkdir(parents=True)
        for n, project in enumerate(projects):
            project.mkdir()
            (sessions / f"id{n}.jsonl").write_text("")
            os.utime(sessions / f"id{n}.jsonl", (2000 - n, 2000 - n))
        (sessions / "cwd_latest.json").write_text(json.dumps({str(p): f"id{n}" for n, p in enumerate(projects)}))
        s.send({"id": 23, "do": "recent"})
        assert s.expect(re(23))["data"] == [str(home), str(projects[0]), str(projects[1])]
        ok("recent: the running folder, then the latest chats")

        assert str(one.pid) in cli() and "not answering" not in cli()
        assert "off" in cli("off")
        assert s.expect(lambda m: m.get("t") == "serve")["on"] is False
        s.expect(of(one.pid, t="inst", on=False), 2)
        s.send({"id": 24, "do": "spawn", "cwd": str(home)})
        assert "off" in s.expect(re(24))["error"]
        assert "Remote is off" in cli()
        cli("on")
        assert s.expect(lambda m: m.get("t") == "serve")["on"] is True
        s.expect(of(one.pid, t="inst", on=True), 2)
        ok("off and on, and the list for people")

        one.do("exit")
        s.expect(of(one.pid, t="inst", on=False), 2)
        if WINDOWS or sys.platform == "darwin":
            s.send({"id": 25, "do": "spawn", "cwd": str(projects[0])})
            answer = s.expect(re(25), 30, "the scheduled task")
            assert answer["ok"] is True, answer
            assert not list(remote.glob("spawn-*")), list(remote.glob("spawn-*"))
            if WINDOWS:
                tasks = subprocess.run(["schtasks", "/Query", "/FO", "CSV"], capture_output=True, errors="replace").stdout
                assert "nominal-remote-spawn" not in tasks, "a task stayed"
            ok("with no terminal running: a one-time task on the desktop (dry), removed afterwards")

        secrets = [x for e in engines for x in (e.key, e.pipe, e.pipe.replace("\\", "\\\\"))]
        before = time.monotonic()
        s.proc.stdin.close()
        assert s.proc.wait(2) == 0
        ok(f"ends {(time.monotonic() - before) * 1000:.0f} ms after stdin closes")
        time.sleep(0.2)
        said = b"".join(s.raw) + b"".join(s.errors)
        assert not any(x.encode() in said for x in secrets)
        ok("no key and no pipe name in anything it said")
        # Nobody reads what it says, as with a phone that sleeps: closing stdin still ends it
        three = start()
        stuck = subprocess.Popen([nominal, "remote", "serve"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            three.expect(lambda m: m["event"] == "client")
            for n in range(5):
                three.do("big", id=str(n), size=3_000_000)
            time.sleep(1)
            stuck.stdin.close()
            assert stuck.wait(2) == 0
        finally:
            if stuck.poll() is None:
                stuck.kill()
        ok("ends also while nobody reads its output")
        print("all passed")
    finally:
        for p in serves + engines:  # only what was started here
            if p.proc.poll() is None:
                p.proc.kill()
                p.proc.wait()
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--engine"]:
        engine(sys.argv[2], sys.argv[3])
    else:
        built = [ROOT / "target" / kind / PROGRAM for kind in ("release", "debug")]
        main(str(Path(sys.argv[1]).resolve() if sys.argv[1:] else next(p for p in built if p.is_file())))
