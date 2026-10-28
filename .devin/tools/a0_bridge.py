#!/usr/bin/env python3
"""a0_bridge — per-project A0 chat daemon for the Petal Gear deck.

Holds a persistent `devin acp` session per repo root so the Command Deck
can talk to A0 on any project without opening Devin tabs. Session ids
persist to <root>/.devin/a0/session.json and are resumed via session/load,
so conversations survive bridge restarts. Turn parts append to
<root>/.devin/a0/turns.jsonl — a durable chat log per project.

    python a0_bridge.py [--port 8473]

API (localhost only):
    GET  /health                         -> {ok, version, sessions}
    GET  /a0/state?root=<dir>            -> {root, session_id, busy, turns}
    GET  /a0/turns?root=<dir>&after=N    -> {turns: [...], busy}
    GET  /a0/sessions                    -> [{root, session_id, busy}]
    POST /a0/say    {"root","text"}      -> {ok, seq} | 409 busy | 400
    POST /a0/reset  {"root"}             -> drops the session (next say = new)

Events also hook into PGTK (`a0.prompt` / `a0.turn`) when pgtk serve is up.
"""
from __future__ import annotations

import collections
import json
import os
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from acp_client import AcpClient  # noqa: E402

VERSION = "0.1.0"
PORT = int(os.environ.get("A0_PORT", "8473"))
PGTK_URL = os.environ.get("PGTK_URL", "http://127.0.0.1:8741").rstrip("/")
TURNS_CAP = 400
PROMPT_TIMEOUT = 4 * 3600

SESSIONS: dict[str, "A0Session"] = {}
SESSIONS_LOCK = threading.Lock()


