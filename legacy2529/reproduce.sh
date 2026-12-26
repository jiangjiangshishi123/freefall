#!/bin/sh
set -eu
repo=$(git rev-parse --show-toplevel)
cd "$repo"
py="$repo/.venv/bin/python"
export PYTHONUTF8=1 PYTHONPATH=src PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1
base=67d375713405aab12cea4bc5eadab121d822af71
head=68ceb0d5ce95ca315f32a5feece8f1070ed3c087
main=a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
test "$(git rev-parse "$head^")" = "$base"
test "$(git merge-base "$main" "$head")" = "$base"
tree=$(git merge-tree --write-tree "$main" "$head")
out=$(mktemp -d)
for pair in base:"$base" head:"$head" main:"$main" combined:"$tree"; do
    label=${pair%%:*}
    rev=${pair#*:}
    echo "$label $rev"
    mkdir "$out/$label"
    git archive "$rev" src tests protocol pyproject.toml | tar -xf - -C "$out/$label"
    git show "${head}:tests/test_live.py" > "$out/$label/tests/proof_2529.py"
    test "$(git hash-object --no-filters "$out/$label/tests/proof_2529.py")" = 45e2b05e93a76fa5133de03c61f823de0961a097
done
cd "$out"
cmp base/src/freefall/live/openai.py main/src/freefall/live/openai.py
cmp head/src/freefall/live/openai.py combined/src/freefall/live/openai.py
"$py" -c 'import platform,pytest; print(platform.platform(),platform.python_version(),"pytest",pytest.__version__)'
for label in base head main combined; do
    (
        cd "$label"
        "$py" - <<'PY'
from pathlib import Path
from freefall.live import agent, openai
from freefall.server import session
for m in (agent, openai, session):
    assert Path(m.__file__).resolve().is_relative_to(Path("src").resolve())
PY
        result=0
        log="$out/$label-pytest.log"
        "$py" -W error -m pytest -o addopts= -q --tb=short -p no:cacheprovider --basetemp .tmp-check \
            tests/proof_2529.py -k openai_late_transcription > "$log" 2>&1 || result=$?
        printf '%-8s exit %s  ' "$label" "$result"
        tail -1 "$log"
        case "$label" in
            base|main) test "$result" = 1 && grep -q '2 failed' "$log" ;;
            *) test "$result" = 0 && grep -q '2 passed' "$log" ;;
        esac
    )
done
cat > "$out/replay.py" <<'PY'
"""Offline caption replay. No connection, task execution, screen or microphone."""
import asyncio
import json
import sys
from dataclasses import asdict
from itertools import permutations
from pathlib import Path
from types import SimpleNamespace

from freefall.live import agent, openai
from freefall.live.qwen import QwenOmniBackend

for mod in agent, openai:
    assert Path(mod.__file__).resolve().is_relative_to(Path("src").resolve())

tx = "conversation.item.input_audio_transcription."


def turn(i):
    return [dict(type="input_audio_buffer.speech_" + k, item_id=i) for k in ("started", "stopped")]


def delta(i, text):
    return dict(type=tx + "delta", item_id=i, delta=text)


def final(i, text):
    return dict(type=tx + "completed", item_id=i, transcript=text)


def commit(i):
    return dict(type="input_audio_buffer.committed", item_id=i)


class Socket:
    def __init__(self, messages):
        self.items = iter(messages)

    async def recv(self):
        await asyncio.sleep(0)
        return json.dumps(next(self.items))


async def replay(messages, backend_class=openai.OpenAIRealtimeBackend):
    backend = backend_class(api_key="fixture")
    backend._ws = Socket(messages + [dict(type="response.done", response={"status": "completed"})])
    captions, other = [], []

    async def emit(kind, **data):
        if kind == "live.transcript" and data["role"] == "user":
            captions.append(data["text"])

    session = SimpleNamespace(clock=SimpleNamespace(now=lambda: 0.0), emit=emit)
    live = agent.LiveAgent(session, backend, None, None)
    try:
        async for event in backend.events():
            if event.kind in ("activity", "transcript_in"):
                await live._on_event(event)
            else:
                # Observe tool events at the adapter boundary and never execute them.
                row = asdict(event)
                row["audio"] = row["audio"].hex()
                other.append(row)
            if event.kind == "turn_complete":
                break
    finally:
        await live.close()
    return captions, other


