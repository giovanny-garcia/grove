#!/usr/bin/env python3
"""agent_loop — MITL wave orchestrator for Devin worktree workflows.

Launch specialists into git worktrees via the Devin CLI, collect their
ending reports, and drive the A0 verdict loop:
approve -> merge | reloop -> send feedback | escalate -> human.

Usage:
  python .devin/tools/agent_loop.py init    wave_01 [--title T] [--worktree-root DIR]
  python .devin/tools/agent_loop.py doctor  wave_01               # substrate probe
  python .devin/tools/agent_loop.py serve   wave_01 [--port 8460]   # dashboard
  python .devin/tools/agent_loop.py launch  wave_01 [--only a,b] [--dry]
  python .devin/tools/agent_loop.py status  wave_01
  python .devin/tools/agent_loop.py collect wave_01
  python .devin/tools/agent_loop.py watch   wave_01 [--once] [--force]
  python .devin/tools/agent_loop.py verdict wave_01 <slug> approve \
      [--note "..."]
  python .devin/tools/agent_loop.py verdict wave_01 <slug> reloop \
      --note "feedback" [--session <id>]
  python .devin/tools/agent_loop.py verdict wave_01 <slug> escalate \
      --note "why"
  python .devin/tools/agent_loop.py fleet   [--root DIR ...] [--port 8470]
  python .devin/tools/agent_loop.py prune   wave_01 [--force]  # rm IDE session tabs
  python .devin/tools/agent_loop.py export  <dest-repo-path>   # copy bundle elsewhere

`watch` is the unattended loop: it launches tasks (respecting
`watch.max_parallel` and `start_after`), waits for REPORT.md, runs the
automated checks — REPORT present, diff inside the task's `writes`
claim, optional `verify` command — then auto-approves, auto-reloops
with the failure as feedback (up to `watch.max_rounds`), or escalates.
Running tasks are also watched for trouble: a failed-tool-call storm
(`watch.max_failed_calls`) escalates immediately, and a transcript
silent for `watch.stalled_seconds` (default 1800, 0 disables) is
killed and relaunched. Killing watch is safe; state.json resumes
where it left off.

Wave layout (manifest-driven):
  .devin/waves/<wave>/manifest.json   task registry (see wave_01 for schema)
  .devin/waves/<wave>/prompts/<slug>.md   specialist prompt (prompt-file)
  .devin/waves/<wave>/reports/        launch logs + session exports land here
  .devin/waves/<wave>/state.json      live loop state (generated)

The specialist's ending report is REPORT.md at its worktree root,
committed on its branch — the contract is in every prompt.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
import traceback
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from acp_client import AcpClient  # noqa: E402

# Lives at <repo>/.devin/tools/agent_loop.py — parents[2] is the repo root.
# AGENT_LOOP_REPO overrides it (e.g. running the toolkit copy directly).
REPO = Path(os.environ.get("AGENT_LOOP_REPO")
            or Path(__file__).resolve().parents[2]).resolve()
DEVIN = os.environ.get("AGENT_LOOP_DEVIN", "devin")
# Fleet budget governor: every launch claims against the deck's
# /api/budget/claim (rate-speed limit — caps live sessions + daily spend).
# A denied claim holds the task; an UNREACHABLE bus fails open so a dead
# deck can't freeze the fleet. AGENT_LOOP_NO_BUDGET=1 bypasses entirely.
BUDGET_URL = os.environ.get("AGENT_LOOP_BUDGET_URL",
                            "http://localhost:3000/api/budget/claim")
# Keep every subprocess console-less on Windows — without this flag a
# windowed parent (FleetDesk.exe, detached acp_run) makes each git /
# tasklist / devin call flash a cmd window on screen.
CFLAGS = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0
SESSION_ID_RE = re.compile(r"(?:devin[-_])?[0-9a-f]{32}", re.I)
# Always-allowed paths outside a task's `writes` claim.
SCOPE_ALLOW = ("REPORT.md", ".devin/")
# Files that make up the portable bundle — copied by `export`.
TOOLS_FILES = ("agent_loop.py", "acp_run.py", "acp_client.py",
               "fleet_desktop.py")


def wave_dir(wave: str) -> Path:
    return REPO / ".devin" / "waves" / wave


def load_manifest(wave: str) -> dict:
    path = wave_dir(wave) / "manifest.json"
    if not path.exists():
        sys.exit(f"no manifest: {path} — author one (copy .devin/waves/<wave>)")
    return json.loads(path.read_text(encoding="utf-8"))


def load_state(wave: str) -> dict:
    return load_wave_state(wave_dir(wave))


def save_state(wave: str, state: dict) -> None:
    path = wave_dir(wave) / "state.json"
    path.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    publish(wave)


def acp_live(wave: str, slug: str) -> dict:
    return acp_live_wd(wave_dir(wave), slug)


def acp_live_wd(wd: Path, slug: str) -> dict:
    """Tail of the task's ACP transcript: event count + last activity."""
    path = wd / "reports" / f"{slug}.acp.jsonl"
    live = {"events": 0, "session": None, "last_kind": None,
            "last_tool": None, "last_text": None, "tools": 0, "failed": 0}
    try:
        lines = open(path, encoding="utf-8",
                     errors="replace").read().splitlines()
    except OSError:
        return live
    live["events"] = len(lines)
    for line in lines[-300:]:
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        k, d = ev.get("kind"), ev.get("data")
        live["last_kind"] = k
        if k == "session":
            live["session"] = (d or {}).get("id")
        elif k == "tool_call":
            live["last_tool"] = (d or {}).get("title") or (d or {}).get("kind")
        elif k in ("agent_message_chunk", "agent_thought_chunk"):
            live["last_text"] = str(d).strip()[-140:]
    for line in lines:
        if '"tool_call"' in line and '"tool_call_update"' not in line:
            live["tools"] += 1
        elif '"tool_call_update"' in line and '"failed"' in line:
            live["failed"] += 1
    return live


def load_wave_state(wd: Path) -> dict:
    p = wd / "state.json"
    if p.exists():
        return json.loads(p.read_text(encoding="utf-8"))
    return {"tasks": {}}


def build_payload(man: dict, state: dict, repo: Path, wd: Path) -> dict:
    """status.json-shaped payload for a wave — works for any repo."""
    base = man["base_branch"]
    tasks = []
    for slug in man["merge_order"]:
        if slug not in man["tasks"]:
            continue
        task = man["tasks"][slug]
        ts = task_state(state, slug)
        wt = Path(man["worktree_root"]) / slug
        tasks.append({
            "slug": slug,
            "status": live_status(man, state, slug),
            "round": ts["round"],
            "ahead": git(repo, "rev-list", "--count",
                         f"{base}..{task['branch']}") if wt.exists() else "0",
            "report": (wt / "REPORT.md").exists(),
            "verdict": ts["verdict"],
            "branch": task["branch"],
            "notes": task.get("notes", ""),
            "history": ts.get("history", []),
            "live": acp_live_wd(wd, slug),
        })
    return {
        "wave": man["wave"],
        "title": man.get("title", ""),
        "updated": time.strftime("%Y-%m-%d %H:%M:%S"),
        "base_branch": base,
        "merge_order": man["merge_order"],
        "tasks": tasks,
    }


