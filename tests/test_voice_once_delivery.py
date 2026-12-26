"""A failed final delivery cannot leave a runnable single request."""

import asyncio
import io
from contextlib import ExitStack, closing
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from test_voice_local import _fake_capture
from test_voice_once import END, FIRST, SECOND, Source

from freefall import audio, cli
from freefall.brain import Printer
from freefall.config import Config
from freefall.decide.fake import FakeDecider
from freefall.providers.fake import FakeProvider
from freefall.tasks import TaskStore
from freefall.telemetry import Telemetry


@pytest.mark.parametrize("failure", ["write", "flush", "none"])
def test_single_request_is_not_released_before_its_final_output(monkeypatch, tmp_path, failure):
    """Exercise the CLI with a synthetic screen, a scripted voice and a one-shot output error."""
    _fake_capture(monkeypatch)
    source = Source([FIRST] * 10 + END + [SECOND] * 10 + END)
    transcribe = AsyncMock(return_value="read the heading")
    monkeypatch.setattr(audio, "wav_chunks", source.stream)
    monkeypatch.setattr(audio, "make_stt", lambda *_: SimpleNamespace(name="fixture", transcribe=transcribe))
    cfg = Config(
        provider="fake:scripted",
        decider="fake",
        stt="fake:fixture",
        data_dir=str(tmp_path),
        runs_dir=str(tmp_path / "runs"),
        app_notes=False,
    )
    monkeypatch.setattr(cli, "load_config", lambda *a, **kw: cfg)
    planner = FakeProvider(script=['done "finished"\n'])
    monkeypatch.setattr("freefall.providers.get_provider", lambda *_: planner)
    decider = FakeDecider({"addressed_to_agent": 1, "intent_complete": 1})
    monkeypatch.setattr("freefall.decide.get_decider", lambda *_: decider)

    class Destination(io.StringIO):
        writing_final = False

        def write(self, text):
            self.writing_final = "voice final:" in text
            if self.writing_final and failure == "write":
                raise OSError("fixture output unavailable")
            return super().write(text)

        def flush(self):
            if self.writing_final and failure == "flush":
                self.writing_final = False
                raise OSError("fixture output unavailable")
            super().flush()

    output = Destination()
    monkeypatch.setattr("freefall.brain.Printer", lambda clock: Printer(clock, output))
    # Use the CLI's real constructors in tmp_path. Close both resources even
    # when an output failure returns from the CLI before its normal teardown.
    with ExitStack() as resources:

        def track(factory):
            def open_resource(*args, **kwargs):
                return resources.enter_context(closing(factory(*args, **kwargs)))

            return open_resource

        monkeypatch.setattr("freefall.telemetry.Telemetry", track(Telemetry))
        monkeypatch.setattr("freefall.tasks.TaskStore", track(TaskStore))
        result = cli.main(["run", "--dry-run", "--no-tap", "--voice-file", "fixture.wav", "--voice-once"])
    assert len(list((tmp_path / "runs").glob("*.jsonl"))) == 1
    assert (tmp_path / "tasks.sqlite").is_file()
    with closing(TaskStore(tmp_path / "tasks.sqlite")) as stored:
        assert [t.title for t in stored.list()] == (["read the heading"] if failure == "none" else [])
    print(
        f"case={failure} exit={result} planner={len(planner.calls)} STT={transcribe.await_count} source_closed={source.closed}"
    )
    assert source.closed and source.read == 10 + len(END)
    transcribe.assert_awaited_once()
    if failure == "none":
        assert result == 0 and len(planner.calls) == 1
    else:
        assert result == 2 and not planner.calls
        assert "voice input unavailable" in output.getvalue()


def test_a_failed_final_callback_cannot_release_the_request(monkeypatch):
    source = Source([FIRST] * 10 + END + [SECOND] * 10)
    transcribe = AsyncMock(return_value="read the heading")
    monkeypatch.setattr(audio, "wav_chunks", source.stream)
    monkeypatch.setattr(audio, "make_stt", lambda *_: SimpleNamespace(name="fixture", transcribe=transcribe))
    args = SimpleNamespace(voice_file="fixture.wav", voice_once=True)
    brain = SimpleNamespace(add_utterance=Mock(side_effect=RuntimeError("final not accepted")))

    async def run():
        try:
            await cli._voice_start(args, Config(stt="fake:fixture"), None, brain, lambda _: None)
        finally:
            await brain._voice_task

    with pytest.raises(RuntimeError, match="final not accepted"):
        asyncio.run(run())
    assert source.closed and source.read == 10 + len(END)
    transcribe.assert_awaited_once()
    brain.add_utterance.assert_called_once_with("read the heading")
