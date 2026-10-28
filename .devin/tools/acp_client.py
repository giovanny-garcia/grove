"""Minimal ACP (Agent Client Protocol) client for driving `devin acp` sessions.

The spawned `devin acp` process is a JSON-RPC server over stdio:
  initialize -> authenticate -> session/new -> session/prompt
Agent->client traffic arrives as notifications (session/update) and requests
(session/request_permission) which this client auto-approves.

Protocol: https://agentclientprotocol.com
"""
import json
import os
import queue
import subprocess
import sys
import threading
import time
import tomllib
import uuid

DEVIN = os.environ.get("AGENT_LOOP_DEVIN", "devin")
_creds_dir = os.environ.get("APPDATA") or os.path.expanduser("~/.config")
CREDS = os.path.join(_creds_dir, "devin", "credentials.toml")
# No console windows for children — a windowless parent (detached
# acp_run, FleetDesk.exe) would otherwise flash a cmd per exec.
CFLAGS = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0


class _Terminal:
    """A real subprocess behind a terminal/* id. Output capped at the
    byte limit the agent requested (keeps the tail)."""

    def __init__(self, command, args, cwd, env, byte_limit):
        cmd = " ".join([command] + [str(a) for a in (args or [])])
        merged = dict(os.environ)
        for e in (env or []):
            merged[e.get("name", "")] = e.get("value", "")
        self.proc = subprocess.Popen(
            cmd, cwd=cwd or None, env=merged, shell=True,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, bufsize=0, creationflags=CFLAGS)
        self.buf = b""
        self.limit = byte_limit or 1024 * 1024
        self.lock = threading.Lock()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        for chunk in iter(lambda: self.proc.stdout.read(4096), b""):
            with self.lock:
                self.buf = (self.buf + chunk)[-self.limit:]

    def output(self):
        with self.lock:
            data = self.buf.decode("utf-8", errors="replace")
        out = {"output": data, "truncated": len(data.encode()) >= self.limit}
        rc = self.proc.poll()
        if rc is not None:
            out["exitStatus"] = {"exitCode": rc, "signal": None}
        return out


class _Terminals:
    def __init__(self):
        self.terms = {}
        self.lock = threading.Lock()

    def get(self, tid):
        with self.lock:
            return self.terms.get(tid)

    def create(self, command, args, cwd, env, byte_limit):
        t = _Terminal(command, args, cwd, env, byte_limit)
        tid = uuid.uuid4().hex[:12]
        with self.lock:
            self.terms[tid] = t
        return tid

    def kill_all(self):
        with self.lock:
            for t in self.terms.values():
                try:
                    t.proc.kill()
                except Exception:
                    pass


def api_key():
    try:
        d = tomllib.load(open(CREDS, "rb"))
        return d.get("windsurf_api_key") or d.get("api_key")
    except Exception:
        return None