def publish(wave: str) -> None:
    """Emit status.json + dashboard.html for the sidepanel view."""
    try:
        man = load_manifest(wave)
    except SystemExit:
        return
    payload = build_payload(man, load_state(wave), REPO, wave_dir(wave))
    (wave_dir(wave) / "status.json").write_text(
        json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    (wave_dir(wave) / "dashboard.html").write_text(
        DASHBOARD_HTML, encoding="utf-8")
    _pgtk_emit_if_changed(wave, payload)


# ---------- PGTK telemetry --------------------------------------------------
# Best-effort: a dead `pgtk serve` or a git hiccup must never break the loop.

def _pgtk_emit_if_changed(wave: str, payload: dict) -> None:
    """POST wave.status to PGTK when the task signature moved — covers
    launch/verdict/watch uniformly since they all flow through publish()."""
    try:
        sig = json.dumps([(t["slug"], t["status"], t["verdict"], t["round"])
                          for t in payload["tasks"]], sort_keys=True)
        sig_file = wave_dir(wave) / ".pgtk_sig"
        prev = sig_file.read_text(encoding="utf-8") if sig_file.exists() else ""
        if sig == prev:
            return
        sig_file.write_text(sig, encoding="utf-8")
        import pgtk_sync
        pgtk_sync.hook_emit("wave.status", {
            "wave": payload["wave"], "base_branch": payload["base_branch"],
            "tasks": [{k: t.get(k) for k in ("slug", "status", "verdict", "branch", "round")}
                      for t in payload["tasks"]],
        })
        pgtk_sync.sync()
    except Exception as e:
        print(f"pgtk emit skipped: {e}")


DASHBOARD_HTML = """<!doctype html>
<html><head><meta charset="utf-8"><title>agent loop</title>
<style>
body{background:#14161a;color:#dfe3e8;font:13px/1.45 Consolas,monospace;margin:0;padding:14px}
h1{font-size:15px;margin:0 0 2px}.sub{color:#8a93a0;margin-bottom:10px}
.overall{height:16px;background:#262a33;margin-bottom:4px;
  clip-path:polygon(8px 0,100% 0,calc(100% - 8px) 100%,0 100%)}
.overall>div{height:100%;background:#3fbf6f;transition:width .4s;
  clip-path:polygon(0 0,calc(100% - 10px) 0,100% 50%,calc(100% - 10px) 100%,0 100%)}
.overall>div.notip{clip-path:none}
.ocount{color:#8a93a0;font-size:11px;margin-bottom:16px}
.lane{display:flex;gap:2px;margin:0 0 16px;height:10px;
  clip-path:polygon(6px 0,100% 0,calc(100% - 6px) 100%,0 100%)}
.lane div{flex:1;background:#2a2e36;
  clip-path:polygon(3px 0,100% 0,calc(100% - 3px) 100%,0 100%)}
.card{background:#1c1f26;border:1px solid #2a2e36;border-radius:6px;
  padding:10px 12px;margin-bottom:8px}
.row{display:flex;align-items:center;gap:10px}
.slug{font-weight:700;min-width:130px}
.badge{padding:1px 8px;border-radius:10px;font-size:11px;text-transform:uppercase;
  letter-spacing:.04em}
.badge.pending,.fill.pending{background:#3a3f4a}
.badge.held,.fill.held{background:#7a6432}
.badge.running,.fill.running{background:#3f7fbf}
.badge.died,.fill.died{background:#bf4a3f}
.badge.reported,.fill.reported{background:#bf9a3f}
.badge.relooped,.fill.relooped{background:#8a5abf}
.badge.merged,.fill.merged{background:#3fbf6f}
.badge.escalated,.fill.escalated{background:#bf3f6f}
.notes{color:#8a93a0;font-size:12px;flex:1}
.pct{color:#8a93a0;font-size:11px;min-width:34px;text-align:right}
.bar{height:12px;background:#262a33;margin-top:8px;
  clip-path:polygon(6px 0,100% 0,calc(100% - 6px) 100%,0 100%)}
.fill{height:100%;transition:width .4s;
  clip-path:polygon(0 0,calc(100% - 8px) 0,100% 50%,calc(100% - 8px) 100%,0 100%)}
.fill.notip{clip-path:none}
.fill.running{background:repeating-linear-gradient(45deg,#3f7fbf 0 8px,#2a5a8f 8px 16px);
  background-size:22px 100%;animation:crawl 1s linear infinite}
@keyframes crawl{to{background-position:22px 0}}
.meta{color:#8a93a0;font-size:12px;margin-top:6px;white-space:pre-wrap}
.act{color:#a8c48a;font-size:11px;margin-top:5px;font-style:italic;
  white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.sess{color:#565d68;font-size:10px}
a{color:#7ab3ff}
.err{color:#e06c60}
</style></head><body>
<h1 id="t">agent loop</h1><div class="sub" id="s">waiting for status.json…</div>
<div class="overall"><div id="obar" style="width:0%"></div></div>
<div class="ocount" id="ocount"></div>
<div class="lane" id="lane"></div><div id="cards"></div>
<script>
const PCT={pending:4,held:4,running:45,reported:78,relooped:45,
  died:30,escalated:30,merged:100};
function esc(s){const d=document.createElement('div');d.textContent=s;return d.innerHTML}
async function tick(){
  try{
    const r = await fetch('status.json?'+Date.now()); const d = await r.json();
    document.getElementById('t').textContent = d.wave + ' — ' + d.title;
    document.getElementById('s').textContent =
      'base ' + d.base_branch + ' · updated ' + d.updated;
    const done = d.tasks.filter(t=>t.status=='merged').length;
    const ob=document.getElementById('obar');
    ob.style.width=(100*done/d.tasks.length)+'%';
    ob.classList.toggle('notip',done==d.tasks.length);
    document.getElementById('ocount').textContent =
      done + ' / ' + d.tasks.length + ' merged';
    document.getElementById('lane').innerHTML = d.tasks.map(t =>
      `<div class="fill ${t.status}" style="width:auto" title="${t.slug}: ${t.status}"></div>`).join('');
    document.getElementById('cards').innerHTML = d.tasks.map(t => {
      const pct = PCT[t.status]||0;
      const L = t.live||{};
      const act = L.events
        ? `<div class="act">` +
          (L.last_tool?`▸ ${esc(L.last_tool)} · `:'') +
          `${L.events} events · ${L.tools||0} tools` +
          (L.failed?` · <span class="err">${L.failed} failed</span>`:'') +
          (L.last_text?` — “${esc(L.last_text)}”`:'') +
          (L.session?` <span class="sess">${esc(L.session)}</span>`:'') +
          `</div>`
        : '';
      return `<div class="card"><div class="row">
        <span class="slug">${t.slug}</span>
        <span class="badge ${t.status}">${t.status}</span>
        <span class="notes">${esc(t.notes||'')}</span>
        <span class="pct">${pct}%</span>
      </div><div class="bar"><div class="fill ${t.status}${(pct<18||pct>=100)?' notip':''}" style="width:${pct}%"></div></div>` +
      act +
      `<div class="meta">round ${t.round} · ${t.ahead} commits ahead · ` +
      (t.report?'REPORT.md ✓':'no report') +
      (t.verdict?` · verdict: ${t.verdict}`:'') +
      (t.history.length?'\\n'+t.history.map(h=>`${h.at}  ${h.verdict}${h.note?' — '+h.note:''}`).join('\\n'):'') +
      `</div></div>`}).join('');
  }catch(e){document.getElementById('s').innerHTML =
    '<span class="err">status.json not ready — is the loop running?</span>'}
}
tick(); setInterval(tick, 10000);
</script></body></html>
"""


def task_state(state: dict, slug: str) -> dict:
    return state["tasks"].setdefault(slug, {
        "session_id": None, "pid": None, "status": "pending",
        "round": 0, "verdict": None, "history": [],
    })


def git(repo: Path, *args: str) -> str:
    out = subprocess.run(["git", "-C", str(repo), *args],
                         capture_output=True, text=True, creationflags=CFLAGS)
    return out.stdout.strip()


def git_rc(repo: Path, *args: str) -> tuple[int, str]:
    out = subprocess.run(["git", "-C", str(repo), *args],
                         capture_output=True, text=True, creationflags=CFLAGS)
    return out.returncode, (out.stdout + out.stderr).strip()


def devin_cmd(args: list[str], cwd: Path, log: Path) -> subprocess.Popen:
    """Spawn a detached `devin` run; output goes to `log`."""
    return spawn_cmd([DEVIN, *args], cwd, log)


def spawn_cmd(argv: list[str], cwd: Path, log: Path) -> subprocess.Popen:
    """Spawn a detached process; output goes to `log`."""
    log.parent.mkdir(parents=True, exist_ok=True)
    stream = open(log, "a", encoding="utf-8", errors="replace")
    flags = 0
    if os.name == "nt":
        flags = subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP
    return subprocess.Popen(argv, cwd=str(cwd), stdout=stream,
                          stderr=subprocess.STDOUT, creationflags=flags)


def acp_transcript(wave: str, slug: str) -> Path:
    return wave_dir(wave) / "reports" / f"{slug}.acp.jsonl"


def acp_session_id(wave: str, slug: str) -> str | None:
    """Last ACP session id recorded in the task's transcript."""
    try:
        sid = None
        for line in open(acp_transcript(wave, slug), encoding="utf-8"):
            try:
                ev = json.loads(line)
            except json.JSONDecodeError:
                continue
            if ev.get("kind") == "session" and ev.get("data", {}).get("id"):
                sid = ev["data"]["id"]
        return sid
    except OSError:
        return None


def acp_launch(wave: str, slug: str, wt: Path, prompt: Path,
               log: Path, session: str | None = None,
               feedback: str | None = None) -> subprocess.Popen:
    """Spawn the ACP task driver (acp_run.py) for a worktree task."""
    argv = [sys.executable,
            str(Path(__file__).parent / "acp_run.py"),
            "--cwd", str(wt),
            "--prompt-file", str(prompt),
            "--transcript", str(acp_transcript(wave, slug))]
    if session:
        argv += ["--session", session]
    if feedback:
        argv += ["--feedback", feedback]
    return spawn_cmd(argv, wt, log)


def pid_alive(pid: int | None) -> bool:
    if not pid:
        return False
    if os.name == "nt":
        out = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH"],
                             capture_output=True, text=True,
                             creationflags=CFLAGS)
        return str(pid) in out.stdout
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def latest_session_id(worktree: Path) -> str | None:
    try:
        out = subprocess.run([DEVIN, "list"], cwd=str(worktree),
                             capture_output=True, text=True, timeout=30,
                             creationflags=CFLAGS)
    except (subprocess.TimeoutExpired, OSError):
        return None
    ids = SESSION_ID_RE.findall(out.stdout)
    return ids[0] if ids else None


