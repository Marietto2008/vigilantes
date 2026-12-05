# SPDX-License-Identifier: BSD-2-Clause
"""The client of llama-server (brief v5, 7.2), standard library only. Endpoints and fields as documented
in tools/server/README.md of llama.cpp b12181 (the pinned port, sha256 d776f0e9... checked on 2026-12-01):
GET /health (200 {"status": "ok"}, 503 while loading), POST /tokenize ({"content"} -> {"tokens": [...]}),
POST /v1/chat/completions (OpenAI style; tools with --jinja; chat_template_kwargs {"enable_thinking"};
response_format {"type": "json_object"}; "usage" and "timings" in the answer). VERIFY against the
installed binary's --help when it exists (R8). Any failure is LLMUnavailable: the caller waits (blind
mode), it never retries in a loop."""

import json
import socket
import urllib.error
import urllib.request


class LLMUnavailable(Exception):
    pass


class LLM:
    def __init__(self, base="http://127.0.0.1:8080", timeout=600, thinking=None):
        # thinking: the default for chat() calls that do not choose (None = the chat template's own default).
        # Phase 1 chose M2 with thinking on (docs/phase1-report.md, Q5/Q6).
        self.base, self.timeout, self.thinking = base.rstrip("/"), timeout, thinking

    def _req(self, method, path, body=None, timeout=None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method,
                                     headers={"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=timeout or self.timeout) as r:
                return json.loads(r.read().decode("utf-8", "replace"))
        except urllib.error.HTTPError as e:
            raise LLMUnavailable("HTTP %d on %s" % (e.code, path)) from e
        except (urllib.error.URLError, socket.timeout, ConnectionError, ValueError, OSError) as e:
            raise LLMUnavailable("%s on %s" % (e, path)) from e

    def healthy(self):
        try:
            return self._req("GET", "/health", timeout=5).get("status") == "ok"
        except LLMUnavailable:
            return False

    def count_tokens(self, text):
        r = self._req("POST", "/tokenize", {"content": text}, timeout=30)
        t = r.get("tokens")
        if not isinstance(t, list):
            raise LLMUnavailable("bad /tokenize answer")
        return len(t)

    def chat(self, messages, tools=None, max_tokens=2048, temperature=0.2, thinking=None, json_mode=False):
        """One completion. Returns (message dict, usage dict)."""
        body = {"model": "vigilantes", "messages": messages, "max_tokens": max_tokens,
                "temperature": temperature, "stream": False}
        if tools:
            body["tools"] = tools
        if thinking is None:
            thinking = self.thinking
        if thinking is not None:
            body["chat_template_kwargs"] = {"enable_thinking": bool(thinking)}
        if json_mode:
            body["response_format"] = {"type": "json_object"}
        r = self._req("POST", "/v1/chat/completions", body)
        try:
            msg = r["choices"][0]["message"]
        except (KeyError, IndexError, TypeError) as e:
            raise LLMUnavailable("bad completion answer") from e
        if not isinstance(msg, dict):
            raise LLMUnavailable("bad completion message")
        return msg, r.get("usage") or {}