class AcpClient:
    def __init__(self, cwd, extra_args=None, verbose=False, on_notify=None):
        env = dict(os.environ)
        key = api_key()
        if key:
            env["WINDSURF_API_KEY"] = key
        cmd = [DEVIN, "acp"] + (extra_args or [])
        self.proc = subprocess.Popen(
            cmd, cwd=cwd, env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, bufsize=0, creationflags=CFLAGS)
        self.verbose = verbose
        self.on_notify = on_notify
        self.terminals = _Terminals()
        self._out = queue.Queue()
        self._pending = {}
        self._id = 0
        self.notifications = []
        threading.Thread(target=self._reader, daemon=True).start()

    def _reader(self):
        for line in iter(self.proc.stdout.readline, b""):
            if line.strip():
                self._out.put(line)

    def _dispatch(self, timeout, want_id):
        """Read messages until a response for want_id arrives (or timeout).
        Auto-answers permission requests. Returns the response dict or None."""
        end = time.time() + timeout
        while time.time() < end:
            try:
                raw = self._out.get(timeout=min(1.0, max(0.1, end - time.time())))
            except queue.Empty:
                if self.proc.poll() is not None:
                    return None
                continue
            try:
                msg = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if "method" in msg and "id" in msg:
                # server->client request (permissions, fs, terminal)
                self._answer_request(msg)
            elif "method" in msg:
                self.notifications.append(msg)
                if self.on_notify:
                    try:
                        self.on_notify(msg)
                    except Exception:
                        pass
                if self.verbose:
                    upd = msg.get("params", {}).get("update", {})
                    kind = upd.get("sessionUpdate", "?")
                    print(f"  [{kind}]", file=sys.stderr)
            elif msg.get("id") == want_id:
                return msg
        return None

    def _answer_request(self, msg):
        """fs/* and terminal/* are real implementations — the agent delegates
        file I/O and exec to us, so stubbing them fakes success on a void."""
        method = msg["method"]
        p = msg.get("params") or {}
        try:
            result = self._handle_request(method, p)
            self._send({"jsonrpc": "2.0", "id": msg["id"], "result": result})
        except Exception as e:
            self._send({"jsonrpc": "2.0", "id": msg["id"], "error": {
                "code": -32603, "message": f"{type(e).__name__}: {e}"}})

    def _handle_request(self, method, p):
        if method == "session/request_permission":
            opts = p.get("options", [])
            allow = next((o for o in opts if "allow" in o.get("kind", "")),
                         opts[0] if opts else {})
            return {"outcome": {"outcome": "selected",
                                "optionId": allow.get("optionId", "")}}
        if method == "session/request_user_input":
            return {"outcome": {"outcome": "cancelled"}}
        if method == "fs/read_text_file":
            content = open(p["path"], encoding="utf-8",
                           errors="replace").read()
            line, limit = p.get("line"), p.get("limit")
            if line is not None:
                lines = content.splitlines()[max(0, line - 1):]
                if limit:
                    lines = lines[:limit]
                content = "\n".join(lines)
            return {"content": content}
        if method == "fs/write_text_file":
            path = p["path"]
            os.makedirs(os.path.dirname(os.path.abspath(path)),
                        exist_ok=True)
            open(path, "w", encoding="utf-8").write(p.get("content", ""))
            return {}
        if method == "terminal/create":
            tid = self.terminals.create(
                p.get("command", ""), p.get("args"), p.get("cwd"),
                p.get("env"), p.get("outputByteLimit"))
            return {"terminalId": tid}
        if method == "terminal/output":
            t = self.terminals.get(p.get("terminalId"))
            if not t:
                raise RuntimeError("unknown terminal " + str(p.get("terminalId")))
            return t.output()
        if method == "terminal/wait_for_exit":
            t = self.terminals.get(p.get("terminalId"))
            if not t:
                raise RuntimeError("unknown terminal " + str(p.get("terminalId")))
            return {"exitCode": t.proc.wait(), "signal": None}
        if method == "terminal/kill":
            t = self.terminals.get(p.get("terminalId"))
            if t:
                t.proc.kill()
            return {}
        if method == "terminal/release":
            t = self.terminals.get(p.get("terminalId"))
            if t:
                try:
                    t.proc.kill()
                except Exception:
                    pass
            return {}
        return {}

    def _send(self, obj):
        data = (json.dumps(obj) + "\n").encode()
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def rpc(self, method, params=None, timeout=60):
        self._id += 1
        rid = self._id
        self._send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params or {}})
        resp = self._dispatch(timeout, rid)
        if resp is None:
            return None
        return resp.get("result", resp)

    def initialize(self):
        return self.rpc("initialize", {
            "protocolVersion": 1,
            "clientCapabilities": {
                "fs": {"readTextFile": True, "writeTextFile": True},
                "terminal": True},
            "clientInfo": {"name": "agent-loop", "version": "1.0"}}, timeout=30)

    def authenticate(self):
        key = api_key()
        return self.rpc("authenticate", {
            "methodId": "devin-browser", "meta": {"api_key": key}}, timeout=90)

    def new_session(self, cwd):
        return self.rpc("session/new", {"cwd": cwd, "mcpServers": []}, timeout=60)

    def prompt(self, session_id, text, timeout=7200):
        return self.rpc("session/prompt", {
            "sessionId": session_id,
            "prompt": [{"type": "text", "text": text}]}, timeout=timeout)

    def close(self):
        self.terminals.kill_all()
        try:
            self.proc.kill()
        except Exception:
            pass


if __name__ == "__main__":
    cwd = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    text = sys.argv[2] if len(sys.argv) > 2 else "Reply with exactly: OK"
    c = AcpClient(cwd, verbose=True)
    print("init:", c.initialize())
    print("auth:", c.authenticate())
    s = c.new_session(cwd)
    print("session:", s)
    if s and s.get("sessionId"):
        print("prompting…")
        print("resp:", c.prompt(s["sessionId"], text))
    c.close()
