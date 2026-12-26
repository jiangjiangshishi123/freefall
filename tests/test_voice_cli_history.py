"""The CLI uses callbacks while a library caller can still inspect the complete event stream."""

import asyncio
import gc
import weakref
from types import SimpleNamespace

import pytest

from freefall import audio, cli
from freefall.audio import voice
from freefall.audio.voice import TranscriptionFailed, VoiceDecisionFailed, VoicePipeline
from freefall.config import Config
from freefall.decide import Answer

RATE = 8000
SPEECH = b"\x00\x20" * 960
PAUSE = bytes(RATE)


def simulate(monkeypatch, entries, *, continuous=False, cancel=False):
    state = SimpleNamespace(
        events=[], reasons=[], messages=[], finals=[], observed=[], closed=False, decisions=0, calls=0
    )
    clean = voice.clean_transcript

    class Tracked(str):
        pass

    def track(value):
        text = Tracked(clean(value))
        if text.startswith("background"):
            state.observed.append(weakref.ref(text))
        return text

    def create(*args, **kwargs):
        state.pipe = VoicePipeline(*args, **kwargs)
        return state.pipe

    async def transcribe(pcm, rate):
        item = entries[state.calls]
        state.calls += 1
        if isinstance(item, Exception):
            raise item
        return item

    async def decide(questions, *, text):
        state.decisions += 1
        if text == "undecided":
            return []
        return [Answer("addressed_to_agent", "predicate", probability=float(text.startswith("open")))]

    async def chunks(*args, **kwargs):
        try:
            for _ in entries:
                yield SPEECH, RATE
                yield PAUSE, RATE
                # Observe the pipeline before the next request, not after shutdown.
                state.events.append(len(state.pipe.events))
                state.reasons.append(len(state.pipe.stt_failures))
            gc.collect()
            state.referenced = sum(ref() is not None for ref in state.observed)
            if cancel:
                waiting.set()
                await asyncio.Future()
        finally:
            state.closed = True

    monkeypatch.setattr(audio, "mic_chunks" if continuous else "wav_chunks", chunks)
    monkeypatch.setattr(audio, "VoicePipeline", create)
    monkeypatch.setattr(audio, "make_stt", lambda *_: SimpleNamespace(name="fixture", transcribe=transcribe))
    monkeypatch.setattr(voice, "clean_transcript", track)
    args = SimpleNamespace(voice_file=None if continuous else "fixture.wav")
    cfg = Config(stt="fake:fixture", partial_every_s=600, stt_early="off")
    brain = SimpleNamespace(add_utterance=state.finals.append)
    waiting = asyncio.Event()

    async def run():
        opening = asyncio.create_task(
            cli._voice_start(args, cfg, SimpleNamespace(decide=decide), brain, state.messages.append)
        )
        if cancel:
            await waiting.wait()
            opening.cancel()
        try:
            state.result = await opening
        except (TranscriptionFailed, VoiceDecisionFailed, asyncio.CancelledError) as exc:
            state.result = exc
        await asyncio.gather(brain._voice_task, return_exceptions=True)

    asyncio.run(asyncio.wait_for(run(), 5))
    assert state.closed
    return state


@pytest.mark.parametrize("continuous", [False, True], ids=["recording", "continuous"])
@pytest.mark.parametrize("count", [1, 96])
def test_the_cli_releases_ignored_transcripts_and_keeps_accepted_followups(monkeypatch, count, continuous):
    entries = [f"background remark {i}" for i in range(count)]
    state = simulate(monkeypatch, entries + ["open notes", "open calendar"], continuous=continuous)
    assert state.calls == state.decisions == count + 2
    assert state.result == "open notes" and state.finals == ["open notes", "open calendar"]
    assert len(state.observed) == count and state.referenced == 0
    assert max(state.events) == 0
    assert "background" not in "".join(state.messages)


def test_cancelling_a_wait_does_not_preserve_ignored_text(monkeypatch):
    state = simulate(monkeypatch, ["background remark"] * 80, continuous=True, cancel=True)
    assert isinstance(state.result, asyncio.CancelledError)
    assert state.referenced == 0 and max(state.events) == 0
    assert not state.finals and state.decisions == 80


def test_a_repeated_failure_keeps_its_full_count_and_first_seen_order(monkeypatch):
    entries = [RuntimeError(f"HTTP {status}: private-service-body") for status in [503, 429, 503] * 32]
    state = simulate(monkeypatch, entries)
    assert isinstance(state.result, TranscriptionFailed)
    assert str(state.result) == "fixture could not transcribe 96 utterances (HTTP 503, HTTP 429)"
    assert state.decisions == 0 and not state.finals
    assert max(state.reasons) == 2 and max(state.events) == 0


def test_distinct_errors_cannot_grow_the_summary_without_limit(monkeypatch):
    entries = [RuntimeError(f"HTTP {400 + i}: private-service-body") for i in range(40)]
    state = simulate(monkeypatch, entries)
    assert isinstance(state.result, TranscriptionFailed)
    message = str(state.result)
    assert "40 utterances" in message and "HTTP 400" in message and "HTTP 407" in message
    assert "HTTP 408" not in message and "omitted" in message and "private-service-body" not in message
    assert max(state.reasons) == 8 and max(state.events) == 0


