"""Use the configured language for each utterance, including on a warm model."""

import asyncio
import sys
from unittest.mock import MagicMock

import pytest

from freefall import cli
from freefall.audio import local_speech
from freefall.audio.stt import make_stt
from freefall.config import Config

CANARY = "canary:180m-flash"
PCM = bytes(6400)


@pytest.fixture
def runtime(monkeypatch):
    monkeypatch.setitem(sys.modules, "Foundation", MagicMock())
    # A long enough wave for the recognizer, without the optional ONNX dependencies.
    numpy = MagicMock()
    wave = numpy.frombuffer.return_value.astype.return_value.__truediv__.return_value
    wave.__len__.return_value = len(PCM) // 2
    asr = MagicMock()
    asr.load_model.return_value.recognize.return_value = "test"
    monkeypatch.setitem(sys.modules, "numpy", numpy)
    monkeypatch.setitem(sys.modules, "onnx_asr", asr)
    monkeypatch.setitem(sys.modules, "onnxruntime", MagicMock())
    monkeypatch.setattr(local_speech, "_model", None)
    monkeypatch.setattr(local_speech, "problem", lambda _: None)
    monkeypatch.setenv("FREEFALL_SPEECH_LANGUAGE", "en")
    return asr


def recognize(spec, code):
    stt = make_stt(spec, Config(stt_language=code))
    return asyncio.run(stt.transcribe(PCM, local_speech.RATE))


@pytest.mark.parametrize(
    "code,expected", [("fr-FR", "fr"), ("ES", "es"), ("de_DE", "de"), ("auto", "en"), ("ja", "en")]
)
def test_canary_uses_supported_language_or_system_default(runtime, code, expected):
    assert recognize(CANARY, code) == "test"
    assert runtime.load_model.return_value.recognize.call_args.kwargs["language"] == expected


def test_preloaded_model_does_not_keep_another_requests_language(runtime):
    local_speech._run(CANARY, None)
    for code in ("fr", "es", "", "fr"):
        recognize(CANARY, code)
    assert runtime.load_model.call_count == 1
    calls = runtime.load_model.return_value.recognize.call_args_list
    assert [call.kwargs["language"] for call in calls] == ["fr", "es", "en", "fr"]


@pytest.mark.parametrize("spec", ["parakeet:v3", "whisper:small", "whisper:turbo"])
def test_auto_detecting_models_keep_their_own_language_detection(runtime, spec):
    recognize(spec, "fr")
    assert "language" not in runtime.load_model.return_value.recognize.call_args.kwargs


@pytest.mark.parametrize(
    "hint,requested,preference,actual",
    [
        ("zh-CN", "Chinese", "en", "English (en)"),
        ("ja", "Japanese", "es-MX", "Spanish (es)"),
        ("it", "Italian", "fr_FR", "French (fr)"),
        ("zh-Hant", "Chinese", "de_DE.UTF-8", "German (de)"),
    ],
)
def test_doctor_reports_the_language_canary_actually_uses(runtime, monkeypatch, hint, requested, preference, actual):
    monkeypatch.setenv("FREEFALL_SPEECH_LANGUAGE", preference)
    cfg = Config(provider="fake:demo", decider="local", stt=CANARY, stt_language=hint)
    line, fix = cli.voice_check(cfg)
    assert requested in line and actual in line
    assert fix and "--stt-language" in fix and "--stt whisper:small" in fix
    assert (cfg.stt, cfg.stt_language) == (CANARY, hint)
    runtime.load_model.assert_not_called()
    recognize(CANARY, hint)
    used = runtime.load_model.return_value.recognize.call_args.kwargs["language"]
    assert f"({used})" in line


def test_warm_model_keeps_its_language_when_preferences_change(runtime, monkeypatch):
    local_speech._run(CANARY, None)  # loaded with English as its default
    monkeypatch.setenv("FREEFALL_SPEECH_LANGUAGE", "fr")
    line, _ = cli.voice_check(Config(stt=CANARY, stt_language="zh"))
    assert "English (en)" in line
    recognize(CANARY, "zh")
    assert runtime.load_model.call_count == 1
    assert runtime.load_model.return_value.recognize.call_args.kwargs["language"] == "en"
    line, fix = cli.voice_check(Config(stt=CANARY))
    assert fix is None and "English (en)" in line


