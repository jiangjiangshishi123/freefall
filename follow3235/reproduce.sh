#!/bin/sh
set -eu
main=855d3eeb535fd69f07bb223c2dac695e5e71addf
prior=eae0ce1127f69fd3969f7bfb6e4f7c1cb2ed3b51
revision=4af75ae8338f975c82447320e0dec9514f11afa4
combined=$(git merge-tree --write-tree "$main" "$revision")
test "$combined" = "$(git merge-tree --write-tree "$revision" "$main")"
mkdir -p .scratch
work=$(mktemp -d "$PWD/.scratch/canary-proof.XXXXXX")
mkdir "$work/home" "$work/models"
py="$PWD/.venv/bin/python"
git show "$revision:tests/test_canary_language.py" > "$work/test_canary_language.py"
cat > "$work/isolated_lab.py" <<'GUARD'
import sys
from types import SimpleNamespace
sys.modules["Foundation"] = SimpleNamespace(NSLocale=SimpleNamespace(preferredLanguages=lambda:["en-US"]))
def guard(event, args):
    if event in {"socket.connect", "socket.getaddrinfo", "socket.bind", "subprocess.Popen", "os.system"}:
        raise RuntimeError("Disabled during this replay")
sys.addaudithook(guard)
GUARD
cat > "$work/compare.py" <<'PY'
"""Compare Canary diagnostics and the option supplied to the stand-in recognizer."""

import os
import sys
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

prefs = ["ja-JP", "fr_CA.UTF-8"]
sys.modules["Foundation"] = SimpleNamespace(NSLocale=SimpleNamespace(preferredLanguages=lambda: prefs))
from freefall import cli
from freefall.audio import local_speech as s, stt
from freefall.config import Config

C = "canary:180m-flash"
s.sys = SimpleNamespace(platform="darwin")
s.python_supported = s.runtime_available = lambda: True
s.installed = lambda spec: spec == C
Config.api_key = Config.api_key_source = lambda *_: None
np, engine = MagicMock(), MagicMock()
np.frombuffer.return_value.astype.return_value.__truediv__.return_value.__len__.return_value = 3200
model = engine.load_model.return_value
model.recognize.return_value = "fixture words"
sys.modules.update(numpy=np, onnxruntime=MagicMock(), onnx_asr=engine)


def check(raw, label=""):
    code = stt.normalize_language(raw)
    cfg = Config(provider="fake:demo", decider="local", stt=C, stt_language=code)
    before = engine.load_model.call_count, model.recognize.call_count
    line, fix = cli.voice_check(cfg)
    notes = " ".join(cli.serve_notes(cfg))
    assert before == (engine.load_model.call_count, model.recognize.call_count)
    assert (cfg.stt, cfg.stt_language) == (C, code)
    s._run(C, bytes(6400), language_hint=stt.make_stt(C, cfg).language_hint)
    used = model.recognize.call_args.kwargs["language"]
    name = stt.language_name(used)
    if label:
        print(f"{label:16} engine={used}  doctor names it={name in line!s:5} serve names it={name in notes!s:5} advice={bool(fix)}")
        if label in ("auto", "zh-CN"):
            print("  " + line)
    return used, name in line and name in notes, bool(fix), "audio stays on this device" in line


def warm(code, fail):
    prefs[:] = [code]
    engine.load_model.side_effect = RuntimeError("fixture failure") if fail else None
    try:
        s._run(C, None)
    except RuntimeError:
        assert fail and s._model is None
    finally:
        engine.load_model.side_effect = None


def profile(platform, preferred, values):
    s.sys.platform = platform
    prefs[:] = preferred
    for key, value in zip(("FREEFALL_SPEECH_LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG"), values):
        os.environ[key] = value