def cmd_launch(wave: str, only: set[str] | None, dry: bool) -> None:
    man = load_manifest(wave)
    state = load_state(wave)
    for slug, task in man["tasks"].items():
        if only and slug not in only:
            continue
        ts = task_state(state, slug)
        if ts["status"] == "running" and pid_alive(ts["pid"]):
            print(f"{slug}: already running (pid {ts['pid']}) — skip")
            continue
        wt = ensure_worktree(man, slug)
        prompt = (wave_dir(wave) / task.get("prompt", f"prompts/{slug}.md")).resolve()
        if not prompt.exists():
            sys.exit(f"{slug}: prompt missing: {prompt}")
        if dry:
            print(f"{slug}: acp_run.py --cwd {wt} --prompt-file {prompt}")
            continue
        _launch_one(man, state, slug, wave)
    save_state(wave, state)


def cmd_status(wave: str) -> None:
    man = load_manifest(wave)
    state = load_state(wave)
    base = man["base_branch"]
    for slug, task in man["tasks"].items():
        ts = task_state(state, slug)
        wt = Path(man["worktree_root"]) / slug
        ahead = git(REPO, "rev-list", "--count", f"{base}..{task['branch']}") if wt.exists() else "-"
        report = "REPORT" if (wt / "REPORT.md").exists() else "     "
        verdict = ts["verdict"] or "-"
        print(f"{slug:16} {live_status(man, state, slug):9} r{ts['round']} ahead={ahead:>3} {report} verdict={verdict}")
    save_state(wave, state)


def cmd_collect(wave: str) -> None:
    man = load_manifest(wave)
    base = man["base_branch"]
    for slug, task in man["tasks"].items():
        wt = Path(man["worktree_root"]) / slug
        print(f"=== {slug} ({task['branch']}) ===")
        if not (wt / "REPORT.md").exists():
            print("  no REPORT.md yet")
            continue
        print(git(REPO, "diff", "--stat", f"{base}...{task['branch']}"))
        print(git(REPO, "log", "--format=%h %s", f"{base}..{task['branch']}"))
        print(f"  report: {wt / 'REPORT.md'}")


def rm_session(sid: str | None) -> None:
    """Delete an IDE session tab — work is in git, transcript preserved.
    Best-effort: a hung `devin rm` must not kill the watch loop."""
    if not sid:
        return
    try:
        subprocess.run([DEVIN, "rm", sid, "--force"],
                       capture_output=True, timeout=30, creationflags=CFLAGS)
    except (subprocess.TimeoutExpired, OSError) as e:
        print(f"rm session {sid}: {e} — continuing")


def task_sessions(wave: str, slug: str) -> list[str]:
    """Every session id recorded in the task's transcript, oldest first."""
    out = []
    try:
        for line in open(acp_transcript(wave, slug),
                         encoding="utf-8", errors="replace"):
            if '"session"' in line:
                ev = json.loads(line)
                if ev.get("kind") == "session":
                    sid = (ev.get("data") or {}).get("id")
                    if sid and sid not in out:
                        out.append(sid)
    except OSError:
        pass
    return out


def do_approve(man: dict, state: dict, slug: str) -> None:
    """Merge --no-ff into base_branch. Escalates instead on conflict."""
    ts = task_state(state, slug)
    order = man["merge_order"]
    later = [s for s in order[:order.index(slug)]
             if task_state(state, s)["verdict"] != "approve"
             and s in man["tasks"]]
    if later:
        print(f"warning: merging {slug} ahead of {later} (planned order)")
    branch = man["tasks"][slug]["branch"]
    rc, out = git_rc(REPO, "merge", "--no-ff", branch,
                     "-m", f"Merge {branch} ({man['wave']} — {slug})")
    if rc != 0:
        # Every task commits REPORT.md at the worktree root, so merges
        # after the first always add/add-conflict on it. If REPORT.md
        # (or other always-allowed paths) are the ONLY conflicts, take
        # the incoming version and finish the merge instead of
        # escalating real work over a bookkeeping file.
        unmerged = [p for p in git(REPO, "diff", "--name-only",
                                   "--diff-filter=U").splitlines() if p]
        if unmerged and all(any(p.startswith(a) for a in SCOPE_ALLOW)
                            or p == "REPORT.md" for p in unmerged):
            for p in unmerged:
                git(REPO, "checkout", "--theirs", "--", p)
                git(REPO, "add", "--", p)
            rc2, _ = git_rc(REPO, "commit", "--no-edit")
            if rc2 == 0:
                print(f"{slug}: auto-resolved report-only conflict on "
                      + ", ".join(unmerged))
                ts["status"], ts["verdict"] = "merged", "approve"
                for sid in task_sessions(man["wave"], slug):
                    rm_session(sid)
                return
        git(REPO, "merge", "--abort")
        ts["status"], ts["verdict"] = "escalated", "escalate"
        ts["history"].append({"at": time.strftime("%Y-%m-%d %H:%M"),
                              "verdict": "escalate",
                              "note": f"merge conflict: {out[:400]}"})
        print(f"{slug}: merge conflict — escalated for human resolution")
        return
    print(out)
    ts["status"], ts["verdict"] = "merged", "approve"
    for sid in task_sessions(man["wave"], slug):
        rm_session(sid)


def do_reloop(man: dict, state: dict, slug: str, wave: str,
              note: str, session: str | None) -> None:
    ts = task_state(state, slug)
    sid = session or ts.get("session_id") or acp_session_id(wave, slug)
    wt = Path(man["worktree_root"]) / slug
    task = man["tasks"][slug]
    prompt = (wave_dir(wave) / task.get("prompt", f"prompts/{slug}.md")).resolve()
    if not budget_claim(wave, slug):
        ts["status"] = "budget-hold"
        print(f"{slug}: reloop held — fleet budget exhausted or paused")
        return
    proc = acp_launch(wave, slug, wt, prompt,
                      wave_dir(wave) / "reports" / f"{slug}.reloop.log",
                      session=sid, feedback=note)
    ts.update(pid=proc.pid, status="running", verdict="reloop")
    ts["round"] += 1
    print(f"{slug}: relooped session {sid or 'new'} pid {proc.pid} (round {ts['round']})")