def test_auto_uses_the_current_preference_after_a_failed_load(runtime, monkeypatch):
    runtime.load_model.side_effect = RuntimeError("fixture load failed")
    with pytest.raises(RuntimeError, match="fixture load failed"):
        local_speech._run(CANARY, None)
    runtime.load_model.side_effect = None
    monkeypatch.setenv("FREEFALL_SPEECH_LANGUAGE", "fr_CA.UTF-8")
    line, fix = cli.voice_check(Config(stt=CANARY))
    assert fix is None and "French (fr)" in line
    assert runtime.load_model.call_count == 1  # doctor did not try to reload it
    recognize(CANARY, "auto")
    assert runtime.load_model.return_value.recognize.call_args.kwargs["language"] == "fr"


@pytest.mark.parametrize("hint", ["", "auto", "detect", "en_US", "fr-FR", "ES", "de"])
def test_automatic_and_supported_languages_need_no_fix(runtime, monkeypatch, hint):
    def check(spec):
        assert spec == CANARY, "no need to inspect other models"

    monkeypatch.setattr(local_speech, "problem", check)
    cfg = Config(provider="fake:demo", decider="local", stt=CANARY, stt_language=hint)
    line, fix = cli.voice_check(cfg)
    notes = " ".join(cli.serve_notes(cfg))
    assert fix is None and "audio stays on this device: ready" in line
    assert "--stt" not in notes
    if hint in ("", "auto", "detect"):
        for message in (line, notes):
            assert "English (en)" in message and "auto" in message.lower()
    runtime.load_model.assert_not_called()


@pytest.mark.parametrize("other", ["whisper:turbo", None])
def test_fallback_suggests_an_available_local_model_without_installing_it(runtime, monkeypatch, other):
    monkeypatch.setattr(local_speech, "problem", lambda spec: None if spec in (CANARY, other) else "missing")
    monkeypatch.setattr(local_speech, "install", lambda *a: pytest.fail("unexpected installation"))
    cfg = Config(provider="fake:demo", decider="local", stt=CANARY, stt_language="zh")
    line, fix = cli.voice_check(cfg)
    notes = " ".join(cli.serve_notes(cfg))
    assert line and fix and "English (en)" in notes and "Chinese" in notes
    for message in (fix, notes):
        if other:
            assert f"--stt {other}" in message and "install" not in message
        else:
            assert "freefall speech-model install whisper:small" in message
        assert "http" not in message
    assert cfg.stt == CANARY and cfg.stt_language == "zh"
    runtime.load_model.assert_not_called()


@pytest.mark.parametrize("reason", [local_speech.NO_RUNTIME, local_speech.UNSUPPORTED])
def test_doctor_preserves_the_missing_runtime_reason(runtime, monkeypatch, reason):
    monkeypatch.setattr(local_speech, "problem", lambda spec: reason)
    cfg = Config(provider="fake:demo", decider="local", stt=CANARY, stt_language="it")
    line, fix = cli.voice_check(cfg)
    assert "not ready" in line and "Italian" in line
    assert reason in fix and "--stt-language" in fix
    assert "speech-model install" not in fix + " ".join(cli.serve_notes(cfg))
    line, fix = cli.voice_check(Config(stt=CANARY))
    assert "audio stays on this device: not ready" in line and fix == reason
    runtime.load_model.assert_not_called()


@pytest.mark.parametrize("spec", ["whisper:small", "whisper:turbo", "parakeet:v3", "fake:fixture"])
def test_models_without_a_fixed_language_list_get_no_canary_warning(runtime, spec):
    cfg = Config(provider="fake:demo", decider="local", stt=spec, stt_language="ja-JP")
    _, fix = cli.voice_check(cfg)
    assert fix is None and "--stt" not in " ".join(cli.serve_notes(cfg))
    runtime.load_model.assert_not_called()


@pytest.mark.parametrize("source", [["--voice"], ["--voice-file", "fixture.wav"]])
def test_voice_run_warns_before_starting_without_switching_models(runtime, monkeypatch, capsys, source):
    async def start(args, cfg):
        warning = capsys.readouterr().err
        assert "Chinese" in warning and "English (en)" in warning
        assert (cfg.stt, cfg.stt_language) == (CANARY, "zh")
        return 0

    monkeypatch.setattr(cli, "_run_async", start)
    assert cli.main(["run", "--provider", "fake:demo", "--stt", CANARY, "--stt-language", "zh-CN", *source]) == 0
    runtime.load_model.assert_not_called()
