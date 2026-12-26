"""Use an explicit synthetic catalog and files in a temporary directory."""
import dataclasses
import hashlib
import os
import tempfile
from freefall.audio import local_speech as speech
from freefall.cli import main


spec = "whisper:small"
original = b"vocabulary"
with tempfile.TemporaryDirectory() as root:
    os.environ["FREEFALL_MODELS_DIR"] = root
    files = {"vocab.json": ("vocab.json", len(original), hashlib.sha256(original).hexdigest())}
    speech.MODELS[spec] = dataclasses.replace(speech.MODELS[spec], files=files)
    folder = speech.model_dir(spec)
    folder.mkdir()
    vocab = folder / "vocab.json"
    print("Offline CLI demo using one synthetic 10-byte file, no speech engine")
    for label, data, expected in (
        ("Valid", original, 0),
        ("Last byte changed", original[:-1] + b"!", 1),
        ("Original restored", original, 0),
    ):
        vocab.write_bytes(data)
        print(f"{label}, {vocab.stat().st_size} bytes. Size check passes: {speech.installed(spec)}")
        print("$ freefall speech-model verify whisper:small")
        result = main(["speech-model", "verify", spec])
        print("exit", result)
        assert result == expected
        assert vocab.read_bytes() == data
