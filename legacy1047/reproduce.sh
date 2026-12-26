#!/bin/sh
set -eu
repo=$(git rev-parse --show-toplevel)
cd "$repo"
py="$repo/.venv/bin/python"
export PYTHONPATH=src PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1
base=30085234f8fe4fee8a42e2bc31a25843f294ed7a
head=4cc85a3b7595e80f69ebbc4ff2eac8b516c5a395
main=a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
test "$(git rev-parse "$head^")" = "$base"
test "$(git merge-base "$main" "$head")" = "$base"
tree=$(git merge-tree --write-tree "$main" "$head")
work=$(mktemp -d)
test_file=tests/test_voice_mandarin.py
"$py" -c 'import platform, pytest; print(platform.platform(),platform.python_version(),"pytest",pytest.__version__)'
cat > "$work/trace.py" <<'PY'
"""Test the pause separately from unfinished partial callbacks, with the PR fixtures."""
import asyncio
import sys
from collections import Counter
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, "tests")
import test_voice_mandarin as fixture

assert Path(fixture.cli.__file__).resolve().is_relative_to(Path("src").resolve())
marks = {fixture.PREFIX: "A", fixture.SUFFIX: "B", fixture.REQUEST: "A+B"}


async def replay(language, pause_ms, packet_ms, offset_ms, early):
    stt = fixture.Recognizer()
    cfg = fixture.Config(stt="fake:clauses", stt_language=language, stt_early=early, partial_every_s=60)
    decider = fixture.FakeDecider({"addressed_to_agent": 1, "intent_complete": 1})
    pcm = fixture.quiet(offset_ms) + fixture.HEAD * 60 + fixture.quiet(pause_ms) + fixture.TAIL * 60 + fixture.quiet(900)
    finals = []
    brain = SimpleNamespace(add_utterance=finals.append)
    with (
        patch.object(fixture.audio, "make_stt", return_value=stt),
        patch.object(fixture.audio, "wav_chunks", lambda path, realtime: fixture.chunks(pcm, packet_ms)),
    ):
        first = await fixture.cli._voice_start(SimpleNamespace(voice_file="synthetic.wav"), cfg, decider, brain, lambda _: None)
        await brain._voice_task
    assert all(c["questions"] == ["addressed_to_agent"] for c in decider.calls)
    assert [c["text"] for c in decider.calls] == finals
    assert first == finals[0]
    key = ",".join(marks[t] for t in finals)
    assert key in ("A,B", "A+B")
    return key


async def run():
    print("A = first clause, B = negation | one transcript A+B or two transcripts A,B")
    print("24 kHz synthetic PCM | partial_every_s = 60 | no partial decisions")
    for language in ("zh", "auto", "en-US"):
        for pause in (560, 600, 640):
            counts = Counter()
            for packet in (20, 30, 40):
                for offset in range(0, packet, 10):
                    for early in ("on", "off"):
                        key = await replay(language, pause, packet, offset, early)
                        counts[key] += 1
            print(f"{language:<5} gap {pause} ms | together {counts['A+B']:2}/18 | separate {counts['A,B']:2}/18")


asyncio.run(run())
PY
for label in base head main combined; do
    case "$label" in
        base) rev=$base ;;
        head) rev=$head ;;
        main) rev=$main ;;
        combined) rev=$tree ;;
    esac
    printf '\n%s %s\n' "$label" "$rev"
    mkdir "$work/$label"
    git archive "$rev" src tests pyproject.toml | tar -xf - -C "$work/$label"
    case "$label" in
        base|main) git show "${head}:$test_file" > "$work/$label/$test_file" ;;
    esac
    test "$(git hash-object --stdin < "$work/$label/$test_file")" = cc5733dc01936ceb0ec2ef6afb7f586f2c046fc1
    (
        cd "$work/$label"
        "$py" - <<'PY'
from pathlib import Path
from freefall import audio, cli
from freefall.audio import voice, early
from freefall.brain import loop
for module in (audio, cli, voice, early, loop):
    assert Path(module.__file__).resolve().is_relative_to(Path("src").resolve())
PY
        for selection in pause behavior full; do
            case "$selection" in
                pause) set -- tests/test_voice_mandarin.py::test_cli_waits_for_both_clauses ;;
                behavior) set -- tests/test_voice_mandarin.py::test_cli_waits_for_both_clauses \
                    tests/test_voice_mandarin.py::test_next_request_does_not_overwrite_a_task_from_a_final_transcript ;;
                full) set -- "$test_file" ;;
            esac
            result=0
            "$py" -m pytest -o addopts= -q --tb=short -p no:cacheprovider --basetemp .tmp-check "$@" \
                > "$selection.log" 2>&1 || result=$?
            printf '%s | exit %s | ' "$selection" "$result"
            tail -1 "$selection.log"
            case "$label" in
                base|main) test "$result" = 1 ;;
                head|combined) test "$result" = 0 ;;
            esac
        done
        if test "$label" = base || test "$label" = main; then
            grep '^E   AssertionError:' behavior.log | sort | uniq -c
        fi
        "$py" "$work/trace.py"
        if test "$label" = main || test "$label" = combined; then
            "$py" -m pytest -o addopts= -q --tb=short -p no:cacheprovider --basetemp .tmp-neighbors \
                tests/test_early_stt.py tests/test_early_tail.py tests/test_vad_noise_escape.py \
                tests/test_voice_decision_errors.py tests/test_voice_startup.py tests/test_wav_pacing.py \
                tests/test_wav_truncation.py
        fi
    )
done
