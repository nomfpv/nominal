"""A mock of the Mistral API on 127.0.0.1 for tests/e2e.py. Standard library only.

Every request is recorded in Mock.requests. What a chat request gets back is decided by Mock.script, a function that
takes the request body and returns a reply made with reply(), or None for the default answer. Mock.local makes it a
server for local models as well: lm_studio(..), ollama(..) or any function from a path to what it answers there.
"""

import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def reply(text="", reasoning="", tools=(), prompt_tokens=1000, completion_tokens=20, status=200, error="", delay=0.0,
          chunk_delay=0.0, chunks=None, thoughts=(), tool_delay=0.0):
    """tools: (name, arguments dict) pairs. chunks: the text in pieces, chunk_delay seconds apart; thoughts: the reasoning
    the same way. tool_delay: the arguments come in small pieces, this many seconds apart."""
    return locals()


BUDGET = {
    "vibe_budget": {"initial_budget": 50, "usage_percentage": 23.4, "currency": "EUR", "reset_at": "2030-02-01T00:00:00Z"},
    "api_budget": {"initial_budget": 20, "usage_percentage": 61.0, "currency": "EUR", "reset_at": "2030-02-01T00:00:00Z"},
}


def lm_studio(models):
    """models: as LM Studio lists them in /api/v1/models. A path it doesn't know gets an error with status 200."""

    def v0(m):
        more = m.get("capabilities", {})
        return {"id": m["key"], "type": "embeddings" if m["type"] == "embedding" else "vlm" if more.get("vision") else "llm",
                "state": "loaded" if m["loaded_instances"] else "not-loaded", "max_context_length": m["max_context_length"],
                "capabilities": ["tool_use"] if more.get("trained_for_tool_use") else []}

    return lambda path: {
        "/api/v1/models": {"models": models},
        "/api/v0/models": {"object": "list", "data": [v0(m) for m in models]},
        "/v1/models": {"object": "list", "data": [{"id": m["key"], "object": "model"} for m in models]},
    }.get(path, {"error": "Unexpected endpoint or method. (%s)" % path})


def ollama(names, context=32768):
    """The first one is loaded, with this context."""
    return {
        "/api/tags": {"models": [{"name": n, "model": n} for n in names]},
        "/api/ps": {"models": [{"name": n, "model": n, "context_length": context} for n in names[:1]]},
        "/api/show": {"capabilities": ["completion", "tools"], "model_info": {"general.architecture": "x", "x.context_length": 40960}},
        "/v1/models": {"object": "list", "data": [{"id": n, "object": "model"} for n in names]},
    }.get


