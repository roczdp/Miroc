# Audiobook packaging

The deployment target remains the project's existing macOS 27.3 setting.
The app uses SwiftUI, AVAudioFile / AVAudioConverter and a bounded-memory MP4
chapter writer. No external encoder or FFmpeg runtime is required.

## Verification

Run from the repository root:

```sh
swiftc -parse-as-library \
  Miroc/Miroc/Features/Audiobook/AudiobookProject.swift \
  Miroc/Miroc/Features/Audiobook/M4BContainer.swift \
  Miroc/Miroc/Features/Audiobook/AudioPipeline.swift \
  Miroc/Miroc/Features/Audiobook/AudiobookModel.swift \
  Miroc/Miroc/Features/Audiobook/AudiobookProjectStore.swift \
  Tests/AudiobookSmokeTests.swift -o /tmp/Miroc-AudiobookSmokeTests
/tmp/Miroc-AudiobookSmokeTests
```

The tests generate short tone and silence fixtures, then check natural sorting,
content deduplication, invalid input, mixed rates/channels, silence detection,
windowed waveform reads, native AAC export, exact Unicode chapter titles and
boundaries, book tags, square cover copying and embedded artwork, metadata-only
updates preserving compressed media, preset invalidation, stereo resampling,
loudness processing, cancellation cleanup, JSON persistence, missing-source
folder relinking, waveform regeneration and deletion during active import.

Build the full app:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project Miroc/Miroc.xcodeproj -scheme Miroc \
  -configuration Debug -derivedDataPath /tmp/Miroc-Audiobook-Build \
  CODE_SIGNING_ALLOWED=NO build
```

## Storage

- Application Support / bundle ID / `AudiobookProjects/<UUID>/project.json`:
  versioned editing state, source bookmarks, chapters, project bookmarks, metadata,
  encoding settings and last export reference.
- The same project directory's `Assets/cover.jpg`: cropped cover copy.
- Caches / bundle ID / `AudiobookProjects/<UUID>`: 100 ms peak blocks per source;
  visible regions are aggregated into a bounded number of waveform columns.
- Export task directories contain encoded AAC only while needed. Output is staged
  beside the destination and replaced only after AVFoundation validates duration,
  chapter count, Unicode names and chapter starts. Cancellation removes staging.

Original audio stays in place. Source fingerprints are checked before a full
export. Deleting a project waits for its active work and deletes its support and
cache directories, while preserving original audio and exported audiobooks.

Metadata-only updates require a successful previous export and unchanged audio,
chapter titles/boundaries and encoding options. They work without original audio
if the previous exported file is still accessible. Existing media payloads and
their offsets stay unchanged; new metadata and a chapter track are appended.
Repeated metadata updates can therefore modestly grow the file.

## Manual checks

- Switch between GIF, audiobook and placeholder pages. New/open audiobook
  projects must have independent windows without the main sidebar.
- Import a folder, reorder by row handle, review anomalies, remove and undo.
- Select a chapter, edit a title, drag boundaries, split/merge and add a bookmark.
  Space must control playback only when a text editor does not have focus.
- Preview title cleaning and cover cropping before applying them.
- Select an export folder, package, inspect the result card, reopen the project
  and use Show last export. Existing output replacement requires confirmation.
- Open a representative long book in Apple Books, verify Chinese chapter names,
  chapter jumps, final chapter duration, speed controls and playback position.
- Repeat with a signed sandbox build, removable-volume inputs and folder grants.

Apple Books behavior and full-length-book performance still require device/UI
validation; automated tests validate the actual chapter track with AVFoundation.
Unsupported codecs are reported as source anomalies rather than silently skipped.
Normalization uses gated BS.1770 K-weighted integrated loudness with a sample-peak
ceiling; it does not claim true-peak limiting. Playback across input-file boundaries
uses successive AVPlayer items, while export is one continuous encoder stream.
