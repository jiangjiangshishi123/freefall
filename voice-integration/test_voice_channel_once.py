"""Check the real CLI dry-run path through channel selection, endpointing and the HTTP encoder."""

import asyncio
import wave
from array import array

from freefall import audio, cli
from test_voice_local import _fake_capture
from test_voice_once_language import B, C, WHOLE, Wire, fixture


def test_cli_sends_only_the_selected_first_utterance_to_stt(tmp_path, monkeypatch, capsys):
    _fake_capture(monkeypatch)
    rate = 24_000
    _, full, samples = fixture(rate)
    other = 18_000
    clip = tmp_path / "two speakers.wav"
    stereo = array("h", (n for x in array("h", samples) for n in (other, x)))
    with wave.open(str(clip), "wb") as f:
        f.setparams((2, 2, rate, 0, "NONE", "not compressed"))
        f.writeframes(stereo.tobytes())

    wire = Wire(monkeypatch)
    original = audio.wav_chunks

    async def observe(*args, **kwargs):
        # Replay the real WAV source at its normal pace. Inspect its lifetime only.
        from contextlib import aclosing

        try:
            async with aclosing(original(*args, **kwargs)) as source:
                async for chunk in source:
                    wire.chunks += 1
                    yield chunk
        finally:
            wire.closed = True

    monkeypatch.setattr(audio, "wav_chunks", observe)
    config = tmp_path / "config.toml"
    config.write_text(
        f'data_dir = "{tmp_path.as_posix()}"\nruns_dir = "{(tmp_path / "runs").as_posix()}"\n'
        'partial_every_s = 0.0\nstt_early = "on"\n',
        encoding="utf-8",
    )
    script = tmp_path / "fake.txt"
    script.write_text('done "finished"\n')
    monkeypatch.setenv("FREEFALL_FAKE_SCRIPT_FILE", str(script))
    monkeypatch.setenv("FREEFALL_FAKE_ANSWERS", '{"addressed_to_agent":1, "intent_complete":1}')
    try:
        rc = cli.main(
            [
                "run",
                "--config",
                str(config),
                "--dry-run",
                "--no-tap",
                "--provider",
                "fake:scripted",
                "--stt",
                "openai-compatible:fixture",
                "--decider",
                "fake",
                "--voice-file",
                str(clip),
                "--voice-channel",
                "2",
                "--voice-once",
                "--stt-language",
                "zh-CN",
            ]
        )
    finally:
        asyncio.run(wire.http.aclose())
    output = capsys.readouterr().out
    assert rc == 0, output
    final = [line.partition("voice final: ")[2] for line in output.splitlines() if "voice final: " in line]
    print("CLI WAV | channel 2 | zh-CN | 560 ms gap | 720 ms before next request")
    print("Transcript", final)
    print("STT calls", len(wire.calls), "captured HTTP requests", len(wire.requests))
    observed = wire.requests[0][0]
    print("Samples", len(observed) // 2, "source closed before STT", wire.requests[0][3])
    print(
        "Negation", B * 20 in observed, "next command", C * 20 in observed, "other track", other in array("h", observed)
    )
    assert final == [repr(WHOLE)]
    assert "channel 2" in output and "task: " + WHOLE in output
    sent = wire.check(rate, "zh", full)
    assert other not in array("h", sent)
    assert len(sent) == 2 * wire.chunks * 720
    print("Other channel absent, next command absent, network transport mocked")
