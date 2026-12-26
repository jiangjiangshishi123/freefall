"""Offline cross-PR checks using the production OpenAI-compatible WAV encoder."""

import asyncio
import io
import wave
from email import policy
from email.parser import BytesParser
from types import SimpleNamespace

import httpx
import pytest
from freefall import audio, cli
from freefall.audio import stt
from freefall.config import Config
from freefall.decide.fake import FakeDecider

A = b"\x00\x10\x00\xf0"
B = b"\x00\x20\x00\xe0"
C = b"\x00\x30\x00\xd0"
FIRST = "请读出标题"
WHOLE = "请读出标题，不要点击"
NEXT = "打开邮件"


def fixture(rate):
    first = A * (rate * 600 // 2000)
    full = first + bytes(2 * (rate * 560 // 1000)) + B * (rate * 600 // 2000)
    later = C * (rate * 480 // 2000) + bytes(2 * (rate * 900 // 1000))
    return first, full, full + bytes(2 * (rate * 720 // 1000)) + later


class Wire:
    def __init__(self, monkeypatch):
        self.calls = []
        self.requests = []
        self.closed = False
        self.chunks = 0
        original = stt.OpenAITranscription.transcribe

        async def traced(recognizer, pcm, rate):
            self.calls.append((pcm, rate, self.closed))
            return await original(recognizer, pcm, rate)

        monkeypatch.delenv("OPENAI_COMPATIBLE_API_KEY", raising=False)
        monkeypatch.setenv("FREEFALL_OPENAI_COMPATIBLE_BASE_URL", "http://127.0.0.1:9/v1")
        monkeypatch.setattr(stt.OpenAITranscription, "transcribe", traced)
        self.http = httpx.AsyncClient(transport=httpx.MockTransport(self.answer), trust_env=False)
        monkeypatch.setattr(stt, "client", lambda base: self.http)

    def answer(self, request):
        header = ("Content-Type: " + request.headers["content-type"] + "\r\n\r\n").encode("ascii")
        message = BytesParser(policy=policy.default).parsebytes(header + request.content)
        fields = {
            part.get_param("name", header="content-disposition"): part.get_payload(decode=True)
            for part in message.iter_parts()
        }
        with wave.open(io.BytesIO(fields["file"]), "rb") as wav:
            assert wav.getnchannels() == 1 and wav.getsampwidth() == 2
            pcm = wav.readframes(wav.getnframes())
            rate = wav.getframerate()
        assert "authorization" not in request.headers and request.url.host == "127.0.0.1"
        text = NEXT if C * 20 in pcm else WHOLE if B * 20 in pcm else FIRST
        self.requests.append((pcm, rate, fields.get("language", b"").decode("ascii"), self.closed))
        return httpx.Response(200, json={"text": text})

    def check(self, rate, hint, expected):
        assert len(self.calls) == len(self.requests) == 1
        pcm, sample_rate, language, closed = self.requests[0]
        assert self.calls[0] == (pcm, rate, True)
        assert sample_rate == rate and hint == language and self.closed and closed
        assert pcm.startswith(expected), "the request lost its final clause"
        assert not any(pcm[len(expected) :]), "only quiet padding may follow the selected request"
        assert C * 20 not in pcm, "the next command reached the transcriber"
        return pcm


@pytest.mark.parametrize("rate", [16_000, 24_000, 44_100])
@pytest.mark.parametrize("chunk_ms", [20, 30, 40])
@pytest.mark.parametrize("early", ["on", "off"])
@pytest.mark.parametrize("tag", ["zh", "zh-CN", "ZH_Hans_CN", "auto", "en"])
def test_one_call_keeps_the_mandarin_negation_and_nothing_from_the_next_turn(monkeypatch, rate, chunk_ms, early, tag):
    first, full, stream = fixture(rate)
    wire = Wire(monkeypatch)

    async def chunks():
        step = 2 * (rate * chunk_ms // 1000)
        try:
            for index in range(0, len(stream), step):
                wire.chunks += 1
                yield stream[index : index + step], rate
                await asyncio.sleep(0)
        finally:
            wire.closed = True

    monkeypatch.setattr(audio, "mic_chunks", chunks)
    args = cli.build_parser().parse_args(["run", "--voice", "--voice-once", "--stt-language", tag])
    cfg = Config(
        stt="openai-compatible:fixture",
        stt_language=args.stt_language,
        stt_early=early,
        partial_every_s=0,
    )
    decider = FakeDecider({"addressed_to_agent": 1, "intent_complete": 1})
    finals = []
    brain = SimpleNamespace(add_utterance=finals.append)

    async def run():
        async with wire.http:
            try:
                return await cli._voice_start(args, cfg, decider, brain, lambda _: None)
            finally:
                await brain._voice_task

    result = asyncio.run(run())
    zh = tag.lower().startswith("zh")
    assert result == (WHOLE if zh else FIRST)
    assert finals == [result] and brain.task_from_partial is False
    assert [call["questions"] for call in decider.calls] == [["addressed_to_agent"]]
    assert [call["text"] for call in decider.calls] == [result]
    payload = wire.check(rate, "zh" if zh else ("" if tag == "auto" else tag), full if zh else first)
    assert 2 * (rate * chunk_ms // 1000) * wire.chunks == len(payload) < len(full) + 2 * (rate * 720 // 1000)
