"""Continuous reader for supported fresh rips. All unconfirmed output stays in a private staging directory."""

import fcntl
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from . import cli as engine
from . import ctdb

# Darwin IOCDMediaBSDClient.h uses _IOR/_IOW('d', 99, uint16_t).
# IOCDTypes.h defines kCDSpeedMax as a request for the hardware maximum.
_CD_SPEED = (2 << 16) | (ord("d") << 8) | 99
_GET_SPEED = 0x40000000 | _CD_SPEED
_SET_SPEED = 0x80000000 | _CD_SPEED
_MAX_SPEED = 0xFFFF


def request_max_speed(device):
    """Best effort after unmount and validation of the audio CD. Never force an RPM."""
    if sys.platform != "darwin" or not re.fullmatch(r"/dev/disk[0-9]+", device):
        return
    raw = device.replace("/dev/disk", "/dev/rdisk", 1)
    try:
        fd = os.open(raw, os.O_RDONLY | os.O_NONBLOCK)
        try:
            fcntl.ioctl(fd, _SET_SPEED, struct.pack("=H", _MAX_SPEED))
            try:
                result = fcntl.ioctl(fd, _GET_SPEED, bytes(2))
                rate = struct.unpack("=H", result)[0]
            except OSError:
                rate = 0
        finally:
            os.close(fd)
    except (OSError, OverflowError) as exc:
        engine.say(f"Drive speed request unavailable ({exc}). Using the drive's automatic speed.")
        return
    detail = f" Drive reports {rate} kB/s." if 0 < rate < _MAX_SPEED else ""
    engine.say(f"Requested maximum supported CD speed.{detail} Measuring actual throughput…")


def read_image(device, toc, image, log, begin, complete):
    """One uncorrected little-endian pass, explicitly bounded by the audio TOC."""
    if not ctdb.layout(toc):
        raise ValueError("The audio layout is unsuitable for a continuous read")
    tracks = toc["tracks"]
    last = tracks[-1]
    span = f"1[.0]-{last['number']}[.{last['sectors'] - 1}]"
    args = ["cd-paranoia", "-d", device, "-Z", "-X", "-q", "-r", "--", span, image]
    size = sum(t["sectors"] * 2352 for t in tracks)
    request_max_speed(device)
    pos = index = 0
    started = previous = time.monotonic()
    begin(0, 0)

    def progress(written):
        nonlocal pos, index, previous
        while index < len(tracks):
            length = tracks[index]["sectors"] * 2352
            if written < pos + length:
                break
            now = time.monotonic()
            complete(index, pos, length, now - previous)
            previous = now
            pos += length
            index += 1
            if index < len(tracks):
                begin(index, pos)

    with log.open("ab") as messages:
        engine.monitored_read(
            args, image, size, timeout=5400, progress=progress, stdout=messages, stderr=messages
        )
    if not image.exists() or image.stat().st_size != size:
        raise RuntimeError("Continuous read returned the wrong amount of audio")
    progress(size)
    return time.monotonic() - started


