#!/bin/sh
set -eu
repo=$(git rev-parse --show-toplevel)
cd "$repo"
py="$repo/.venv/bin/python"
export PYTHONPATH=src PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1
old=dc829028ad048a3f858a41ba58f5374ddf494f07
new=ac60b344c77a2ead68b0c79c01d2f4037b454047
main=a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
test "$(git rev-parse "$new^")" = "$old"
before=$(git merge-tree --write-tree "$main" "$old")
after=$(git merge-tree --write-tree "$main" "$new")
out=$(mktemp -d)
for pair in head:"$old" combined:"$before" fixed:"$new" fixed-combined:"$after"; do
    label=${pair%%:*}
    rev=${pair#*:}
    echo "$label $rev"
    mkdir "$out/$label"
    git archive "$rev" scripts src tests protocol pyproject.toml | tar -xf - -C "$out/$label"
done
cd "$out"
"$py" -c 'import platform,pytest; print(platform.platform(),platform.python_version(),"pytest",pytest.__version__)'
for label in head combined fixed fixed-combined; do
    (
        cd "$label"
        "$py" - <<'PY'
from pathlib import Path
from scripts import bench_live_events as events
from freefall.live import agent
assert Path(events.__file__).resolve() == Path('scripts/bench_live_events.py').resolve()
assert Path(agent.__file__).resolve() == Path('src/freefall/live/agent.py').resolve()
PY
        for kind in original expanded; do
            case "$kind" in
                original) file=../head/tests/test_bench_live_events.py; expected=e9f61d074d9f58067b1fe70af499d48e4ef423c4 ;;
                expanded) file=../fixed/tests/test_bench_live_events.py; expected=2feb5a0a8e8f18b1de6ca18990377a511b3bcde0 ;;
            esac
            test "$(git hash-object --no-filters "$file")" = "$expected"
            cp "$file" tests/proof_test_cases.py
            result=0
            log="$out/$label-$kind-proof.log"
            "$py" -W error -m pytest -o addopts= -q -p no:cacheprovider --basetemp .tmp-proof --tb=short tests/proof_test_cases.py > "$log" 2>&1 || result=$?
            printf '%-15s %-9s exit %d   ' "$label" "$kind" "$result"
            tail -1 "$log"
            case "$label-$kind" in
                combined-*|head-expanded) test "$result" = 1 ;;
                *) test "$result" = 0 ;;
            esac
        done
    )
done
cat > caption.py <<'PY'
"""Inspect the final caption sent by the real event handler and the remaining input buffer."""
import asyncio
import sys
from pathlib import Path

sys.path.insert(0, ".")
from scripts import bench_live_events as bench

assert Path(bench.__file__).resolve() == Path("scripts/bench_live_events.py").resolve()


async def observe():
    fixture = bench.Fixture()
    agent = bench.LiveAgent(fixture, bench.Wire(), None, None, idle_gap_s=0)
    delivered = []
    emit = fixture.emit

    async def record(kind, **data):
        if kind == "live.transcript" and data.get("final"):
            delivered.append((data["role"], data["text"]))
        await emit(kind, **data)

    fixture.emit = record
    try:
        await agent._on_event(bench.LiveEvent("activity", active=True))
        await agent._on_event(bench.LiveEvent("transcript_in", text="Stop", final=True))
        print("User final delivered", delivered, "cached user_text", repr(agent.user_text))
        assert delivered == [("user", "Stop")]
    finally:
        await agent.close()


asyncio.run(observe())
PY
cat > inspect-report.py <<'PY'
"""Read stdout strictly. Keep stderr for review and never strip diagnostics to obtain JSON."""
import json
import os
from pathlib import Path
import subprocess
import sys

