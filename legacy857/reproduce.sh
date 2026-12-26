#!/bin/sh
set -eu
repo=$(git rev-parse --show-toplevel)
cd "$repo"
py="$repo/.venv/bin/python"
export PYTHONPATH=src PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1
head=a0c5339f8387dc77e9a73ee3cfd884a295c518f7
main=a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
first=baae4ab12ef4fd54bdec6858461d687b4fd6f16c
bound=68ad9de45cda0f18ba47249f34d4f19d5b68bf13
previous=f54c0a8d5690ac7513a9585fb86742ca45cc4c70
parent=b015caacb838178b6cb7855e0b2e413e052725a5
layer=49a36d7b450b8f146618f6f240d7ba27dfef876b
test "$(git rev-parse "$layer^")" = "$parent"
test "$(git rev-parse "$head^")" = "$previous"
test "$(git rev-parse "$bound^")" = "$first"
combined=$(git merge-tree --write-tree "$main" "$head")
out=$(mktemp -d)
"$py" -c 'import platform,pytest; print(platform.platform(),platform.python_version(),"pytest",pytest.__version__)'
for pair in first:"$first" bound:"$bound" previous:"$previous" head:"$head" parent:"$parent" layer:"$layer" main:"$main" combined:"$combined"; do
    label=${pair%%:*}
    rev=${pair#*:}
    echo "$label $rev"
    mkdir "$out/$label"
    case "$label" in
        main|parent|layer)
            git archive "$rev" src | tar -xf - -C "$out/$label" ;;
        first|bound|previous)
            git archive "$rev" scripts src tests pyproject.toml | tar -xf - -C "$out/$label"
            git show "${head}:tests/test_bench_grounding.py" > "$out/$label/tests/test_857_head.py" ;;
        *) git archive "$rev" scripts src tests pyproject.toml | tar -xf - -C "$out/$label" ;;
    esac
done
cd "$out"
cat > joins.py <<'PY'
"""Use identical, synthetic two-row prediction files across scorer revisions."""
import contextlib
import io
import json
import sys
from pathlib import Path

sys.path.insert(0, ".")
from scripts import bench_grounding as bench

assert Path(bench.__file__).resolve() == Path("scripts/bench_grounding.py").resolve()
out = Path(sys.argv[1])
if sys.argv[2] == "write":
    a, b = [x for x in bench.cases(True) if x["query"] == "Save button" and x["change"] == "base"]
    assert a["density"] == "sparse" and b["density"] == "dense"
    ref = next(n for n, item in b["table"].elements.items() if item["title"] == "Save")
    miss = next(n for n, item in a["table"].elements.items() if item["title"] == "Save As")
    one = bench.inputs(a, "elements")[0] | {"response": {"ref": miss}}
    two = bench.inputs(b, "both")[0] | {"response": {"ref": ref}}
    for label in ("distinct", "relabeled"):
        if label == "relabeled":
            two["id"] = one["id"]
        (out / (label + ".jsonl")).write_text(json.dumps(one) + "\n" + json.dumps(two) + "\n")
else:
    for label in ("distinct", "relabeled"):
        saved = out / (label + ".jsonl")
        stdout, stderr = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                status = bench.main(["--mirror", "--predictions", str(saved)])
        except SystemExit as exc:
            assert exc.code == 2 and "digest" in stderr.getvalue() and not stdout.getvalue()
            print(label, "rejected: request digest mismatch")
            continue
        assert status == 0
        pair = json.loads(stdout.getvalue())["paired"]["elements_to_both"]
        print(label, "matched", pair["matched"], "fixed", pair["fixed"])
PY
cat > marker.py <<'PY'
"""Controlled mismatch on a plain Save/Save As pair, which both revisions support."""
import asyncio
import sys
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, ".")
from freefall.live.agent import LiveAgent
from freefall.live.resolve import Found
from scripts import bench_grounding as bench

assert Path(bench.__file__).resolve() == Path("scripts/bench_grounding.py").resolve()
case = next(bench.cases())
save = bench.point(case["target"])
other = next(bench.point(c) for c in case["table"].elements.values() if c.get("title") == "Save As")
for target in (save, other):
    async def fake_reply(self, query):
        await self.s.emit("ink.draw", params=dict(x=save[0]-14, y=save[1]-14, w=28, h=28))
        self.refs["t1"] = Found(*target, "reference", "ax", 0)
        return {"ok": True, "found": True, "ref": "t1"}

    with patch.object(LiveAgent, "tool_find", fake_reply):
        try:
            resp = asyncio.run(bench._live_find(case))
            outcome = bench.score(case, "elements", resp)["status"]
        except ValueError as exc:
            outcome = f"rejected: {exc}"
        print("marker", save, "saved reference", target, outcome)
