"""End-to-end tests for maki's remote control channel and `nominal remote serve`.

    python tests/remote.py [path/to/maki] [path/to/nominal]

Runs the real maki binary in a hidden PTY (via tests/e2e.py + tests/mock.py)
inside a private temporary home folder with no real keys or visible windows.
"""

import ctypes
import ctypes.wintypes as wt
import json
import os
import queue
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))

from e2e import Box, Maki  # noqa: E402
from mock import reply  # noqa: E402

WINDOWS = os.name == "nt"


class _Overlapped(ctypes.Structure):
    _fields_ = [
        ("Internal", ctypes.c_void_p),
        ("InternalHigh", ctypes.c_void_p),
        ("Offset", wt.DWORD),
        ("OffsetHigh", wt.DWORD),
        ("hEvent", wt.HANDLE),
    ]


if WINDOWS:
    _k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _k32.CreateFileW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p, wt.DWORD, wt.DWORD, wt.HANDLE]
    _k32.CreateFileW.restype = wt.HANDLE
    _k32.CreateEventW.argtypes = [ctypes.c_void_p, wt.BOOL, wt.BOOL, wt.LPCWSTR]
    _k32.CreateEventW.restype = wt.HANDLE
    _k32.ReadFile.argtypes = [wt.HANDLE, ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD), ctypes.POINTER(_Overlapped)]
    _k32.ReadFile.restype = wt.BOOL
    _k32.WriteFile.argtypes = [wt.HANDLE, ctypes.c_void_p, wt.DWORD, ctypes.POINTER(wt.DWORD), ctypes.POINTER(_Overlapped)]
    _k32.WriteFile.restype = wt.BOOL
    _k32.GetOverlappedResult.argtypes = [wt.HANDLE, ctypes.POINTER(_Overlapped), ctypes.POINTER(wt.DWORD), wt.BOOL]
    _k32.GetOverlappedResult.restype = wt.BOOL
    _k32.CancelIoEx.argtypes = [wt.HANDLE, ctypes.POINTER(_Overlapped)]
    _k32.CancelIoEx.restype = wt.BOOL
    _k32.CloseHandle.argtypes = [wt.HANDLE]
    _k32.CloseHandle.restype = wt.BOOL
    _k32.ResetEvent.argtypes = [wt.HANDLE]
    _k32.ResetEvent.restype = wt.BOOL
    _INVALID_HANDLE = wt.HANDLE(-1).value
    _ERROR_IO_PENDING = 997


