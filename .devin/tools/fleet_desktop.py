#!/usr/bin/env python3
"""fleet_desktop — persistent desktop viewer for agent-loop waves + custom
segments from any system.

A local HTTP server (127.0.0.1:<port>) renders a single scrollable page
inside a pywebview window (WebView2 — built into Windows). The built-in
top section shows every repo's agent-loop waves (same data as `fleet`);
below it, user-declared segments from other systems stack in order.

Usage:
  python fleet_desktop.py                 # desktop window + server
  python fleet_desktop.py --no-window     # server only (open URL yourself)
  python fleet_desktop.py --build         # PyInstaller -> dist/FleetDesk.exe
  python fleet_desktop.py --port 8472

Config:  %USERPROFILE%\\.devin-fleet\\config.json
  {"roots": ["C:/path/to/repos"], "port": 8471,
   "on_top": false, "width": 480, "height": 720}

Segments: drop a *.json file in %USERPROFILE%\\.devin-fleet\\segments\\
  {
    "title": "My System",
    "kind": "text" | "html" | "json" | "url" | "console",
    "src":  "C:/path/file.log" | "http://localhost:3000/api"
            | "<src tag>" for kind=console (console source filter),
    "html": "<b>inline markup</b>",      // kind=html, alternative to src
    "height": 140 | "s" | "m" | "l" | "xl",
    "interval": 15,                       // refresh seconds (default 30)
    "lines": 40                           // tail length (text / console)
    "order": 50                           // optional sort key
  }
Anything that can write a JSON file can publish a segment.

Console: built-in tagged log at the bottom. Lines are [src]-tagged.
Push from any system:
  curl "http://127.0.0.1:8471/api/log?src=GNote&msg=hello"
  curl -X POST -H "Content-Type: application/json" ^
    -d "{\\"src\\":\\"GNote\\",\\"msg\\":\\"hello\\"}" ^
    http://127.0.0.1:8471/api/log
kind=console segments show a filtered view (src field = tag filter).

Launchers: drop a *.json file in %USERPROFILE%\\.devin-fleet\\launchers\\
  {
    "name": "my-server",                  // unique id
    "cmd":  "node serve.mjs",            // command line (shell)
    "cwd":  "G:/apps/web",               // optional working dir
    "env":  {"EXTRA": "1"},              // optional extra env vars
    "src":  "myapp"                      // console tag for events
  }
Control from the "processes" section in the UI, or the API:
  GET /api/procs            -> [{"name","status","pid","cmd",...}]
  GET /api/launch?name=X    -> start launcher X (409 if already running)
  GET /api/stop?name=X      -> stop tracked process X
Process stdout/stderr goes to .devin-fleet/proc-logs/<name>.log.
"""

from __future__ import annotations

import argparse
import collections
import itertools
import json
import os
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent_loop  # noqa: E402  (fleet_waves, build_payload, fleet_detail…)

CFG_DIR = Path(os.path.expandvars(r"%USERPROFILE%")) / ".devin-fleet"
SEG_DIR = CFG_DIR / "segments"
LAUNCH_DIR = CFG_DIR / "launchers"
PROC_LOG_DIR = CFG_DIR / "proc-logs"
SIZES = {"s": 90, "m": 140, "l": 260, "xl": 420}
# Keep helper subprocesses console-less on Windows — a windowed
# FleetDesk.exe makes each tasklist / taskkill call flash a cmd window
# on screen (same convention as agent_loop.CFLAGS).
CFLAGS = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0

# Tagged console buffer — every line carries a [src] tag so readers can
# tell which system printed it. Any process can push a line:
#   curl "http://127.0.0.1:8471/api/log?src=GNote&msg=build+done"
#   POST /api/log  {"src": "GNote", "msg": "build done"}
CONSOLE = collections.deque(maxlen=800)
_CON_SEQ = itertools.count(1)
_CON_LOCK = threading.Lock()


def say(src: str, msg: str) -> None:
    with _CON_LOCK:
        CONSOLE.append({"seq": next(_CON_SEQ),
                        "t": time.strftime("%H:%M:%S"),
                        "src": str(src or "?"), "msg": str(msg)})


def cfg() -> dict:
    d = {"roots": [], "port": 8471, "on_top": False,
         "width": 480, "height": 720, "title": "FleetDesk"}
    try:
        d.update(json.loads((CFG_DIR / "config.json").read_text(
            encoding="utf-8")))
    except (OSError, json.JSONDecodeError):
        pass
    return d


def scan_roots(extra: list[str]) -> list[Path]:
    roots = [agent_loop.REPO.parent, Path.home() / "Documents"]
    roots += [Path(r) for r in extra] + [Path(r) for r in cfg()["roots"]]
    seen, out = set(), []
    for r in roots:
        r = r.resolve()
        if r not in seen and r.is_dir():
            seen.add(r)
            out.append(r)
    return out


