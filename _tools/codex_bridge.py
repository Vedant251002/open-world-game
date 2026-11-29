#!/usr/bin/env python3
"""Local OpenAI-compatible bridge to the Codex CLI (ChatGPT login), for playtesting only.

The game POSTs /v1/chat/completions here; each request runs one
`codex exec` call on the server's logged-in ChatGPT account.
Bound to 127.0.0.1 so nothing outside this machine can use it.

    python3 _tools/codex_bridge.py             # port 8788, gpt-6-luna
    BRIDGE_MODEL=gpt-6.2-sol python3 _tools/codex_bridge.py

Only the models in ALLOWED are used. Not for real players: a personal
subscription must not serve other people's requests.
"""
import json, os, re, shutil, subprocess, sys, tempfile, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("BRIDGE_PORT", "8788"))
DEFAULT = os.environ.get("BRIDGE_MODEL", "gpt-6-luna")
ALLOWED = {"gpt-6-luna", "gpt-6.2-sol", "gpt-6.1-terra"}
EFFORT = os.environ.get("BRIDGE_EFFORT", "none")
# A scratch working directory for the CLI (read-only sandbox), and the log
# next to this script. Both portable: Linux, macOS and Windows.
JAIL = os.environ.get("BRIDGE_CWD") or os.path.join(tempfile.gettempdir(), "codex_bridge_cwd")
LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "codex_bridge.log")
# On Windows the npm-installed CLI is a .cmd shim, which subprocess only finds
# by its full path.
CLI = shutil.which("codex") or "codex"


def pick_model(asked: str) -> str:
    asked = (asked or "").lower()
    for m in ALLOWED:
        if m == asked:
            return m
    return DEFAULT


def text_of(content) -> str:
    if isinstance(content, list):
        return "\n".join(p.get("text", "") for p in content if isinstance(p, dict))
    return str(content or "")


def _strict(schema):
    """OpenAI structured outputs need additionalProperties:false and all keys required."""
    if isinstance(schema, dict):
        if schema.get("type") == "object" and "properties" in schema:
            schema.setdefault("additionalProperties", False)
            schema["required"] = list(schema["properties"].keys())
        for v in list(schema.values()):
            _strict(v)
    elif isinstance(schema, list):
        for v in schema:
            _strict(v)
    return schema


def run(body: dict) -> tuple[str, dict]:
    model = pick_model(body.get("model", ""))
    system, convo = [], []
    for m in body.get("messages", []):
        t = text_of(m.get("content"))
        if m.get("role") == "system":
            system.append(t)
        else:
            convo.append(f"[{m.get('role', 'user')}]\n{t}")
    rf = body.get("response_format") or {}
    schema = (rf.get("json_schema") or {}).get("schema") if rf.get("type") == "json_schema" else None
    tools = [t["function"] for t in body.get("tools") or [] if t.get("type") == "function"]
    if tools:
        alts = [{"type": "object", "additionalProperties": False,
                 "properties": {"name": {"type": "string", "enum": [f["name"]]},
                                "arguments": {"type": "string",
                                              "description": "JSON-encoded arguments object for " + f["name"] + ": "
                                              + json.dumps(f.get("parameters") or {})}},
                 "required": ["name", "arguments"]} for f in tools]
        schema = {"type": "object", "additionalProperties": False,
                  "properties": {"calls": {"type": "array", "items": {"anyOf": alts}}},
                  "required": ["calls"]}
        menu = "\n".join(f"- {f['name']}: {f.get('description', '')}" for f in tools)
        system.append("You act by calling tools, in order. Put every call in `calls` as {name, arguments}, "
                      "where arguments is a JSON-encoded object string. Make at least one call. Available tools:\n" + menu)
    elif schema:
        import copy
        schema = _strict(copy.deepcopy(schema))
    sysp = "\n\n".join(system) or "You are a helpful assistant."
    if rf.get("type") == "json_object" and not schema:
        sysp += "\n\nReply with a single JSON object and nothing else."
    prompt = ("You are the backend AI of a video game. Answer directly from the instructions below; the tools listed there are available to you.\n\n"
              "# Instructions\n" + sysp + "\n\n# Conversation\n" + "\n\n".join(convo))
    os.makedirs(JAIL, exist_ok=True)
    tag = uuid.uuid4().hex[:8]
    outf, schf = f"{JAIL}/out_{tag}.txt", f"{JAIL}/schema_{tag}.json"
    cmd = [CLI, "exec", "-m", model, "-c", f"model_reasoning_effort={EFFORT}", "--skip-git-repo-check",
           "--ephemeral", "--ignore-rules", "-s", "read-only", "-o", outf]
    if schema:
        json.dump(schema, open(schf, "w"))
        cmd += ["--output-schema", schf]
    cmd += ["-"]
    t0 = time.time()
    p = subprocess.run(cmd, input=prompt, capture_output=True, text=True, timeout=80, cwd=JAIL)
    try:
        raw = open(outf).read().strip()
    except FileNotFoundError:
        raise RuntimeError((p.stderr or p.stdout)[-400:])
    finally:
        for f in (outf, schf):
            if os.path.exists(f):
                os.remove(f)
    if not raw:
        raise RuntimeError((p.stderr or "empty reply")[-400:])
    raw = re.sub(r"^```(?:json)?\s*|\s*```$", "", raw)
    m = re.search(r"tokens used\s*\n?\s*([\d,]+)", p.stderr or "")
    toks = int(m.group(1).replace(",", "")) if m else 0
    if os.environ.get("BRIDGE_DEBUG"):
        dd = os.path.join(JAIL, "bridge_dump")
        os.makedirs(dd, exist_ok=True)
        json.dump({"body": body, "raw": raw}, open(f"{dd}/codex-{time.strftime('%H%M%S')}-{tag}.json", "w"), indent=1)
    meta = {"model": model, "secs": round(time.time() - t0, 1), "in": toks, "out": 0, "schema": bool(schema)}
    if tools:
        out = json.loads(raw)
        calls = []
        for c in out.get("calls", []):
            a = c.get("arguments", "{}")
            try:
                a = json.loads(a) if isinstance(a, str) else a
            except Exception:
                a = {}
            calls.append({"name": c.get("name", ""), "arguments": a})
        meta["tool_calls"] = calls
        return "", meta
    return raw, meta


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
        self._send(200, {"data": [{"id": m} for m in sorted(ALLOWED)]})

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
                "id": "cx-" + uuid.uuid4().hex[:12], "object": "chat.completion",
                "model": meta["model"], "created": int(time.time()),
                "choices": [{"index": 0, "finish_reason": "tool_calls" if calls is not None else "stop",
                             "message": msg}],
                "usage": {"prompt_tokens": meta["in"], "completion_tokens": meta["out"]},
            })
        except Exception as e:
            with open(LOG, "a") as f:
                f.write(json.dumps({"t": time.strftime("%H:%M:%S"), "error": str(e)[:300]}) + "\n")
            self._send(502, {"error": {"message": f"codex bridge: {e}"}})


if __name__ == "__main__":
    print(f"codex bridge on 127.0.0.1:{PORT} default={DEFAULT}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