def do_escalate(man: dict, state: dict, slug: str, note: str | None) -> None:
    ts = task_state(state, slug)
    ts["status"], ts["verdict"] = "escalated", "escalate"
    if note and (not ts["history"] or ts["history"][-1].get("note") != note):
        ts["history"].append({"at": time.strftime("%Y-%m-%d %H:%M"),
                              "verdict": "escalate", "note": note})
    print(f"{slug}: escalated — {note or 'see REPORT.md'}")


def cmd_verdict(wave: str, slug: str, verdict: str, note: str | None,
                session: str | None) -> None:
    man = load_manifest(wave)
    if slug not in man["tasks"]:
        sys.exit(f"unknown task {slug}; manifest has: {', '.join(man['tasks'])}")
    state = load_state(wave)
    ts = task_state(state, slug)
    ts["history"].append({"at": time.strftime("%Y-%m-%d %H:%M"),
                          "verdict": verdict, "note": note})
    if verdict == "approve":
        do_approve(man, state, slug)
    elif verdict == "reloop":
        do_reloop(man, state, slug, wave,
                  note or "A0 review: contract items unmet — see REPORT.md comments.",
                  session)
    elif verdict == "escalate":
        do_escalate(man, state, slug, note)
    save_state(wave, state)


# ---------- watch: the unattended loop --------------------------------------


def watch_cfg(man: dict) -> dict:
    cfg = {"max_parallel": 3, "poll_seconds": 60, "max_rounds": 3,
           "preflight": True, "max_failed_calls": 30,
           "stalled_seconds": 1800, "prune_sessions": True}
    cfg.update(man.get("watch", {}))
    return cfg


def real_report(man: dict, slug: str, wt: Path) -> bool:
    """REPORT.md only counts when the branch has moved — merged waves
    leave a REPORT.md on master, so a fresh worktree inherits one and
    would false-positive 'reported' (and even 'approved') with zero
    commits."""
    if not (wt / "REPORT.md").exists():
        return False
    task = man["tasks"][slug]
    ahead = git(REPO, "rev-list", "--count",
                f"{man['base_branch']}..{task['branch']}")
    try:
        return int(ahead) > 0
    except ValueError:
        return False


def live_status(man: dict, state: dict, slug: str) -> str:
    """Derived status for watch decisions (also the `status` readout)."""
    ts = task_state(state, slug)
    wt = Path(man["worktree_root"]) / slug
    if ts["status"] in ("merged", "escalated", "held"):
        return ts["status"]
    if ts["status"] == "running":
        if pid_alive(ts["pid"]):
            return "running"
        return "reported" if real_report(man, slug, wt) else "died"
    if ts["status"] == "pending" and real_report(man, slug, wt):
        return "reported"
    return ts["status"]


def scope_violations(man: dict, slug: str) -> list[str]:
    """Files the branch touched outside its `writes` claim."""
    task = man["tasks"][slug]
    out = git(REPO, "diff", "--name-only", f"{man['base_branch']}...{task['branch']}")
    globs = task.get("writes", [])
    bad = []
    for path in filter(None, out.splitlines()):
        if path.endswith(".uid"):
            continue  # Godot-generated sidecar of an in-scope source file
        if any(path.startswith(a) for a in SCOPE_ALLOW):
            continue
        if not any(fnmatch.fnmatch(path, g) or path.startswith(g.rstrip("*"))
                   for g in globs):
            bad.append(path)
    return bad


def run_verify(task: dict, wt: Path) -> tuple[bool, str]:
    """Optional per-task check command, run in the worktree."""
    cmd = task.get("verify")
    if not cmd:
        return True, ""
    out = subprocess.run(cmd if isinstance(cmd, list) else shlex.split(cmd),
                         cwd=str(wt), capture_output=True, text=True,
                         timeout=int(task.get("verify_timeout", 600)),
                         creationflags=CFLAGS)
    tail = (out.stdout + out.stderr).strip().splitlines()[-15:]
    return out.returncode == 0, "\n".join(tail)


def auto_review(man: dict, state: dict, slug: str, wave: str,
                cfg: dict) -> None:
    """Checks -> automatic verdict. Only judgment calls escalate."""
    ts = task_state(state, slug)
    wt = Path(man["worktree_root"]) / slug
    failures = []
    if not (wt / "REPORT.md").exists():
        failures.append("REPORT.md missing")
    bad = scope_violations(man, slug)
    if bad:
        failures.append("out-of-scope files: " + ", ".join(bad[:8]))
    ok, tail = run_verify(man["tasks"][slug], wt)
    if not ok:
        failures.append(f"verify failed:\n{tail}")
    if not failures:
        print(f"{slug}: checks green — approving")
        do_approve(man, state, slug)
        return
    if ts["round"] < int(cfg["max_rounds"]):
        note = ("A0 auto-checks failed (round %d): %s — fix, commit, and "
                "rewrite REPORT.md." % (ts["round"], "; ".join(failures)))
        print(f"{slug}: {note}")
        ts["history"].append({"at": time.strftime("%Y-%m-%d %H:%M"),
                              "verdict": "reloop", "note": note})
        # Always reloop — do_reloop resumes the transcript session or
        # launches fresh with the note as feedback. Setting bare
        # "pending" here livelocks: REPORT.md exists, so live_status
        # reads "reported" again next sweep and the round never moves.
        do_reloop(man, state, slug, wave, note, None)
    else:
        note = (f"checks still failing after {ts['round']} rounds: "
                + "; ".join(failures))
        do_escalate(man, state, slug, note)


def merge_ready(man: dict, state: dict, slug: str) -> bool:
    """All tasks ahead in merge_order must be merged (or escalated)."""
    order = man["merge_order"]
    if slug not in order:
        return True
    for s in order[:order.index(slug)]:
        if s in man["tasks"] and live_status(man, state, s) not in ("merged", "escalated"):
            return False
    return True


def cmd_doctor(wave: str) -> bool:
    """Preflight substrate check: can an ACP session actually WRITE and
    EXEC inside a worktree dir? Verifies on-disk from the host side —
    the agent's own report is not trusted. Catches a broken fs/terminal
    bridge before the wave burns real rounds on it."""
    man = load_manifest(wave)
    probe_dir = Path(man["worktree_root"]) / "_doctor"
    probe_dir.mkdir(parents=True, exist_ok=True)
    probe = probe_dir / "probe.txt"
    probe.unlink(missing_ok=True)
    print(f"doctor: probing {probe_dir} …")
    c = AcpClient(str(probe_dir))
    try:
        if not c.initialize():
            print("doctor: initialize failed")
            return False
        c.authenticate()  # result is falsy even when accepted; session/new is the real check
        s = c.new_session(str(probe_dir))
        if not s or not s.get("sessionId"):
            print("doctor: session/new failed")
            return False
        r = c.prompt(s["sessionId"],
                     "Use your write tool to create a file named "
                     "probe.txt containing exactly: LOOP_OK\n"
                     "Then use your exec tool to run: echo EXEC_OK\n"
                     "Then reply with exactly: DONE",
                     timeout=420)
        if not r or r.get("stopReason") != "end_turn":
            print(f"doctor: prompt ended abnormally: {r}")
            return False
    finally:
        c.close()
    ok = probe.exists() and "LOOP_OK" in probe.read_text(
        encoding="utf-8", errors="replace")
    if ok:
        probe.unlink()
        print("doctor: write+exec verified on disk — substrate OK")
    else:
        print("doctor: probe.txt missing/empty on disk — writes are NOT "
              "persisting; fix the fs bridge before launching")
    return ok


