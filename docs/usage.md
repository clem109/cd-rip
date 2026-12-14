# Usage

## Output formats

Use `--format alac|aac|flac|wav` with `rip` or `watch`. ALAC is the default.
For AAC, choose `--aac-bitrate 128|192|256|320` (default 256).
FLAC never imports into Music. WAV carries ID3 tags, whose support varies by player.
Lossless formats undergo PCM identity checks; AAC uses decode and duration validation.
Different codecs and AAC bitrates use separate archive directories.

## Ripping performance

### Measure your drive

Insert a clean audio CD. Stop the watcher and close other ripping apps. Run
`.venv/bin/cd-rip speed-test` from a configured checkout. The command reads one
temporarily unmounted disc into a temporary raw audio file, then removes the
file and requests a remount. There are no metadata lookups, imports or archive
writes. Allow roughly 900 MB free for a long disc.

For a direct comparison, run `.venv/bin/cd-rip speed-test --compare`. This
times a continuous pass and the original per-track secure reads of the same
disc. It compares all audio bytes and prints secure seconds divided by
continuous seconds. The result measures extraction only. The second pass
may benefit from a warm drive or its cache. Neither pass writes to the archive.

Fast read and the speed test ask macOS for the maximum CD speed the hardware
supports. Some drives or USB adapters ignore or reject that request. The log
shows whether the request succeeded and the reported rate if available.
The actual audio throughput is measured separately. Secure reads keep their
normal drive settings.

The speed test reports time per track and average extraction rate. It counts
spin-up for the first track. Timing comes from file growth sampled every 25 ms,
so compare album totals as well as individual songs. At a sustained 36×, three
minutes of audio take five seconds to read. At 48×, four minutes take five seconds.
Encoding, verification, metadata, physical ejection and Music import take extra time.
To compare actual rips, use the same CD and format with separate empty output
directories and `--no-music`. Compare time to ejection in the activity log and
`last_session_to_verified_seconds` in each job. Do not sum the overlapping read
and encode times. A resumed session only measures that session.

### Secure reading

Disable Fast read in Settings or pass `--secure` to skip the CUETools lookup.
The drive reads one track at a time with cd-paranoia error correction while a
worker encodes and checks the last track. Each verified track becomes playable
and resumable immediately. Artwork and lyrics load in parallel. This remains a
good option for damaged, unusual or irreplaceable discs.

### Fast read (default, experimental)

New albums use **Fast read** by default in the Mac app and with `rip` or
`watch`. This sends the disc layout to the CUETools Database. The reader
uses only exact layouts with a full set of checksums and confidence of at least
two. If unavailable, it uses the normal secure reader. Fresh fast reads need
roughly three times the size of the uncompressed audio free.

On a matchable CD, one cd-paranoia process reads the bounded audio range with
its reread and correction pass disabled. Completed regions are encoded and
checked in the background. All output stays provisional until the full disc
and every track checksum match one reference at a common sample offset.
The search covers ±2,939 stereo frames and never shifts the saved files.
If a few checks fail, the reader can retry those tracks securely, including an
adjacent track where an offset crosses a boundary. It then repeats the complete
check. If no match is possible it discards the provisional files and starts a
secure rip. This can be slower than secure mode alone.