PY
cat > summary.py <<'PY'
"""Summarize the checked-in harness's observations of real Live.find against synthetic AX."""
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
def read(name):
    return json.loads((out / (name + ".json")).read_text())

for label in ("parent", "layer", "main", "combined"):
    live = read(label + "-live")
    matcher = read(label + "-matcher")
    assert live["trials"] == matcher["trials"]
    assert len(live["trials"]) == 120
print("Source        upper first   lower first   changed on reorder")
for label, pair, side in (
    ("b015caac", "parent-layer", "before"),
    ("49a36d7b", "parent-layer", "after"),
    ("a85dec96", "layer-main", "after"),
    ("0078a228", "main-combined", "after"),
):
    group = read(pair + "-live")["summary"]["all"]
    upper, lower = [group[k][side].get("passed", 0) for k in ("upper_first", "lower_first")]
    print(f"{label}        {upper:2}/60         {lower:2}/60             {len(group['order_sensitive'][side])}/60")
same = read("main-same-layer-report")["summary"]["all"]
print("Main, identical names in one layer:", sum(same[k]["after"].get("false_pick", 0) for k in ("default", "mirror")), "picks / 40")
layout = read("main-standard-report")["summary"]["base"]
print("Main, confusable names in base layouts")
print("Target below", layout["default"]["after"])
print("Target above", layout["mirror"]["after"])
print("Cases changing outcome or label with position", len(layout["position_sensitive"]["after"]), "/ 20")
PY
(cd head && "$py" "$out/joins.py" "$out" write)
for label in first bound previous head combined; do
    (
        cd "$label"
        case "$label" in
            first|bound|previous) file=tests/test_857_head.py ;;
            *) file=tests/test_bench_grounding.py ;;
        esac
        test "$(git hash-object --no-filters "$file")" = 14ec305ef088b41f3b7d0b8acbb1f12b6ac364ac
        printf '\n%s\n' "$label"
        result=0
        "$py" -m pytest -o addopts= -q --tb=short -p no:cacheprovider --basetemp .tmp-view \
            "$file::test_prediction_must_carry_the_exact_view_digest" > view.log 2>&1 || result=$?
        tail -1 view.log
        if test "$label" = first; then
            test "$result" = 1
            grep 'Failed: DID NOT RAISE ValueError' view.log
        else
            test "$result" = 0
        fi
        "$py" "$out/joins.py" "$out" read
        case "$label" in
            previous|head|combined) "$py" "$out/marker.py" ;;
        esac
        case "$label" in
            head|combined)
                "$py" -m pytest -o addopts= -q --tb=short -p no:cacheprovider --basetemp .tmp-suite "$file" ;;
        esac
    )
done
cd combined
for label in parent layer main combined; do
    PYTHONPATH="../$label/src" "$py" - "$label" <<'PY'
from pathlib import Path
from freefall.live import resolve,agent
import sys
base=Path('..',sys.argv[1],'src').resolve()
for mod in (resolve,agent):assert Path(mod.__file__).resolve().is_relative_to(base)
PY
    PYTHONPATH="../$label/src" "$py" scripts/bench_grounding.py --snapshot --popover --live-find > "$out/$label-live.json"
    PYTHONPATH="../$label/src" "$py" scripts/bench_grounding.py --snapshot --popover > "$out/$label-matcher.json"
done
for pair in parent:layer layer:main main:combined; do
    a=${pair%%:*}
    b=${pair#*:}
    PYTHONPATH=src "$py" scripts/bench_grounding.py --compare "$out/$a-live.json" "$out/$b-live.json" > "$out/$a-$b-live.json"
done
PYTHONPATH=../main/src "$py" scripts/bench_grounding.py --snapshot --ambiguous --live-find > "$out/main-same-layer.json"
PYTHONPATH=src "$py" scripts/bench_grounding.py --compare "$out/main-same-layer.json" "$out/main-same-layer.json" > "$out/main-same-layer-report.json"
PYTHONPATH=../main/src "$py" scripts/bench_grounding.py --snapshot --live-find > "$out/main-standard.json"
PYTHONPATH=src "$py" scripts/bench_grounding.py --compare "$out/main-standard.json" "$out/main-standard.json" > "$out/main-standard-report.json"
"$py" "$out/summary.py" "$out"
