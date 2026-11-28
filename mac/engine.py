import os
import sys
from pathlib import Path

from cdrip.cli import entrypoint

if getattr(sys, "frozen", False):
    contents = Path(sys.executable).resolve().parents[2]
    os.environ["PATH"] = f"{contents}/Helpers:/usr/bin:/bin:/usr/sbin:/sbin"
entrypoint()