def load_segments() -> list[dict]:
    segs = []
    if not SEG_DIR.is_dir():
        return segs
    for f in sorted(SEG_DIR.glob("*.json")):
        try:
            s = json.loads(f.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as e:
            segs.append({"id": f.stem, "title": f.stem, "kind": "text",
                         "error": f"bad segment json: {e}"})
            continue
        s["id"] = f.stem
        segs.append(s)
    segs.sort(key=lambda s: (s.get("order", 100), s["id"]))
    return segs


def seg_height(s: dict) -> int:
    h = s.get("height", "m")
    if isinstance(h, str):
        return SIZES.get(h.lower(), 140)
    try:
        return max(40, int(h))
    except (TypeError, ValueError):
        return 140


def seg_content(s: dict) -> str:
    """Server-rendered payload for text/html/json segments."""
    if s.get("error"):
        return s["error"]
    kind = s.get("kind", "text")
    if kind == "console":
        return "(console segments render from /api/console)"
    src = s.get("src", "")
    try:
        if kind == "html":
            if "html" in s:
                return s["html"]
            return Path(src).read_text(encoding="utf-8", errors="replace")
        if kind == "json":
            raw = _fetch(src) if src.startswith(("http://", "https://")) \
                else Path(src).read_text(encoding="utf-8", errors="replace")
            try:
                return json.dumps(json.loads(raw), indent=2)
            except json.JSONDecodeError:
                return raw
        # text: tail a file (or inline "text" field)
        if "text" in s:
            return s["text"]
        lines = int(s.get("lines", 40))
        data = Path(src).read_text(encoding="utf-8", errors="replace")
        return "\n".join(data.splitlines()[-lines:])
    except OSError as e:
        return f"segment read failed: {e}"


def _fetch(url: str, timeout: float = 5.0) -> str:
    return urllib.request.urlopen(url, timeout=timeout).read().decode(
        "utf-8", errors="replace")


# ─── Process launchers ────────────────────────────────────────────────────────
# Tracked children: name -> {"spec", "popen", "started", "log", "reported"}.
# Children spawn detached so they outlive FleetDesk restarts — which also
# means a fresh FleetDesk can't adopt orphans from a previous run; stopped
# entries just show as "stopped".
PROCS: dict[str, dict] = {}
_PROC_LOCK = threading.Lock()


def load_launchers() -> list[dict]:
    out = []
    if not LAUNCH_DIR.is_dir():
        return out
    for f in sorted(LAUNCH_DIR.glob("*.json")):
        try:
            s = json.loads(f.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as e:
            out.append({"name": f.stem,
                        "error": f"bad launcher json: {e}"})
            continue
        s["name"] = s.get("name") or f.stem
        out.append(s)
    return out


def launch_proc(spec: dict) -> tuple[bool, str]:
    name = spec["name"]
    children = spec.get("children")
    if children:
        specs = {s["name"]: s for s in load_launchers()}
        ok, msgs = True, []
        for c in children:
            cs = specs.get(c)
            if not cs or not cs.get("cmd"):
                ok = False
                msgs.append(f"{c}: unknown launcher")
                continue
            o, m = launch_proc(cs)
            ok = ok and o
            msgs.append(f"{c}: {m}")
        return ok, "; ".join(msgs)
    with _PROC_LOCK:
        ent = PROCS.get(name) or _adopt(name)
        if ent and _ent_status(ent)[0] == "running":
            return False, "already running"
        try:
            PROC_LOG_DIR.mkdir(parents=True, exist_ok=True)
            lf = open(PROC_LOG_DIR / f"{name}.log", "ab", buffering=0)
            env = os.environ.copy()
            spec_env = dict(spec.get("env") or {})
            # "PATH" in a launcher prepends to the inherited PATH rather
            # than replacing it — far less surprising.
            extra_path = spec_env.pop("PATH", None)
            env.update(spec_env)
            if extra_path:
                env["PATH"] = extra_path + os.pathsep + env["PATH"]
            flags = 0
            if os.name == "nt":
                flags = (subprocess.DETACHED_PROCESS
                         | subprocess.CREATE_NEW_PROCESS_GROUP)
            # stdin is a pipe we hold open: DEVNULL gives an instant EOF,
            # which console readers (powershell -File) treat as Ctrl+C
            # (exit 0xC000013A). An open pipe blocks their reads instead.
            # When FleetDesk exits the pipe dies, so stdin-readers exit
            # too — stdin-ignoring children (servers) still survive and
            # get adopted via the pid file.
            popen = subprocess.Popen(
                spec["cmd"], cwd=spec.get("cwd") or None, env=env,
                shell=True, stdin=subprocess.PIPE,
                stdout=lf, stderr=subprocess.STDOUT,
                creationflags=flags, close_fds=True)
        except Exception as e:
            return False, f"launch failed: {e}"
        PROCS[name] = {"spec": spec, "popen": popen,
                       "started": time.time(), "reported": False}
        try:
            (PROC_LOG_DIR / f"{name}.pid").write_text(str(popen.pid))
        except OSError:
            pass
    say(spec.get("src", "fleetdesk"), f"launch {name} (pid {popen.pid})")
    return True, f"started pid {popen.pid}"


def _pid_alive(pid: int) -> bool:
    """Works for adopted pids we never spawned (no Popen handle)."""
    if os.name == "nt":
        r = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH"],
                           capture_output=True, text=True, timeout=5,
                           creationflags=CFLAGS)
        return str(pid) in r.stdout
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _adopt(name: str) -> dict | None:
    """Rebuild a tracking entry from a leftover pid file."""
    try:
        pid = int((PROC_LOG_DIR / f"{name}.pid").read_text().strip())
    except (OSError, ValueError):
        return None
    if pid <= 0 or not _pid_alive(pid):
        return None
    ent = {"spec": {"name": name}, "popen": None, "pid": pid,
           "adopted": True, "started": 0, "reported": False}
    PROCS[name] = ent
    return ent


def _ent_status(ent: dict) -> tuple[str, int | None]:
    """(status, pid) for a tracked entry — adopted entries have no Popen."""
    if ent.get("adopted") or ent["popen"] is None:
        pid = ent.get("pid", 0)
        return ("running", pid) if _pid_alive(pid) else ("stopped", None)
    rc = ent["popen"].poll()
    if rc is None:
        return "running", ent["popen"].pid
    return f"exited {rc}", None


def stop_proc(name: str) -> tuple[bool, str]:
    spec = next((s for s in load_launchers() if s["name"] == name), None)
    if spec and spec.get("children"):
        msgs = [f"{c}: {stop_proc(c)[1]}" for c in spec["children"]]
        return True, "; ".join(msgs)
    with _PROC_LOCK:
        ent = PROCS.get(name) or _adopt(name)
        if not ent:
            return False, "not running"
        status, pid = _ent_status(ent)
        if status != "running":
            return False, "not running"
        if os.name == "nt":
            subprocess.call(
                ["taskkill", "/PID", str(pid), "/T", "/F"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                creationflags=CFLAGS)
        elif ent["popen"] is not None:
            ent["popen"].terminate()
        else:
            try:
                os.kill(pid, 15)
            except OSError:
                pass
        try:
            (PROC_LOG_DIR / f"{name}.pid").unlink(missing_ok=True)
        except OSError:
            pass
    say(ent["spec"].get("src", "fleetdesk"), f"stop {name}")
    return True, "stopped"


def _child_status(name: str) -> str:
    ent = PROCS.get(name) or _adopt(name)
    return _ent_status(ent)[0] if ent else "stopped"


def procs_payload() -> dict:
    out = []
    for spec in load_launchers():
        name = spec["name"]
        status, pid = "stopped", None
        if spec.get("children"):
            states = [_child_status(c) for c in spec["children"]]
            running = sum(1 for s in states if s == "running")
            if running == len(states):
                status = "running"
            elif running:
                status = "partial"
            elif any(s.startswith("exited") for s in states):
                status = next(s for s in states
                              if s.startswith("exited"))
            else:
                status = "stopped"
        else:
            ent = PROCS.get(name) or _adopt(name)
            if ent:
                status, pid = _ent_status(ent)
                if status.startswith("exited") and not ent.get("reported"):
                    ent["reported"] = True
                    say(spec.get("src", "fleetdesk"),
                        f"{name} {status}")
        out.append({"name": name, "title": spec.get("title", name),
                    "status": status, "pid": pid,
                    "cmd": spec.get("cmd", ""),
                    "children": spec.get("children"),
                    "url": spec.get("url", ""),
                    "error": spec.get("error", "")})
    return {"procs": out}


DESKTOP_HTML = """<!doctype html>
<html><head><meta charset="utf-8"><title>FleetDesk</title>
<style>
body{background:#14161a;color:#dfe3e8;font:12px/1.45 Consolas,monospace;
  margin:0;padding:0}
header{position:sticky;top:0;background:#14161a;padding:8px 12px;
  border-bottom:1px solid #2a2e36;display:flex;gap:10px;align-items:center;
  z-index:9}
h1{font-size:14px;margin:0}
.meta{color:#8a93a0;font-size:11px;flex:1;overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
button{background:#262a33;color:#7ab3ff;border:1px solid #2a2e36;
  border-radius:3px;font:11px Consolas,monospace;padding:1px 8px;
  cursor:pointer}
main{padding:8px}
.sect{background:#1c1f26;border:1px solid #2a2e36;border-radius:6px;
  margin-bottom:8px;overflow:hidden}
.sect>.shead{display:flex;align-items:center;gap:8px;padding:6px 10px;
  cursor:pointer;user-select:none;border-bottom:1px solid #2a2e36;
  clip-path:none}
.stitle{font-weight:700}
.sk{color:#8a93a0;font-size:10px}
.sbody{overflow:auto;padding:6px 10px}
.sbody pre{margin:0;white-space:pre-wrap;font:11px/1.4 Consolas,monospace}
.sbody iframe{width:100%;height:100%;border:0;background:#0e1013}
.wave{border-top:1px solid #2a2e36;padding:6px 0}
.wave:first-child{border-top:0;padding-top:0}
.wrow{display:flex;align-items:center;gap:8px;cursor:pointer;
  user-select:none}
.chev{color:#8a93a0;font-size:9px;width:10px}
.repo{color:#7ab3ff;font-size:10px;min-width:80px;max-width:120px;
  overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.wname{font-weight:700;font-size:12px}
.wtitle{color:#8a93a0;font-size:11px;flex:1;overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
.seg{display:flex;gap:2px;width:150px;height:12px;flex-shrink:0;
  clip-path:polygon(6px 0,100% 0,calc(100% - 6px) 100%,0 100%)}
.seg>div{flex:1;background:#2a2e36;
  clip-path:polygon(4px 0,100% 0,calc(100% - 4px) 100%,0 100%)}
.count{color:#8a93a0;font-size:10px;min-width:96px;text-align:right}
.badge{padding:1px 6px;border-radius:9px;font-size:9px;
  text-transform:uppercase;letter-spacing:.04em;flex-shrink:0}
.seg>div.pending,.badge.pending{background:#3a3f4a}
.seg>div.held,.badge.held{background:#7a6432}
.seg>div.running,.badge.running{background:#3f7fbf}
.seg>div.died,.badge.died{background:#bf4a3f}
.seg>div.reported,.badge.reported{background:#bf9a3f}
.seg>div.relooped,.badge.relooped{background:#8a5abf}
.seg>div.merged,.badge.merged{background:#3fbf6f}
.seg>div.escalated,.badge.escalated{background:#bf3f6f}
.tasks{display:none;margin-top:6px}
.wave.open .tasks{display:block}
.trow{display:flex;align-items:center;gap:8px;padding:2px 0;cursor:pointer}
.tslug{font-weight:700;min-width:110px;font-size:11px}
.tnote{color:#8a93a0;font-size:10px;flex:1;overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
.detail{display:none;color:#8a93a0;font-size:11px;white-space:pre-wrap;
  border-left:2px solid #2a2e36;margin:3px 0 6px;padding:3px 0 3px 8px;
  max-height:320px;overflow:auto}
.detail.open{display:block}
.err{color:#e06c60}
.prow{display:flex;align-items:center;gap:8px;padding:4px 0}
.dot{width:9px;height:9px;border-radius:50%;flex-shrink:0}
.dot.running{background:#3fbf6f;box-shadow:0 0 7px #3fbf6f}
.dot.stopped{background:#3a3f4a}
.dot.partial{background:#bf9a3f;box-shadow:0 0 7px #bf9a3f}
.dot.dead{background:#bf4a3f;box-shadow:0 0 7px #bf4a3f}
.pname{font-weight:700;min-width:110px;font-size:11px}
.pnote{color:#8a93a0;font-size:10px;flex:1;overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
.pstat{color:#8a93a0;font-size:10px;flex-shrink:0}
.pbtn{padding:2px 10px;border-radius:4px;font-weight:700;font-size:11px}
.pbtn.start{color:#3fbf6f;border-color:#2f5a40}
.pbtn.stop{color:#e06c60;border-color:#5a2f2f}
.pbtn.open{color:#7ab3ff;border-color:#2a3e5a}
#console{height:150px;font:11px/1.45 Consolas,monospace}
.cline{white-space:pre-wrap;word-break:break-all}
.cline .ct{color:#5a6270}
.cline .cs{font-weight:700}
#refresh{font-size:13px;padding:0 8px;line-height:1.2}
#refresh.spin{animation:spin .9s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}
.meta.fresh{color:#3fbf6f}
.abtn{background:none;border:0;color:#5a6270;font-size:10px;
  cursor:pointer;padding:0 2px;flex-shrink:0}
.abtn:hover{color:#e06c60}
.archhead{color:#5a6270;font-size:10px;padding:7px 0 2px;cursor:pointer;
  user-select:none;border-top:1px dashed #2a2e36;margin-top:6px}
.arow{display:flex;align-items:center;gap:8px;padding:2px 0;
  color:#5a6270;font-size:11px}
.arow .abtn{color:#5a6270;border:1px solid #2a2e36;border-radius:3px;
  padding:0 7px}
.arow .abtn:hover{color:#3fbf6f}
</style></head><body>
<header><h1>FleetDesk</h1><div class="meta" id="meta">…</div>
  <button id="refresh" title="refresh everything now">⟳</button>
  <button id="addseg" title="open segments folder">＋</button></header>
<main>
  <div class="sect"><div class="shead" id="lhead">
    <span class="chev" id="lchev">▾</span><span class="stitle">agent loops</span>
    <span class="sk" id="lcount"></span></div>
    <div class="sbody" id="loops">loading…</div></div>
  <div class="sect"><div class="shead" id="chead">
    <span class="chev" id="cchev">▾</span><span class="stitle">console</span>
    <span class="sk" id="ccount"></span></div>
    <div class="sbody" id="console"></div></div>
  <div class="sect"><div class="shead" id="phead">
    <span class="chev" id="pchev">▾</span><span class="stitle">processes</span>
    <span class="sk" id="pcount"></span></div>
    <div class="sbody" id="procs">loading…</div></div>
  <div id="segs"></div>
</main>
<script>
const openW=new Set(),openT=new Set(),closedS=new Set(),timers={};
const esc=s=>String(s??'').replace(/&/g,'&amp;').replace(/</g,'&lt;')
  .replace(/>/g,'&gt;');
document.getElementById('addseg').onclick=()=>fetch('/api/open-segments');
let archOpen=false;
async function refreshAll(){
  const b=document.getElementById('refresh');b.classList.add('spin');
  document.getElementById('meta').textContent='refreshing…';
  await Promise.all([tickWaves(),tickProcs(),tickConsole(),tickSegs()]);
  b.classList.remove('spin');
}
document.getElementById('refresh').onclick=refreshAll;
document.getElementById('lhead').onclick=()=>{
  const b=document.getElementById('loops');
  const hid=b.style.display=='none';
  b.style.display=hid?'':'none';
  document.getElementById('lchev').textContent=hid?'▾':'▸';};
document.getElementById('chead').onclick=()=>{
  const b=document.getElementById('console');
  const hid=b.style.display=='none';
  b.style.display=hid?'':'none';
  document.getElementById('cchev').textContent=hid?'▾':'▸';};
document.getElementById('phead').onclick=()=>{
  const b=document.getElementById('procs');
  const hid=b.style.display=='none';
  b.style.display=hid?'':'none';
  document.getElementById('pchev').textContent=hid?'▾':'▸';};

const srcHue=s=>{let h=0;for(const c of s)h=(h*31+c.charCodeAt(0))>>>0;
  return h%360};
const fmtCon=l=>`<div class="cline"><span class="ct">${l.t}</span> `+
  `<span class="cs" style="color:hsl(${srcHue(l.src)},65%,68%)">`+
  `[${esc(l.src)}]</span> ${esc(l.msg)}</div>`;
let conAfter=0,conTotal=0;
async function tickConsole(){
  let d;
  try{const r=await fetch('/api/console?after='+conAfter+'&'+Date.now());
    d=await r.json();}
  catch(e){return}
  if(!d.lines.length)return;
  const el=document.getElementById('console');
  const atBottom=el.scrollTop+el.clientHeight>=el.scrollHeight-24;
  el.innerHTML+=d.lines.map(fmtCon).join('');
  conAfter=d.lines[d.lines.length-1].seq;
  conTotal+=d.lines.length;
  document.getElementById('ccount').textContent=conTotal+' lines';
  if(atBottom)el.scrollTop=el.scrollHeight;
}

async function tickWaves(){
  let d;
  try{const r=await fetch('/api/waves?'+Date.now());d=await r.json();}
  catch(e){return}
  const tot=d.waves.reduce((a,w)=>a+w.tasks.length,0);
  const dn=d.waves.reduce((a,w)=>a+w.tasks
    .filter(t=>t.status=='merged').length,0);
  document.getElementById('lcount').textContent=
    d.waves.length+' waves · '+dn+'/'+tot+' merged'
    +(d.archived.length?' · '+d.archived.length+' archived':'');
  const meta=document.getElementById('meta');
  meta.textContent='updated '+d.at.split(' ')[1];
  meta.classList.add('fresh');
  setTimeout(()=>meta.classList.remove('fresh'),1200);
  document.getElementById('loops').innerHTML=d.waves.map((w,i)=>{
    const key=w.repo+'/'+w.wave;
    if(w.error)return `<div class="wave"><div class="wrow">
      <span class="repo">${esc(w.repo)}</span><span class="wname">${esc(w.wave)}</span>
      <span class="err">${esc(w.error)}</span></div></div>`;
    const dd=w.tasks.filter(t=>t.status=='merged').length;
    const rn=w.tasks.filter(t=>t.status=='running').length;
    const ex=w.tasks.filter(t=>t.status=='escalated'||t.status=='died').length;
    const seg=w.tasks.map(t=>`<div class="${t.status}"
      title="${esc(t.slug)}: ${t.status}"></div>`).join('');
    const rows=w.tasks.map(t=>{
      const tk=key+'/'+t.slug,op=openT.has(tk);
      const id='d-'+tk.replace(/[^a-z0-9]/gi,'_');
      return `<div class="trow" data-t="${tk}" data-wk="${key}"
        data-s="${esc(t.slug)}">
        <span class="tslug">${esc(t.slug)}</span>
        <span class="badge ${t.status}">${t.status}</span>
        <span class="tnote">${esc(t.notes||'')}</span>
        <span class="count">r${t.round}·${t.ahead}↑</span></div>
      <div class="detail${op?' open':''}" id="${id}">…</div>`;}).join('');
    return `<div class="wave${openW.has(key)?' open':''}">
      <div class="wrow" data-k="${key}">
        <span class="chev">${openW.has(key)?'▾':'▸'}</span>
        <span class="repo">${esc(w.repo)}</span>
        <span class="wname">${esc(w.wave)}</span>
        <span class="wtitle">${esc(w.title||'')}</span>
        <div class="seg">${seg}</div>
        <span class="count">${dd}/${w.tasks.length}`+
        (rn?` ·${rn}run`:'')+(ex?` ·${ex}esc`:'')+`</span>
        <button class="abtn" data-arc="${key}" title="archive wave">arc</button>
        </div>
      <div class="tasks">${rows}</div></div>`;
  }).join('');
  if(d.archived.length){
    document.getElementById('loops').innerHTML+=
      `<div class="archhead" id="archhead">
        ${archOpen?'▾':'▸'} archived (${d.archived.length})</div>
      <div id="archlist" style="display:${archOpen?'block':'none'}">`+
      d.archived.map(a=>`<div class="arow">
        <span class="repo">${esc(a.repo)}</span>
        <span class="wname">${esc(a.wave)}</span>
        <span style="flex:1"></span>
        <button class="abtn" data-unarc="${a.key}">restore</button>
        </div>`).join('')+`</div>`;
    document.getElementById('archhead').onclick=()=>{
      archOpen=!archOpen;tickWaves()};
    document.querySelectorAll('[data-unarc]').forEach(b=>b.onclick=async()=>{
      b.disabled=true;
      await fetch('/api/archive?off=1&k='+encodeURIComponent(b.dataset.unarc));
      setTimeout(tickWaves,300);});
  }
  document.querySelectorAll('[data-arc]').forEach(b=>b.onclick=async e=>{
    e.stopPropagation();b.disabled=true;
    await fetch('/api/archive?k='+encodeURIComponent(b.dataset.arc));
    setTimeout(tickWaves,300);});
  document.querySelectorAll('#loops .wrow').forEach(r=>r.onclick=()=>{
    const k=r.dataset.k;openW.has(k)?openW.delete(k):openW.add(k);
    tickWaves()});
  document.querySelectorAll('#loops .trow').forEach(r=>r.onclick=e=>{
    e.stopPropagation();const tk=r.dataset.t;
    openT.has(tk)?openT.delete(tk):openT.add(tk);tickWaves()});
  for(const tk of openT){
    const el=document.querySelector(`[data-t="${tk}"]`);
    if(el)loadDetail(tk,el.dataset.wk,el.dataset.s);}
}
async function loadDetail(tk,wk,slug){
  const el=document.getElementById('d-'+tk.replace(/[^a-z0-9]/gi,'_'));
  if(!el)return;
  try{const r=await fetch(`/api/wdetail?k=${encodeURIComponent(wk)}&slug=`+
    encodeURIComponent(slug));el.textContent=await r.text();}
  catch(e){el.textContent='detail failed';}
}

async function tickProcs(){
  let d;
  try{const r=await fetch('/api/procs?'+Date.now());d=await r.json();}
  catch(e){return}
  const run=d.procs.filter(p=>p.status=='running').length;
  document.getElementById('pcount').textContent=
    run+'/'+d.procs.length+' up';
  document.getElementById('procs').innerHTML=d.procs.map(p=>{
    const dead=p.status.indexOf('exited')==0;
    const cls=p.status=='running'?'running'
      :(p.status=='partial'?'partial':(dead?'dead':'stopped'));
    const ctl=p.cmd||p.children;
    const btn=p.status=='running'
      ?`<button class="pbtn stop" data-stop="${esc(p.name)}">■ stop</button>`
      :`<button class="pbtn start" data-start="${esc(p.name)}">▶ start</button>`;
    const openBtn=p.url
      ?`<button class="pbtn open" data-open="${esc(p.name)}">↗ open</button>`:'';
    const note=p.children?p.children.join(' + '):p.cmd;
    return `<div class="prow"><span class="dot ${cls}"></span>
      <span class="pname">${esc(p.title||p.name)}</span>
      <span class="pnote" title="${esc(note)}">${esc(p.error||note)}</span>
      <span class="pstat">${esc(p.status)}${p.pid?' · '+p.pid:''}</span>
      ${openBtn}${ctl?btn:''}</div>`;
  }).join('')||'<div class="cline ct">(no launchers — see launchers folder)</div>';
  document.querySelectorAll('[data-start]').forEach(b=>b.onclick=async()=>{
    b.disabled=true;
    await fetch('/api/launch?name='+encodeURIComponent(b.dataset.start));
    setTimeout(tickProcs,400);});
  document.querySelectorAll('[data-stop]').forEach(b=>b.onclick=async()=>{
    b.disabled=true;
    await fetch('/api/stop?name='+encodeURIComponent(b.dataset.stop));
    setTimeout(tickProcs,400);});
  document.querySelectorAll('[data-open]').forEach(b=>b.onclick=async()=>{
    await fetch('/api/open?name='+encodeURIComponent(b.dataset.open));});
}

async function tickSegs(){
  let list;
  try{const r=await fetch('/api/layout?'+Date.now());list=await r.json();}
  catch(e){return}
  const host=document.getElementById('segs');
  const cur=new Set(list.map(s=>s.id));
  host.innerHTML=list.map(s=>{
    const h=s.height;
    const closed=closedS.has(s.id);
    return `<div class="sect" data-id="${esc(s.id)}">
      <div class="shead"><span class="chev">${closed?'▸':'▾'}</span>
        <span class="stitle">${esc(s.title||s.id)}</span>
        <span class="sk">${esc(s.kind)}</span></div>
      <div class="sbody" style="height:${closed?0:h}px;
        display:${closed?'none':'block'}" id="sb-${esc(s.id)}">`+
      (s.kind=='url'
        ?`<iframe src="${esc(s.src)}" loading="lazy"></iframe>`
        :`<pre>…</pre>`)+`</div></div>`;
  }).join('');
  host.querySelectorAll('.shead').forEach(h=>h.onclick=()=>{
    const id=h.parentElement.dataset.id;
    closedS.has(id)?closedS.delete(id):closedS.add(id);tickSegs()});
  for(const id of Object.keys(timers)){if(!cur.has(id)){
    clearInterval(timers[id]);delete timers[id];}}
  for(const s of list){
    if(s.kind=='url'||closedS.has(s.id))continue;
    const load=async()=>{
      const el=document.getElementById('sb-'+s.id);if(!el)return;
      try{
        if(s.kind=='console'){
          const r=await fetch('/api/console?lines='+(s.lines||100)
            +(s.src?'&src='+encodeURIComponent(s.src):'')
            +'&'+Date.now());
          const d=await r.json();
          el.innerHTML=d.lines.map(fmtCon).join('')
            ||'<div class="cline ct">(no lines yet)</div>';
          el.scrollTop=el.scrollHeight;
        }else{
          const r=await fetch('/api/seg/'+encodeURIComponent(s.id)
            +'?'+Date.now());
          const txt=await r.text();
          if(s.kind=='html')el.innerHTML=txt;else el.textContent=txt;
        }
      }catch(e){el.textContent='segment fetch failed';}};
    load();
    if(timers[s.id])clearInterval(timers[s.id]);
    timers[s.id]=setInterval(load,Math.max(5,(s.interval||30))*1000);
  }
}
tickWaves();tickSegs();tickConsole();tickProcs();
setInterval(tickWaves,10000);setInterval(tickSegs,10000);
setInterval(tickConsole,3000);setInterval(tickProcs,5000);
</script></body></html>
"""


def wave_key(w: dict) -> str:
    return f"{w['repo']}/{Path(w['dir']).name}"


def find_wave(roots: list[Path], key: str) -> dict | None:
    return next((w for w in agent_loop.fleet_waves(roots)
                 if wave_key(w) == key), None)


def make_handler(roots):
    import http.server
    import urllib.parse

    prev_status = {}  # repo/wave/slug -> last status (console transitions)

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
            if u.path in ("/", "/index.html"):
                return self.send_body(DESKTOP_HTML,
                                      "text/html; charset=utf-8")
            if u.path == "/api/waves":
                return self.send_body(json.dumps(self._waves()),
                                      "application/json")
            if u.path == "/api/wdetail":
                w = find_wave(roots, q.get("k", [""])[0])
                if not w:
                    return self.send_body("bad params", code=400)
                return self.send_body(
                    agent_loop.fleet_detail(w, q.get("slug", [""])[0]))
            if u.path == "/api/archive":
                w = find_wave(roots, q.get("k", [""])[0])
                if not w:
                    return self.send_body("unknown wave", code=404)
                marker = Path(w["dir"]) / "ARCHIVED"
                wname = Path(w["dir"]).name
                if q.get("off"):
                    marker.unlink(missing_ok=True)
                    say(w["repo"], f"restored {wname}")
                else:
                    marker.write_text(time.strftime("%Y-%m-%d %H:%M"),
                                      encoding="utf-8")
                    say(w["repo"], f"archived {wname}")
                return self.send_body("ok")
            if u.path == "/api/layout":
                segs = [{
                    "id": s["id"], "title": s.get("title", s["id"]),
                    "kind": s.get("kind", "text"),
                    "height": seg_height(s), "src": s.get("src", ""),
                    "interval": s.get("interval", 30),
                    "lines": s.get("lines", 100),
                } for s in load_segments()]
                return self.send_body(json.dumps(segs),
                                      "application/json")
            if u.path == "/api/console":
                src = q.get("src", [""])[0].lower()
                after = int(q.get("after", ["0"])[0] or 0)
                limit = int(q.get("lines", ["300"])[0] or 300)
                with _CON_LOCK:
                    items = [e for e in CONSOLE
                             if e["seq"] > after
                             and (not src or e["src"].lower() == src)]
                return self.send_body(json.dumps({"lines": items[-limit:]}),
                                      "application/json")
            if u.path == "/api/log":
                say(q.get("src", ["app"])[0], q.get("msg", [""])[0])
                return self.send_body("ok")
            if u.path == "/api/procs":
                return self.send_body(json.dumps(procs_payload()),
                                      "application/json")
            if u.path == "/api/launch":
                name = q.get("name", [""])[0]
                spec = next((s for s in load_launchers()
                             if s["name"] == name
                             and (s.get("cmd") or s.get("children"))), None)
                if not spec:
                    return self.send_body("unknown launcher", code=404)
                ok, msg = launch_proc(spec)
                return self.send_body(msg, code=200 if ok else 409)
            if u.path == "/api/stop":
                name = q.get("name", [""])[0]
                ok, msg = stop_proc(name)
                return self.send_body(msg, code=200 if ok else 404)
            if u.path == "/api/open":
                name = q.get("name", [""])[0]
                spec = next((s for s in load_launchers()
                             if s["name"] == name), None)
                if not spec or not spec.get("url"):
                    return self.send_body("no url", code=404)
                if os.name == "nt":
                    os.startfile(spec["url"])
                else:
                    subprocess.Popen(["xdg-open", spec["url"]],
                                     stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
                say(spec.get("src", "fleetdesk"),
                    f"open {name} -> {spec['url']}")
                return self.send_body("ok")
            if u.path == "/api/open-segments":
                SEG_DIR.mkdir(parents=True, exist_ok=True)
                if os.name == "nt":
                    os.startfile(str(SEG_DIR))
                return self.send_body("ok")
            if u.path.startswith("/api/seg/"):
                sid = u.path.rsplit("/", 1)[-1]
                s = next((x for x in load_segments()
                          if x["id"] == sid), None)
                if not s:
                    return self.send_body("unknown segment", code=404)
                if s.get("kind") == "url":
                    return self.send_body("(url segment — iframe)")
                return self.send_body(seg_content(s))
            return self.send_body("not found", code=404)

        def do_POST(self):
            u = urllib.parse.urlparse(self.path)
            if u.path != "/api/log":
                return self.send_body("not found", code=404)
            try:
                n = int(self.headers.get("Content-Length", 0))
                body = self.rfile.read(n).decode("utf-8", "replace")
                q = urllib.parse.parse_qs(u.query)
                src, msg = q.get("src", ["app"])[0], body
                try:
                    d = json.loads(body)
                    src, msg = d.get("src", src), d.get("msg", body)
                except json.JSONDecodeError:
                    form = urllib.parse.parse_qs(body)
                    if form:
                        src = form.get("src", [src])[0]
                        msg = form.get("msg", [body])[0]
                say(src, msg)
                return self.send_body("ok")
            except Exception as e:
                return self.send_body(f"log failed: {e}", code=400)

        def _waves(self):
            res, archived = [], []
            # Rescan every poll — new waves appear without an app restart.
            for w in agent_loop.fleet_waves(roots):
                wd = Path(w["dir"])
                if (wd / "ARCHIVED").exists():
                    archived.append({"repo": w["repo"], "wave": wd.name,
                                     "key": wave_key(w)})
                    continue
                try:
                    man = json.loads(
                        (wd / "manifest.json").read_text(encoding="utf-8"))
                    repo = Path(man.get("main_repo") or w["root"])
                    p = agent_loop.build_payload(
                        man, agent_loop.load_wave_state(wd), repo, wd)
                    p["repo"] = w["repo"]
                    res.append(p)
                    wname = p.get("wave", wd.name)
                    for t in p.get("tasks", []):
                        key = f"{w['repo']}/{wname}/{t.get('slug')}"
                        old = prev_status.get(key)
                        cur = t.get("status")
                        if old and cur and old != cur:
                            say(w["repo"], f"{wname}/{t['slug']}: "
                                          f"{old} -> {cur}")
                        prev_status[key] = cur
                except Exception as e:
                    res.append({"repo": w["repo"], "wave": wd.name,
                                "error": str(e), "tasks": []})
            return {"at": time.strftime("%Y-%m-%d %H:%M:%S"),
                    "waves": res, "archived": archived}
    return H


def ensure_dirs() -> None:
    SEG_DIR.mkdir(parents=True, exist_ok=True)
    readme = SEG_DIR / "README.txt"
    if not readme.exists():
        readme.write_text(
            "Drop <name>.json files here to add desktop segments.\n"
            "Fields: title, kind (text|html|json|url|console), src,\n"
            "html (inline for kind=html), height (px or s/m/l/xl),\n"
            "interval (seconds), lines (tail length), order.\n"
            "Example:\n"
            '  {"title":"My Bot","kind":"text",\n'
            '   "src":"C:/logs/bot.log","height":"m","interval":15}\n'
            "\nConsole: POST/GET /api/log?src=<tag>&msg=<line> prints\n"
            "a tagged line to the built-in console. kind=console\n"
            "segments show the same feed filtered by src.\n",
            encoding="utf-8")
    LAUNCH_DIR.mkdir(parents=True, exist_ok=True)
    PROC_LOG_DIR.mkdir(parents=True, exist_ok=True)
    lreadme = LAUNCH_DIR / "README.txt"
    if not lreadme.exists():
        lreadme.write_text(
            "Drop <name>.json files here to add process launchers.\n"
            "Fields: name, cmd (required), cwd, env, url, src,\n"
            "        title, children (group of other launchers).\n"
            "Example:\n"
            '  {"name":"my-server","cmd":"node serve.mjs",\n'
            '   "cwd":"G:/apps/web","url":"http://localhost:8080",\n'
            '   "src":"myapp"}\n'
            "Group:\n"
            '  {"name":"dev","children":["frontend","backend"],\n'
            '   "url":"http://localhost:5173"}\n'
            "\nEach appears in the processes section with start/stop;\n"
            "\"url\" adds an \"open\" button -> native browser.\n"
            "API: /api/launch, /api/stop, /api/open, /api/procs.\n"
            "stdout/stderr -> .devin-fleet/proc-logs/<name>.log.\n"
            "env PATH prepends to inherited PATH (never replaces).\n"
            "Pids are tracked in proc-logs/*.pid, so a restarted\n"
            "FleetDesk adopts still-running children.\n",
            encoding="utf-8")


def serve(port: int, roots: list[str]) -> str:
    import http.server
    roots = scan_roots(roots)
    waves = agent_loop.fleet_waves(roots)
    say("fleetdesk", f"scanning — {len(waves)} wave(s) found")
    for w in waves:
        print(f"  wave: {w['repo']} :: {Path(w['dir']).name}")
        say(w["repo"], f"watching {Path(w['dir']).name}")
    handler = make_handler(roots)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{port}/", srv


def build() -> None:
    """Bundle a single-file FleetDesk.exe via PyInstaller."""
    here = Path(__file__).resolve().parent
    out = agent_loop.REPO / "dist"
    cmd = [sys.executable, "-m", "PyInstaller", "--onefile", "--windowed",
           "--name", "FleetDesk", "--distpath", str(out),
           "--workpath", str(agent_loop.REPO / "build"),
           "--specpath", str(agent_loop.REPO / "build"),
           str(here / "fleet_desktop.py")]
    print("build:", " ".join(cmd))
    rc = subprocess.call(cmd, cwd=str(here))
    if rc == 0:
        print(f"exe: {out / 'FleetDesk.exe'}")
    sys.exit(rc)


def main() -> None:
    ap = argparse.ArgumentParser(prog="fleet_desktop")
    ap.add_argument("--port", type=int)
    ap.add_argument("--root", action="append")
    ap.add_argument("--no-window", action="store_true")
    ap.add_argument("--build", action="store_true")
    a = ap.parse_args()
    if a.build:
        build()
    ensure_dirs()
    c = cfg()
    port = a.port or c["port"]
    url, srv = serve(port, a.root or [])
    print(f"fleetdesk: {url}")
    if a.no_window:
        try:
            while True:
                time.sleep(3600)
        except KeyboardInterrupt:
            return
    try:
        import webview
    except ImportError:
        sys.exit("pip install pywebview   (or run --no-window)")
    webview.create_window(c.get("title", "FleetDesk"), url,
                          width=c["width"], height=c["height"],
                          on_top=c["on_top"], resizable=True,
                          min_size=(320, 320))
    webview.start()
    srv.shutdown()


if __name__ == "__main__":
    import subprocess
    main()