def kill_tree(pid: int | None) -> None:
    if not pid:
        return
    if os.name == "nt":
        subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"],
                       capture_output=True, creationflags=CFLAGS)
    else:
        try:
            os.killpg(pid, 9)
        except Exception:
            pass


def transcript_failures(wave: str, slug: str) -> int:
    """Failed tool_call_update count *for the current round* — the
    broken-substrate signal. Scoped to lines after the last `spawn`
    marker so previous rounds' failures don't trip the breaker."""
    n = 0
    try:
        for line in open(acp_transcript(wave, slug),
                         encoding="utf-8", errors="replace"):
            if '"spawn"' in line:
                n = 0
            elif '"failed"' in line and 'tool_call_update' in line:
                n += 1
    except OSError:
        pass
    return n


def transcript_age(wave: str, slug: str, ts: dict) -> float:
    """Seconds since the task last emitted transcript output. Falls back
    to time-since-launch when no transcript exists yet; 0 if unknowable
    (never stall-kills on an unknown age)."""
    try:
        return time.time() - acp_transcript(wave, slug).stat().st_mtime
    except OSError:
        pass
    try:
        return time.time() - time.mktime(
            time.strptime(ts.get("launched") or "", "%Y-%m-%d %H:%M"))
    except (ValueError, OverflowError):
        return 0.0


def cmd_watch(wave: str, once: bool, force: bool) -> None:
    man = load_manifest(wave)
    cfg = watch_cfg(man)
    lock = wave_dir(wave) / "watch.lock"
    if lock.exists():
        try:
            old = int(lock.read_text().strip())
        except ValueError:
            old = None
        if old and pid_alive(old) and old != os.getpid():
            if not force:
                sys.exit(f"watch: already running as pid {old} "
                         "(--force to take over)")
            print(f"watch: taking over — killing old daemon pid {old}")
            kill_tree(old)
            time.sleep(1)
    lock.write_text(str(os.getpid()))
    state = load_state(wave)
    if cfg.get("preflight", True) and not state.get("doctor_ok"):
        if not cmd_doctor(wave):
            sys.exit("watch: doctor preflight failed — refusing to launch")
        state["doctor_ok"] = True
        save_state(wave, state)
    while True:
        try:
            state = load_state(wave)
            running = sum(1 for s in man["tasks"]
                          if live_status(man, state, s) == "running")
            changed = False
            for slug in man["tasks"]:
                ts = task_state(state, slug)
                st = live_status(man, state, slug)
                if st == "running":
                    fails = transcript_failures(wave, slug)
                    age = transcript_age(wave, slug, ts)
                    stall = int(cfg.get("stalled_seconds") or 0)
                    if fails >= int(cfg.get("max_failed_calls", 30)):
                        print(f"{slug}: {fails} failed tool calls — "
                              "substrate suspect; killing + escalating")
                        kill_tree(ts["pid"])
                        ts["history"].append({
                            "at": time.strftime("%Y-%m-%d %H:%M"),
                            "verdict": "escalate",
                            "note": f"{fails} failed tool calls mid-round — "
                                    "environment suspected, not task failure"})
                        do_escalate(man, state, slug,
                                    "circuit breaker: failed-tool-call storm")
                        changed = True
                    elif stall and age > stall:
                        print(f"{slug}: transcript silent {int(age // 60)}m — "
                              f"killing stalled pid {ts['pid']}")
                        kill_tree(ts["pid"])
                        ts["history"].append({
                            "at": time.strftime("%Y-%m-%d %H:%M"),
                            "verdict": "stalled",
                            "note": f"no output {int(age // 60)}m — killed"})
                        if ts["round"] < int(cfg["max_rounds"]):
                            # pending → relaunched next sweep (resumes session)
                            ts["status"] = "pending"
                        else:
                            do_escalate(man, state, slug,
                                        "stalled: transcript silent — max rounds")
                        changed = True
                elif st in ("pending", "held"):
                    if man["tasks"][slug].get("start_after") and not force:
                        if ts["status"] != "held":
                            ts["status"] = "held"
                            changed = True
                        continue
                    if running < int(cfg["max_parallel"]):
                        print(f"{slug}: launching")
                        _launch_one(man, state, slug, wave)
                        running += 1
                        changed = True
                elif st == "died":
                    if ts["round"] < int(cfg["max_rounds"]):
                        print(f"{slug}: died without REPORT — relaunching")
                        ts["status"] = "pending"
                    else:
                        do_escalate(man, state, slug,
                                    "process died without REPORT.md")
                    changed = True
                elif st == "reported":
                    if merge_ready(man, state, slug):
                        auto_review(man, state, slug, wave, cfg)
                    changed = True
            if cfg.get("prune_sessions", True):
                prune_sessions(wave, man, state)
            save_state(wave, state)
            terminal = all(live_status(man, state, s) in ("merged", "escalated")
                           for s in man["tasks"])
            if terminal or once:
                print("watch: all tasks terminal" if terminal
                      else "watch: sweep done")
                break
        except Exception:
            # One bad sweep must not kill the daemon — log and retry next poll.
            print("watch: sweep error —\n" + traceback.format_exc(limit=5),
                  flush=True)
        time.sleep(int(cfg["poll_seconds"]))


def ensure_worktree(man: dict, slug: str) -> Path:
    """The task's isolated checkout, created on demand — shared by
    `launch` and the watch sweep so a missing worktree can never reach
    Popen as a nonexistent cwd."""
    task = man["tasks"][slug]
    wt = Path(man["worktree_root"]) / slug
    if wt.exists():
        return wt
    args = ["worktree", "add", str(wt)]
    rc, _ref = git_rc(REPO, "show-ref", "--verify",
                      f"refs/heads/{task['branch']}")
    args += ([task["branch"]] if rc == 0
             else ["-b", task["branch"], man["base_branch"]])
    rc, err = git_rc(REPO, *args)
    if rc != 0:
        raise RuntimeError(f"{slug}: worktree add failed: {err}")
    print(f"{slug}: worktree created: {wt} ({task['branch']})", flush=True)
    return wt


def budget_claim(wave: str, slug: str) -> bool:
    """Ask the fleet governor for a spend slot before launching.
    Explicit denial → hold; any transport error → allow (advisory gate)."""
    if os.environ.get("AGENT_LOOP_NO_BUDGET"):
        return True
    try:
        req = urllib.request.Request(
            BUDGET_URL, method="POST",
            data=json.dumps({"proj": REPO.name, "wave": wave,
                             "slug": slug}).encode(),
            headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=3) as r:
            ok = bool(json.loads(r.read()).get("ok"))
    except Exception:
        return True
    if not ok:
        print(f"{slug}: budget claim denied by fleet governor", flush=True)
    return ok


def _launch_one(man: dict, state: dict, slug: str, wave: str) -> None:
    """Single task launch — shared by `launch` and `watch`."""
    task = man["tasks"][slug]
    ts = task_state(state, slug)
    if not budget_claim(wave, slug):
        ts["status"] = "budget-hold"
        print(f"{slug}: launch held — fleet budget exhausted or paused")
        return
    wt = ensure_worktree(man, slug)
    prompt = (wave_dir(wave) / task.get("prompt", f"prompts/{slug}.md")).resolve()
    reports = wave_dir(wave) / "reports"
    log = reports / f"{slug}.launch.log"
    session = acp_session_id(wave, slug) if ts["round"] > 0 else None
    proc = acp_launch(wave, slug, wt, prompt, log, session=session)
    ts.update(pid=proc.pid, status="running", verdict=None,
              launched=time.strftime("%Y-%m-%d %H:%M"))
    ts["round"] += 1
    print(f"{slug}: launched pid {proc.pid} (round {ts['round']}) — {log}")


