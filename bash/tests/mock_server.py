#!/usr/bin/env python3
"""A fake OpenAI-compatible provider, so gemma.sh's transport can be tested
without a key or a network.

Behaviours are keyed off the prompt, which keeps the test readable:
  ...TOOLCALL <path>...  first round: a tool_call for read_file; second: a text answer
  ...SILENT...           says nothing for 30 s, to trip the idle budget
  anything else          "hello" + " world", streamed or blocking
Every request body is appended to --request-log so the test can assert what was
actually sent, not just what came back.
"""

import argparse
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def last_user_text(messages):
    for message in reversed(messages):
        if message.get("role") == "user":
            content = message.get("content")
            if isinstance(content, str):
                return content
            if isinstance(content, list):
                return "".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def has_tool_result(messages):
    return any(m.get("role") == "tool" for m in messages)


class Handler(BaseHTTPRequestHandler):
    request_log = "/dev/null"

    def log_message(self, *args):
        pass

    def _json(self, status, document):
        body = json.dumps(document).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _sse_head(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()

    def _sse(self, document):
        self.wfile.write(("data: " + json.dumps(document) + "\n\n").encode())
        self.wfile.flush()

    def do_GET(self):
        if self.path.rstrip("/").endswith("models"):
            self._json(200, {"data": [{"id": "mock/model-a"}, {"id": "mock/model-b"}]})
            return
        if self.path.rstrip("/").endswith("health"):
            self._json(200, {"ok": True})
            return
        self._json(404, {"error": {"message": "no such path"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode("utf-8", "replace")
        try:
            body = json.loads(raw)
        except ValueError:
            self._json(400, {"error": {"message": "request was not JSON"}})
            return
        with open(self.request_log, "a", encoding="utf-8") as handle:
            handle.write(raw + "\n")

        messages = body.get("messages") or []
        prompt = last_user_text(messages)
        streaming = bool(body.get("stream"))

        if "SILENT" in prompt:
            # Long silence: the client must give up and name its idle budget.
            time.sleep(30)
            if streaming:
                self._sse_head()
                self._sse({"choices": [{"delta": {"content": "late"}, "index": 0}]})
                self.wfile.write(b"data: [DONE]\n\n")
                return
            self._json(200, {"choices": [{"message": {"content": "late"}, "finish_reason": "stop"}]})
            return

        if ("TOOLCALL-SHELL" in prompt or "TOOLCALL" in prompt) and not has_tool_result(messages):
            # run_shell is an exec tool, so this is the path that has to ask permission.
            if "TOOLCALL-SHELL" in prompt:
                command = prompt.split("TOOLCALL-SHELL", 1)[1].strip() or "true"
                name, arguments = "run_shell", json.dumps({"command": command})
            else:
                target = prompt.split("TOOLCALL", 1)[1].strip().split()[0] if prompt.split("TOOLCALL", 1)[1].strip() else "/dev/null"
                name, arguments = "read_file", json.dumps({"path": target})
            if streaming:
                self._sse_head()
                self._sse({"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "id": "call_1", "type": "function",
                     "function": {"name": name, "arguments": ""}}]}}]})
                self._sse({"choices": [{"index": 0, "delta": {"tool_calls": [
                    {"index": 0, "function": {"arguments": arguments}}]}}]})
                self._sse({"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]})
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                return
            self._json(200, {"choices": [{"finish_reason": "tool_calls", "message": {
                "content": "", "tool_calls": [{"id": "call_1", "type": "function",
                                              "function": {"name": name, "arguments": arguments}}]}}]})
            return

        # No has_tool_result guard here: a reasoning turn is not a tool round, and the
        # guard made this branch unreachable once the session already had a tool result.
        if "EMOJI" in prompt:
            # Two Windows bugs in one response: a valid emoji (needs UTF-8 all the way to
            # the session file) and a truncated multi-byte sequence (the byte pair that
            # used to become a lone surrogate and kill json.dump).
            if streaming:
                self._sse_head()
                self._sse({"choices": [{"index": 0, "delta": {"content": "party \U0001F389 "}}]})
                self.wfile.write(b'data: {"choices":[{"index":0,"delta":{"content":"broken \xf0\x9f"}}]}\n\n')
                self._sse({"choices": [{"index": 0, "delta": {"content": "done"}}]})
                self._sse({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                return
            self._json(200, {"choices": [{"finish_reason": "stop", "message": {"content": "party \U0001F389 done"}}]})
            return

        if "THINK" in prompt:
            # A reasoning model: thoughts stream first and are not part of the answer.
            if streaming:
                self._sse_head()
                self._sse({"choices": [{"index": 0, "delta": {"reasoning_content": "thinking about it\n"}}]})
                self._sse({"choices": [{"index": 0, "delta": {"reasoning_content": "still thinking"}}]})
                self._sse({"choices": [{"index": 0, "delta": {"content": "answer text"}}]})
                self._sse({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                return
            self._json(200, {"choices": [{"finish_reason": "stop", "message": {
                "content": "answer text", "reasoning_content": "thinking about it"}}]})
            return

        if has_tool_result(messages):
            text = "all done"
        else:
            text = "hello world"

        if streaming:
            self._sse_head()
            for piece in (text[:5], text[5:]):
                if not piece:
                    continue
                self._sse({"choices": [{"index": 0, "delta": {"content": piece}}]})
            self._sse({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                       "usage": {"prompt_tokens": 11, "completion_tokens": 3}})
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            return

        self._json(200, {"choices": [{"finish_reason": "stop", "message": {"content": text}}],
                         "usage": {"prompt_tokens": 11, "completion_tokens": 3}})


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--request-log", default="/dev/null")
    args = parser.parse_args(argv)
    Handler.request_log = args.request_log
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print("mock provider on %d" % args.port, flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main(sys.argv[1:])
