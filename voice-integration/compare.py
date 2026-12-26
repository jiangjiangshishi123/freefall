"""Independent integration check for Freefall PRs 1047, 3223 and 3226.

Run from a Freefall clone with those three public PR commits and the project
venv. No checkout, merge commit, microphone, desktop, network or real model.
"""

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

support = Path(__file__).resolve().parent
root = Path.cwd()
main = "a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a"
language = "4cc85a3b7595e80f69ebbc4ff2eac8b516c5a395"
channel = "97a0acc0d36c8bed3b01e77eaa01ddf2d46af69e"
once = "70ed7441f0dacc1c6078c5dd37a25ed95e71a63b"
py = root / ".venv/bin/python"


def tree(*args, expected=0):
    command = ["git", "merge-tree", "--write-tree", *args]
    p = subprocess.run(command, check=False, capture_output=True, text=True)
    if p.returncode != expected:
        raise RuntimeError(p.stderr or p.stdout)
    return p.stdout.splitlines()[0]


def replace(text, old, new):
    assert text.count(old) == 1
    return text.replace(old, new)


def run(folder, files, expected):
    env = dict(os.environ, PYTHONPATH="src", PYTHONDONTWRITEBYTECODE="1", PYTEST_DISABLE_PLUGIN_AUTOLOAD="1")
    args = [str(py), "-m", "pytest", "-o", "addopts=", "-q", "-s", "-p", "no:cacheprovider", "--tb=short", *files]
    result = subprocess.run(args, cwd=folder, env=env, capture_output=True, text=True)
    for line in result.stdout.splitlines():
        if line.startswith(("CLI WAV", "Transcript", "STT calls", "Samples", "Negation")):
            print(line)
    print(result.stdout.splitlines()[-1])
    if result.returncode != expected:
        sys.exit(result.stderr or "unexpected test result")


assert py.is_file()
zh_tree = tree(main, language)
input_tree = tree(once, channel)
joined = tree("--merge-base=" + main, zh_tree, input_tree, expected=1)
with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    archive = subprocess.check_output(["git", "archive", joined, "src", "tests", "pyproject.toml", "protocol"])
    subprocess.run(["tar", "-xf", "-", "-C", work], input=archive, check=True)
    for test in ("test_voice_once_language.py", "test_voice_channel_once.py"):
        (folder / "tests" / test).write_bytes((support / test).read_bytes())

    cli = folder / "src/freefall/cli.py"
    voice = folder / "src/freefall/audio/voice.py"
    text = cli.read_text()
    matches = list(re.finditer(r"^<<<<<<< [^\n]*\n(.*?)^=======\n(.*?)^>>>>>>> [^\n]*\n", text, re.M | re.S))
    assert len(matches) == 1
    m = matches[0]
    assert sorted(x.splitlines()[-1].strip() for x in m.groups()) == [
        "brain.task_from_partial = not once", "brain.task_from_partial = not pipe.final_only"
    ]
    cli.write_text(text[:m.start()] + "        brain.task_from_partial = not (once or pipe.final_only)\n" + text[m.end():])
    current = ["tests/test_voice_mandarin.py", "tests/test_voice_once.py", "tests/test_wav_channel.py"]
    extra = ["tests/test_voice_once_language.py", "tests/test_voice_channel_once.py"]
    print("Only the CLI conflict resolved")
    run(folder, current, 0)
    run(folder, extra[-1:], 1)

    v = replace(
        voice.read_text(),
        "chunks: AsyncIterator[tuple[bytes, int]], stopped: Callable[[], bool]\n",
        "chunks: AsyncIterator[tuple[bytes, int]], stopped: Callable[[], bool], stt_language: str\n",
    )
    v = replace(v, "            vad = EnergyVAD(rate=rate)\n", "            vad = make_voice_vad(rate, stt_language)\n")
    v = replace(v, "first = await _first_utterance(chunks, stopped)",
                "first = await _first_utterance(chunks, stopped, self.stt_language)")
    voice.write_text(v)
    print("Use the same language-aware detector for a single request")
    run(folder, current + extra, 0)
