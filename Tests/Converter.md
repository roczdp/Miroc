# Format Converter

The Format Converter sidebar group contains Video, Audio and Image Format
Converter entries. Each entry opens its own searchable project library and
creates projects with one immutable media kind and one workspace. Projects open
in separate type-specific SwiftUI windows without media tabs. Each project keeps
its source, export settings, destination and latest result.

## Verify

```sh
Scripts/test-converter.sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild -project Miroc/Miroc.xcodeproj -scheme Miroc -configuration Debug \
-derivedDataPath /tmp/Miroc-Converter-Build CODE_SIGNING_ALLOWED=NO build
```

The smoke executable generates its own images, tones, portrait video, video with
audio and HLG 10-bit video. Tests cover JPEG/PNG/TIFF/HEIC/AVIF/WebP encoding and
redecode, EXIF and orientation, encoded preview, waveform generation, FLAC/ALAC/
AAC/WAV/AIFF/MP3/Ogg Opus, Unicode tags/artwork, resampling, channel conversion, gated
BS.1770 loudness, H.264/HEVC/ProRes/AV1, resizing, frame-rate conversion, portrait
orientation, A/V duration, 10-bit output, HDR signaling, SDR output, cooperative
pause/cancel, partial cleanup, source overwrite rejection, existing-output
replacement, project isolation/restore/rename/delete, missing source relocation,
and preserving the current source after a failed replacement.

Set `MIROC_KEEP_FIXTURES=1` to keep generated outputs. AV1 output is checked for
container dimensions/timing natively and was independently decoded with FFmpeg
(including 10-bit/HDR outputs). The development machine cannot decode even an
independently produced AV1 reference through AVFoundation. Native playback of
AV1 input therefore depends on the machine's decoder support; export uses the
bundled SVT encoder and does not require native AV1 encode/decode support.

## Storage and tasks

- Application Support / bundle ID / `ConversionProjectsV2/<UUID>/project.json`:
  version-2 snapshots, fixed media kind and source/output directory security
  bookmarks. The earlier multi-tab project storage is not read or migrated.
- Caches / bundle ID / `ConversionProjectsV2/<UUID>/audio-wave.json`: bounded
  waveform peaks; rebuildable from the source.
- Outputs are staged beside the destination as `.Miroc-<UUID>.<ext>`. Completion
  verifies output structure, then commits atomically. Failed/cancelled writes
  remove staging files. Overwriting an existing output requires UI confirmation.
- Close saves the project, pauses playback and cancels work. Delete awaits
  cancelled tasks before removing project/cache folders. Originals and exports
  are retained. Conversion itself is not resumed after process termination.

## Manual checks

- Open two projects, reopen an already-open project, rename, search, close and
  reopen; switch the three sidebar entries and verify category-specific lists,
  counts, search, creation, sources/settings and windows without media tabs.
- Import through the native picker and drag/drop; replace, cancel replacement,
  reject invalid files, relocate a missing source and choose a fresh source.
- Video: audio-enabled native player, seeking, fractional FPS, codecs/profiles,
  hardware required versus software, resolution, bitrate tiers, AAC/ALAC/no-audio.
- Audio: waveform seeking, zoom/pan, volume, pause/resume/cancel conversion,
  compression levels, metadata/artwork and normalization.
- Image: move comparison divider, shared zoom/pan, encoded preview refresh,
  camera EXIF, color conversion, metadata/profile switches, transparent images.
- Check Simplified Chinese/English, dark/light appearance, minimum/default sizes,
  and sandbox bookmarks after relaunch/removable-volume changes.

RAW uses CIRAWFilter and requires camera support from macOS. Actual CR3/NEF/ARW
camera files were not available for automated tests. Image exports currently
render to 8-bit SDR; HDR gain maps and full sensor RAW data are not retained.
Video tests verify 10-bit/HDR signaling and successful decoding; visual HDR tone
mapping and color accuracy still need representative footage and a HDR display.
Dolby Vision dynamic metadata is not copied. Loudness uses a sample-peak ceiling,
not a true-peak limiter. Metadata preservation maps supported common tags,
EXIF/TIFF/GPS/IPTC and artwork rather than every vendor/private metadata field.

Supplementary library build/signing details: `Scripts/Codecs/README.md`.

Video bitrate uses High / Medium (default) / Low / Same as source. Automatic tiers
scale with actual output dimensions, frame rate, codec and HDR/10-bit headroom;
the UI, file-size estimate and encoder share one conversion plan. Same as source
targets the source video track's average bitrate, independent of output size or
codec; actual encoded rate/quality can vary. It is disabled when the track rate
is unknown, and an existing selection falls back to Medium after replacing with
such a file. ProRes remains profile-controlled. Smoke checks cover policy
ordering/scaling, unknown/high source rates, preset persistence, estimate
consistency and real preset exports.

The Chinese project library, independent window, close/reopen
restoration, native file/folder pickers, comparison preview and image export
completion were also verified through the running app UI.

The split navigation was verified in the running Chinese UI: each of the three
entries shows only its own projects/count, creates the matching independent
window without media tabs, and has a corresponding File > Format Converter
creation command. Closing each window returns to its category library.
