"""One CLI request closes its audio source before any transcription."""

import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from freefall import audio, cli
from freefall.audio.voice import TranscriptionFailed, VoiceDecisionFailed
from freefall.config import Config
from freefall.decide.fake import FakeDecider

RATE = 16_000
SILENCE = bytes(960)  # 30 ms
FIRST = b"\x00\x08" * 480
SECOND = b"\x00\x10" * 480
END = [SILENCE] * 17  # first 30 ms boundary past the 500 ms hangover


class Source:
    def __init__(self, chunks):
        self.chunks = chunks
        self.read = 0
        self.closed = False

    async def stream(self, *args, **kwargs):
        try:
            for chunk in self.chunks:
                self.read += 1
                yield chunk, RATE
                await asyncio.sleep(0)
        finally:
            self.closed = True


def listen(monkeypatch, source, transcribe, *, once=True, file=False, speculate=False, decider=None):
    monkeypatch.setattr(audio, "wav_chunks" if file else "mic_chunks", source.stream)
    monkeypatch.setattr(audio, "make_stt", lambda *a: SimpleNamespace(name="stub", transcribe=transcribe))
    args = SimpleNamespace(voice_file="fixture.wav" if file else None, voice_once=once)
    cfg = Config(stt="fake:fixture", partial_every_s=0 if speculate else 60, stt_early="on" if speculate else "off")
    brain = SimpleNamespace(add_utterance=Mock())
    lines = []

    async def run():
        try:
            return await cli._voice_start(args, cfg, decider, brain, lines.append)
        finally:
            await brain._voice_task

    return asyncio.run(run()), brain, lines


@pytest.mark.parametrize("file", [False, True], ids=["microphone-stub", "file-stub"])
def test_first_request_closes_the_source_before_transcription(monkeypatch, file):
    first = [FIRST] * 10 + END
    source = Source(first + [SECOND] * 10 + END)
    calls = []

    async def transcribe(pcm, rate):
        calls.append((max(pcm[1::2]), source.closed))
        return "open calendar"

    text, brain, _ = listen(monkeypatch, source, transcribe, file=file)
    assert calls == [(8, True)]
    assert source.read == len(first)
    assert text == "open calendar" and not brain.task_from_partial
    brain.add_utterance.assert_called_once_with(text)


def test_one_request_keeps_the_quiet_pause_and_last_word_without_speculation(monkeypatch):
    first = [FIRST] * 10 + [SILENCE] * 10 + [SECOND] * 4 + END
    source = Source(first + [FIRST] * 10)
    transcribe = AsyncMock(return_value="open the calendar tomorrow")
    decider = FakeDecider({"addressed_to_agent": 0.95, "intent_complete": 0.95})
    text, _, _ = listen(monkeypatch, source, transcribe, speculate=True, decider=decider)
    transcribe.assert_awaited_once_with(b"".join(first), RATE)
    assert text == "open the calendar tomorrow"
    assert [call["questions"] for call in decider.calls] == [["addressed_to_agent"]]


@pytest.mark.parametrize("chunks", [[], [SILENCE] * 8, [FIRST] * 2])
def test_silence_or_short_sound_never_reaches_stt(monkeypatch, chunks):
    source = Source(chunks)
    transcribe = AsyncMock()
    text, _, _ = listen(monkeypatch, source, transcribe)
    assert text is None and source.closed
    transcribe.assert_not_awaited()


def test_end_of_file_keeps_the_final_samples(monkeypatch):
    chunks = [FIRST] * 4 + [SECOND[:74]]
    transcribe = AsyncMock(return_value="open calendar")
    text, _, _ = listen(monkeypatch, Source(chunks), transcribe, file=True)
    assert text == "open calendar"
    transcribe.assert_awaited_once_with(b"".join(chunks), RATE)


@pytest.mark.parametrize("chunks", [[FIRST] * 700, [FIRST * 700]], ids=["continuous", "single-block"])
def test_forced_split_cannot_turn_a_long_request_into_an_incomplete_one(monkeypatch, chunks):
    source = Source(chunks)
    transcribe = AsyncMock()
    with pytest.raises(ValueError, match="recording limit"):
        listen(monkeypatch, source, transcribe)
    assert source.closed
    transcribe.assert_not_awaited()


