#!/usr/bin/env python3
"""pgtk_sync — Petal Gear telemetry sync for the strip club repo.

Sibling of petal-gear-a0's pgtk_bridge.js: reads git topology and the
.devin/waves/*/status.json wave overlays, maintains state_machine.json in
the orchestrator schema the Command Deck reads, and emits a `pgtk.sync`
hook to `pgtk serve` (127.0.0.1:8741) when it is running.

    python .devin/tools/pgtk_sync.py            # single sync pass
    python .devin/tools/pgtk_sync.py --json     # dump the state machine

Stdlib-only, best-effort: every failure lands in state_machine.json events
or prints a warning — sync never blocks the loop that called it.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
STATE_FILE = REPO / "state_machine.json"
WAVES_DIR = REPO / ".devin" / "waves"
PGTK_URL = os.environ.get("PGTK_URL", "http://127.0.0.1:8741").rstrip("/")

# Deck status palette (gkraken contract) — strip_club already uses these.
WAVE_STATUSES = ("pending", "running", "reported", "held", "merged",
                 "relooped", "died", "escalated")


def _git(*args: str) -> str | None:
    try:
        return subprocess.run(
            ["git", "-C", str(REPO), *args],
            capture_output=True, text=True, timeout=15,
        ).stdout.strip()
    except Exception:
        return None


def _load(path: Path, fallback):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return fallback


def _push_event(state: dict, level: str, message: str) -> None:
    state["events"].append({
        "ts": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()),
        "level": level, "message": message,
    })
    if len(state["events"]) > 100:
        state["events"] = state["events"][-100:]
    if level == "CRITICAL":
        state["status"] = "CRITICAL"
        state["metrics"]["critical_events"] += 1


def hook_emit(name: str, payload: dict) -> dict:
    """POST /hook/<name> to `pgtk serve`. Best-effort, ~1.5s, never raises."""
    if os.environ.get("PGTK_DISABLED", "").lower() in ("1", "true", "yes"):
        return {"ok": False, "error": "telemetry disabled"}
    try:
        req = urllib.request.Request(
            f"{PGTK_URL}/hook/{name}",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=1.5) as r:
            return json.loads(r.read().decode("utf-8"))
    except Exception as e:
        return {"ok": False, "error": str(e)}


def _wave_tasks() -> list[dict]:
    """Newest .devin/waves/*/status.json wins — GKraken overlay contract."""
    best, best_t = None, -1.0
    if WAVES_DIR.is_dir():
        for sub in WAVES_DIR.iterdir():
            p = sub / "status.json"
            try:
                t = p.stat().st_mtime
                if t > best_t:
                    best, best_t = p, t
            except OSError:
                continue
    data = _load(best, None) if best else None
    if not isinstance(data, dict):
        return []
    return [t for t in data.get("tasks", []) if isinstance(t, dict)]


def sync() -> dict:
    state = _load(STATE_FILE, None)
    if not isinstance(state, dict):
        state = {
            "agent": "A0", "status": "INITIALIZING", "last_updated": "",
            "active_wave": None, "waves": [],
            "metrics": {"waves_completed": 0, "branches_created": 0,
                        "gnote_entries": 0, "critical_events": 0,
                        "loop_velocity": 0},
            "telemetry": {"loop": "pgtk_sync", "enabled": True,
                          "last_sync": "", "sync_count": 0,
                          "git_topology": {}},
            "events": [],
        }
    state.setdefault("waves", [])
    state.setdefault("events", [])
    state.setdefault("metrics", {"waves_completed": 0, "branches_created": 0,
                                 "gnote_entries": 0, "critical_events": 0,
                                 "loop_velocity": 0})
    state.setdefault("telemetry", {"loop": "pgtk_sync", "enabled": True,
                                   "last_sync": "", "sync_count": 0,
                                   "git_topology": {}})

    inside = _git("rev-parse", "--is-inside-work-tree") == "true"
    if not inside:
        _push_event(state, "CRITICAL",
                    "git tree unreadable — workspace is not a git repo")
    else:
        current = _git("branch", "--show-current") or _git("rev-parse", "--short", "HEAD") or "HEAD"
        branches = [b.strip() for b in (_git("branch", "--list", "--format=%(refname:short)") or "").split("\n") if b.strip()]
        count = int(_git("rev-list", "--count", "HEAD") or 0)
        dirty = bool(_git("status", "--porcelain"))
        state["telemetry"]["git_topology"] = {
            "current_branch": current, "branches": branches,
            "commit_count": count, "dirty": dirty,
        }
        known = {w.get("branch") for w in state["waves"]}
        for b in branches:
            if b.startswith("wt/") and b not in known:
                slug = b.split("/", 1)[1]
                state["waves"].append({
                    "wave": len(state["waves"]) + 1,
                    "slug": slug, "branch": b, "status": "active",
                })
                _push_event(state, "INFO", f"worktree branch detected: {b}")
        state["metrics"]["branches_created"] = len(state["waves"])
        if state["status"] == "INITIALIZING":
            state["status"] = "ACTIVE"

    # Roll the live wave overlay into the waves[] view the deck reads.
    seen = {w.get("slug") for w in state["waves"]}
    for t in _wave_tasks():
        if t.get("slug") and t["slug"] not in seen:
            state["waves"].append({
                "wave": len(state["waves"]) + 1, "slug": t["slug"],
                "branch": t.get("branch", ""), "status": t.get("status", "pending"),
            })
            seen.add(t["slug"])

    now = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())
    state["telemetry"]["last_sync"] = now
    state["telemetry"]["sync_count"] = int(state["telemetry"].get("sync_count", 0)) + 1
    state["last_updated"] = now
    state["metrics"]["loop_velocity"] = state["telemetry"]["sync_count"]
    STATE_FILE.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    hook_emit("pgtk.sync", {
        "repo": REPO.name, "branch": state["telemetry"]["git_topology"].get("current_branch", ""),
        "sync": state["telemetry"]["sync_count"], "status": state["status"],
        "dirty": state["telemetry"]["git_topology"].get("dirty", False),
    })
    return state


if __name__ == "__main__":
    s = sync()
    if "--json" in sys.argv:
        print(json.dumps(s, indent=2))
    else:
        t = s.get("telemetry", {})
        g = t.get("git_topology", {})
        print(f"[pgtk] sync #{t.get('sync_count')} @ {t.get('last_sync')}")
        print(f"[pgtk] branch: {g.get('current_branch', '?')} | branches: "
              f"{len(g.get('branches', []))} | dirty: {g.get('dirty')}")
        print(f"[pgtk] status: {s.get('status')} | waves tracked: {len(s.get('waves', []))}")