INIT_MANIFEST = {
    "wave": "<wave>",
    "title": "<title>",
    "main_repo": "<repo>",
    "worktree_root": "<worktree_root>",
    "base_branch": "<base>",
    "merge_order": ["example-task"],
    "watch": {"max_parallel": 3, "poll_seconds": 60, "max_rounds": 3,
              "preflight": True, "max_failed_calls": 30,
              "stalled_seconds": 1800, "prune_sessions": True},
    "defaults": {"permission_mode": "smart", "model": None},
    "tasks": {
        "example-task": {
            "branch": "wt/example-task",
            "writes": ["<paths this task may touch>"],
            "notes": "Delete or replace — scaffold only.",
        },
    },
}

INIT_PROMPT = """# <slug> — <one-line goal>

You are a specialist agent working in an isolated git worktree of this repo.

## Task
<what to build/fix, acceptance criteria>

## Scope
You may only create/modify files under: <writes claim>
If you need to touch anything else, note it in REPORT.md instead.

## Ending report (REQUIRED)
Commit a REPORT.md at the worktree root on your branch:
- What you changed (files + summary)
- Which task items are done vs. deferred
- Test/verify results (paste commands + outcomes)
- Deviations from scope
"""


def prune_sessions(wave: str, man: dict, state: dict,
                   all_sessions: bool = False) -> int:
    """Delete IDE session tabs — terminal tasks lose ALL their sessions,
    active tasks keep only their latest (so session/load resume still
    works). Already-removed ids are tracked in state so we don't spam
    `devin rm` every sweep."""
    pruned = set(state.setdefault("pruned_sessions", []))
    n = 0
    for slug in man["tasks"]:
        sids = task_sessions(wave, slug)
        terminal = live_status(man, state, slug) in ("merged", "escalated")
        doomed = sids if (terminal or all_sessions) else sids[:-1]
        for sid in doomed:
            if sid in pruned:
                continue
            print(f"{slug}: rm session tab {sid}")
            rm_session(sid)
            pruned.add(sid)
            n += 1
    state["pruned_sessions"] = sorted(pruned)
    return n


def cmd_prune(wave: str, all_sessions: bool = False) -> None:
    man = load_manifest(wave)
    state = load_state(wave)
    n = prune_sessions(wave, man, state, all_sessions)
    print(f"prune: removed {n} session tab(s)")
    save_state(wave, state)


BUNDLE_README = """# agent-loop — MITL wave orchestrator

Drives specialist Devin agents in isolated git worktrees:
launch -> collect REPORT.md -> auto-review -> approve/merge | reloop |
escalate. Self-contained: `.devin/tools/` holds the whole system
(`agent_loop.py` + `acp_run.py` + `acp_client.py`); nothing else in the
repo is required.

## Setup in a new repo

    python path/to/agent_loop.py export C:\\path\\to\\repo   # copies .devin/tools + this README
    cd repo
    python .devin/tools/agent_loop.py init my_wave          # scaffolds waves/my_wave/

Then edit `.devin/waves/<wave>/manifest.json` (tasks, branches, `writes`
claims, `merge_order`, watch knobs) and write one prompt per task at
`.devin/waves/<wave>/prompts/<slug>.md`. Worktrees are auto-created
under `manifest.worktree_root` on launch.

## Commands

    doctor              preflight: verify an ACP agent can write+exec in a worktree
    launch <wave> [--only a,b] [--dry]
    status <wave>       task table + republish status.json
    collect <wave>      diffstat/log for reported tasks
    watch <wave> [--once] [--force]   the unattended loop
    verdict <wave> <slug> approve|reloop|escalate [--note] [--session]
    serve <wave> [--port 8460]        dashboard at http://localhost:8460/dashboard.html
    serve <wave> [--port 8460]        dashboard at http://localhost:8460/dashboard.html
    fleet [--root DIR] [--port 8470]  multi-repo view at http://localhost:8470/
    prune <wave> [--force]            delete IDE session tabs (--force: ALL of them)
    export <dest>       copy the bundle into another repo

## Desktop app (fleet_desktop.py)

Persistent desktop widget: the fleet waves view on top, plus custom
segments any system can publish by dropping a JSON file in
`%USERPROFILE%\\.devin-fleet\\segments\\`.

    python .devin/tools/fleet_desktop.py             # window + local server :8471
    python .devin/tools/fleet_desktop.py --no-window # server only
    python .devin/tools/fleet_desktop.py --build     # PyInstaller -> dist/FleetDesk.exe

Segment JSON: {"title","kind":text|html|json|url,"src","html","height"
(px or s/m/l/xl),"interval","lines","order"}. See
%USERPROFILE%\\.devin-fleet\\segments\\README.txt (auto-written).
Config: %USERPROFILE%\\.devin-fleet\\config.json — roots, port, on_top,
window size. Requires `pip install pywebview` for the window.

## The contract

Each specialist works in `worktree_root/<slug>` on `task.branch` and MUST
commit `REPORT.md` at the worktree root: what changed, done vs deferred,
verify results, scope deviations. Auto-review fails diffs that touch
files outside `task.writes` (REPORT.md and .devin/ are always allowed)
and reloops with the failures as feedback; after `watch.max_rounds` it
escalates.

## Watch knobs (manifest.watch)

    max_parallel       concurrent tasks (default 3)
    poll_seconds       sweep interval (default 60)
    max_rounds         attempts before escalation (default 3)
    preflight          run doctor before launching (default true)
    max_failed_calls   failed-tool-call circuit breaker (default 30)
    stalled_seconds    kill+relaunch silent runs (default 1800, 0 disables)
    prune_sessions     auto-delete IDE session tabs each sweep (default true)

## Housekeeping

- `state.json` is the resumable truth — killing watch is safe, and
  hand-editing statuses (`pending`/`held`/`escalated`) is the supported
  way to steer it.
- `status.json` + `dashboard.html` are generated by `serve`/watch.
- `reports/*.acp.jsonl` are full session transcripts — the audit trail
  for reloops (`session/load` resumes the same session).
- IDE session tabs are pruned automatically; merged/escalated tasks lose
  every tab, active tasks keep their latest.
"""


def cmd_export(dest: Path) -> None:
    """Copy the agent-loop bundle into another repo for reuse."""
    src = Path(__file__).resolve().parent
    tdir = dest / ".devin" / "tools"
    tdir.mkdir(parents=True, exist_ok=True)
    for name in TOOLS_FILES:
        shutil.copy2(src / name, tdir / name)
        print(f"  + {tdir / name}")
    (dest / ".devin" / "waves").mkdir(parents=True, exist_ok=True)
    readme = dest / ".devin" / "README.md"
    if not readme.exists():
        readme.write_text(BUNDLE_README, encoding="utf-8")
    print(f"exported bundle -> {tdir}")
    print(f"next: cd {dest} && python .devin/tools/agent_loop.py init <wave>")


def cmd_init(wave: str, title: str | None, worktree_root: str | None) -> None:
    """Scaffold .devin/waves/<wave>/ + tools in the current repo."""
    wd = wave_dir(wave)
    (wd / "prompts").mkdir(parents=True, exist_ok=True)
    (wd / "reports").mkdir(exist_ok=True)
    base = git(REPO, "branch", "--show-current") or "master"
    man = json.loads(json.dumps(INIT_MANIFEST))
    man["wave"], man["title"] = wave, title or wave
    man["main_repo"] = str(REPO)
    man["worktree_root"] = worktree_root or str(REPO.parent / f"{REPO.name}-wt")
    man["base_branch"] = base
    mpath = wd / "manifest.json"
    if not mpath.exists():
        mpath.write_text(json.dumps(man, indent=2) + "\n", encoding="utf-8")
    ppath = wd / "prompts" / "example-task.md"
    if not ppath.exists():
        ppath.write_text(INIT_PROMPT, encoding="utf-8")
    gi = REPO / ".gitignore"
    rules = [".devin/waves/*/state.json", ".devin/waves/*/status.json",
             ".devin/waves/*/dashboard.html", ".devin/waves/*/reports/",
             ".devin/waves/*/watch.log"]
    cur = gi.read_text(encoding="utf-8") if gi.exists() else ""
    add = [r for r in rules if r not in cur]
    if add:
        gi.write_text(cur + ("\n" if cur and not cur.endswith("\n") else "")
                      + "\n".join(add) + "\n", encoding="utf-8")
    readme = REPO / ".devin" / "README.md"
    if not readme.exists():
        readme.write_text(BUNDLE_README, encoding="utf-8")
    print(f"initialized {wd}")
    print("next: edit manifest.json + write prompts/<slug>.md, then")
    print(f"  python .devin/tools/agent_loop.py watch {wave}")
    print(f"  python .devin/tools/agent_loop.py serve {wave} --port 8460")


