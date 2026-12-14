"""Generated stereo PCM, normal encoders and a simulated optical drive. No network."""

import argparse
import hashlib
import random
import subprocess
import tempfile
import threading
import unittest
import wave
import zlib
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import Mock, patch

from cdrip import cli, ctdb, fast


def table(lengths=(75, 88, 92)):
    pos, rows = 150, []
    for i, size in enumerate(lengths):
        rows.append({"number": i + 1, "offset": pos, "sectors": size})
        pos += size
    return dict(first=1, last=len(rows), tracks=rows, leadout=pos, id="test-cd")


TOC = table()
TRACKS = [random.Random(i).randbytes(n * 2352) for i, n in enumerate((75, 88, 92))]
PCM = b"".join(TRACKS)


def reference(offset=0):
    # Independent ranges for a 255-sector album. The tail has 5 extra sectors.
    points = [10, 75, 163, 255 - 15]
    points = [n * 2352 + offset * 4 for n in points]
    crc = zlib.crc32(PCM[points[0] : points[-1]])
    tracks = tuple(zlib.crc32(PCM[a:b]) for a, b in zip(points, points[1:]))
    return ctdb.Reference(crc, tracks, 4)


def xml(key="0:75:163:255", confidence=4):
    ref = reference()
    tracks = " ".join(f"{value:08x}" for value in ref.tracks)
    return (
        f'<ctdb xmlns="http://db.cuetools.net/ns/mmd-1.0#"><entry confidence="{confidence}" '
        f'crc32="{ref.disc:08x}" stride="5880" toc="{key}" trackcrcs="{tracks}"/></ctdb>'
    ).encode()


class Checksums(unittest.TestCase):
    def test_exact_layout_and_trusted_records_only(self):
        key = ctdb.layout(TOC)
        self.assertEqual(key, "0:75:163:255")
        self.assertEqual(ctdb.parse(xml(), key), [reference()])
        for data in (
            xml(confidence=1),
            xml("0:75:164:255"),
            xml().replace(b"5880", b"1"),
            xml().replace(b"trackcrcs", b"invalid"),
            b"<!DOCTYPE ctdb>",
        ):
            self.assertEqual(ctdb.parse(data, key), [])

    def test_lookup_only_sends_layout_and_handles_failure(self):
        response = Mock()
        response.geturl.return_value = ctdb.URL + "0:75:163:255"
        response.read.return_value = xml()
        with patch.object(ctdb.urllib.request, "urlopen") as urlopen:
            urlopen.return_value.__enter__.return_value = response
            self.assertEqual(ctdb.lookup(TOC, "cd-test"), [reference()])
            req = urlopen.call_args.args[0]
            self.assertEqual(req.full_url, ctdb.URL + "0:75:163:255")
            self.assertIsNone(req.data)
            response.read.return_value = b"broken xml"
            self.assertFalse(ctdb.lookup(TOC, "cd-test"))
            urlopen.side_effect = TimeoutError()
            self.assertFalse(ctdb.lookup(TOC, "cd-test"))

    def test_rolling_matches_independent_crcs(self):
        with tempfile.TemporaryDirectory() as folder:
            image = Path(folder) / "disc"
            image.write_bytes(PCM)
            for offset in (-2939, -667, 0, 6, 2939):
                ref = reference(offset)
                self.assertEqual(ctdb.assess(image, TOC, [ref]), (ref, offset, set()))
            ref = reference()
            wrong = ctdb.Reference(ref.disc, tuple(reversed(ref.tracks)), 4)
            self.assertIsNone(ctdb.assess(image, TOC, [wrong]))
            self.assertIsNone(ctdb.assess(image, TOC, [reference(2940)]))
            image.write_bytes(PCM[:-4])
            self.assertIsNone(ctdb.assess(image, TOC, [ref]))

    def test_damage_at_boundary_covers_both_possible_tracks(self):
        with tempfile.TemporaryDirectory() as folder:
            image = Path(folder) / "disc"
            damaged = bytearray(PCM)
            damaged[len(TRACKS[0]) + 1] ^= 1
            image.write_bytes(damaged)
            self.assertEqual(ctdb.assess(image, TOC, [reference(6)])[2], {0, 1})
            self.assertEqual(ctdb.assess(image, TOC, [reference(-6)])[2], {0, 1})
            self.assertEqual(ctdb.assess(image, TOC, [reference()])[2], {1})

    def test_unsupported_layout_rejected(self):
        layout = table()
        layout["tracks"][1]["offset"] += 1
        for candidate in (layout, table((33,)), dict(TOC, first=2), dict(TOC, leadout=999)):
            self.assertIsNone(ctdb.layout(candidate))


