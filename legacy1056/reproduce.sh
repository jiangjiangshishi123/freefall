#!/bin/sh
set -eu
repo=$(git rev-parse --show-toplevel)
cd "$repo"
py="$repo/.venv/bin/python"
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONUTF8=1 PYTHONPATH=src
head=29a63a6219571ae29d034566de932450bd282777
previous=b4e5599898beca7b8f160b9eccf69dc0bdf0795a
base=8fc22dd0255aebf05d1aa777dd2920ebdcdd472a
main=a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
bench=a0c5339f8387dc77e9a73ee3cfd884a295c518f7
test "$(git rev-parse "$head^")" = "$previous"
test "$(git merge-base "$main" "$head")" = "$base"
combined=$(git merge-tree --write-tree "$main" "$head")
out=$(mktemp -d)
for pair in base:"$base" previous:"$previous" head:"$head" main:"$main" combined:"$combined"; do
    label=${pair%%:*}
    rev=${pair#*:}
    echo "$label $rev"
    mkdir "$out/$label"
    git archive "$rev" src tests protocol pyproject.toml | tar -xf - -C "$out/$label"
    git show "${head}:tests/test_live_ambiguity.py" > "$out/$label/tests/proof_1056.py"
    test "$(git hash-object --no-filters "$out/$label/tests/proof_1056.py")" = 5b9b638ec53595dd100210eff7f8754cec391e88
done
git show "${bench}:scripts/bench_grounding.py" > "$out/bench_grounding.py"
cd "$out"
"$py" -c 'import platform,pytest; print(platform.platform(),platform.python_version(),"pytest",pytest.__version__)'
for label in base main previous head combined; do
    (
        cd "$label"
        "$py" - <<'PY'
from pathlib import Path
from freefall.live import agent, resolve
for m in (agent, resolve):
    assert Path(m.__file__).resolve().is_relative_to(Path("src").resolve())
PY
        case "$label" in
            base|main) runs="behavior" ;;
            previous) runs="positions" ;;
            head|combined) runs="behavior positions full" ;;
        esac
        for group in $runs; do
            case "$group" in
                behavior) set -- tests/proof_1056.py -k 'same_name_different_points_need_an_ordinal or requested_words_can_break_a_fuzzy_tie_in_either_order or ambiguity_stops_find_act_and_draw_without_fallback_or_input or a_saved_ref_cannot_bypass_a_new_tie or missing_width_does_not_renumber_the_next_field' ;;
                positions) set -- tests/proof_1056.py -k 'a_taller_proxy_cannot_move_the_requested_position or equally_common_roles_do_not_break_a_position_tie_by_input_order or a_missing_position_stays_a_miss_even_if_two_roles_tie or a_proxy_cannot_reenable_a_disabled_position' ;;
                full) set -- tests/test_live_ambiguity.py tests/test_transient_targets.py ;;
            esac
            result=0
            log="$out/$label-$group.log"
            "$py" -W error -m pytest -o addopts= -q -p no:cacheprovider --basetemp .tmp-proof --tb=short "$@" > "$log" 2>&1 || result=$?
            printf '%-10s %-9s exit %s  ' "$label" "$group" "$result"
            tail -1 "$log"
        done
    )
done
cat > observe.py <<'PY'
"""Run Live.find and Live.act against the PR's in-memory session fixture."""
import asyncio
import sys
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, "tests")
from proof_1056 import button, make_agent
from freefall.live import agent, resolve

for mod in (agent, resolve):
    assert Path(mod.__file__).resolve().is_relative_to(Path("src").resolve())


async def observe():
    for name, boxes, label, reuse in (
        ("tied Save", [button(), button(y=80)], "Save button", False),
        ("second Save", [button(), button(y=80)], "second Save button", False),
        ("Reply vs Reply All", [button("Reply All")], "Reply button", False),
        ("stale Save ref", [button()], "Save button", True),
    ):
        live = make_agent(boxes)
        assert isinstance(live.s.live_act, AsyncMock) and isinstance(live.s.emit, AsyncMock)
        found = await live.tool_find(label)
        if reuse:
            boxes.append(button(y=80))
            command = "click @" + found["ref"]
        else:
            command = f'click @"{label}"'
        reply = await live.tool_act(command)
        decisions = "clarify" if found.get("clarify") else "point" if found.get("found") else "miss"
        action = "clarify" if reply.get("clarify") else "sent" if reply["ok"] else "refused"
        lines = [line for call in live.s.live_act.await_args_list for line in call.args[0]]
        print(f"{name:19} find {decisions:7} | act {action:7} | mock client {lines}")
        if not reuse and decisions == "clarify":
            assert not live.refs and not live.decider.calls
            live.resolver.grounder.locate.assert_not_awaited()
            live.s.emit.assert_not_awaited()
            live.s.live_act.assert_not_awaited()