def hook_emit(name: str, payload: dict) -> None:
    """Best-effort PGTK hook — a0 chat mirrors into FleetDesk/console."""
    if os.environ.get("PGTK_DISABLED", "").lower() in ("1", "true", "yes"):
        return
    try:
        req = urllib.request.Request(
            f"{PGTK_URL}/hook/{name}",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"}, method="POST")
        urllib.request.urlopen(req, timeout=1.0).read()
    except Exception:
        pass


class A0Session:
    """One repo root -> one live `devin acp` session."""

    def __init__(self, root: Path):
        self.root = root
        self.client: AcpClient | None = None
        self.sid: str | None = None
        self.busy = False
        self.lock = threading.Lock()
        self.turns: collections.deque[dict] = collections.deque(maxlen=TURNS_CAP)
        self._seq = 0
        self._dir = root / ".devin" / "a0"
        self._load_turns()

    # ---- persistence ----

    @property
    def _sid_file(self) -> Path:
        return self._dir / "session.json"

    def _load_turns(self) -> None:
        try:
            for line in (self._dir / "turns.jsonl").read_text(
                    encoding="utf-8", errors="replace").splitlines():
                p = json.loads(line)
                self.turns.append(p)
                self._seq = max(self._seq, int(p.get("seq", 0)))
            try:
                saved = json.loads(self._sid_file.read_text(encoding="utf-8"))
                self.sid = saved.get("session_id")
            except Exception:
                pass
        except OSError:
            pass

    def _save_sid(self) -> None:
        try:
            self._dir.mkdir(parents=True, exist_ok=True)
            self._sid_file.write_text(
                json.dumps({"session_id": self.sid,
                            "saved": time.strftime("%Y-%m-%dT%H:%M:%SZ",
                                                   time.gmtime())}),
                encoding="utf-8")
        except OSError:
            pass

    # ---- turn parts ----

    def _add(self, kind: str, text: str) -> dict:
        self._seq += 1
        part = {"seq": self._seq, "t": time.strftime("%H:%M:%S"),
                "kind": kind, "text": str(text)}
        self.turns.append(part)
        try:
            self._dir.mkdir(parents=True, exist_ok=True)
            with open(self._dir / "turns.jsonl", "a", encoding="utf-8") as f:
                f.write(json.dumps(part) + "\n")
        except OSError:
            pass
        return part

    def _append(self, kind: str, text: str) -> None:
        """Append to the last part of the same kind (streaming chunks)."""
        if self.turns and self.turns[-1]["kind"] == kind:
            self.turns[-1]["text"] += text
            return
        self._add(kind, text)

    def _notify(self, msg: dict) -> None:
        if msg.get("method") != "session/update":
            return
        upd = msg.get("params", {}).get("update", {})
        kind = upd.get("sessionUpdate", "?")
        if kind == "agent_message_chunk":
            self._append("agent", upd.get("content", {}).get("text", ""))
        elif kind == "agent_thought_chunk":
            self._append("think", upd.get("content", {}).get("text", ""))
        elif kind in ("tool_call", "tool_call_update"):
            title = upd.get("title") or upd.get("kind") or "tool"
            status = upd.get("status", "")
            if kind == "tool_call" or status in ("completed", "failed"):
                self._add("tool", f"{title} [{status or 'running'}]")

    # ---- lifecycle ----

    def _ensure_client(self) -> str | None:
        """Spin up `devin acp` + a session. Returns an error string or None."""
        if self.client is not None and self.sid:
            return None
        try:
            self.client = AcpClient(str(self.root), on_notify=self._notify)
            init = self.client.initialize()
            if not init or "error" in (init or {}):
                self.client.close(); self.client = None
                return f"initialize failed: {init}"
            auth = self.client.authenticate()
            if auth is None or (isinstance(auth, dict) and "error" in auth):
                self.client.close(); self.client = None
                return f"authenticate failed: {auth}"
            sid = None
            if self.sid:
                s = self.client.rpc("session/load", {
                    "sessionId": self.sid, "cwd": str(self.root),
                    "mcpServers": []}, timeout=60)
                if s and "error" not in s:
                    sid = self.sid
            if not sid:
                s = self.client.new_session(str(self.root))
                if not s or "error" in s or not s.get("sessionId"):
                    self.client.close(); self.client = None
                    return f"session/new failed: {s}"
                sid = s["sessionId"]
            self.sid = sid
            self._save_sid()
            return None
        except Exception as e:
            try:
                if self.client:
                    self.client.close()
            except Exception:
                pass
            self.client = None
            return f"{type(e).__name__}: {e}"

    def say(self, text: str) -> tuple[bool, str]:
        with self.lock:
            if self.busy:
                return False, "busy"
            self.busy = True
        self._add("user", text)
        threading.Thread(target=self._turn, args=(text,), daemon=True).start()
        return True, str(self._seq)

    def _turn(self, text: str) -> None:
        err = self._ensure_client()
        if err:
            self._add("status", f"a0 offline: {err}")
            self.busy = False
            return
        hook_emit("a0.prompt", {"root": self.root.name, "text": text[:140]})
        try:
            resp = self.client.prompt(self.sid, text, timeout=PROMPT_TIMEOUT)
        except Exception as e:
            resp = {"error": f"{type(e).__name__}: {e}"}
        if resp is None or "error" in (resp or {}):
            self._add("status", f"prompt failed: {resp} — session will respawn on next message")
            self.client.close()
            self.client = None
            self.busy = False
            return
        stop = resp.get("stopReason", "?")
        self._add("status", f"turn complete [{stop}]")
        hook_emit("a0.turn", {"root": self.root.name, "stop": stop})
        self.busy = False

    def drop(self) -> None:
        try:
            if self.client:
                self.client.close()
        except Exception:
            pass
        self.client = None
        self.sid = None
        try:
            self._sid_file.unlink(missing_ok=True)
        except OSError:
            pass


def get_session(root: Path) -> A0Session:
    key = str(root.resolve())
    with SESSIONS_LOCK:
        s = SESSIONS.get(key)
        if s is None:
            s = A0Session(root.resolve())
            SESSIONS[key] = s
        return s


def _body(handler) -> dict:
    n = int(handler.headers.get("Content-Length", 0) or 0)
    if not n:
        return {}
    try:
        return json.loads(handler.rfile.read(n).decode("utf-8"))
    except Exception:
        return {}


def _root_of(args: dict, params) -> Path | None:
    raw = args.get("root") or params.get("root") or ""
    if not raw:
        return None
    p = Path(str(raw)).resolve()
    return p if p.is_dir() else None


class Handler(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        raw = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *_):
        pass

    def do_GET(self):
        from urllib.parse import urlparse, parse_qs
        u = urlparse(self.path)
        q = parse_qs(u.query)
        params = {k: v[0] for k, v in q.items()}
        if u.path == "/health":
            return self._json(200, {"ok": True, "version": VERSION,
                                    "sessions": len(SESSIONS)})
        if u.path == "/a0/state":
            root = _root_of({}, params)
            if not root:
                return self._json(400, {"ok": False, "error": "bad or missing root"})
            s = get_session(root)
            return self._json(200, {"ok": True, "root": str(root),
                                    "session_id": s.sid, "busy": s.busy,
                                    "turns": len(s.turns)})
        if u.path == "/a0/turns":
            root = _root_of({}, params)
            if not root:
                return self._json(400, {"ok": False, "error": "bad or missing root"})
            s = get_session(root)
            after = int(params.get("after", "0") or 0)
            limit = int(params.get("lines", "200") or 200)
            parts = [p for p in s.turns if p["seq"] > after][-limit:]
            return self._json(200, {"ok": True, "busy": s.busy,
                                    "session_id": s.sid, "turns": parts})
        if u.path == "/a0/sessions":
            return self._json(200, {"ok": True, "sessions": [
                {"root": k, "session_id": s.sid, "busy": s.busy,
                 "turns": len(s.turns)}
                for k, s in SESSIONS.items()]})
        return self._json(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        from urllib.parse import urlparse
        u = urlparse(self.path)
        body = _body(self)
        if u.path == "/a0/say":
            root = _root_of(body, {})
            if not root:
                return self._json(400, {"ok": False, "error": "bad or missing root"})
            text = str(body.get("text", "")).strip()
            if not text:
                return self._json(400, {"ok": False, "error": "empty text"})
            s = get_session(root)
            ok, seq = s.say(text)
            return self._json(200 if ok else 409,
                              {"ok": ok, "seq": seq,
                               "error": None if ok else seq})
        if u.path == "/a0/reset":
            root = _root_of(body, {})
            if not root:
                return self._json(400, {"ok": False, "error": "bad or missing root"})
            get_session(root).drop()
            return self._json(200, {"ok": True})
        return self._json(404, {"ok": False, "error": "not found"})


def main() -> int:
    port = PORT
    if "--port" in sys.argv:
        i = sys.argv.index("--port")
        if i + 1 < len(sys.argv):
            port = int(sys.argv[i + 1])
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(f"a0_bridge -> http://127.0.0.1:{port} (Ctrl+C to stop)")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