def test_rejected_speech_does_not_advance_to_the_next_speaker(monkeypatch):
    source = Source([FIRST] * 10 + END + [SECOND] * 10 + END)
    transcribe = AsyncMock(return_value="how was your day")
    decider = FakeDecider({"addressed_to_agent": 0.1})
    text, brain, lines = listen(monkeypatch, source, transcribe, decider=decider)
    assert text is None and source.read == 27 and source.closed
    brain.add_utterance.assert_not_called()
    assert not any("Still listening" in line for line in lines)


@pytest.mark.parametrize("error", [TranscriptionFailed, VoiceDecisionFailed])
def test_failed_first_attempt_preserves_the_failure(monkeypatch, error):
    source = Source([FIRST] * 10 + END + [SECOND] * 10 + END)
    transcribe = AsyncMock(return_value="open calendar")
    if error is TranscriptionFailed:
        transcribe.side_effect = RuntimeError("private detail")
    with pytest.raises(error):
        listen(monkeypatch, source, transcribe, decider=SimpleNamespace(decide=AsyncMock(return_value=[])))
    assert source.read == 27 and source.closed
    transcribe.assert_awaited_once()


def test_cancellation_discards_unfinished_speech(monkeypatch):
    async def run():
        started = asyncio.Event()
        closed = asyncio.Event()

        async def stream():
            try:
                for _ in range(5):
                    yield FIRST, RATE
                started.set()
                await asyncio.Future()
            finally:
                closed.set()

        transcribe = AsyncMock()
        monkeypatch.setattr(audio, "mic_chunks", stream)
        monkeypatch.setattr(audio, "make_stt", lambda *a: SimpleNamespace(name="fake", transcribe=transcribe))
        args = cli.build_parser().parse_args(["run", "--voice", "--voice-once"])
        brain = SimpleNamespace(add_utterance=Mock())
        task = asyncio.create_task(cli._voice_start(args, Config(stt="fake:x"), None, brain, lambda _: None))
        async with asyncio.timeout(5):
            await started.wait()
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        assert closed.is_set() and brain._voice_task.done()
        transcribe.assert_not_awaited()
        brain.add_utterance.assert_not_called()

    asyncio.run(run())


@pytest.mark.parametrize("stage", ["listening", "transcribing", "deciding"])
def test_stop_discards_audio_and_late_answers(monkeypatch, stage):
    switch = SimpleNamespace(stopped=False)
    source = Source([FIRST] * 10 + END)

    async def stream():
        async for frame in source.stream():
            if stage == "listening" and source.read == 5:
                switch.stopped = True
            yield frame

    async def transcribe(pcm, rate):
        assert stage != "listening"
        switch.stopped = stage == "transcribing"
        return "open calendar"

    class Decider(FakeDecider):
        async def decide(self, *args, **kwargs):
            switch.stopped = True
            return await super().decide(*args, **kwargs)

    monkeypatch.setattr(audio, "mic_chunks", stream)
    monkeypatch.setattr(audio, "make_stt", lambda *a: SimpleNamespace(name="fake", transcribe=transcribe))
    brain = SimpleNamespace(add_utterance=Mock(), killswitch=switch)
    args = cli.build_parser().parse_args(["run", "--voice", "--voice-once"])
    decider = Decider({"addressed_to_agent": 1})
    assert asyncio.run(cli._voice_start(args, Config(stt="fake:x"), decider, brain, lambda _: None)) is None
    assert switch.stopped and len(decider.calls) == int(stage == "deciding")
    brain.add_utterance.assert_not_called()


def test_default_mode_still_delivers_follow_up_speech(monkeypatch):
    source = Source([FIRST] * 10 + END + [SECOND] * 10 + END)
    transcribe = AsyncMock(side_effect=["open calendar", "next week"])
    text, brain, _ = listen(monkeypatch, source, transcribe, once=False)
    assert text == "open calendar"
    assert [call.args[0] for call in brain.add_utterance.call_args_list] == ["open calendar", "next week"]


def test_once_requires_an_explicit_voice_source(monkeypatch, capsys):
    monkeypatch.setattr(cli, "_run_async", lambda *args: pytest.fail("unexpected session"))
    assert cli.main(["run", "--voice-once", "--text", "open calendar"]) == 2
    assert "--voice-once" in capsys.readouterr().err