class PipeClient:
    """Full-duplex JSON-lines client for a local named pipe or unix socket."""

    def __init__(self, path):
        self.closed = False
        self.queue = queue.Queue()
        self.seen = []
        self.eof = threading.Event()
        if WINDOWS:
            h = _k32.CreateFileW(path, 0xC0000000, 0, None, 3, 0x40000000, None)
            if h == _INVALID_HANDLE:
                raise OSError(ctypes.get_last_error(), f"CreateFileW({path}) failed")
            self._h = h
            self._re = _k32.CreateEventW(None, True, False, None)
            self._we = _k32.CreateEventW(None, True, False, None)
            self._wlock = threading.Lock()
        else:
            self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self._sock.connect(path)
        threading.Thread(target=self._reader, daemon=True).start()

    def _read_chunk(self):
        if not WINDOWS:
            return self._sock.recv(65536)
        buf = ctypes.create_string_buffer(65536)
        n = wt.DWORD(0)
        _k32.ResetEvent(self._re)
        ov = _Overlapped(hEvent=self._re)
        ok = _k32.ReadFile(self._h, buf, 65536, ctypes.byref(n), ctypes.byref(ov))
        if not ok:
            err = ctypes.get_last_error()
            if err != _ERROR_IO_PENDING:
                return b""
            if not _k32.GetOverlappedResult(self._h, ctypes.byref(ov), ctypes.byref(n), True):
                return b""
        return buf.raw[: n.value]

    def _reader(self):
        held = b""
        try:
            while not self.closed:
                chunk = self._read_chunk()
                if not chunk:
                    break
                at = time.perf_counter_ns()
                held += chunk
                while b"\n" in held:
                    raw, held = held.split(b"\n", 1)
                    if not raw:
                        continue
                    msg = json.loads(raw.decode("utf-8"))
                    msg["_at"] = at
                    self.queue.put(msg)
        finally:
            self.eof.set()

    def send(self, obj):
        data = (json.dumps(obj) + "\n").encode("utf-8")
        if not WINDOWS:
            self._sock.sendall(data)
            return
        with self._wlock:
            view = memoryview(data)
            while view:
                chunk = bytes(view[:65536])
                n = wt.DWORD(0)
                _k32.ResetEvent(self._we)
                ov = _Overlapped(hEvent=self._we)
                ok = _k32.WriteFile(self._h, chunk, len(chunk), ctypes.byref(n), ctypes.byref(ov))
                if not ok:
                    err = ctypes.get_last_error()
                    if err != _ERROR_IO_PENDING:
                        raise OSError(err, "WriteFile failed")
                    if not _k32.GetOverlappedResult(self._h, ctypes.byref(ov), ctypes.byref(n), True):
                        raise OSError(ctypes.get_last_error(), "GetOverlappedResult(write) failed")
                view = view[n.value :]

    def expect(self, pred, timeout=10.0, what="message"):
        end = time.monotonic() + timeout
        for i, msg in enumerate(self.seen):
            if pred(msg):
                return self.seen.pop(i)
        while True:
            left = end - time.monotonic()
            if left <= 0:
                raise AssertionError(f"timed out waiting for {what}; buffered={self.seen[-5:]}")
            try:
                msg = self.queue.get(timeout=min(left, 0.2))
            except queue.Empty:
                if self.eof.is_set():
                    raise AssertionError(f"pipe closed while waiting for {what}") from None
                continue
            if pred(msg):
                return msg
            self.seen.append(msg)

    def close(self):
        if self.closed:
            return
        self.closed = True
        if WINDOWS:
            _k32.CancelIoEx(self._h, None)
            _k32.CloseHandle(self._h)
            _k32.CloseHandle(self._re)
            _k32.CloseHandle(self._we)
        else:
            try:
                self._sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self._sock.close()