class DriveSpeed(unittest.TestCase):
    def test_supported_maximum_is_unsigned_16_bit_on_raw_cd_device(self):
        with (
            patch.object(fast.sys, "platform", "darwin"),
            patch.object(fast.os, "open", return_value=123) as start,
            patch.object(fast.os, "close") as close,
            patch.object(
                fast.fcntl, "ioctl", side_effect=[bytes(2), (4224).to_bytes(2, "little")]
            ) as ioctl,
            patch.object(cli, "say") as say,
        ):
            fast.request_max_speed("/dev/disk12")
            self.assertEqual(start.call_args.args[0], "/dev/rdisk12")
            self.assertEqual(ioctl.call_args_list[0].args, (123, 0x80026463, bytes([255, 255])))
            self.assertEqual(ioctl.call_args_list[1].args, (123, 0x40026463, bytes(2)))
            close.assert_called_once_with(123)
            self.assertIn("4224 kB/s", say.call_args.args[0])

    def test_speed_request_rejection_does_not_block_read(self):
        with (
            patch.object(fast.sys, "platform", "darwin"),
            patch.object(fast.os, "open", return_value=123) as start,
            patch.object(fast.os, "close") as close,
            patch.object(fast.fcntl, "ioctl", side_effect=OSError("unsupported")),
            patch.object(cli, "say") as say,
        ):
            fast.request_max_speed("/dev/disk1s2")
            start.assert_not_called()
            fast.request_max_speed("/dev/disk5")
            close.assert_called_once_with(123)
            self.assertIn("automatic speed", say.call_args.args[0])


