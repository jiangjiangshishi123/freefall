"""Only the selected WAV channel may reach voice detection and transcription."""

import asyncio
import wave
from array import array
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from test_voice_local import _fake_capture

from freefall import audio, cli
from freefall.audio import sources
from freefall.config import Config


def recording(path, *tracks, rate=16_000):
    interleaved = array("h", (x for frame in zip(*tracks, strict=True) for x in frame))
    with wave.open(str(path), "wb") as wav:
        wav.setparams((len(tracks), 2, rate, 0, "NONE", "not compressed"))
        wav.writeframes(interleaved.tobytes())
    return path


@pytest.mark.parametrize("left", [1, 0], ids=["opposite-polarity", "silent-selected-channel"])
def test_only_the_selected_voice_reaches_transcription(tmp_path, monkeypatch, left):
    # With both channels mixed, the two copies cancel or the other speaker
    # is heard despite the selected channel containing only silence.
    samples = array("h", [4000, -4000]) * 1200
    selected = array("h", (left * x for x in samples))
    path = recording(tmp_path / "split.wav", selected, [-x for x in samples])
    stt = SimpleNamespace(name="stub", transcribe=AsyncMock(return_value="open notes"))
    monkeypatch.setattr(audio, "make_stt", lambda *args: stt)
    args = SimpleNamespace(voice_file=str(path), voice_channel=1)
    cfg = Config(stt="fake:test", stt_early="off", partial_every_s=60)

    async def listen():
        brain = SimpleNamespace(add_utterance=lambda text: None)
        request = await cli._voice_start(args, cfg, None, brain, lambda line: None)
        await brain._voice_task
        return request

    request = asyncio.run(listen())
    if left:
        assert request == "open notes"
        stt.transcribe.assert_awaited_once_with(selected.tobytes(), 16_000)
    else:
        assert request is None
        stt.transcribe.assert_not_awaited()


def test_cli_replays_the_second_channel_with_the_dry_run_provider(tmp_path, monkeypatch, capsys):
    _fake_capture(monkeypatch)
    right = array("h", [-7000, 8000]) * 1200
    path = recording(tmp_path / "split.wav", [-x for x in right], right)
    stt = SimpleNamespace(name="stub", transcribe=AsyncMock(return_value="open notes"))
    monkeypatch.setattr(audio, "make_stt", lambda *args: stt)
    config = tmp_path / "test.toml"
    config.write_text(
        f'data_dir = "{tmp_path.as_posix()}"\nruns_dir = "{(tmp_path / "runs").as_posix()}"\n'
        'stt_early = "off"\npartial_every_s = 60.0\n',
        encoding="utf-8",
    )
    script = tmp_path / "script.txt"
    script.write_text('done "finished"\n')
    monkeypatch.setenv("FREEFALL_FAKE_SCRIPT_FILE", str(script))
    args = ["run", "--config", str(config), "--provider", "fake:scripted", "--stt", "fake:test", "--decider", "local"]
    assert cli.main([*args, "--no-tap", "--voice-file", str(path), "--voice-channel", "2"]) == 0
    out = capsys.readouterr().out
    assert "channel 2" in out and "task: open notes" in out
    stt.transcribe.assert_awaited_once_with(right.tobytes(), 16_000)


def test_partial_transcripts_cannot_include_the_other_channel(tmp_path):
    left = array("h", [5000, -5000]) * 2400
    path = recording(tmp_path / "split.wav", left, [14000] * len(left))
    stt = SimpleNamespace(name="stub", transcribe=AsyncMock(return_value="open"))

    async def chunks():
        async for chunk in audio.wav_chunks(path, realtime=False, channel=1):
            yield chunk
            await asyncio.sleep(0)  # let each pending partial run

    pipeline = audio.VoicePipeline(stt, None, partial_every_s=0)
    events = asyncio.run(pipeline.run(chunks()))
    assert {event.kind for event in events} >= {"partial", "final"}
    assert all(left.tobytes().startswith(call.args[0]) for call in stt.transcribe.await_args_list)


@pytest.mark.parametrize("rate,count", [(8000, 1), (22_050, 2), (44_100, 3), (48_000, 6)])
def test_every_channel_keeps_its_samples_rate_and_tail_and_mix_is_unchanged(tmp_path, rate, count):
    tracks = [array("h", [-32768 + i, 32767 - i, -3 + i, i]) * 501 for i in range(count)]
    path = recording(tmp_path / "tracks.wav", *tracks, rate=rate)
    mixed = array("h", (sum(frame) // count for frame in zip(*tracks)))
    assert audio.read_wav(path) == (mixed.tobytes(), rate)

    async def check():
        for n, track in enumerate(tracks, 1):
            replay = bytearray()
            async for chunk, hz in audio.wav_chunks(path, realtime=False, channel=n):
                assert hz == rate
                replay.extend(chunk)
            assert replay == track.tobytes()

    asyncio.run(check())


@pytest.mark.parametrize("channel", [0, -1, 3, True, 1.0, "1"])
def test_invalid_selection_never_falls_back_to_a_mix(tmp_path, channel):
    path = recording(tmp_path / "two.wav", [1], [2])
    with pytest.raises(ValueError, match="channel"):
        audio.read_wav(path, channel=channel)


def test_selected_channel_still_requires_complete_frames(tmp_path):
    path = recording(tmp_path / "cut.wav", [1, 2], [3, 4])
    path.write_bytes(path.read_bytes()[:-2])  # the last left sample is present, but its partner is missing
    with pytest.raises(ValueError, match="truncated PCM WAV"):
        audio.read_wav(path, channel=1)


def test_playback_rechecks_the_channel_if_the_file_changed(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("USERPROFILE", str(tmp_path))
    path = recording(tmp_path / "two tracks.wav", [1], [2])
    sources.check_wav_channel("~/two tracks.wav", 2)
    recording(path, [1])

    async def replay():
        async for _ in audio.wav_chunks("~/two tracks.wav", realtime=False, channel=2):
            pytest.fail("fell back to the remaining channel")

    with pytest.raises(ValueError, match="channel"):
        asyncio.run(replay())


@pytest.mark.parametrize("channel", ["left", "1.5", ""])
def test_cli_requires_an_integer(channel):
    with pytest.raises(SystemExit) as exc:
        cli.build_parser().parse_args(["run", "--voice-file", "two.wav", "--voice-channel", channel])
    assert exc.value.code == 2


@pytest.mark.parametrize(
    "case", ["missing-file-flag", "microphone", "channel-zero", "out-of-range", "bad-header", "bad-chunk"]
)
def test_invalid_channel_stops_before_live_confirmation_or_session_setup(tmp_path, monkeypatch, capsys, case):
    path = recording(tmp_path / "one.wav", [1, 2])
    if case == "bad-header":
        path.write_bytes(b"")
    elif case == "bad-chunk":
        path.write_bytes(b"RIFF\x0c\0\0\0WAVEJUNK\xf4\x01\0\0")  # 500 bytes past the parent chunk
    channel = {"channel-zero": "0", "out-of-range": "2"}.get(case, "1")
    args = ["run", "--live", "--provider", "ollama:test", "--voice-channel", channel]
    if case != "missing-file-flag":
        args += ["--voice-file", str(path)]
    if case == "microphone":
        args.append("--voice")
    monkeypatch.setattr(cli, "_run_async", lambda *a: pytest.fail("started a session"))
    monkeypatch.setattr("freefall.safety.terminal.ask_line", lambda *a: pytest.fail("asked for live confirmation"))
    assert cli.main(args) == 2
    assert "--voice-channel" in capsys.readouterr().err
