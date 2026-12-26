import asyncio
import tempfile
import wave
from array import array
from pathlib import Path
from freefall.audio import VoicePipeline, read_wav, wav_chunks


class Recorder:
    name = "offline"
    def __init__(self):
        self.samples = []

    async def transcribe(self, pcm, rate):
        self.samples.append(len(pcm) // 2)
        return "open notes"


async def check():
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "stereo.wav"
        for language in ("en", "fr", "ar"):
            pcm, rate = read_wav(f"tests/fixtures/voice/{language}_open_type.wav")
            samples = array("h", pcm)
            for label, left, right in (("mono pair", 1, 1), ("opposite polarity", 1, -1), ("right only", 0, 1)):
                stereo = array("h", (x * sign for x in samples for sign in (left, right)))
                with wave.open(str(path), "wb") as wav:
                    wav.setparams((2, 2, rate, 0, "NONE", "not compressed"))
                    wav.writeframes(stereo.tobytes())
                rec = Recorder()
                await VoicePipeline(rec, None, partial_every_s=60).run(wav_chunks(path, realtime=False, channel=1))
                print(language, label, "selected channel 1, samples sent to stub STT", rec.samples)
                assert rec.samples == ([len(samples)] if left else [])


asyncio.run(check())