def slice_wav(image, start, length, wav):
    with image.open("rb") as source, wave.open(str(wav), "wb") as target:
        source.seek(start)
        target.setparams((2, 2, 44100, length // 4, "NONE", "not compressed"))
        while length:
            block = source.read(min(length, 1 << 20))
            if not block:
                raise RuntimeError("Short read from provisional audio")
            target.writeframesraw(block)
            length -= len(block)


def replace_slice(image, start, length, wav):
    with wave.open(str(wav), "rb") as source, image.open("r+b") as target:
        if source.getparams()[:4] != (2, 2, 44100, length // 4):
            raise RuntimeError("Secure retry does not match CD audio layout")
        target.seek(start)
        while length:
            block = source.readframes(min(length // 4, 1 << 18))
            if not block:
                raise RuntimeError("Short secure reread")
            target.write(block)
            length -= len(block)


def _recheck_device(device, toc):
    if engine.PAUSE_READ.is_set():
        raise RuntimeError("Reading paused. Resume to retry this disc.")
    if engine.read_toc(device) != toc:
        raise RuntimeError("Disc changed during fast read. Please reinsert the original disc.")


def attempt(device, folder, job, targets, bitrate, publish):
    """Stage encodes while the drive reads. Only publish a complete, confirmed pressing."""
    toc, meta = job["toc"], job["metadata"]
    tracks = toc["tracks"]
    size = sum(t["sectors"] * 2352 for t in tracks)
    if job["files"] or job.get("rip_error") or any(folder.glob("*.partial.wav")):
        engine.say("Resuming with secure reads.")
        return False
    if not ctdb.layout(toc) or shutil.disk_usage(folder).free < 3 * size + 64 * 1024**2:
        engine.say("Using secure reads for this disc layout or available disk space.")
        return False
    engine.say("Checking the CUETools Database for this disc layout…")
    refs = ctdb.lookup(toc, engine.UA)
    if not refs:
        engine.say("No suitable CUETools reference. Using secure reads.")
        return False
    _recheck_device(device, toc)
    with tempfile.TemporaryDirectory(dir=folder, prefix=".fast-") as tmp:
        work = Path(tmp)
        image = work / "disc.pcm"
        timing = {}
        queued = {}
        slices = {}
        repaired = set()

        def encode(index, pos, length):
            wav = work / f"{index:02}.wav"
            slice_wav(image, pos, length, wav)
            result = engine.prepare_track(
                wav, work / targets[index].name, meta, index, job["format"], bitrate
            )
            wav.unlink()
            return result

        def begin(index, pos):
            engine.event(
                "track",
                number=index + 1,
                total=len(tracks),
                title=meta["tracks"][index]["title"],
                partial=str(image),
                expected=tracks[index]["sectors"] * 2352,
                start=pos,
            )

        def complete(index, pos, length, elapsed):
            timing[index] = elapsed
            slices[index] = pos, length
            queued[index] = pool.submit(encode, index, pos, length)
            rate = tracks[index]["sectors"] / 75 / max(elapsed, 0.001)
            engine.say(
                f"Track {index + 1:02} read in {elapsed:.2f}s ({rate:.1f}×), awaiting checks."
            )
            engine.event("encoding", number=index + 1)

        with ThreadPoolExecutor(max_workers=1, thread_name_prefix="fast-encode") as pool:
            try:
                seconds = read_image(device, toc, image, folder / "fast.rip.log", begin, complete)
            except (subprocess.CalledProcessError, RuntimeError) as exc:
                _recheck_device(device, toc)
                engine.say(f"Fast read failed ({exc}). Switching to secure reads.")
                return False
            engine.event("verifying")
            engine.say(f"Continuous read took {seconds:.2f}s. Checking the disc and track CRCs…")
            check = ctdb.assess(image, toc, refs)
            if check and check[2]:
                # The original encode must have stopped reading each slice before replacement.
                _recheck_device(device, toc)
                for index in sorted(check[2]):
                    queued[index].result()
                    pos, length = slices[index]
                    number = index + 1
                    wav = work / f"retry-{number}.wav"
                    engine.say(f"Securely rereading track {number}…")
                    engine.event(
                        "track",
                        number=number,
                        total=len(tracks),
                        title="Secure reread",
                        partial=str(wav),
                        expected=length,
                    )
                    started = time.monotonic()
                    engine.extract_track(device, toc, number, wav, folder / f"{number:02}.rip.log")
                    timing[index] += time.monotonic() - started
                    replace_slice(image, pos, length, wav)
                    wav.unlink()
                    repaired.add(index)
                    queued[index] = pool.submit(encode, index, pos, length)
                engine.event("verifying")
                check = ctdb.assess(image, toc, refs)
            if not check or check[2]:
                _recheck_device(device, toc)
                engine.say(
                    "No complete checksum match. Discarding provisional files and reading securely."
                )
                return False
            results = [queued[i].result() for i in range(len(tracks))]
        _recheck_device(device, toc)
        ref, offset, _ = check
        job["ctdb"] = {
            "crc32": f"{ref.disc:08x}",
            "confidence": ref.confidence,
            "offset_frames": offset,
            "burst_seconds": seconds,
            "secure_retries": [i + 1 for i in sorted(repaired)],
        }
        engine.say(
            f"CUETools disc and track checks matched at {offset:+d} frames (confidence {ref.confidence})."
        )
        for i, result in enumerate(results):
            publish(i, result, timing[i], "secure+ctdb" if i in repaired else "burst+ctdb")
        return True


def compare_secure(device, toc, root, seconds):
    """Compare drive time alone. WAV inspection stays outside the timer."""
    _recheck_device(device, toc)
    engine.say("Timing the normal secure reads on the same CD…")
    total = 0.0
    different = []
    with (root / "audio.pcm").open("rb") as image:
        for track in toc["tracks"]:
            number, frames = track["number"], track["sectors"] * 588
            wav = root / f"{number}.wav"
            engine.say(f"Secure read {number} of {len(toc['tracks'])}")
            start = time.monotonic()
            engine.extract_track(device, toc, number, wav, root / "log")
            total += time.monotonic() - start
            with wave.open(str(wav), "rb") as check:
                if check.getparams()[:4] != (2, 2, 44100, frames):
                    raise RuntimeError("Secure comparison returned an unexpected audio layout")
                equal = True
                while frames:
                    n = min(frames, 65536)
                    chunk = check.readframes(n)
                    if len(chunk) != n * 4:
                        raise RuntimeError("Secure comparison returned truncated audio")
                    equal &= chunk == image.read(n * 4)
                    frames -= n
                if not equal:
                    different.append(number)
            wav.unlink()
    _recheck_device(device, toc)
    engine.say(
        f"Secure {total:.2f}s / continuous {seconds:.2f}s = {total / seconds:.2f}× read speed ratio."
    )
    if different:
        engine.say(f"Audio differed on tracks {different}. Use secure mode for this CD.")
    else:
        engine.say(
            "Both reads produced identical audio. This test excludes encoding and online checks."
        )


def speed_test(device, compare=False):
    """Measure the drive without changing an archive, importing audio or using the network."""
    toc = engine.read_toc(device)
    if not ctdb.layout(toc):
        raise ValueError("Please use a standard audio CD for the speed test")
    tracks = toc["tracks"]
    duration = sum(t["sectors"] for t in tracks) / 75
    times = []
    with tempfile.TemporaryDirectory(prefix="cd-rip-speed-") as tmp:
        root = Path(tmp)
        extra = max(t["sectors"] for t in tracks) * 2352 if compare else 0
        if shutil.disk_usage(root).free < duration * 176400 + extra + 64 * 1024**2:
            raise RuntimeError("Insufficient temporary disk space")
        engine.say("Measuring a continuous read. No tracks are saved. The CD will stay inserted.")
        engine.run(["diskutil", "unmountDisk", device], capture_output=True, timeout=30)
        try:
            _recheck_device(device, toc)

            def report(i, pos, length, elapsed):
                times.append(elapsed)
                audio = length / 176400
                engine.say(
                    f"Track {i + 1:02}   {audio:.1f}s of audio   {elapsed:.2f}s   {audio / max(elapsed, 0.001):.1f}×"
                )

            seconds = read_image(
                device, toc, root / "audio.pcm", root / "log", lambda *_: None, report
            )
            engine.say(
                f"{duration / 60:.1f} min read in {seconds:.2f}s ({duration / seconds:.1f}×). "
                f"{sum(t <= 5 for t in times)} of {len(times)} tracks read in 5s or less. "
                f"At that average a 4-minute track takes {240 * seconds / duration:.1f}s to read. "
                "This excludes encoding, verification and import."
            )
            if compare:
                compare_secure(device, toc, root, seconds)
        finally:
            engine.run(["diskutil", "mountDisk", device], capture_output=True, timeout=30)
