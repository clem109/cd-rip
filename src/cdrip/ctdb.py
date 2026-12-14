"""Read-only CUETools Database lookup and offset-aware CD image checks.

CRC coverage follows the CTDB client (CUETools.AccurateRip/CDRepair.cs
and AccurateRip.cs). A comparison offset never moves saved audio.
"""

import http.client
import mmap
import re
import urllib.request
import xml.etree.ElementTree as ET
import zlib
from dataclasses import dataclass
from functools import lru_cache

STRIDE = 10 * 588  # stereo sample frames
SEARCH = 5 * 588 - 1
MAX_XML = 2_000_000
URL = "https://db.cue.tools/lookup2.php?version=3&ctdb=1&fuzzy=0&metadata=none&toc="


@dataclass(frozen=True)
class Reference:
    disc: int
    tracks: tuple[int, ...]
    confidence: int


def layout(toc):
    """Only accept contiguous audio starting at track 1, with explicit bounds."""
    tracks = toc["tracks"]
    if not 1 <= len(tracks) <= 99 or toc["first"] != 1 or toc["last"] != len(tracks):
        return None
    positions = [t["offset"] - 150 for t in tracks] + [toc["leadout"] - 150]
    if positions[0] < 0 or positions[-1] > 450_000:
        return None
    for i, track in enumerate(tracks):
        length = positions[i + 1] - positions[i]
        if track["number"] != i + 1 or length != track["sectors"] or length < 75:
            return None
    return ":".join(map(str, positions))


def parse(data, key):
    """Ignore fuzzy matches, incomplete references and single submissions."""
    if len(data) > MAX_XML or b"<!" in data or b"\x00" in data:
        return []
    count = key.count(":")
    refs = {}
    for entry in ET.fromstring(data).iter():
        if entry.tag.rsplit("}", 1)[-1] != "entry" or entry.get("toc") != key:
            continue
        if entry.get("stride") != str(STRIDE):
            continue
        strength = entry.get("confidence", "")
        if not re.fullmatch("[0-9]{1,9}", strength) or int(strength) < 2:
            continue
        hashes = [entry.get("crc32", ""), *entry.get("trackcrcs", "").split()]
        if len(hashes) != count + 1 or not all(re.fullmatch("[a-fA-F0-9]{1,8}", s) for s in hashes):
            continue
        disc, *tracks = [int(s, 16) for s in hashes]
        ref = Reference(disc, tuple(tracks), int(strength))
        refs[ref] = None
    return sorted(refs, key=lambda ref: -ref.confidence)[:32]


def lookup(toc, user_agent):
    key = layout(toc)
    if not key:
        return []
    req = urllib.request.Request(URL + key, headers={"User-Agent": user_agent})
    try:
        with urllib.request.urlopen(req, timeout=4) as response:
            if not response.geturl().startswith("https://db.cue.tools/"):
                return []
            return parse(response.read(MAX_XML + 1), key)
    except (OSError, ValueError, LookupError, http.client.HTTPException, ET.ParseError):
        return []


def windows(toc):
    """Return half-open byte ranges, omitting CTDB's unverified disc edges."""
    pos = [0]
    for track in toc["tracks"]:
        pos.append(pos[-1] + track["sectors"] * 2352)
    pos[0] += STRIDE * 4
    pos[-1] -= STRIDE * 4 + pos[-1] % (STRIDE * 4)
    return list(zip(pos, pos[1:]))


def _times(matrix, vector):
    value = 0
    while vector:
        bit = vector & -vector
        value ^= matrix[bit.bit_length() - 1]
        vector ^= bit
    return value


@lru_cache(maxsize=8)
def _shift(length):
    """Linear part of CRC32 concatenation, precomputed for a fixed window."""
    identity = tuple(1 << i for i in range(32))
    result = identity
    operator = (0xEDB88320, *identity[:-1])
    bits = length * 8
    while bits:
        if bits & 1:
            result = tuple(_times(operator, row) for row in result)
        operator = tuple(_times(operator, row) for row in operator)
        bits >>= 1
    return tuple(tuple(_times(result, x << bits) for x in range(256)) for bits in (0, 8, 16, 24))


def _offsets(pcm, start, end, wanted):
    """Scan once, then advance by a stereo sample using only the two edges."""
    a, b, c, d = _shift(end - start)
    left, right = start - SEARCH * 4, end - SEARCH * 4
    crc = zlib.crc32(pcm[left:right])
    for offset in range(-SEARCH, SEARCH + 1):
        if crc in wanted:
            yield offset, crc
        if offset == SEARCH:
            break
        gone = zlib.crc32(pcm[left : left + 4])
        crc = (
            zlib.crc32(pcm[right : right + 4], crc)
            ^ a[gone & 255]
            ^ b[(gone >> 8) & 255]
            ^ c[(gone >> 16) & 255]
            ^ d[gone >> 24]
        )
        left += 4
        right += 4


def _checksum(pcm, bounds, offset):
    left, right = bounds
    return zlib.crc32(pcm[left + offset * 4 : right + offset * 4])


def assess(image, toc, refs):
    """Return (reference, sample offset, suspect indices), or None.

    An empty set of suspects requires the whole image AND every track at
    the same alignment against the same submission. Partial matches are
    only hints for secure retries. They never authorise a track for export.
    """
    if not refs or not layout(toc):
        return None
    bounds = windows(toc)
    expected = sum(t["sectors"] * 2352 for t in toc["tracks"])
    if image.stat().st_size != expected:
        return None
    with image.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as buf:
        with memoryview(buf) as pcm:
            first, last = bounds[0][0], bounds[-1][1]
            for offset, crc in _offsets(pcm, first, last, {r.disc for r in refs}):
                matches = [r for r in refs if r.disc == crc]
                for ref in matches:
                    if all(
                        _checksum(pcm, b, offset) == ref.tracks[i] for i, b in enumerate(bounds)
                    ):
                        return ref, offset, set()
                # A disc-only hit (e.g. silence or an inconsistent record) is insufficient.
                return None

            # A damaged first track should not force us to reread an entire disc.
            # Limit the cost of searching repeated audio or ambiguous references.
            candidates = set()
            for i in dict.fromkeys((0, len(bounds) // 2, len(bounds) - 1)):
                wanted = {r.tracks[i] for r in refs}
                for offset, crc in _offsets(pcm, *bounds[i], wanted):
                    candidates.update((r, offset) for r in refs if r.tracks[i] == crc)
                    if len(candidates) > 4:
                        return None
            best = None
            for ref, offset in candidates:
                bad = {
                    i
                    for i, pair in enumerate(bounds)
                    if _checksum(pcm, pair, offset) != ref.tracks[i]
                }
                if not bad or len(bad) * 2 > len(bounds):
                    continue
                # An offset can move a failed checksum across a track boundary.
                neighbour = 1 if offset > 0 else -1
                if offset:
                    bad |= {i + neighbour for i in bad if 0 <= i + neighbour < len(bounds)}
                if len(bad) < len(bounds) and (best is None or len(bad) < len(best[2])):
                    best = ref, offset, bad
            return best