def test_an_unusually_long_exception_name_does_not_fill_the_diagnostic(monkeypatch):
    error = type("ServiceError" * 100, (Exception,), {})
    state = simulate(monkeypatch, [error("private-service-body")])
    assert isinstance(state.result, TranscriptionFailed)
    assert state.pipe.stt_failures == ["other transcription error"]
    assert "private-service-body" not in str(state.result)


def test_eight_distinct_reasons_and_a_repeat_need_no_omission_marker(monkeypatch):
    errors = [RuntimeError(f"HTTP {400 + i}") for i in range(8)]
    state = simulate(monkeypatch, errors + [RuntimeError("HTTP 403")])
    assert isinstance(state.result, TranscriptionFailed)
    assert "9 utterances" in str(state.result) and "omitted" not in str(state.result)
    assert state.pipe.stt_failures == [f"HTTP {400 + i}" for i in range(8)]


def test_ongoing_errors_warn_once_without_hiding_a_later_request(monkeypatch):
    entries = [RuntimeError("HTTP 503: private-service-body") for _ in range(25)]
    state = simulate(monkeypatch, entries + ["undecided", "open notes"], continuous=True)
    assert state.result == "open notes" and state.finals == ["open notes"]
    assert sum("--stt" in line for line in state.messages) == 1
    assert sum("--decider" in line for line in state.messages) == 1
    assert max(state.events) == 0 and max(state.reasons) == 1
    assert "private-service-body" not in "".join(state.messages)


def test_decision_failure_without_an_accepted_request_is_preserved(monkeypatch):
    state = simulate(monkeypatch, ["background remark", "undecided"])
    assert isinstance(state.result, VoiceDecisionFailed)
    assert not state.finals and state.decisions == 2


@pytest.mark.parametrize("complete", [False, True])
def test_partial_decisions_and_final_delivery_do_not_depend_on_history(monkeypatch, complete):
    seen = []
    pipelines = []
    transcript = iter(["open my notes app", "open my notes app please"])
    partial = asyncio.Event()

    async def transcribe(*args):
        return next(transcript)

    async def decide(questions, *, text):
        seen.append((text, [q.name for q in questions]))
        if len(questions) == 2:
            partial.set()
        return [Answer(q.name, q.kind, probability=float(complete or q.name != "intent_complete")) for q in questions]

    async def chunks(*args, **kwargs):
        yield SPEECH, RATE
        yield SPEECH, RATE
        await partial.wait()
        yield PAUSE, RATE

    def build(*args, **kwargs):
        pipe = VoicePipeline(*args, **kwargs)
        pipelines.append(pipe)
        return pipe

    monkeypatch.setattr(audio, "VoicePipeline", build)
    monkeypatch.setattr(audio, "wav_chunks", chunks)
    monkeypatch.setattr(audio, "make_stt", lambda *_: SimpleNamespace(name="fixture", transcribe=transcribe))
    finals = []
    brain = SimpleNamespace(add_utterance=finals.append)
    cfg = Config(stt="fake:fixture", partial_every_s=0, stt_early="off")

    async def run():
        result = await cli._voice_start(
            SimpleNamespace(voice_file="fixture.wav"), cfg, SimpleNamespace(decide=decide), brain, lambda _: None
        )
        await brain._voice_task
        return result

    first = asyncio.run(asyncio.wait_for(run(), 5))
    assert first == ("open my notes app" if complete else "open my notes app please")
    assert finals == ["open my notes app please"]
    assert seen[0] == ("open my notes app", ["addressed_to_agent", "intent_complete"])
    assert len(seen) == (1 if complete else 2)
    assert not pipelines[0].events


def test_library_callers_still_get_all_events_and_repeated_failures():
    async def fail(*args):
        raise RuntimeError("HTTP 503: private-service-body")

    async def chunks():
        for _ in range(12):
            yield SPEECH, RATE
            yield PAUSE, RATE

    pipe = VoicePipeline(SimpleNamespace(transcribe=fail), None, partial_every_s=600)
    events = asyncio.run(pipe.run(chunks()))
    assert events is pipe.events
    assert [(e.kind, e.text) for e in events] == [("stt_error", "HTTP 503")] * 12
    assert pipe.stt_failures == ["HTTP 503"] * 12


def test_default_library_history_keeps_ignored_and_accepted_text():
    transcripts = iter(["background remark", "open notes"])

    async def transcribe(*args):
        return next(transcripts)

    async def decide(questions, *, text):
        return [Answer("addressed_to_agent", "predicate", probability=float(text == "open notes"))]

    async def chunks():
        for _ in range(2):
            yield SPEECH, RATE
            yield PAUSE, RATE

    pipe = VoicePipeline(SimpleNamespace(transcribe=transcribe), SimpleNamespace(decide=decide), partial_every_s=600)
    events = asyncio.run(pipe.run(chunks()))
    assert [(event.kind, event.text) for event in events] == [("ignored", "background remark"), ("final", "open notes")]