class Mock:
    def __init__(self, script=None, local=None):
        self.script = script
        self.local = local
        self.requests = []  # {"method", "path", "headers", "body", "time"}
        self.lock = threading.Lock()
        mock = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def record(self, body):
                with mock.lock:
                    mock.requests.append({"method": self.command, "path": self.path, "headers": dict(self.headers),
                                          "body": body, "time": time.time()})

            def send_json(self, status, value, extra=()):
                data = json.dumps(value).encode()
                self.send_response(status)
                for k, v in extra:
                    self.send_header(k, v)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                self.record(None)
                if mock.local and "/billing/" not in self.path:
                    found = mock.local(self.path.split("?")[0])
                    self.send_json(200 if found else 404, found or {"message": "not found"})
                elif self.path.endswith("/billing/budget"):
                    self.send_json(200, BUDGET)
                elif self.path.endswith("/models?limit=1000"):  # Anthropic
                    ids = ["claude-opus-5-6", "claude-sonnet-5-6"]
                    self.send_json(200, {"data": [{"id": i, "display_name": i, "type": "model"} for i in ids], "has_more": False})
                elif self.path.split("?")[0].endswith("/models"):
                    self.send_json(200, {"object": "list", "data": [], "models": []})
                else:
                    self.send_json(404, {"message": "not found"})

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                body = json.loads(raw or b"{}")
                self.record(body)
                if mock.local and self.path == "/api/show":
                    return self.send_json(200, mock.local(self.path))
                if not self.path.split("?")[0].endswith(("/chat/completions", "/messages")):
                    return self.send_json(404, {"message": "not found"})
                r = (mock.script and mock.script(body)) or reply("Mock answer.")
                try:
                    (self.answer_claude if "/messages" in self.path else self.answer)(body, r)
                except OSError:
                    pass  # maki hung up: the run was cancelled

            def answer(self, body, r):
                time.sleep(r["delay"])
                if r["status"] != 200:
                    # maki retries a 429 itself; the tests want the error at once
                    extra = [("x-should-retry", "false")] if r["status"] == 429 else []
                    return self.send_json(r["status"], {"error": {"message": r["error"] or "mock error"}}, extra)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                def send(choices, **extra):
                    event = {"id": "mock", "object": "chat.completion.chunk", "model": body.get("model"), "choices": choices}
                    self.wfile.write(b"data: " + json.dumps(event | extra).encode() + b"\n\n")
                    self.wfile.flush()

                def delta(d, finish=None):
                    send([{"index": 0, "delta": d, "finish_reason": finish}])

                delta({"role": "assistant", "content": ""})
                if r["reasoning"]:
                    delta({"reasoning_content": r["reasoning"]})
                for piece in r["thoughts"]:
                    delta({"reasoning_content": piece})
                    time.sleep(r["chunk_delay"])
                for piece in r["chunks"] or ([r["text"]] if r["text"] else []):
                    delta({"content": piece})
                    time.sleep(r["chunk_delay"])
                for i, (name, args) in enumerate(r["tools"]):
                    text, call = json.dumps(args), "call%d_%d" % (len(mock.requests), i)
                    size = 25 if r["tool_delay"] else len(text)
                    delta({"tool_calls": [{"index": i, "id": call, "type": "function",
                                           "function": {"name": name, "arguments": text[:size]}}]})
                    for at in range(size, len(text), size):
                        time.sleep(r["tool_delay"])
                        delta({"tool_calls": [{"index": i, "function": {"arguments": text[at:at + size]}}]})
                delta({}, "tool_calls" if r["tools"] else "stop")
                usage = {"prompt_tokens": r["prompt_tokens"], "completion_tokens": r["completion_tokens"]}
                usage["total_tokens"] = sum(usage.values())
                send([], usage=usage)
                self.wfile.write(b"data: [DONE]\n\n")

        def answer_claude(self, body, r):
            """The same reply in the format of Anthropic's Messages API."""
            time.sleep(r["delay"])
            if r["status"] != 200:
                extra = [("x-should-retry", "false")] if r["status"] == 429 else []
                return self.send_json(r["status"], {"type": "error", "error": {"type": "x", "message": r["error"] or "mock error"}}, extra)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()

            def send(kind, **data):
                self.wfile.write(("event: %s\ndata: %s\n\n" % (kind, json.dumps({"type": kind, **data}))).encode())
                self.wfile.flush()

            def block(index, start, deltas, pause=0.0):
                send("content_block_start", index=index, content_block=start)
                for d in deltas:
                    send("content_block_delta", index=index, delta=d)
                    time.sleep(pause)
                send("content_block_stop", index=index)

            send("message_start", message={"id": "m", "type": "message", "role": "assistant", "content": [],
                                           "model": body.get("model"),
                                           "usage": {"input_tokens": r["prompt_tokens"], "output_tokens": 1}})
            n = 0
            if r["reasoning"]:
                block(n, {"type": "thinking", "thinking": ""},
                      [{"type": "thinking_delta", "thinking": r["reasoning"]},
                       {"type": "signature_delta", "signature": "mock-signature"}])
                n += 1
            pieces = r["chunks"] or ([r["text"]] if r["text"] else [])
            if pieces:
                block(n, {"type": "text", "text": ""}, [{"type": "text_delta", "text": p} for p in pieces], r["chunk_delay"])
                n += 1
            for i, (name, args) in enumerate(r["tools"]):
                block(n + i, {"type": "tool_use", "id": "toolu_%d_%d" % (len(mock.requests), i), "name": name, "input": {}},
                      [{"type": "input_json_delta", "partial_json": json.dumps(args)}])
            send("message_delta", delta={"stop_reason": "tool_use" if r["tools"] else "end_turn"},
                 usage={"output_tokens": r["completion_tokens"]})
            send("message_stop")

        Handler.answer_claude = answer_claude
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = "http://127.0.0.1:%d/v1" % self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def chats(self):
        with self.lock:
            return [r for r in self.requests if r["method"] == "POST" and r["body"] and "messages" in r["body"]]

    def close(self):
        self.server.shutdown()
        self.server.server_close()