def matrix():
    profiles = [
        ("darwin",["fr"],("es_MX.UTF-8@variant","","","de"),"es"),
        ("darwin",["ja-JP","de_AT.UTF-8","fr-FR"],("","","","es"),"de"),
        ("darwin",["pt-BR","it"],("","FR_ca.utf8","",""),"fr"),
        ("darwin",[],("","","",""),"en"),
        ("darwin",["EN-gb"],("xx","","fr",""),"en"),
        ("darwin",["zh-Hant","es-419"],("","de","",""),"es"),
        ("linux",[],("","de_DE.UTF-8@euro","fr","es"),"de"),
        ("linux",[],("","","fr.UTF-8","en"),"fr"),
        ("linux",[],("","","","es_MX@variant"),"es"),
        ("linux",[],("","ja_JP.UTF-8","","fr"),"en"),
        ("linux",[],("","","","C.UTF-8"),"en"),
        ("linux",[],("de-CH","fr","",""),"de"),
    ]
    groups = {
        "auto": ["", "auto", "detect", " Auto "],
        "supported": ["EN-us", "en_US.utf8", "fr-CA", "FR_FR.UTF-8", "es_419", "ES-MX", "de-DE", "de_AT.ISO8859-1"],
        "unsupported": ["zh-Hant", "ja_JP", "it_IT.UTF-8", "pt-BR", "yue-HK", "xx-XZ"],
    }
    for group,hints in groups.items():
        total = named = warnings = privacy = 0
        for platform,preferred,values,default in profiles:
            for state in ("cold", "warm", "retry"):
                for hint in hints:
                    s._model = None
                    prior = "fr" if default == "de" else "de"
                    profile("darwin", [prior], ("","","",""))
                    if state != "cold":
                        warm(prior, state == "retry")
                    profile(platform, preferred, values)
                    chosen,both,fix,local = check(hint)
                    expected = prior if state == "warm" else default
                    assert chosen == (stt.normalize_language(hint) if group == "supported" else expected)
                    total += 1
                    named += both
                    warnings += fix
                    privacy += local
        print(f"{group:12} named by both {named}/{total}  advice {warnings}",end="")
        print(f"  local audio notice {privacy}/{total}" if group=="auto" else "")


if __name__=="__main__":
    profile("darwin",["ja-JP","fr_CA.UTF-8"],("","","",""))
    check("auto", "auto")
    check("zh-CN", "zh-CN")
    check("de-AT", "de-AT")
    prefs[:] = ["es-MX"]
    check("detect", "warm after es")
    s._model = None
    warm("es-MX", True)
    check("", "retry after es")
    matrix()
    s._model = None
    s.runtime_available = lambda: False
    cfg = Config(provider="fake:demo", decider="local", stt=C, stt_language="zh")
    _, fix = cli.voice_check(cfg)
    with patch("signal.signal"), redirect_stdout(StringIO()):
        install = cli.cmd_speech_model(SimpleNamespace(action="install", model="whisper:small"))
    with patch.object(cli, "load_config", return_value=cfg), redirect_stderr(StringIO()) as err:
        status = cli.main(["run", "--voice-file", "unused.wav", "--stt", C, "--stt-language", "zh"])
    assert status == 2 and err.getvalue().strip() == "error: " + s.NO_RUNTIME
    assert install == 1 and s.NO_RUNTIME in fix
    print("NO_RUNTIME kept", s.NO_RUNTIME in fix, " run exit", status, " install exit", install, " suggests failed install", "speech-model install" in fix)
PY

isolated_python() {
    env -i PATH=/usr/bin:/bin HOME="$work/home" XDG_CONFIG_HOME="$work/home" TMPDIR="$work/home" \
        PYTHONUTF8=1 PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 \
        FREEFALL_MODELS_DIR="$work/models" PYTHONPATH="$work/$tree/src:$work" \
        "$py" -W error "$@"
}

for tree in "$main" "$prior" "$revision" "$combined"; do
    mkdir "$work/$tree"
    git archive "$tree" src | tar -x -C "$work/$tree"
    printf '\nSource %.8s\n' "$tree"
    isolated_python -c 'import isolated_lab,runpy,sys; runpy.run_path(sys.argv[1],run_name="__main__")' "$work/compare.py"
    for group in explicit all; do
        node="$work/test_canary_language.py"
        if test "$group" = explicit; then
            node="$node::test_doctor_reports_the_language_canary_actually_uses"
        fi
        result=0
        isolated_python -m pytest -p isolated_lab -o addopts= -q --tb=short -p no:cacheprovider \
            --basetemp "$work/pytest-$tree-$group" "$node" > "$work/$tree-$group.log" 2>&1 || result=$?
        printf '%s tests | ' "$group"
        tail -1 "$work/$tree-$group.log"
        if test "$tree" = "$main" || { test "$tree" = "$prior" && test "$group" = all; }; then
            test "$result" -eq 1
        else
            test "$result" -eq 0
        fi
    done
done