def cmd_serve(wave: str, port: int) -> None:
    """Serve the wave dir (dashboard.html + status.json) over HTTP."""
    import http.server
    import functools
    wd = wave_dir(wave)
    publish(wave)
    handler = functools.partial(
        http.server.SimpleHTTPRequestHandler, directory=str(wd))
    print(f"dashboard: http://localhost:{port}/dashboard.html  (Ctrl+C stops)")
    http.server.ThreadingHTTPServer(("127.0.0.1", port), handler).serve_forever()


# ---------- fleet: one page watching every repo's waves ---------------------

FLEET_HTML = """<!doctype html>
<html><head><meta charset="utf-8"><title>agent loops</title>
<style>
body{background:#14161a;color:#dfe3e8;font:13px/1.45 Consolas,monospace;margin:0;padding:14px}
h1{font-size:15px;margin:0 0 2px}.sub{color:#8a93a0;margin-bottom:14px}
.wave{background:#1c1f26;border:1px solid #2a2e36;border-radius:6px;
  padding:8px 12px;margin-bottom:6px}
.wrow{display:flex;align-items:center;gap:10px;cursor:pointer;user-select:none}
.chev{color:#8a93a0;font-size:10px;width:12px}
.repo{color:#7ab3ff;font-size:11px;min-width:90px;max-width:140px;
  overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.wname{font-weight:700}
.wtitle{color:#8a93a0;font-size:12px;flex:1;overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
.seg{display:flex;gap:2px;width:170px;height:14px;flex-shrink:0;
  clip-path:polygon(7px 0,100% 0,calc(100% - 7px) 100%,0 100%)}
.seg>div{flex:1;background:#2a2e36;
  clip-path:polygon(4px 0,100% 0,calc(100% - 4px) 100%,0 100%)}
.gbar{height:16px;background:#262a33;margin-bottom:6px;
  clip-path:polygon(8px 0,100% 0,calc(100% - 8px) 100%,0 100%)}
.gbar>div{height:100%;background:#3fbf6f;transition:width .4s;
  clip-path:polygon(0 0,calc(100% - 10px) 0,100% 50%,calc(100% - 10px) 100%,0 100%)}
.gbar>div.notip{clip-path:none}
.count{color:#8a93a0;font-size:11px;min-width:110px;text-align:right}
.badge{padding:1px 7px;border-radius:9px;font-size:10px;
  text-transform:uppercase;letter-spacing:.04em;flex-shrink:0}
.seg>div.pending,.badge.pending,.tbfill.pending{background:#3a3f4a}
.seg>div.held,.badge.held,.tbfill.held{background:#7a6432}
.seg>div.running,.badge.running,.tbfill.running{background:#3f7fbf}
.seg>div.died,.badge.died,.tbfill.died{background:#bf4a3f}
.seg>div.reported,.badge.reported,.tbfill.reported{background:#bf9a3f}
.seg>div.relooped,.badge.relooped,.tbfill.relooped{background:#8a5abf}
.seg>div.merged,.badge.merged,.tbfill.merged{background:#3fbf6f}
.seg>div.escalated,.badge.escalated,.tbfill.escalated{background:#bf3f6f}
.tasks{display:none;margin-top:8px;border-top:1px solid #2a2e36;padding-top:6px}
.wave.open .tasks{display:block}
.trow{display:flex;align-items:center;gap:8px;padding:3px 0;cursor:pointer}
.tslug{font-weight:700;min-width:130px}
.tnote{color:#8a93a0;font-size:11px;flex:1;overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
.tbar{width:140px;height:12px;background:#262a33;flex-shrink:0;
  clip-path:polygon(6px 0,100% 0,calc(100% - 6px) 100%,0 100%)}
.tbfill{height:100%;
  clip-path:polygon(0 0,calc(100% - 8px) 0,100% 50%,calc(100% - 8px) 100%,0 100%)}
.tbfill.notip{clip-path:none}
.tbfill.running{background:repeating-linear-gradient(45deg,#3f7fbf 0 8px,#2a5a8f 8px 16px);
  background-size:22px 100%;animation:crawl 1s linear infinite}
@keyframes crawl{to{background-position:22px 0}}
.detail{display:none;color:#8a93a0;font-size:12px;white-space:pre-wrap;
  border-left:2px solid #2a2e36;margin:4px 0 8px;padding:4px 0 4px 10px;
  max-height:420px;overflow:auto}
.detail.open{display:block}
.detail b{color:#dfe3e8}
.err{color:#e06c60}
</style></head><body>
<h1>agent loops</h1><div class="sub" id="s">scanning…</div>
<div class="gbar"><div id="gbar" style="width:0%"></div></div>
<div id="waves"></div>
<script>
const PCT={pending:4,held:4,running:45,reported:78,relooped:45,
  died:30,escalated:30,merged:100};
const openW=new Set(), openT=new Set();
const esc=s=>String(s??'').replace(/&/g,'&amp;').replace(/</g,'&lt;')
  .replace(/>/g,'&gt;');
async function tick(){
  let d;
  try{const r=await fetch('/api/status?'+Date.now());d=await r.json();}
  catch(e){document.getElementById('s').innerHTML=
    '<span class="err">fleet server not responding</span>';return}
  const tot=d.waves.reduce((a,w)=>a+w.tasks.length,0);
  const done=d.waves.reduce((a,w)=>a+w.tasks
    .filter(t=>t.status=='merged').length,0);
  document.getElementById('s').textContent=d.waves.length+' wave(s) · '
    +done+'/'+tot+' tasks merged · updated '+d.at;
  const gb=document.getElementById('gbar');
  gb.style.width=(tot?100*done/tot:0)+'%';
  gb.classList.toggle('notip',!tot||done==tot);
  const host=document.getElementById('waves');
  host.innerHTML=d.waves.map((w,i)=>{
    const key=w.repo+'/'+w.wave;
    if(w.error)return `<div class="wave"><div class="wrow">
      <span class="repo">${esc(w.repo)}</span><span class="wname">${esc(w.wave)}</span>
      <span class="err">${esc(w.error)}</span></div></div>`;
    const dn=w.tasks.filter(t=>t.status=='merged').length;
    const rn=w.tasks.filter(t=>t.status=='running').length;
    const ex=w.tasks.filter(t=>t.status=='escalated'||t.status=='died').length;
    const seg=w.tasks.map(t=>`<div class="${t.status}"
      title="${esc(t.slug)}: ${t.status}"></div>`).join('');
    const cnt=`${dn}/${w.tasks.length} merged`
      +(rn?` · ${rn} run`:'')+(ex?` · ${ex} esc`:'');
    const rows=w.tasks.map(t=>{
      const tk=key+'/'+t.slug,pct=PCT[t.status]||0;
      const id='d-'+tk.replace(/[^a-z0-9]/gi,'_');
      const op=openT.has(tk);
      return `<div class="trow${op?' open':''}" data-t="${tk}"
        data-w="${i}" data-s="${esc(t.slug)}">
        <span class="tslug">${esc(t.slug)}</span>
        <span class="badge ${t.status}">${t.status}</span>
        <div class="tbar"><div class="tbfill ${t.status}${(pct<18||pct>=100)?' notip':''}"
          style="width:${pct}%"></div></div>
        <span class="tnote">${esc(t.notes||'')}</span>
        <span class="count">r${t.round} · ${t.ahead}↑</span></div>
      <div class="detail${op?' open':''}" id="${id}">loading…</div>`;
    }).join('');
    return `<div class="wave${openW.has(key)?' open':''}">
      <div class="wrow" data-k="${key}">
        <span class="chev">${openW.has(key)?'▾':'▸'}</span>
        <span class="repo">${esc(w.repo)}</span>
        <span class="wname">${esc(w.wave)}</span>
        <span class="wtitle">${esc(w.title||'')}</span>
        <div class="seg">${seg}</div>
        <span class="count">${cnt}</span></div>
      <div class="tasks">${rows}</div></div>`;
  }).join('');
  host.querySelectorAll('.wrow').forEach(r=>r.onclick=()=>{
    const k=r.dataset.k;
    openW.has(k)?openW.delete(k):openW.add(k);tick()});
  host.querySelectorAll('.trow').forEach(r=>r.onclick=e=>{
    e.stopPropagation();const tk=r.dataset.t;
    openT.has(tk)?openT.delete(tk):openT.add(tk);tick()});
  for(const tk of openT){
    const el=host.querySelector(`[data-t="${tk}"]`);
    if(el)loadDetail(tk,+el.dataset.w,el.dataset.s);}
}
async function loadDetail(tk,wi,slug){
  const el=document.getElementById('d-'+tk.replace(/[^a-z0-9]/gi,'_'));
  if(!el)return;
  try{
    const r=await fetch(`/api/detail?w=${wi}&slug=${encodeURIComponent(slug)}`);
    el.textContent=await r.text();
  }catch(e){el.textContent='detail fetch failed';}
}
tick(); setInterval(tick,10000);
</script></body></html>
"""