[CTDB](https://cue.tools/wiki/CUETools_Database) coverage excludes small regions
at the beginning and end of the disc. The checksum window starts ten sectors in
and ends ten sectors plus the remaining partial ten-sector block before the end,
adjusted by the comparison offset. CRCs cannot rule out all errors. CD Rip does
not download repair data, alter audio from the database or submit rips.
The existing codec checks still apply. The application ejects only after all
files have been checked and recorded. `job.json` records the read method, track
timings and, for a successful fast rip, the CTDB comparison details.

Pause before the fast pass is confirmed discards provisional data. Resume uses
secure reading and preserves already archived tracks. A failed secure read
still stops the rip. This feature needs real Mac drive testing before release.

## Storage

The default archive is `~/Music/CD Rip/<disc-id>/`. Each folder contains ALAC tracks,
embedded tags, cover art, available lyrics, extraction logs, and `job.json` for resuming.

Set `CD_RIP_OUTPUT` or pass `--output` to use another archive. Pass the same output
directory to `status`. Set `CD_RIP_STATE_DIR` to override the process-lock directory,
normally `~/Library/Application Support/cd-rip/`.

The local `./cd-rip` development launcher preserves an existing `library/` directory.
The installed `cd-rip` command uses the default archive unless overridden.

## Identification and missing metadata

MusicBrainz identifies CDs by disc layout. Multiple editions prompt for a choice.
The Mac app recommends the most complete locally plausible match and selects it after a
10-second countdown. Choose another edition or pause the countdown when the packaging differs.
If the initial lookup fails, audio extraction continues and identification is retried
before tagging and Music import. If it still fails, the app shows Needs attention and
keeps the audio safely archived; Music import waits for identification.

```sh
cd-rip retry-metadata '/path/to/album'
cd-rip retry-metadata '/path/to/album' --release MUSICBRAINZ_RELEASE_UUID
cd-rip import-music '/path/to/album'
```

Use the UUID from a MusicBrainz **release** URL, not a release-group URL.
These commands do not need the disc. For manual artwork, put a JPEG named `cover.jpg`
in the album folder before retrying. Existing cached artwork and lyrics are preserved;
move them aside before switching to a different edition if they are incorrect.

Metadata comes from [MusicBrainz](https://musicbrainz.org/), artwork from the
[Cover Art Archive](https://coverartarchive.org/), and lyrics from [LRCLIB](https://lrclib.net/).
Lookups send disc IDs and track metadata to these services; audio stays local.
Plain lyrics are embedded; timed lyrics are saved as `.lrc` files.

## Music import

macOS may ask permission for Terminal to control Music. Music's copy-files setting
determines whether it copies the imported tracks or references the archive.
Later tag changes do not update separate copies already imported into Music.
No cloud upload or Sync Library settings are changed.

An interrupted import is marked uncertain to avoid duplicates. Check Music before retrying:

```sh
cd-rip import-music '/path/to/album' --retry-uncertain
```

Only use this flag if the uncertain track was not added. Completed imports are skipped.
Duplicate detection covers this tool's jobs, not previous Music imports.

## Read failures

If the drive reports busy when opening a track, the app checks that the same disc is
inserted, requests a normal unmount, and retries at most twice. It never force-unmounts
another app or disables secure reading. If the drive remains busy, stop CD playback or
importing in other apps, then choose **Resume Rip**.

Uncorrectable reads stop extraction and leave the disc inserted. Saved tracks and logs remain.
Use **Pause Rip** to stop the current read, then **Resume Rip** to retry the unfinished
track without rereading completed tracks. The CLI equivalent is `cd-rip rip`.
Reads stop if no audio is written for two minutes or output exceeds the expected track
length. Exact audio boundaries prevent enhanced CDs' extra sessions being read as music.
Failed partial WAVs are retained with a `.failed-…wav` name when retrying.
Clean/reinsert the disc if a read error persists. If a crash leaves an unrecorded
`.m4a`, move it aside before retrying; the tool refuses to overwrite it.

Use `--no-eject` to keep a completed CD inserted, or `--device /dev/diskN` with `rip`
to select a drive. Only mounted audio CDs are accepted.

Watch mode ignores a CD that was already inserted when the watcher started. In the Mac app,
choose **Scan for CD** to process the currently inserted disc without restarting the watcher.
For an incomplete album, **Resume Rip** replaces the scan control.
CD detection uses `diskutil` device metadata and does not inspect the mounted CD filesystem.

## Limits

The initial hardware test covered a standard nine-track audio CD on a USB optical drive,
including ALAC conversion, artwork, lyrics, eject, and Music import.
Mixed-mode discs, hidden tracks, pre-emphasis, unusual gaps, and drive-offset correction
are not validated. PCM equality confirms lossless encoding, not an independent reference rip.
