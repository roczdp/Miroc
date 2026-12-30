# Video to GIF verification

From the repository root on macOS with the installed Swift toolchain:

```sh
swiftc -parse-as-library \
  Miroc/Miroc/Features/Projects/GIFProject.swift \
  Miroc/Miroc/Features/Projects/GIFProjectStore.swift \
  Miroc/Miroc/Features/VideoToGIF/VideoGIFService.swift \
  Miroc/Miroc/Features/VideoToGIF/VideoToGIFModel.swift \
  Tests/VideoGIFSmokeTests.swift \
  -o /tmp/Miroc-GIFSmokeTests
/tmp/Miroc-GIFSmokeTests
```

The executable generates its own two-second portrait video. It checks source FPS choices (including fractional and low FPS), bounded thumbnails, duplicate-frame removal, centisecond GIF timing against the shared preview timeline, frame boundary seeking, both playback modes, top-left crop coordinates using known pixel colors, scaling, GIF dimensions/frame counts/loop metadata, atomic replacement, invalid crop/range/media, frame limits, cancellation cleanup, rule selection and undo, and all three workflow stages.

The model checks specifically verify that importing stays in step 1, applying step 1 clears all work in steps 2/3, applying step 2 resets crop/scale/results, unapplied changes block export, failed replacements and cancelled extraction preserve previous work, and direct export writes the expected file.

Build the complete SwiftUI application with Xcode:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project Miroc/Miroc.xcodeproj -scheme Miroc \
  -configuration Debug -derivedDataPath /tmp/Miroc-ThreeStep-Build \
  CODE_SIGNING_ALLOWED=NO build
```

Generate a video for manual UI checks:

```sh
/tmp/Miroc-GIFSmokeTests --fixture /tmp/Miroc-portrait-test.mov
```

Manual checks:

- Import a video; verify silent playback, playhead capture, range validation, FPS choices and the 300-frame limit.
- Apply step 1; inspect Cover Flow using scrolling, arrow keys and the timeline. Browsing must not select a frame. Toggle the centered frame with Space or a click; check the bright selection border and selected-frame preview.
- Apply a rule, undo it, and adjust individual frames. Check both timing modes and the displayed GIF duration.
- Apply step 2; drag the crop interior, all four edges and corners, with and without aspect lock. Check numeric coordinates, scale, simulated output, exact GIF preview and export.
- Reapply each earlier step after making downstream edits; all later work must reset. Draft upstream changes must block export until applied.
- Replace a video through the picker and drag/drop; both require confirmation. Cancelling or opening invalid media must preserve the workspace.
- Switch the application language between English and Simplified Chinese and check the three step labels and controls.

Projects are automatically saved under the app's Application Support directory as `Projects/<UUID>/project.json`. This stores a versioned snapshot, security-scoped source bookmark, draft and applied decisions, and preview reference. Source videos remain in their original locations. Reproducible thumbnails and exact GIF previews are in the corresponding Caches directory; missing caches are rebuilt from the source. Deletion waits for cancelled work before removing both project directories and keeps exported GIFs and source videos.

The automated project checks cover two independent projects, JSON round trips, security-scoped references, automatic saving, draft versus applied settings, cached preview reuse, cache deletion and rebuilding, missing-source preservation and relocation, rename, and deletion during encoding.

Additional UI checks:

- The main window shows the project list; other tools remain placeholders. Create a project and verify that the editor opens in a separate window without the sidebar.
- Open two projects at once. Reopening an already-open project should focus its existing window.
- Edit, close, and reopen a project; quit and relaunch the app and repeat. Check the workflow stage, draft/applied selections, crop, scale, timing, and preview.
- Rename and search projects, then delete an open project. Verify its editor closes and its project/cache directories disappear.
- Remove the referenced source video, reopen, and use Locate video. A matching source should recover the saved work.

The fixture writer uses compatibility APIs; recent SDKs may emit deprecation warnings for those test-only calls.


## Export & size control

Run `Scripts/test-size-export.sh` for decimal MB / safety margin arithmetic, audio budget exhaustion, ordered and disabled fallbacks, real H.264 two-pass size verification, fast HEVC encoding, stereo AAC export, output dimensions/duration, source path and hard-link protection, cancellation before and during export, temporary-file cleanup, independent projects, autosave/reopen, rename, input validation, and project deletion.

The strict strategy performs a trial encode, measures its actual byte count, then re-encodes with a corrected bitrate. It verifies the effective byte limit before saving and permits up to two correction attempts when the encoder overshoots. Fast mode reports the actual final size and warns when it exceeds the requested limit. Both strategies export an SDR MP4 with AAC audio when the source has audio.

Manual checks: open **Edit & Adjust → Export & Size Control**, create a project, import a video (or a finished file exported by the editor), adjust the target and fallback options, select a folder, and start export. Check the project-name control, import replacement, actual size / Finder action, existing-file replacement, and cancel. Reopen the project and confirm its source, settings, destination and result are restored. Check both English and Simplified Chinese and window resizing down to its minimum size.
