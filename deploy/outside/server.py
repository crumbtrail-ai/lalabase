"""Sandbox for the outside services Lalabase talks to: the language model (chat, embeddings, list of models) and the push relay.

The same question always gets the same answer: vectors come from the words of a text, so related texts are near each other.
"""
import hashlib
import json
import math
import random
import re
import ssl
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

PUSHES = []


def vector(text, size):
    out = [0.0] * size
    for word in re.findall(r"\w+", str(text).lower())[:4000] or ["empty"]:
        r = random.Random(word[:6])
        for _ in range(12):
            out[r.randrange(size)] += r.choice((-1.0, 1.0))
    length = math.sqrt(sum(x * x for x in out)) or 1.0
    return [round(x / length, 7) for x in out]


def words(text):
    return max(1, len(re.findall(r"\S+", str(text))))


def said(message):
    c = message.get("content")
    return c if isinstance(c, str) else " ".join(p.get("text", "") for p in c or [] if isinstance(p, dict))


def answer(messages, wants_json):
    last = said(next((m for m in reversed(messages) if m.get("role") == "user"), messages[-1]))
    keys = [w for w in dict.fromkeys(re.findall(r"[^\W\d_]{5,}", last))][:8]
    if wants_json:
        return json.dumps({"summary": "About " + ", ".join(keys[:4]), "items": keys})
    return "In short: this is about %s.\n\n- %s\n" % (", ".join(keys[:3]) or "nothing in particular", "\n- ".join(keys[3:]) or "No open points")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        print(self.headers.get("Host", "-") if self.headers else "-", a[0] % a[1:], flush=True)

    def send(self, code, body, kind="application/json", **headers):
        body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/up":
            return self.send(200, {"ok": True})
        if path == "/pushes":
            return self.send(200, PUSHES[-200:])
        if "wrong" in self.headers.get("Authorization", ""):
            return self.send(401, {"error": {"message": "Incorrect API key provided.", "type": "invalid_request_error", "code": "invalid_api_key"}})
        if path == "/v1/models":
            ids = ["gpt-4o", "gpt-4o-mini", "gpt-4.1", "gpt-5-mini", "text-embedding-3-small", "text-embedding-3-large"]
            return self.send(200, {"object": "list", "data": [{"id": i, "object": "model", "created": 1700000000 + n * 1000, "owned_by": "system"} for n, i in enumerate(ids)]})
        return self.send(404, {"error": {"message": "Unknown request URL", "type": "invalid_request_error"}})

    def do_POST(self):
        host, path = (self.headers.get("Host") or "").split(":")[0], urlsplit(self.path).path
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        time.sleep(random.uniform(0.02, 0.15))
        if host == "push.example.com":
            if "/gone" in path:
                return self.send(410, {"reason": "subscription expired"})
            PUSHES.append({"path": path, "topic": self.headers.get("Topic"), "at": time.time()})
            return self.send(201, b"", "text/plain")
        if "wrong" in self.headers.get("Authorization", ""):
            return self.send(401, {"error": {"message": "Incorrect API key provided.", "type": "invalid_request_error", "code": "invalid_api_key"}})
        data = json.loads(raw or b"{}")
        if path == "/v1/embeddings":
            texts = data.get("input", "")
            texts = texts if isinstance(texts, list) else [texts]
            size = data.get("dimensions") or (3072 if "large" in data.get("model", "") else 1536)
            n = sum(words(t) for t in texts)
            return self.send(200, {"object": "list", "model": data.get("model"), "data": [{"object": "embedding", "index": i, "embedding": vector(t, size)} for i, t in enumerate(texts)],
                                   "usage": {"prompt_tokens": n, "total_tokens": n}})
        if path == "/v1/chat/completions":
            messages = data.get("messages") or [{"role": "user", "content": ""}]
            text = answer(messages, "json" in json.dumps(data.get("response_format") or {}))
            asked = sum(words(said(m)) for m in messages)
            usage = {"prompt_tokens": asked, "completion_tokens": words(text), "total_tokens": asked + words(text)}
            base = {"id": "chatcmpl-" + hashlib.sha256(raw).hexdigest()[:20], "created": int(time.time()), "model": data.get("model")}
            if not data.get("stream"):
                return self.send(200, {**base, "object": "chat.completion", "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}], "usage": usage})
            out = []
            for part in re.findall(r"\S+\s*|\s+", text):
                out.append({**base, "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {"content": part}, "finish_reason": None}]})
            out.append({**base, "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
            out.append({**base, "object": "chat.completion.chunk", "choices": [], "usage": usage})
            return self.send(200, "".join("data: %s\n\n" % json.dumps(o) for o in out).encode() + b"data: [DONE]\n\n", "text/event-stream")
        return self.send(404, {"error": {"message": "Unknown request URL", "type": "invalid_request_error"}})


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64


plain, secure = Server(("0.0.0.0", 8080), Handler), Server(("0.0.0.0", 443), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/certs/server.crt", "/certs/server.key")
secure.socket = context.wrap_socket(secure.socket, server_side=True, do_handshake_on_connect=False)
threading.Thread(target=plain.serve_forever, daemon=True).start()
print("answering", flush=True)
secure.serve_forever()