class ServeProc:
    """Drives `nominal remote serve` over stdin/stdout."""

    def __init__(self, nominal, env):
        self.proc = subprocess.Popen(
            [nominal, "remote", "serve"],
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.queue = queue.Queue()
        self.seen = []
        self.stderr = []

        def out():
            for raw in self.proc.stdout:
                at = time.perf_counter_ns()
                msg = json.loads(raw.decode("utf-8"))
                msg["_at"] = at
                self.queue.put(msg)

        def err():
            self.stderr.append(self.proc.stderr.read().decode("utf-8", "replace"))

        threading.Thread(target=out, daemon=True).start()
        threading.Thread(target=err, daemon=True).start()

    def send(self, obj):
        self.proc.stdin.write((json.dumps(obj) + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def expect(self, pred, timeout=10.0, what="serve line"):
        end = time.monotonic() + timeout
        for i, msg in enumerate(self.seen):
            if pred(msg):
                return self.seen.pop(i)
        while True:
            left = end - time.monotonic()
            if left <= 0:
                raise AssertionError(f"timed out waiting for {what}; stderr={''.join(self.stderr)!r}")
            try:
                msg = self.queue.get(timeout=min(left, 0.2))
            except queue.Empty:
                if self.proc.poll() is not None:
                    raise AssertionError(f"serve exited ({self.proc.returncode}) waiting for {what}") from None
                continue
            if pred(msg):
                return msg
            self.seen.append(msg)

    def close(self):
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except OSError:
            pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)


def wait_registry(box, timeout=15.0):
    remote_dir = box.home / ".nominal" / "remote"
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if remote_dir.is_dir():
            files = sorted(remote_dir.glob("*.json"))
            if files:
                return files[0], json.loads(files[0].read_text("utf-8"))
        time.sleep(0.05)
    raise AssertionError("registry file did not appear")


def ok(msg):
    print(f"ok   {msg}", flush=True)


def run_tests(maki_bin, nominal_bin):
    os.environ["NOMINAL_MAKI"] = maki_bin
    os.environ["NOMINAL_BIN"] = nominal_bin

    box = Box()
    init_lua = box.config / "init.lua"
    init_lua.write_text(init_lua.read_text("utf-8").replace("always_yolo = true", "always_yolo = false"), "utf-8")
    spawn_log = box.root / "spawn.log"
    fake_nominal = box.program(
        "fake-nominal",
        f"import json, os, sys\n"
        f"open({str(spawn_log)!r}, 'a', encoding='utf-8').write(json.dumps({{'argv': sys.argv[1:], 'cwd': os.getcwd()}}) + '\\n')\n",
    )

    chunk_sent_ns = {}
    turn = {"n": 0}

    def script(body):
        msgs = body.get("messages", [])
        last_user = ""
        for m in reversed(msgs):
            if m.get("role") == "user":
                c = m.get("content", "")
                last_user = c if isinstance(c, str) else json.dumps(c)
                break
        if msgs and msgs[-1].get("role") == "tool":
            return reply("Tool done.")
        if "STREAM_TEST" in last_user:
            pieces = [f"tok{i:02d} " for i in range(15)]

            class TimedPieces(list):
                def __iter__(self):
                    for p in super().__iter__():
                        chunk_sent_ns[p] = time.perf_counter_ns()
                        yield p

            return reply(chunks=TimedPieces(pieces), chunk_delay=0.04)
        if "PERM_TEST" in last_user:
            return reply(tools=[("bash", {"command": "python -c \"print(1)\"", "description": "test perm"})])
        if "QUESTION_TEST" in last_user:
            return reply(
                tools=[
                    (
                        "question",
                        {
                            "questions": [
                                {
                                    "header": "Pick",
                                    "question": "Which color?",
                                    "options": [
                                        {"label": "Red", "description": "warm"},
                                        {"label": "Blue", "description": "cool"},
                                    ],
                                }
                            ]
                        },
                    )
                ]
            )
        turn["n"] += 1
        return reply(f"Reply {turn['n']}.")

    maki = None
    clients = []
    serve = None
    try:
        maki = Maki(
            script=script,
            box=box,
            env={"NOMINAL_BIN": str(fake_nominal)},
        )
        assert maki.ready(), f"maki did not become ready:\n{maki.screen()}"

        # 1. Registry file
        reg_path, reg = wait_registry(box)
        assert reg["proto"] == 1, reg
        assert isinstance(reg["pid"], int) and reg["pid"] > 0, reg
        assert len(reg["key"]) == 32, reg
        if WINDOWS:
            assert reg["pipe"].startswith(r"\\.\pipe\nominal-"), reg
        ok(f"registry file created ({reg_path.name})")

        # 2. Wrong key is closed immediately
        bad = PipeClient(reg["pipe"])
        clients.append(bad)
        bad.send({"hello": 1, "key": "0" * 32})
        assert bad.eof.wait(3.0), "wrong key was not closed"
        assert bad.queue.empty(), "wrong key received a message"
        bad.close()
        ok("wrong key refused and closed")

        # 3. Two simultaneous clients both get hello within 3 s
        c1 = PipeClient(reg["pipe"])
        c2 = PipeClient(reg["pipe"])
        clients.extend([c1, c2])
        t0 = time.monotonic()
        c1.send({"hello": 1, "key": reg["key"]})
        c2.send({"hello": 1, "key": reg["key"]})
        h1 = c1.expect(lambda m: m.get("t") == "hello", timeout=3.0, what="hello c1")
        h2 = c2.expect(lambda m: m.get("t") == "hello", timeout=3.0, what="hello c2")
        assert h1["pid"] == reg["pid"] and h2["pid"] == reg["pid"]
        assert h1["cols"] > 0 and h1["rows"] > 0
        ok(f"two clients greeted in {(time.monotonic() - t0) * 1000:.0f} ms")

        s1 = c1.expect(lambda m: m.get("t") == "sessions", timeout=5.0, what="sessions")
        assert len(s1["list"]) >= 1
        sid = s1["list"][0]["id"]
        c2.close()

        # 4. Watch + streaming prompt + latency measurement + history ID stability
        c1.send({"id": 1, "do": "watch", "s": sid})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 1)["ok"] is True

        c1.send({"id": 2, "do": "prompt", "s": sid, "text": "STREAM_TEST"})
        re_prompt = c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 2)
        assert re_prompt["ok"] is True and re_prompt["data"] == "started", re_prompt

        stream_item_id = None
        received_text = ""
        delays_ms = []
        end_wait = time.monotonic() + 15.0
        while time.monotonic() < end_wait:
            msg = c1.expect(
                lambda m: m.get("t") in ("item", "delta", "sessions"),
                timeout=max(0.5, end_wait - time.monotonic()),
                what="stream event",
            )
            if msg["t"] == "item" and msg["item"]["kind"] == "text":
                stream_item_id = msg["item"]["id"]
                received_text = msg["item"]["text"]
                for piece, sent_ns in list(chunk_sent_ns.items()):
                    if piece in received_text:
                        delays_ms.append((msg["_at"] - sent_ns) / 1e6)
                        chunk_sent_ns.pop(piece, None)
            elif msg["t"] == "delta" and msg["id"] == stream_item_id:
                received_text += msg["text"]
                for piece, sent_ns in list(chunk_sent_ns.items()):
                    if piece in msg["text"]:
                        delays_ms.append((msg["_at"] - sent_ns) / 1e6)
                        chunk_sent_ns.pop(piece, None)
            elif msg["t"] == "sessions":
                cur = next((x for x in msg["list"] if x["id"] == sid), None)
                if cur and cur["status"] == "idle" and "tok14 " in received_text:
                    break

        assert stream_item_id is not None, "no assistant text item received"
        assert "tok14 " in received_text, f"incomplete stream: {received_text!r}"
        delays_ms.sort()
        med = delays_ms[len(delays_ms) // 2]
        p95 = delays_ms[int(len(delays_ms) * 0.95)]
        mx = delays_ms[-1]
        ok(f"streamed {len(delays_ms)} chunks; delta->pipe delay median={med:.1f} ms, p95={p95:.1f} ms, max={mx:.1f} ms")

        c1.send({"id": 3, "do": "history", "s": sid, "limit": 50})
        hist = c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 3)
        assert hist["ok"] is True
        matched = [it for it in hist["data"]["items"] if it["id"] == stream_item_id]
        assert len(matched) == 1 and matched[0]["text"] == received_text, matched
        ok("history item id and text match live stream")

        # 5. Permission ask & answer from outside
        c1.send({"id": 4, "do": "prompt", "s": sid, "text": "PERM_TEST"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 4)["ok"] is True
        ask_perm = c1.expect(lambda m: m.get("t") == "ask" and m.get("kind") == "permission", timeout=10.0, what="permission ask")
        c1.send({"id": 5, "do": "answer", "s": sid, "ask": ask_perm["id"], "key": "y"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 5)["ok"] is True
        c1.expect(lambda m: m.get("t") == "ask_done" and m.get("id") == ask_perm["id"], timeout=5.0, what="permission ask_done")
        c1.expect(
            lambda m: m.get("t") == "sessions" and any(x["id"] == sid and x["status"] == "idle" for x in m["list"]),
            timeout=15.0,
            what="idle after permission",
        )
        ok("permission ask answered from remote")

        # 6. Question tool ask & answer from outside
        c1.send({"id": 6, "do": "prompt", "s": sid, "text": "QUESTION_TEST"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 6)["ok"] is True
        ask_q = c1.expect(lambda m: m.get("t") == "ask" and m.get("kind") == "question", timeout=10.0, what="question ask")
        assert ask_q["questions"][0]["question"] == "Which color?", ask_q
        c1.send({"id": 7, "do": "answer", "s": sid, "ask": ask_q["id"], "answers": [["Blue"]]})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 7)["ok"] is True
        c1.expect(lambda m: m.get("t") == "ask_done" and m.get("id") == ask_q["id"], timeout=5.0, what="question ask_done")
        c1.expect(
            lambda m: m.get("t") == "sessions" and any(x["id"] == sid and x["status"] == "idle" for x in m["list"]),
            timeout=15.0,
            what="idle after question",
        )
        ok("question ask answered from remote")

        # 7. Screen frames + key/paste incremental diff
        c1.send({"id": 8, "do": "screen", "on": True, "fps": 15})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 8)["ok"] is True
        f1 = c1.expect(lambda m: m.get("t") == "frame" and m.get("full") is True, timeout=5.0, what="full frame")
        assert f1["cols"] > 0 and f1["rows"] > 0 and len(f1["lines"]) > 0
        c1.send({"id": 9, "do": "paste", "text": "hello-frame"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 9)["ok"] is True
        f2 = c1.expect(
            lambda m: m.get("t") == "frame" and m.get("full") is False and "hello-frame" in json.dumps(m["lines"]),
            timeout=5.0,
            what="diff frame with pasted text",
        )
        assert len(f2["lines"]) < f1["rows"]
        c1.send({"id": 10, "do": "screen", "on": False})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 10)["ok"] is True
        ok("screen full + incremental diff frame works")

        # 8. Commands, models, mode, rename, new, close
        c1.send({"id": 11, "do": "commands"})
        re_cmds = c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 11)
        assert re_cmds["ok"] is True and len(re_cmds["data"]) > 0
        c1.send({"id": 12, "do": "models"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 12)["ok"] is True
        c1.send({"id": 13, "do": "mode", "s": sid, "mode": "plan"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 13)["ok"] is True
        c1.send({"id": 14, "do": "mode", "s": sid, "mode": "build"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 14)["ok"] is True
        c1.send({"id": 15, "do": "rename", "s": sid, "title": "Remote Title"})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 15)["ok"] is True
        c1.send({"id": 16, "do": "new"})
        re_new = c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 16)
        assert re_new["ok"] is True and re_new["data"] != sid
        new_sid = re_new["data"]
        c1.send({"id": 17, "do": "close", "s": new_sid})
        assert c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 17)["ok"] is True
        ok("commands, models, mode, rename, new, close work")

        # 9. Integration with real `nominal remote serve` and `nominal remote`
        serve_env = box.env()
        serve_env["NOMINAL_REMOTE_DRY"] = "1"
        serve = ServeProc(nominal_bin, serve_env)
        s_init = serve.expect(lambda m: m.get("t") == "serve", timeout=5.0, what="serve header")
        assert s_init["proto"] == 1 and s_init["on"] is True and "inst" not in s_init
        inst_on = serve.expect(
            lambda m: m.get("t") == "inst" and m.get("inst") == reg["pid"] and m.get("on") is True,
            timeout=5.0,
            what="inst on",
        )
        assert "key" not in inst_on and "pipe" not in inst_on
        s_hello = serve.expect(
            lambda m: m.get("t") == "hello" and m.get("inst") == reg["pid"],
            timeout=3.0,
            what="hello through serve",
        )
        assert s_hello["pid"] == reg["pid"]
        serve.expect(
            lambda m: m.get("t") == "sessions" and m.get("inst") == reg["pid"],
            timeout=5.0,
            what="sessions through serve",
        )

        # CLI `nominal remote` connects simultaneously while `serve` and `c1` are connected
        cli_out = subprocess.run(
            [nominal_bin, "remote"],
            env=serve_env,
            capture_output=True,
            text=True,
            timeout=15,
            check=True,
        ).stdout
        assert str(reg["pid"]) in cli_out, cli_out
        ok("`nominal remote serve` + `nominal remote` work alongside direct client")

        # Forwarded request through serve
        serve.send({"inst": reg["pid"], "id": 100, "do": "commands"})
        re_fwd = serve.expect(lambda m: m.get("t") == "re" and m.get("id") == 100 and m.get("inst") == reg["pid"])
        assert re_fwd["ok"] is True and len(re_fwd["data"]) > 0

        # `spawn` through serve (uses 64-bit request id >= 2^50 on engine pipe)
        t_spawn = time.monotonic()
        serve.send({"id": 101, "do": "spawn", "cwd": str(box.work)})
        re_spawn = serve.expect(lambda m: m.get("t") == "re" and m.get("id") == 101 and "inst" not in m, timeout=8.0, what="spawn reply")
        assert re_spawn["ok"] is True, re_spawn
        spawn_ms = (time.monotonic() - t_spawn) * 1000
        # Wait briefly for fake-nominal to flush spawn.log
        end_log = time.monotonic() + 5.0
        while not spawn_log.exists() and time.monotonic() < end_log:
            time.sleep(0.05)
        assert spawn_log.exists(), "engine did not invoke NOMINAL_BIN pop on spawn"
        recorded = json.loads(spawn_log.read_text("utf-8").splitlines()[0])
        assert recorded["argv"] == ["pop"] and Path(recorded["cwd"]).resolve() == box.work.resolve(), recorded
        ok(f"spawn via serve answered in {spawn_ms:.0f} ms (64-bit id, dummy pop invoked)")

        # 9b. The workers of a chat (workers.lua reads the same files as the board and Alt+W)
        workers_of = lambda m: m.get("t") == "workers" and m.get("s") == sid

        def ask(do, **more):
            ask.n += 1
            c1.send({"id": ask.n, "do": do, "s": sid, **more})
            return c1.expect(lambda m: m.get("t") == "re" and m.get("id") == ask.n, what=do)

        ask.n = 200
        c1.seen.clear()
        assert ask("watch")["ok"] is True
        assert c1.expect(workers_of, what="the empty list")["list"] == []
        ok("a chat without workers: an empty list right after watch")

        agents = box.home / ".nominal" / "agents"
        marks = agents / ("chat-" + "".join(ch for ch in sid if ch.isalnum() or ch == "-")[:80])
        marks.mkdir(parents=True)
        now = int(time.time() * 1000)
        meta = {"status": "running", "started": now, "seen": now, "name": "fix the tests", "task": "Fix the failing tests.",
                "agent": "claude", "model": "claude-opus-5-5", "effort": "high", "tools": 2, "read": 100, "written": 20,
                "step": "reading a file", "cwd": str(box.work), "read_only": True}
        (agents / "w1.json").write_text(json.dumps(meta), "utf-8")
        (agents / "w1.log").write_text("  1s read a.py\n  2s ran the tests\n", "utf-8")
        t_new = time.monotonic()
        (marks / "w1").write_text("", "utf-8")
        listed = c1.expect(lambda m: workers_of(m) and m["list"], what="the new worker")["list"]
        first_ms = (time.monotonic() - t_new) * 1000
        w = listed[0]
        assert (w["id"], w["name"], w["state"], w["source"], w["stop"], w["read_only"]) == ("w1", "fix the tests", "running", "agent", True, True), w
        assert (w["model"], w["effort"], w["tools"], w["says"], w["started"]) == ("claude-opus-5-5", "high", 2, "reading a file", now), w
        assert "ended" not in w and "cost" not in w, w
        c1.expect(lambda m: m.get("t") == "sessions" and any(x["id"] == sid and x.get("workers") == {"works": 1, "all": 1, "failed": 0}
                                                             for x in m["list"]), what="the count in sessions")
        ok(f"a new worker is listed after {first_ms:.0f} ms, with its count in sessions")

        c1.seen.clear()
        assert ask("watch")["ok"] is True
        again = c1.expect(workers_of, what="the list after another watch")
        assert again["list"] == listed and abs(again["now"] - time.time() * 1000) < 5000, again
        serve.send({"inst": reg["pid"], "id": 190, "do": "watch", "s": sid})
        through = serve.expect(lambda m: workers_of(m) and m["list"], what="the workers through serve")
        assert through["inst"] == reg["pid"] and through["list"][0]["id"] == "w1", through
        serve.send({"inst": reg["pid"], "id": 191, "do": "watch", "s": None})
        ok("watch again sends the list again, with the PC's clock; through serve with inst")

        c1.seen.clear()
        time.sleep(1.6)
        c1.send({"id": 199, "do": "commands", "s": sid})
        commands = c1.expect(lambda m: m.get("t") == "re" and m.get("id") == 199)
        assert not any(workers_of(m) for m in c1.seen), "the list was sent again with nothing changed"
        assert not any(c["name"].startswith("/_") for c in commands["data"]), commands

        meta.update(step="writing the fix", tools=3, seen=int(time.time() * 1000))
        (agents / "w1.json").write_text(json.dumps(meta), "utf-8")
        c1.expect(lambda m: workers_of(m) and m["list"][0]["says"] == "writing the fix" and m["list"][0]["tools"] == 3, what="a change")
        ok("the list comes again only when something changed")

        data = ask("worker", worker="w1")["data"]
        assert data["task"] == "Fix the failing tests." and data["report"] == "" and "truncated" not in data, data
        assert [s.split(" ", 1)[1] for s in (x.strip() for x in data["steps"])] == ["read a.py", "ran the tests"], data
        assert ask("worker", worker="nobody")["ok"] is False
        ok("the details of a worker: task and steps")

        assert ask("worker_stop", worker="w1")["ok"] is True
        assert (agents / "w1.stop").exists(), "stopping wrote no stop file"
        meta.update(status="done", ended=int(time.time() * 1000), report="All tests pass.\n" + "x" * 70000)
        (agents / "w1.json").write_text(json.dumps(meta), "utf-8")
        w = c1.expect(lambda m: workers_of(m) and m["list"][0]["state"] == "done", what="the ended worker")["list"][0]
        assert w["stop"] is False and w["ended"] >= now and w["says"] == "All tests pass.", w
        data = ask("worker", worker="w1")["data"]
        assert data["truncated"] is True and len(data["report"].encode()) == 60 * 1024, len(data["report"])
        again = ask("worker_stop", worker="w1")
        assert again["ok"] is False and "ended" in again["error"], again
        ok("stop, an ended worker and a cut report")

        for i in range(2, 66):
            (agents / f"w{i}.json").write_text(json.dumps(dict(meta, started=now + i, ended=now + i)), "utf-8")
            (marks / f"w{i}").write_text("", "utf-8")
        many = c1.expect(lambda m: workers_of(m) and len(m["list"]) == 60 and m["list"][-1]["id"] == "w65", what="a long list")["list"]
        assert [w["id"] for w in many] == [f"w{i}" for i in range(6, 66)], many
        c1.expect(lambda m: m.get("t") == "sessions" and any(x["id"] == sid and x.get("workers", {}).get("all") == 65 for x in m["list"]),
                  what="all of them counted")
        ok("a long list: the newest 60, all 65 counted")
        assert ask("watch", s=None)["ok"] is True

        # 10. Clean exit removes registry file and serve reports inst off
        c1.send({"id": 20, "do": "prompt", "s": sid, "text": "/quit"})
        serve.expect(
            lambda m: m.get("t") == "inst" and m.get("inst") == reg["pid"] and m.get("on") is False,
            timeout=10.0,
            what="inst off after quit",
        )
        end_gone = time.monotonic() + 5.0
        while reg_path.exists() and time.monotonic() < end_gone:
            time.sleep(0.05)
        assert not reg_path.exists(), "registry file remained after clean exit"
        ok("registry file removed on clean exit and serve emitted inst off")

    finally:
        for c in clients:
            c.close()
        if serve is not None:
            serve.close()
        if maki is not None:
            maki.term.kill()
            maki.mock.server.shutdown()
        box.remove()


def main():
    maki_bin = sys.argv[1] if len(sys.argv) > 1 else str(ROOT / "target" / "maki-build" / "release" / ("maki.exe" if WINDOWS else "maki"))
    nominal_bin = sys.argv[2] if len(sys.argv) > 2 else str(ROOT / "target" / "release" / ("nominal.exe" if WINDOWS else "nominal"))
    assert Path(maki_bin).is_file(), f"maki binary not found: {maki_bin}"
    assert Path(nominal_bin).is_file(), f"nominal binary not found: {nominal_bin}"
    run_tests(maki_bin, nominal_bin)
    print("ALL REMOTE E2E TESTS PASSED", flush=True)


if __name__ == "__main__":
    main()