async def run():
    start = turn("a") + turn("b") + [delta("b", "New "), delta("a", "Old")]
    finish = [delta("b", "request"), final("b", "New request.")]
    before, _ = await replay(start + [final("a", "Old.")] + finish)
    after, _ = await replay(start + finish + [final("a", "Old.")])
    fresh = ["New ", "New request", "New request."]
    print("A final before B", before)
    print("A final after B ", after)
    exact = int(before == fresh) + int(after == fresh)
    print("Clean caption sequences", exact, "/ 2")
    strict = last = 0
    sample = []
    for words in (("Old", "Middle", "New"), ("Ancien", "Milieu", "Nouveau"), ("旧请求", "中间请求", "新请求")):
        for order in permutations(range(3)):
            messages = []
            for i in range(3):
                messages.extend(turn(str(i)) + [commit(str(i))])
            messages.extend(final(str(i), words[i]) for i in order)
            received, _ = await replay(messages)
            strict += int(received == [words[2]])
            last += int(received[-1] == words[2])
            sample.append([words[2], order, received])
    print("Three utterances | only newest emitted", strict, "/ 18 | last correct", last, "/ 18")

    messages, expected = [], []
    for i in range(12):
        a, b = f"old-{i}", f"new-{i}"
        prefix = f"Turn {i} "
        messages += turn(a) + turn(b) + [delta(b, prefix), delta(a, "Stale")]
        if i % 2:
            messages.append(final(a, "Stale."))
        messages += [delta(b, "now"), final(b, prefix + "now.")]
        if not i % 2:
            messages.append(final(a, "Stale."))
        expected += [prefix, prefix + "now", prefix + "now."]
    received, _ = await replay(messages)
    print("Single stream, twelve rounds | emitted", len(received), "expected", len(expected), "exact", received == expected)

    controls = [commit("a"), commit("b"), commit("a"), final("a", "Old"), final("b", "New"),
                final("unknown", "Unannounced"), dict(type=tx + "completed", transcript="No ID")]
    compatibility, _ = await replay(controls)
    assert compatibility[-3:] == ["New", "Unannounced", "No ID"]
    qwen, _ = await replay(controls, QwenOmniBackend)
    assert qwen == ["Old", "New", "Unannounced", "No ID"]
    reused, _ = await replay([final("a", "New stream")])
    assert reused == ["New stream"]
    aged, _ = await replay([commit(str(i)) for i in range(65)] +
                           [final("0", "Evicted"), final("1", "Older"), final("64", "Current")])
    assert aged[0] == "Evicted" and aged[-1] == "Current"
    mixed = [dict(type="response.output_text.delta", delta="answer"),
             dict(type="response.output_audio.delta", delta="AAE="),
             dict(type="response.output_item.done", item={"type":"function_call", "status":"completed",
                  "name":"say", "arguments":"{}", "call_id":"fixture"}),
             dict(type="response.done", response={"status":"cancelled", "usage":{"input_tokens":3}})]
    _, events = await replay(start + mixed)
    assert [e["kind"] for e in events] == ["transcript_out","audio_out","tool_call","interrupted","usage","turn_complete"]
    print("Compatibility | unknown and missing IDs kept, Qwen unchanged, fresh stream isolated")
    print("Bounded history, 65 announced IDs", aged)
    data = dict(before=before, after=after, exact=exact, strict=strict, last=last, orders=sample,
                rounds=received, rounds_ok=received == expected, compatibility=compatibility, qwen=qwen, aged=aged, events=events)
    Path(sys.argv[1]).write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")


asyncio.run(run())
PY
for label in base head main combined; do
    echo "$label"
    (cd "$label" && "$py" -W error "$out/replay.py" "$out/$label.json")
done
"$py" - "$out" <<'PY'
import json,sys
from pathlib import Path
d=Path(sys.argv[1])
rows=[json.loads((d/(label+".json")).read_text(encoding="utf-8")) for label in ("base","head","main","combined")]
for index,item in enumerate(rows):
    fixed=index % 2 == 1
    assert item["events"] == rows[0]["events"] and item["qwen"] == rows[0]["qwen"]
    assert item["exact"] == (2 if fixed else 0)
    assert item["strict"] == (18 if fixed else 0)
    assert item["last"] == (18 if fixed else 6)
    assert item["rounds_ok"] == fixed
    assert item["aged"] == (["Evicted","Current"] if fixed else ["Evicted","Older","Current"])
assert rows[1] == rows[3]
print("Matched output, audio, tool, interruption, usage and turn-complete records on all four trees.")
PY
(cd combined && "$py" -W error -m pytest -o addopts= -q -p no:cacheprovider --tb=short --basetemp .tmp-related tests/test_live.py -k 'openai or qwen or caption or transcript')
