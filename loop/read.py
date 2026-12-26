"""Read the recorded latency_bench outputs, without changing the benchmark."""
import json
from pathlib import Path
import subprocess
import sys
side = sys.argv[1]
commit = subprocess.check_output(["git","rev-parse","main" if side=="base" else "HEAD"],text=True).strip()
print("Simulated app, 480 ms planner / 177 ms decider, no real models. All times in ms.")
print("Run    Tasks      Step p50   Step p95    Task p50    First action p50")
for n in (1,2):
    report=json.loads((Path(__file__).parent/f"{side}-full-{n}.json").read_text())
    assert report["commit"]==commit and not report.get("dirty",False)
    s=report["summary"]
    assert report["not_a_real_model_run"] and s["step_ms"]["n"]==100 and s["success"]=="60/60"
    print(f"{n:>2}     {s['success']}     {s['step_ms']['p50']:>7.1f}    {s['step_ms']['p95']:>7.1f}     {s['task_ms']['p50']:>7.1f}        {s['first_action_ms']['p50']:>7.1f}")