base = Path(sys.argv[1]).resolve()
dest = Path(sys.argv[2]).resolve()
show = sys.argv[3:]
env = {**os.environ, "PYTHONPATH": "src", "PYTHONDONTWRITEBYTECODE": "1"}
for label in show:
    for mode, params in (
        ("interrupt", ["--scenario", "interrupt", "--seed", "4"]),
        ("redelivery", ["--scenario", "redelivery", "--seed", "8"]),
        ("default", []),
    ):
        r = subprocess.run([sys.executable, "-W", "error", "scripts/bench_live_events.py", *params],
                           cwd=base / label, env=env, capture_output=True)
        (dest / f"{label}-{mode}.stdout").write_bytes(r.stdout)
        (dest / f"{label}-{mode}.stderr").write_bytes(r.stderr)
        terminal = [sum(line.startswith(b"live tool ") for line in stream.splitlines()) for stream in (r.stdout, r.stderr)]
        try:
            report = json.loads(r.stdout)
        except json.JSONDecodeError:
            assert label == "combined" and mode in ("redelivery", "default") and terminal[0] > 0
            summary = "invalid JSON"
        else:
            assert report["schema"] == "live-events-v1"
            assert all(s == "not_run" for s in report["vendor_sessions"].values())
            assert report["total"] == (60 if mode == "default" else 4)
            assert report["passed"] == (0 if label == "combined" else report["total"])
            summary = f'{report["passed"]}/{report["total"]} passed'
        assert r.returncode == int(label == "combined" and mode != "redelivery")
        print(f"{label:14} {mode:11} exit {r.returncode}  {summary:13} tool lines stdout/stderr {terminal[0]}/{terminal[1]}", flush=True)
PY
cat > compare-matrix.py <<'PY'
"""Replay every default scenario for 48 explicit seeds on both runtimes."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

base, new, merged, out = map(lambda p: Path(p).resolve(), sys.argv[1:])
extra = [flag for i in range(48) for flag in ("--seed", str(i))]
env = {**os.environ, "PYTHONPATH":"src", "PYTHONDONTWRITEBYTECODE":"1", "PYTHONUTF8":"1"}
all_reports = []
for label, source in (("old", base), ("new", new), ("merged", merged)):
    result = subprocess.run([sys.executable, "-W", "error", "scripts/bench_live_events.py", *extra], cwd=source, env=env, capture_output=True, check=True)
    (out / f"{label}-960.json").write_bytes(result.stdout)
    (out / f"{label}-960.stderr").write_bytes(result.stderr)
    report = json.loads(result.stdout)
    assert report["schema"] == "live-events-v1"
    assert report["total"] == report["passed"] == len(report["trials"]) == 960 and not report["failed_by_scenario"]
    assert set(report["vendor_sessions"].values()) == {"not_run"}
    assert len({(r["scenario"], r["phase"], r["seed"]) for r in report["trials"]}) == 960
    assert all(r["final_replies"] == (1 if r["scenario"] == "interrupt" else 0) for r in report["trials"])
    print(label, report["passed"], "/", report["total"], "vendor list", sorted(report["vendor_sessions"]), flush=True)
    print(label, "report SHA-256", hashlib.sha256(result.stdout).hexdigest(), flush=True)
    all_reports.append(report)
assert (out/"old-960.json").read_bytes() == (out/"new-960.json").read_bytes()
a,b,c = all_reports
assert a["trials"] == b["trials"] == c["trials"]
assert [k for k in b if b[k]!=c[k]] == ["vendor_sessions"]
print("Original runtime: byte-identical stdout. Current runtime: all 960 trial records identical.")
PY
for label in head combined fixed fixed-combined; do
    printf '%-15s' "$label"
    (cd "$label" && "$py" "$out/caption.py")
done
"$py" inspect-report.py . "$out" head combined fixed fixed-combined
"$py" compare-matrix.py head fixed fixed-combined "$out"
(cd fixed-combined && "$py" -m pytest -o addopts= -q -p no:cacheprovider --basetemp .tmp-neighbors --tb=short tests/test_live*.py tests/test_stream_repeats.py tests/test_bench_live_events.py)
