import asyncio
from types import SimpleNamespace
from unittest.mock import patch
from freefall import audio, cli
from freefall.config import Config
from freefall.decide.fake import FakeDecider


async def demo():
    closed = False
    chunks_read = 0
    calls, heard = [], []

    async def source():
        nonlocal closed, chunks_read
        try:
            for level in (8, 16):
                for i in range(30):
                    chunks_read += 1
                    yield bytes([0, level if i < 10 else 0]) * 480, 16000
                    await asyncio.sleep(0)
        finally:
            closed = True

    async def transcribe(pcm, rate):
        calls.append((max(pcm[1::2]), closed))
        return "open calendar" if max(pcm[1::2]) == 8 else "open mail"

    with patch.object(audio, "mic_chunks", source), patch.object(audio, "make_stt", return_value=SimpleNamespace(name="synthetic", transcribe=transcribe)):
        brain = SimpleNamespace(add_utterance=heard.append)
        args = cli.build_parser().parse_args(["run", "--voice", "--voice-once"])
        cfg = Config(stt="fake:fixture", partial_every_s=60, stt_early="off")
        decider = FakeDecider({"addressed_to_agent": 1})
        first = await cli._voice_start(args, cfg, decider, brain, lambda _: None)
        await brain._voice_task
        print("first request", first)
        print("source chunks consumed", chunks_read)
        print("STT calls (track marker, source closed)", calls)
        print("final transcripts", heard)


asyncio.run(demo())
