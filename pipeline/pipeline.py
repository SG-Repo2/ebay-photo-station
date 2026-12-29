#!/usr/bin/env python3
"""Pipeline coordinator: turns intake sessions into per-agent task queues.

Muse (the orchestrator) runs each agent as a dedicated subagent with the
spec in agents/. This script is the deterministic bookkeeping layer:
which sessions exist, which step each is on, what outputs are present.
It never calls a model itself.

Usage:
  python3 pipeline/pipeline.py status     # table of sessions x step
  python3 pipeline/pipeline.py next       # JSON: next agent task to run
"""
import json, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INTAKE = ROOT / "intake"
STEPS = [  # (agent spec, output file that marks the step done)
    ("01-identifier", "identification.json"),
    ("02-comps", "comps.json"),
    ("03-pricing", "pricing.json"),
    ("04-listing-writer", "draft.json"),
    ("05-qa", "qa.json"),
    ("06-publisher", "published.json"),  # gated on Sean's approval
]

def sessions():
    if not INTAKE.exists():
        return []
    for d in sorted(INTAKE.iterdir()):
        m = d / "manifest.json"
        if d.is_dir() and m.exists():
            yield d, json.loads(m.read_text())

def step_state(d):
    done = [name for name, out in STEPS if (d / out).exists()]
    nxt = next((name for name, out in STEPS if not (d / out).exists()), None)
    return done, nxt

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    rows = []
    for d, m in sessions():
        done, nxt = step_state(d)
        rows.append({"id": m["id"], "item_type": m.get("item_type", "?"),
                     "status": m["status"], "done": done, "next": nxt})
    if cmd == "status":
        if not rows:
            print("no sessions in intake/")
        for r in rows:
            print(f"{r['id']}  {r['item_type']:<14} {r['status']:<18} "
                  f"done={','.join(r['done']) or '-'}  next={r['next'] or 'COMPLETE'}")
    elif cmd == "next":
        todo = [r for r in rows if r["next"] and r["status"] != "capturing"]
        print(json.dumps(todo, indent=2))