asyncio.run(observe())
PY
cat > positions.py <<'PY'
"""Inspect the actual reply and mock calls behind the four prior-revision assertion failures."""
import asyncio
import sys
from unittest.mock import AsyncMock

sys.path.insert(0, "tests")
from proof_1056 import button, make_agent


async def check(query, rows, reverse):
    observed = []
    for controls in (rows, reverse):
        live = make_agent(controls)
        assert isinstance(live.s.live_act, AsyncMock)
        result = await live.tool_act(f'click @"{query}"')
        lines = [line for call in live.s.live_act.await_args_list for line in call.args[0]]
        if result.get("clarify"):
            assert not result["ok"] and not lines
            observed.append("clarify")
        elif result["ok"]:
            observed.append(lines[0])
        else:
            observed.append("refused")
    print(f"{query:20} forward {observed[0]:14} reverse {observed[1]}")


async def run():
    for slot, target in ((7, "seventh Download"), (8, "last Download")):
        rows = [dict(role="AXLink", title="Download", x=10, y=i * 20, w=80, h=12) for i in range(1, 9)]
        proxy = dict(rows[slot - 1], y=slot * 20 - 34, h=80)
        controls = rows + [proxy]
        await check(target, controls, controls[::-1])
        if slot == 7:
            await check("second Download", controls, controls[::-1])
    links = [dict(role="AXLink", title="Result", x=10, y=i * 20, w=80, h=12) for i in range(1, 8)]
    buttons = [dict(link, role="AXButton", x=140) for link in links]
    await check("seventh result", links + buttons, buttons + links)
    rows = [button(y=i * 20) for i in range(3)]
    controls = rows + [dict(rows[1], enabled=False)]
    await check("second Save button", controls, controls[::-1])


asyncio.run(run())
PY
cat > grounding.py <<'PY'
"""Use the unmodified benchmark from PR 857 to compare two public Live implementations."""
import json
import sys
from pathlib import Path

sys.path.insert(0, ".")
import bench_grounding as bench
from freefall.live import agent, resolve

out = Path(sys.argv[1])
label = sys.argv[2]
assert Path(bench.__file__).resolve() == Path("bench_grounding.py").resolve()
for module in (agent, resolve):
    assert Path(module.__file__).resolve().is_relative_to(Path(label, "src").resolve())
sets = {"names": {}, "same": {"ambiguous": True}, "popover": {"popover": True}}
for key, args in sets.items():
    data = bench.snapshot(live_find=True, **args)
    (out / f"{label}-{key}.json").write_text(json.dumps(data, indent=2))
    if label == "main":
        continue
    before = json.loads((out / f"main-{key}.json").read_text())
    result = bench.compare(before, data)
    (out / f"compare-{key}.json").write_text(json.dumps(result, indent=2))
    for group in (("base", "all", "trim", "unlabeled", "hidden") if key == "names" else ("all",)):
        scores = result["summary"][group]
        for order in (("upper_first", "lower_first") if key == "popover" else ("default", "mirror")):
            row = scores[order]
            print(f"{key}/{group}/{order} - main {dict(row['before'])} -> PR {dict(row['after'])}")
        if not args.get("ambiguous"):
            sensitivity = scores["order_sensitive" if key == "popover" else "position_sensitive"]
            print(f"{key}/{group} changed when flipped: {len(sensitivity['before'])} -> {len(sensitivity['after'])}")
PY
test "$(git hash-object --no-filters bench_grounding.py)" = 2ba2ef6e62de84a8801380e12d1d64eed387236e
for label in main combined; do
    echo "$label"
    (cd "$label" && PYTHONPATH=src "$py" -W error "$out/observe.py")
    PYTHONPATH="$label/src" "$py" -W error "$out/grounding.py" "$out" "$label"
done
for label in previous combined; do
    echo "$label"
    (cd "$label" && "$py" -W error "$out/positions.py")
done
(cd combined && "$py" -W error -m pytest -o addopts= -q -p no:cacheprovider --tb=short --basetemp .tmp-related tests/test_live.py tests/test_live_agent_refs.py tests/test_live_act_limit.py tests/test_live_draw_limit.py tests/test_live_close_waits_briefly.py)
