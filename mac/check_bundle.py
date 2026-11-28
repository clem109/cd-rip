"""Smoke-test the installed Mac bundle with no Homebrew tools on PATH."""

import os
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

from cdrip.cli import FORMATS, encode

if __name__ == "__main__":
    contents = Path(sys.argv[1]).resolve() / "Contents"
    os.environ["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    subprocess.run([contents / "Resources/engine/cd-rip-engine", "doctor"], check=True)
    os.environ["PATH"] = f"{contents}/Helpers:" + os.environ["PATH"]
    subprocess.run(["cd-paranoia", "--version"], check=True)
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / "sample.wav"
        with wave.open(str(wav), "wb") as sample:
            sample.setparams((2, 2, 44100, 0, "NONE", ""))
            sample.writeframes(bytes(range(256)) * 689)
        for fmt, (extension, _) in FORMATS.items():
            encode(wav, Path(tmp) / f"sample-{fmt}.{extension}", fmt)
