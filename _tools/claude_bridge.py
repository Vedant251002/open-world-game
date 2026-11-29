#!/usr/bin/env python3
"""Local OpenAI-compatible bridge to Claude Code, for playtesting only.

The game POSTs /v1/chat/completions here; each request runs one
`claude -p` call on the server's logged-in Claude.ai subscription.
Bound to 127.0.0.1 so nothing outside this machine can use it.

    python3 _tools/claude_bridge.py            # port 8787
    BRIDGE_MODEL=sonnet python3 _tools/claude_bridge.py

Only haiku and sonnet are allowed. Not for real players: a personal
subscription must not serve other people's requests.
"""
import json, os, re, shutil, subprocess, sys, tempfile, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("BRIDGE_PORT", "8787"))
DEFAULT = os.environ.get("BRIDGE_MODEL", "haiku")
ALLOWED = {"haiku", "sonnet"}
# A scratch working directory for the CLI (read-only sandbox), and the log
# next to this script. Both portable: Linux, macOS and Windows.
JAIL = os.environ.get("BRIDGE_CWD") or os.path.join(tempfile.gettempdir(), "claude_bridge_cwd")
LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "claude_bridge.log")
# On Windows the npm-installed CLI is a .cmd shim, which subprocess only finds
# by its full path.
CLI = shutil.which("claude") or "claude"


def pick_model(asked: str) -> str:
    asked = (asked or "").lower()
    for m in ALLOWED:
        if m in asked:
            return m
    return DEFAULT


def text_of(content) -> str:
    if isinstance(content, list):
        return "\n".join(p.get("text", "") for p in content if isinstance(p, dict))
    return str(content or "")


def run(body: dict) -> tuple[str, dict]:
    model = pick_model(body.get("model", ""))
    system, convo = [], []
    for m in body.get("messages", []):
        t = text_of(m.get("content"))
        if m.get("role") == "system":
            system.append(t)
        else:
            convo.append(f"[{m.get('role', 'user')}]\n{t}")
    prompt = "\n\n".join(convo) if len(convo) > 1 else (convo[0].split("\n", 1)[-1] if convo else "")
    cmd = [CLI, "-p", "--model", model, "--output-format", "json",
           "--tools", "", "--no-session-persistence", "--setting-sources", "",
           "--strict-mcp-config"]
    rf = body.get("response_format") or {}
    schema = (rf.get("json_schema") or {}).get("schema") if rf.get("type") == "json_schema" else None
    tools = [t["function"] for t in body.get("tools") or [] if t.get("type") == "function"]
    if tools:
        # Function calling, emulated: one schema whose "calls" array holds
        # {name, arguments} for any of the offered tools, in order.
        alts = [{"type": "object", "additionalProperties": False,
                 "properties": {"name": {"type": "string", "enum": [f["name"]]},
                                "arguments": f.get("parameters") or {"type": "object"}},
                 "required": ["name", "arguments"]} for f in tools]
        schema = {"type": "object", "additionalProperties": False,
                  "properties": {"calls": {"type": "array", "minItems": 1, "items": {"anyOf": alts}}},
                  "required": ["calls"]}
        menu = "\n".join(f"- {f['name']}: {f.get('description', '')}" for f in tools)
        system.append("You act by calling tools, in order. Put every call in `calls` as "
                      "{name, arguments}. Available tools:\n" + menu)
    if schema:
        cmd += ["--json-schema", json.dumps(schema)]
    sysp = "\n\n".join(system) or "You are a helpful assistant."
    if rf.get("type") == "json_object" and not schema:
        sysp += "\n\nReply with a single JSON object and nothing else."
    cmd += ["--system-prompt", sysp]
    t0 = time.time()
    os.makedirs(JAIL, exist_ok=True)
    p = subprocess.run(cmd, input=prompt, capture_output=True, text=True, timeout=180, cwd=JAIL)
    try:
        d = json.loads(p.stdout)
    except Exception:
        raise RuntimeError((p.stderr or p.stdout)[:400])
    if d.get("is_error"):
        raise RuntimeError(str(d.get("result"))[:400])
    out = d.get("structured_output")
    if os.environ.get("BRIDGE_DEBUG"):
        dd = os.path.join(JAIL, "bridge_dump")
        os.makedirs(dd, exist_ok=True)
        tag = ("tools-" if tools else "plain-") + time.strftime("%H%M%S") + "-" + uuid.uuid4().hex[:4]
        json.dump({"body": body, "out": out, "result": d.get("result")},
                  open(f"{dd}/{tag}.json", "w"), indent=1)
    if tools and isinstance(out, dict):
        return "", {"tool_calls": out.get("calls", []), "model": model,
                    "secs": round(time.time() - t0, 1), "schema": True,
                    "in": 0, "out": (d.get("usage") or {}).get("output_tokens", 0)}
    reply = json.dumps(out) if out is not None else str(d.get("result", ""))
    reply = re.sub(r"^```(?:json)?\s*|\s*```$", "", reply.strip())
    u = d.get("usage") or {}
    meta = {"model": model, "secs": round(time.time() - t0, 1),
            "in": u.get("input_tokens", 0) + u.get("cache_read_input_tokens", 0),
            "out": u.get("output_tokens", 0), "schema": bool(schema)}
    return reply, meta


class H(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        self._send(200, {"data": [{"id": "haiku"}, {"id": "sonnet"}]})

    def do_POST(self):
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            reply, meta = run(body)
            calls = meta.pop("tool_calls", None)
            msg = {"role": "assistant", "content": reply}
            if calls is not None:
                msg = {"role": "assistant", "content": None, "tool_calls": [
                    {"id": "call_" + uuid.uuid4().hex[:10], "type": "function",
                     "function": {"name": c.get("name", ""),
                                  "arguments": json.dumps(c.get("arguments", {}))}}
                    for c in calls]}
                meta["calls"] = [c.get("name") for c in calls]
            with open(LOG, "a") as f:
                f.write(json.dumps({"t": time.strftime("%H:%M:%S"), **meta}) + "\n")
            self._send(200, {
                "id": "cc-" + uuid.uuid4().hex[:12], "object": "chat.completion",
                "model": meta["model"], "created": int(time.time()),
                "choices": [{"index": 0, "finish_reason": "tool_calls" if calls is not None else "stop",
                             "message": msg}],
                "usage": {"prompt_tokens": meta["in"], "completion_tokens": meta["out"]},
            })
        except Exception as e:
            with open(LOG, "a") as f:
                f.write(json.dumps({"t": time.strftime("%H:%M:%S"), "error": str(e)[:300]}) + "\n")
            self._send(502, {"error": {"message": f"claude bridge: {e}"}})


if __name__ == "__main__":
    print(f"claude bridge on 127.0.0.1:{PORT} default={DEFAULT}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
