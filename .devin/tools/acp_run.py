"""ACP task driver for agent_loop.

Runs ONE task: opens a devin acp session in a worktree (or resumes an
existing session with feedback), streams session/update notifications to a
JSONL transcript, and exits when the prompt completes.

Usage:
  python acp_run.py --cwd <worktree> --prompt-file <file> \
      --transcript <out.jsonl> [--session <id> --feedback <text>]

Exit codes: 0 = prompt finished (stopReason end_turn/stop); 2 = rpc/setup
failure; 3 = prompt returned a non-end stop reason (cancelled/refusal/…).
"""
import argparse
import json
import os
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from acp_client import AcpClient


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--prompt-file", required=True)
    ap.add_argument("--transcript", required=True)
    ap.add_argument("--session", default=None, help="resume session id")
    ap.add_argument("--feedback", default=None, help="reloop feedback text")
    ap.add_argument("--timeout", type=int, default=14400)
    args = ap.parse_args()

    text = open(args.prompt_file, encoding="utf-8").read()
    if args.feedback:
        text += ("\n\n---\nLOOP FEEDBACK — previous attempt was reviewed and "
                 "needs changes:\n" + args.feedback +
                 "\nAddress the feedback, then re-verify and update REPORT.md.")

    out = open(args.transcript, "a", encoding="utf-8")
    lock = threading.Lock()
    def log(kind, obj):
        with lock:
            out.write(json.dumps({"t": time.time(), "kind": kind, "data": obj}) + "\n")
            out.flush()

    def note(msg):
        if msg.get("method") != "session/update":
            return
        upd = msg.get("params", {}).get("update", {})
        kind = upd.get("sessionUpdate", "?")
        if kind in ("agent_message_chunk", "agent_thought_chunk"):
            log(kind, upd.get("content", {}).get("text", ""))
        elif kind in ("tool_call", "tool_call_update"):
            log(kind, {"id": upd.get("toolCallId"), "title": upd.get("title"),
                       "status": upd.get("status"), "kind": upd.get("kind")})
        else:
            log(kind, {k: v for k, v in upd.items() if k != "sessionUpdate"})

    client = AcpClient(args.cwd, on_notify=note)
    log("spawn", {"cwd": args.cwd, "resume": args.session})

    init = client.initialize()
    if not init or "error" in (init or {}):
        log("error", {"stage": "initialize", "result": init})
        return 2
    auth = client.authenticate()
    if auth is None or (isinstance(auth, dict) and "error" in auth):
        log("error", {"stage": "authenticate", "result": auth})
        return 2

    if args.session:
        s = client.rpc("session/load", {
            "sessionId": args.session, "cwd": args.cwd, "mcpServers": []}, timeout=60)
        sid = args.session if s and "error" not in s else None
        if not sid:
            log("warn", {"stage": "session/load failed, creating new", "result": s})
    else:
        sid = None
    if not sid:
        s = client.new_session(args.cwd)
        if not s or "error" in s or not s.get("sessionId"):
            log("error", {"stage": "session/new", "result": s})
            return 2
        sid = s["sessionId"]
    log("session", {"id": sid, "resumed": bool(args.session)})

    resp = client.rpc("session/prompt", {
        "sessionId": sid,
        "prompt": [{"type": "text", "text": text}]}, timeout=args.timeout)
    log("prompt_result", resp)
    client.close()

    if resp is None or "error" in resp:
        return 2
    stop = resp.get("stopReason", "")
    return 0 if stop in ("end_turn", "stop_sequence", "max_turn_requests") else 3


if __name__ == "__main__":
    sys.exit(main())
