"""Cancellation while preparing a local Whisper request must precede the HTTP handoff."""

import asyncio
import json
import threading
from email.parser import BytesParser
from email.policy import default
from unittest.mock import AsyncMock, Mock

import httpx
import pytest

from freefall.audio import sources, stt
from freefall.config import Config
from freefall.server.session import HEADER, Session

URL = "http://127.0.0.1:8178/v1"
SPEECH = b"\x00\x10\x00\xf0" * 240  # 20 ms, 24 kHz


def transport(monkeypatch, handler):
    opened = []

    def client(_):
        opened.append(True)
        return httpx.AsyncClient(transport=httpx.MockTransport(handler), trust_env=False)

    monkeypatch.setattr(stt.LocalWhisper, "_client", client)
    return opened


@pytest.mark.parametrize("stage", ["resample", "wav"])
def test_stop_during_preparation_prevents_the_local_request(monkeypatch, stage):
    requests = []

    async def receive(request):
        requests.append(request.url.path)
        await asyncio.Future()  # even an in-flight request cannot finish the task

    opened = transport(monkeypatch, receive)
    monkeypatch.setenv("FREEFALL_WHISPER_LOCAL_BASE_URL", URL)

    async def run():
        loop = asyncio.get_running_loop()
        session = Session(Config(provider="fake", decider="fake", stt="whisper-local"))
        session.emit, session.start = AsyncMock(), AsyncMock()
        session.start_warming = lambda: None
        stopping = loop.create_future()
        module, name = (sources, "resample") if stage == "resample" else (stt, "pcm_to_wav")
        original = getattr(module, name)

        def stop():
            stopping.set_result(asyncio.create_task(session.stop(False)))

        def prepare(*args):
            # Queue Stop while preparing the file. No sleeps or machine speed assumptions.
            loop.call_soon_threadsafe(stop)
            return original(*args)

        monkeypatch.setattr(module, name, prepare)
        try:
            for seq in range(12):
                await session.receive(HEADER.pack(2, seq / 50, seq + 1) + SPEECH)
            assert session.early.stats.started == 0
            await session.receive(json.dumps({"type": "input.audio.end", "data": {}}))
            async with asyncio.timeout(5):
                await (await stopping)
            assert not requests
            assert not opened
            session.start.assert_not_awaited()
        finally:
            await session.close()

    asyncio.run(run())


@pytest.mark.parametrize("rate", [16000, 24000, 44100, 48000])
def test_preparation_preserves_the_wav_and_request(monkeypatch, rate):
    requests = []

    def receive(request):
        requests.append(request)
        return httpx.Response(200, json={"text": " ouvrir le calendrier "})

    transport(monkeypatch, receive)
    recognizer = stt.LocalWhisper("tiny", URL, "fr-CA")
    pcm = SPEECH * 3 + b"\x00\x80\xff\x7f"
    expected = stt.pcm_to_wav(sources.resample(pcm, rate, 16000), 16000)
    assert asyncio.run(recognizer.transcribe(pcm, rate)) == "ouvrir le calendrier"
    (request,) = requests
    assert str(request.url) == URL + "/audio/transcriptions" and "authorization" not in request.headers
    content_type = request.headers["content-type"]
    message = BytesParser(policy=default).parsebytes(f"Content-Type: {content_type}\r\n\r\n".encode() + request.content)
    (file,) = [part for part in message.iter_parts() if part.get_filename() == "audio.wav"]
    assert file.get_content_type() == "audio/wav" and file.get_payload(decode=True) == expected
    assert recognizer.last_request == {"model": "tiny", "language": "fr", "response_format": "json"}


@pytest.mark.parametrize("failure", ["resample", "wav", "submit"])
def test_a_preparation_error_releases_the_slot_without_a_request(monkeypatch, failure):
    posts = []

    def respond(request):
        posts.append(request.url.path)
        return httpx.Response(200, json={"text": "ready"})

    transport(monkeypatch, respond)

    async def run():
        recognizer = stt.LocalWhisper("tiny", URL)
        target = {
            "resample": (sources, "resample"),
            "wav": (stt, "pcm_to_wav"),
            "submit": (asyncio.get_running_loop(), "run_in_executor"),
        }
        with monkeypatch.context() as broken:
            broken.setattr(*target[failure], Mock(side_effect=RuntimeError("fixture failure")))
            with pytest.raises(RuntimeError, match="fixture failure"):
                await recognizer.transcribe(SPEECH, 24000)
            assert not posts
        async with asyncio.timeout(5):
            assert await recognizer.transcribe(SPEECH, 24000) == "ready"
        assert posts == ["/v1/audio/transcriptions"]

    asyncio.run(run())


def test_repeated_stop_does_not_queue_work_behind_a_cancelled_conversion(monkeypatch):
    """An abandoned conversion can finish or raise after the caller is gone."""
    posts = []
    owner = threading.get_ident()
    original = sources.resample
    release = threading.Event()

    def respond(request):
        posts.append(request.url.path)
        return httpx.Response(200, json={"text": "new request"})

    transport(monkeypatch, respond)

    async def run():
        loop = asyncio.get_running_loop()
        started = asyncio.Event()
        errors, submissions = [], []
        submit = loop.run_in_executor
        loop.set_exception_handler(lambda _, context: errors.append(context))

        def count(*args):
            submissions.append(1)
            return submit(*args)

        def convert(pcm, rate, target):
            if pcm == SPEECH:
                loop.call_soon_threadsafe(started.set)
                assert threading.get_ident() != owner
                assert release.wait(5)
                raise RuntimeError("worker failed after cancellation")
            return original(pcm, rate, target)

        monkeypatch.setattr(loop, "run_in_executor", count)
        monkeypatch.setattr(sources, "resample", convert)

        def request(pcm):
            # A fresh adapter each time, like a new push-to-talk recording.
            return asyncio.create_task(stt.LocalWhisper("tiny", URL).transcribe(pcm, 24000))

        first = request(SPEECH)
        try:
            async with asyncio.timeout(5):
                await started.wait()
                first.cancel()
                with pytest.raises(asyncio.CancelledError):
                    await first
                for n in range(2, 10):
                    waiting = request(SPEECH * n)
                    await asyncio.sleep(0)
                    waiting.cancel()
                    with pytest.raises(asyncio.CancelledError):
                        await waiting
                last = request(SPEECH * 10)
                await asyncio.sleep(0)
                assert len(submissions) == 1 and not posts
        finally:
            release.set()
        async with asyncio.timeout(5):
            assert await last == "new request"
        assert len(submissions) == 2 and posts == ["/v1/audio/transcriptions"]
        assert not errors

    asyncio.run(run())


def test_a_slow_reply_does_not_hold_the_conversion_slot(monkeypatch):
    async def run():
        sent = asyncio.Event()
        release = asyncio.Event()

        async def receive(request):
            if not sent.is_set():
                sent.set()
                await release.wait()
                return httpx.Response(200, json={"text": "first"})
            return httpx.Response(200, json={"text": "second"})

        transport(monkeypatch, receive)
        first = asyncio.create_task(stt.LocalWhisper("tiny", URL).transcribe(SPEECH, 24000))
        try:
            async with asyncio.timeout(5):
                await sent.wait()
                assert await stt.LocalWhisper("tiny", URL).transcribe(SPEECH, 24000) == "second"
        finally:
            release.set()
            assert await first == "first"

    asyncio.run(run())