def fleet_waves(roots: list[Path]) -> list[dict]:
    """Every .devin/waves/<wave>/manifest.json found: checks each root
    itself (in case it's a repo) and each immediate child dir (in case
    it's a folder of repos, e.g. Documents)."""
    out = []
    for root in roots:
        root = Path(root)
        repos = [root]
        try:
            repos += [d for d in sorted(root.iterdir()) if d.is_dir()]
        except OSError:
            pass
        for repo in repos:
            wr = repo / ".devin" / "waves"
            if not wr.is_dir():
                continue
            for wd in sorted(wr.iterdir()):
                if (wd / "manifest.json").exists():
                    out.append({"repo": repo.name,
                                "root": str(repo), "dir": str(wd)})
    return out


def fleet_detail(w: dict, slug: str) -> str:
    """Read-if-you-want blob: REPORT.md + history + live transcript tail."""
    wd = Path(w["dir"])
    man = json.loads((wd / "manifest.json").read_text(encoding="utf-8"))
    if slug not in man.get("tasks", {}):
        return "unknown task"
    wt = Path(man["worktree_root"]) / slug
    report = (wt / "REPORT.md")
    state = load_wave_state(wd)
    ts = task_state(state, slug)
    live = acp_live_wd(wd, slug)
    parts = []
    if report.exists():
        parts.append(report.read_text(encoding="utf-8", errors="replace"))
    else:
        parts.append("(no REPORT.md yet)")
    hist = ts.get("history", [])
    if hist:
        parts.append("--- history ---\n" + "\n".join(
            f"{h.get('at')}  {h.get('verdict')}"
            + (f" — {h.get('note')}" if h.get("note") else "")
            for h in hist))
    if live.get("events"):
        parts.append("--- live ---\n"
                     f"session {live.get('session')} · {live['events']} events · "
                     f"{live['tools']} tools ({live['failed']} failed)\n"
                     f"last: {live.get('last_tool') or live.get('last_text')}")
    log = wd / "watch.log"
    if log.exists():
        tail = log.read_text(encoding="utf-8",
                             errors="replace").splitlines()[-40:]
        parts.append("--- watch.log (tail) ---\n" + "\n".join(tail))
    return "\n\n".join(parts)


def cmd_fleet(roots: list[str] | None, port: int) -> None:
    """One page watching every repo's waves. Default root: the parent
    dir of this repo (so sibling projects with .devin/waves show up)."""
    import http.server
    import urllib.parse
    scan = [REPO.parent]
    if roots:
        scan += [Path(r) for r in roots]
    waves = fleet_waves(scan)
    for w in waves:
        print(f"  found: {w['repo']} :: {Path(w['dir']).name}")
    if not waves:
        print("fleet: no waves found — run `init <wave>` in a repo first")

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def send_body(self, body, ctype="text/plain; charset=utf-8",
                      code=200):
            data = body.encode() if isinstance(body, str) else body
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            u = urllib.parse.urlparse(self.path)
            q = urllib.parse.parse_qs(u.query)
            if u.path in ("/", "/index.html", "/fleet.html"):
                return self.send_body(FLEET_HTML,
                                      "text/html; charset=utf-8")
            if u.path == "/api/status":
                return self.send_body(json.dumps(self._status()),
                                      "application/json")
            if u.path == "/api/detail":
                try:
                    w = waves[int(q["w"][0])]
                    slug = q["slug"][0]
                except (KeyError, IndexError, ValueError):
                    return self.send_body("bad params", code=400)
                return self.send_body(fleet_detail(w, slug))
            return self.send_body("not found", code=404)

        def _status(self):
            res = []
            for i, w in enumerate(waves):
                wd = Path(w["dir"])
                try:
                    man = json.loads(
                        (wd / "manifest.json").read_text(encoding="utf-8"))
                    repo = Path(man.get("main_repo") or w["root"])
                    payload = build_payload(man, load_wave_state(wd),
                                            repo, wd)
                    payload["repo"] = w["repo"]
                    payload["widx"] = i
                    res.append(payload)
                except Exception as e:
                    res.append({"repo": w["repo"], "wave": wd.name,
                                "error": str(e), "tasks": []})
            return {"at": time.strftime("%Y-%m-%d %H:%M:%S"),
                    "waves": res}

    print(f"fleet: http://localhost:{port}/  ({len(waves)} wave(s), "
          "Ctrl+C stops)")
    http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()


def main() -> None:
    ap = argparse.ArgumentParser(prog="agent_loop")
    ap.add_argument("cmd", choices=["init", "doctor", "launch", "status",
                                    "collect", "watch", "verdict", "serve",
                                    "prune", "export", "fleet"])
    ap.add_argument("wave", nargs="?")
    ap.add_argument("slug", nargs="?")
    ap.add_argument("verdict", nargs="?", choices=["approve", "reloop", "escalate"])
    ap.add_argument("--only")
    ap.add_argument("--note")
    ap.add_argument("--session")
    ap.add_argument("--root", action="append",
                    help="extra repo root for fleet scanning")
    ap.add_argument("--dry", action="store_true")
    ap.add_argument("--once", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--title")
    ap.add_argument("--worktree-root")
    ap.add_argument("--port", type=int, default=None)
    a = ap.parse_args()
    if a.cmd != "fleet" and not a.wave:
        ap.error(f"{a.cmd} needs <wave>")
    if a.cmd == "init":
        cmd_init(a.wave, a.title, a.worktree_root)
    elif a.cmd == "doctor":
        sys.exit(0 if cmd_doctor(a.wave) else 1)
    elif a.cmd == "serve":
        cmd_serve(a.wave, a.port or 8460)
    elif a.cmd == "fleet":
        cmd_fleet(a.root, a.port or 8470)
    elif a.cmd == "prune":
        cmd_prune(a.wave, a.force)
    elif a.cmd == "export":
        cmd_export(Path(a.wave).resolve())
    elif a.cmd == "launch":
        cmd_launch(a.wave, set(a.only.split(",")) if a.only else None, a.dry)
    elif a.cmd == "status":
        cmd_status(a.wave)
    elif a.cmd == "collect":
        cmd_collect(a.wave)
    elif a.cmd == "watch":
        cmd_watch(a.wave, a.once, a.force)
    else:
        if not a.slug or not a.verdict:
            ap.error("verdict needs <wave> <slug> <approve|reloop|escalate>")
        cmd_verdict(a.wave, a.slug, a.verdict, a.note, a.session)


if __name__ == "__main__":
    main()
