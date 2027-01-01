"""`nominal agent` end to end against the mock API: NOMINAL_MAKI=/path/to/maki python tests/agent.py"""

import re
import subprocess
import sys
import time

import e2e
from e2e import FAKE_CLI, Box, cli_calls, content_text, maki_path, nominal_path, test, tool_results
from mock import Mock, reply

e2e.TESTS.clear()


class Agent:
    def __init__(self, script):
        self.box, self.mock = Box(), Mock(script)
        self.env = self.box.env()
        self.env.update(NOMINAL_MAKI=maki_path(), MISTRAL_API_KEY_VIBE="fake-key-for-tests", MISTRAL_VIBE_BASE_URL=self.mock.url)

    def start(self, *args):
        return subprocess.Popen([nominal_path(), "agent", *args], cwd=self.box.work, env=self.env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8")

    def run(self, *args):
        p = self.start(*args)
        out = p.communicate(timeout=60)[0]
        return p.returncode, out

    def wait_chats(self, n):
        end = time.time() + 20
        while len(self.mock.chats()) < n and time.time() < end:
            time.sleep(0.05)
        return len(self.mock.chats()) >= n

    def close(self):
        self.mock.close()
        self.box.remove()


def one_call(*tools):
    """First turn: the tools. Then a report."""
    return lambda body, *_: reply("the report") if tool_results(body) else reply(tools=tools)


@test
def full(check):
    a = Agent(one_call(("write", {"path": "new.txt", "content": "hello"}), ("ask_agent", {"agent": "claude", "prompt": "x"})))
    code, out = a.run("run", "--name", "t", "make a file")
    check(code == 0 and "the report" in out, "runs and reports", out)
    check((a.box.work / "new.txt").exists(), "may write", out)
    check(all(c["body"].get("metadata", {}).get("call_source") == "vibe_code" for c in a.mock.chats()), "bills the Vibe budget")
    code, out = a.run("list")
    check("done" in out, "is in the list", out)
    a.close()


@test
def read_only(check):
    a = Agent(one_call(("write", {"path": "new.txt", "content": "x"}), ("insert_lines", {"path": "old.txt", "line": 1, "content": "x"}),
                       ("bash", {"command": "echo x > shell.txt"}), ("read", {"path": "old.txt", "limit": 0})))
    (a.box.work / "old.txt").write_text("original\n")
    code, out = a.run("run", "--read-only", "look at it")
    names = sorted(p.name for p in a.box.work.iterdir())
    check(names == ["old.txt"] and (a.box.work / "old.txt").read_text() == "original\n", "changes nothing", names)
    results = tool_results(a.mock.chats()[-1]["body"])
    check(any("original" in r for r in results), "may read", results)
    offered = {t["function"]["name"] for t in a.mock.chats()[0]["body"].get("tools", [])}
    check(not offered & {"write", "bash", "insert_lines", "edit"}, "is not offered tools that write", offered)
    a.close()


@test
def other_providers(check):
    a = Agent(one_call())
    for n in ("claude", "agy"):
        a.box.program(n, FAKE_CLI)
    code, out = a.run("run", "--agent", "claude", "--model", "sonnet", "--name", "c", "do usetool")
    check(code == 0 and "Claude answers" in out, "Claude works and reports", out)
    c = cli_calls(a.box)[-1]
    check(c["model"] == "sonnet" and "do usetool" in c["prompt"] and c["agent"] == "full", "with the model asked for", c)
    first = re.search(r"agent (n\w{6}) started", out).group(1)
    code, out = a.run("run", "--resume", first, "and more")
    check(code == 0 and cli_calls(a.box)[-1]["resume"] == "cla-%d" % c["pid"], "goes on in the same session", out)

    code, out = a.run("run", "--model", "antigravity/gemini-4-neon", "--effort", "low", "--read-only", "look\nat it")
    c = cli_calls(a.box)[-1]
    check(code == 0 and "Gemini answers" in out and c["agy"], "a model named as in /model finds its program", out)
    check(c["model"] == "gemini-4-neon-low" and "plan" in c["args"] and "look\nat it" in c["prompt"], "read-only and with its effort", c)
    code, out = a.run("run", "--agent", "gemini", "breaks")
    check(code == 1 and "quota is used up" in out, "an error is told", (code, out))

    code, out = a.run("run", "--agent", "mistral", "--model", "mistral-5-flash", "hi")
    check(code == 0 and a.mock.chats()[-1]["body"]["model"] == "mistral-5-flash", "Mistral with a model by name", out)
    a.run("run", "--model", "codestral-2508", "hi")
    body = a.mock.chats()[-1]["body"]
    check(body["model"] == "codestral-2508" and "reasoning_effort" not in body, "one that can't think isn't told to", body.get("reasoning_effort"))
    code, out = a.run("models")
    check(all(m in out for m in ("mistral-vibe/mistral-5-flash", "claude-fable-5-2", "gemini-test-only")), "lists all models", out)
    a.env["NOMINAL_AGENT"] = "full"
    n = len(cli_calls(a.box))
    code, out = a.run("run", "--agent", "claude", "x")
    check(code == 1 and "agent yourself" in out and len(cli_calls(a.box)) == n, "an agent can't start agents", out)
    a.close()


@test
def effort_per_model(check):
    a = Agent(one_call())
    code, out = a.run("run", "--fast", "--model", "mistral-5-flash", "hi")
    body = a.mock.chats()[-1]["body"]
    check(code == 0 and body["model"] == "mistral-5-flash" and "reasoning_effort" not in body,
          "fast drops off for a model that refuses it", (code, out, body.get("reasoning_effort")))
    code, out = a.run("run", "--fast", "--model", "deepseek-v4-1-flash-1017", "hi")
    body = a.mock.chats()[-1]["body"]
    check(code == 0 and body.get("reasoning_effort") == "none", "fast keeps off for DeepSeek", (code, out, body))
    code, out = a.run("run", "--model", "mistral-large-4", "--effort", "max", "hi")
    body = a.mock.chats()[-1]["body"]
    check(code == 0 and "reasoning_effort" not in body, "drops an effort the model doesn't support", (code, out, body))
    a.close()


@test
def stop_and_kill(check):
    slow = lambda *_: reply(chunks=["word "] * 400, chunk_delay=0.1)
    a = Agent(slow)
    p = a.start("run", "count")
    check(a.wait_chats(1), "asks the model")
    agent = re.search(r"agent (n\w{6}) started", p.stdout.readline()).group(1)
    a.run("stop", agent)
    p.communicate(timeout=20)
    check(p.returncode == 143, "stop ends it", p.returncode)

    p = a.start("run", "count")
    a.wait_chats(2)
    p.kill()
    p.wait()
    ended = False
    for _ in range(50):
        # Its maki holds the connection to the mock open; the folder can only go when it is gone
        ended = not e2e_running(a.box)
        if ended:
            break
        time.sleep(0.1)
    check(ended, "a killed run takes its maki with it")
    a.close()


def e2e_running(box):
    if e2e.WINDOWS:
        # Only the maki of these tests: workers of the user may be running too
        cmd = ["powershell", "-NoProfile", "-Command",
               "(Get-CimInstance Win32_Process -Filter \"Name='maki.exe'\" | Where-Object { $_.CommandLine -like '*stream-json*' "
               "-and $_.ExecutablePath -eq '%s' }).ProcessId" % maki_path().replace("'", "''")]
        return bool(subprocess.run(cmd, capture_output=True, text=True).stdout.strip())
    return subprocess.run(["pgrep", "-f", "maki.*stream-json"], capture_output=True).returncode == 0


if __name__ == "__main__":
    e2e.main()