class Pipeline(unittest.TestCase):
    def setUp(self):
        ctx = ExitStack()
        self.addCleanup(ctx.close)
        self.max_speed = ctx.enter_context(patch.object(fast, "request_max_speed"))
        self.output = Path(ctx.enter_context(tempfile.TemporaryDirectory()))
        self.folder = self.output / TOC["id"]
        self.args = argparse.Namespace(
            output=self.output,
            release=None,
            no_music=True,
            no_eject=False,
            no_lyrics=True,
            fast=True,
            format="alac",
            aac_bitrate=256,
        )
        self.device = "/dev/disk5"
        self.burst = PCM
        self.secure = []
        self.operations = []
        self.commands = []
        meta = cli.unknown(TOC)
        meta.update(album="Test", release_id="test")
        ctx.enter_context(patch.object(cli, "audio_devices", return_value={self.device}))
        ctx.enter_context(patch.object(cli, "identify", return_value=meta))
        ctx.enter_context(
            patch.object(cli, "fetch_enrichment", return_value=(None, [None] * 3, []))
        )
        ctx.enter_context(patch.object(cli, "say"))
        ctx.enter_context(patch.object(cli, "PAUSE_READ", threading.Event()))
        self.toc = ctx.enter_context(patch.object(cli, "read_toc", return_value=TOC))
        self.lookup = ctx.enter_context(patch.object(ctdb, "lookup", return_value=[reference()]))
        self.read = ctx.enter_context(
            patch.object(cli, "monitored_read", side_effect=self.simulate)
        )
        ctx.enter_context(patch.object(cli, "extract_track", side_effect=self.retry))
        native = subprocess.run

        def run(command, **kwargs):
            if command[0] == "diskutil":
                self.operations.append(command[1])
                if command[1] == "eject":
                    self.assertTrue(cli.load_job(self.folder)["audio_complete"])
                return Mock()
            return native(command, **kwargs)

        ctx.enter_context(patch.object(subprocess, "run", side_effect=run))

    def simulate(self, cmd, image, size, progress, **kwargs):
        self.commands.append([str(x) for x in cmd])
        self.assertEqual(size, len(PCM))
        with image.open("wb", buffering=0) as out:
            for pos in range(0, len(self.burst), 32768):
                out.write(self.burst[pos : pos + 32768])
                progress(out.tell())
                if self.folder.exists():
                    self.assertFalse(cli.load_job(self.folder)["files"])
                    self.assertFalse(list(self.folder.glob("*.m4a")))

    def retry(self, device, toc, number, wav, log):
        self.secure.append(number)
        with wave.open(str(wav), "wb") as out:
            out.setparams((2, 2, 44100, 0, "NONE", "not compressed"))
            out.writeframes(TRACKS[number - 1])

    def process(self):
        cli.process_disc(self.device, self.args)
        job = cli.load_job(self.folder)
        self.assertTrue(job["audio_complete"])
        self.assertEqual(len(job["files"]), 3)
        self.assertFalse(list(self.folder.glob(".fast-*")))
        self.assertEqual(self.operations, ["unmountDisk", "eject"])
        for entry, pcm in zip(job["files"], TRACKS):
            file = self.folder / entry["name"]
            self.assertEqual(entry["sha256"], cli.digest(file))
            self.assertEqual(
                cli.pcm_hash(file).decode().strip(), "SHA256=" + hashlib.sha256(pcm).hexdigest()
            )
        return job

    def test_one_bounded_pass_overlaps_encoding(self):
        started = threading.Event()
        original = cli.prepare_track

        def encode(*args):
            started.set()
            return original(*args)

        def simulate(cmd, image, size, progress, **kwargs):
            self.commands.append(cmd)
            with image.open("wb", buffering=0) as out:
                out.write(TRACKS[0])
                progress(out.tell())
                self.assertTrue(started.wait(2))
                out.write(TRACKS[1] + TRACKS[2])
                # Process exits before last poll. The final size must still be consumed.

        self.read.side_effect = simulate
        with patch.object(cli, "prepare_track", side_effect=encode):
            job = self.process()
        self.assertEqual(len(self.commands), 1)
        self.max_speed.assert_called_once_with(self.device)
        self.assertEqual(self.commands[0][-2], "1[.0]-3[.91]")
        self.assertIn("-Z", self.commands[0])
        self.assertIn("-r", self.commands[0])
        self.assertFalse(self.secure)
        self.assertEqual(job["ctdb"]["confidence"], 4)
        self.assertEqual([e["read_method"] for e in job["files"]], ["burst+ctdb"] * 3)

    def test_isolated_corruption_only_rereads_affected_track_and_reencodes(self):
        self.burst = bytearray(PCM)
        self.burst[len(TRACKS[0]) + 1024] ^= 8
        job = self.process()
        self.assertEqual(self.secure, [2])
        self.assertEqual(job["ctdb"]["secure_retries"], [2])
        self.assertEqual(job["files"][1]["read_method"], "secure+ctdb")

    def test_no_reference_skips_fast_read(self):
        self.lookup.return_value = []
        job = self.process()
        self.assertNotIn("ctdb", job)
        self.read.assert_not_called()
        self.assertEqual(self.secure, [1, 2, 3])

    def test_completely_different_audio_falls_back(self):
        self.burst = random.Random(90).randbytes(len(PCM))
        self.assertNotIn("ctdb", self.process())
        self.assertEqual(self.secure, [1, 2, 3])

    def test_short_and_overlong_audio_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            for self.burst in (PCM[:-4], PCM + b"xxxx"):
                with self.assertRaisesRegex(RuntimeError, "wrong amount"):
                    fast.read_image(
                        self.device, TOC, Path(temp) / "image", Path(temp) / "log", Mock(), Mock()
                    )

    def test_pause_preserves_archive_and_remounts(self):
        def pause(*args, **kwargs):
            cli.PAUSE_READ.set()
            raise RuntimeError("Reading paused")

        self.read.side_effect = pause
        with self.assertRaisesRegex(RuntimeError, "paused"):
            cli.process_disc(self.device, self.args)
        self.assertEqual(self.operations, ["unmountDisk", "mountDisk"])
        self.assertFalse(self.secure)
        self.assertFalse(cli.load_job(self.folder)["files"])

    def test_encoder_failure_never_ejects_or_publishes(self):
        with patch.object(cli, "prepare_track", side_effect=RuntimeError("encode failed")):
            with self.assertRaisesRegex(RuntimeError, "encode failed"):
                cli.process_disc(self.device, self.args)
        self.assertEqual(self.operations, ["unmountDisk", "mountDisk"])
        self.assertFalse(cli.load_job(self.folder)["files"])
        self.assertFalse(list(self.folder.glob("*.m4a")))

    def test_changed_disc_stops_before_fallback(self):
        self.toc.side_effect = [TOC, TOC, TOC, dict(TOC, id="different")]
        self.read.side_effect = subprocess.CalledProcessError(1, ["cd-paranoia"])
        with self.assertRaisesRegex(RuntimeError, "Disc changed"):
            cli.process_disc(self.device, self.args)
        self.assertFalse(self.secure)
        self.assertEqual(self.operations, ["unmountDisk", "mountDisk"])

    def test_speed_test_offline_and_remounts(self):
        fast.speed_test(self.device)
        self.assertEqual(self.operations, ["unmountDisk", "mountDisk"])
        self.lookup.assert_not_called()
        self.assertFalse(self.folder.exists())
        self.assertFalse(Path(self.commands[0][-1]).exists())
        self.assertIn("of 3 tracks", cli.say.call_args.args[0])

    def test_compare_identical(self):
        fast.speed_test(self.device, compare=True)
        self.assertEqual(self.secure, [1, 2, 3])
        self.assertIn("identical audio", cli.say.call_args.args[0])
        self.assertIn("read speed ratio", cli.say.call_args_list[-2].args[0])
        self.assertEqual(self.operations, ["unmountDisk", "mountDisk"])
        self.lookup.assert_not_called()

    def test_compare_detects_each_bad_track(self):
        self.burst = bytearray(PCM)
        self.burst[0] ^= 1
        self.burst[-1] ^= 1
        fast.speed_test(self.device, compare=True)
        self.assertIn("[1, 3]", cli.say.call_args.args[0])
        self.assertFalse(self.folder.exists())

    def test_rip_and_watch_defaults_and_secure_override(self):
        for command in ("rip", "watch"):
            for extra, expected in (([], True), (["--fast"], True), (["--secure"], False)):
                with (
                    patch.object(cli.sys, "argv", ["cd-rip", command, *extra]),
                    patch.object(cli, "STATE_DIR", self.output),
                    patch.object(cli, "check_dependencies"),
                    patch.object(cli, "watch" if command == "watch" else "process_disc") as invoked,
                ):
                    cli.main()
                    self.assertIs(invoked.call_args.args[-1].fast, expected)

    def test_secure_skips_fast_lookup(self):
        self.args.fast = False
        self.process()
        self.lookup.assert_not_called()
        self.read.assert_not_called()
        self.assertEqual(self.secure, [1, 2, 3])
