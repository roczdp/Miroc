# Finished video editor verification

Run on macOS from the repository root:

```sh
bash Scripts/test-video-editor.sh
```

The smoke executable generates its own portrait video and audio test signal. It checks bounded real thumbnails and waveform data, orientation and even-pixel crop coordinates, trim and speed duration, decoded +6 dB audio gain, mute/replacement/mixed tracks, SRT validation and retiming, Unicode subtitle embedding, actual burned subtitle pixels, source protection, and cancellation cleanup. A private test directory with write permission disabled verifies that a writable selected file can be overwritten without creating sibling files. Read-only file checks cover preserving existing output, keeping the completed video in the app cache, retrying with the cached result, cleaning staging files, and opening projects from the previous folder-grant implementation. Project checks cover independent projects, automatic saving, bookmarks, rename, reopening, missing-source recovery, failed import preservation, and deletion without removing original media.

Build the complete application:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project Miroc/Miroc.xcodeproj -scheme Miroc \
  -configuration Debug -derivedDataPath /tmp/Miroc-VideoEdit-Build \
  CODE_SIGNING_ALLOWED=NO build
```

Manual checks:

- Open **Edit & Adjust → Finished Video Editing**. Create and reopen projects in separate windows; rename and search from the library.
- In the editor, click the pencil button beside the project title to rename it. The dialog should start with the current project name, reject an empty or whitespace-only name, and leave the name unchanged on Cancel. Saving should update the window title and library immediately and persist after reopening.
- Compare the editor with the reference layout: compact import/zoom/aspect toolbar, central canvas, transport above the timeline, four scrolling inspector sections, and a fixed bottom-right area with output destination, filename, estimate, and a full-width Export button. There should be no Export button in the toolbar. Colors should follow the other project pages; there are no task tabs.
- Import or drop a video, seek and step through frames, play/loop, and change canvas/timeline zoom. Drag both yellow trim handles in both directions, including after zooming and horizontally scrolling. Each handle should keep its initial grab point under the pointer without moving the other endpoint. Pause mid-drag for longer than 160 ms: the player should remain stable, with one preview rebuild after release. Verify the finished duration. Click **Duration** to enter precise trim times.
- Drag the crop interior, edges, and corners; switch between free and locked aspect ratios, then reset to the full frame through the aspect menu.
- Change speed and pitch preservation, listen to gain/mute, and add replacement audio with or without mixing the original track. Added audio starts at output time zero and retains its original speed.
- Import or edit SRT text, check the canvas overlay, font/size/alignment, and export with both burned and switchable subtitles. Subtitle times use source time and are clipped and retimed for export.
- Close/reopen the project and relaunch the app to check restored settings and playhead. Rename/move the original media and verify recovery through its bookmark or **Locate video**.
- Switch between English and Simplified Chinese and inspect labels and compact controls.
- Use **Browse…** under **Output Destination** to select the output file without starting export. Edit the filename and check that the MP4 extension is retained. The selected location and name should survive closing and reopening the project. The bottom-right **Export** button (or Command-Return) should use the selected file, ask before replacing an existing file, and open a save panel if a new filename needs access. Invalid empty names or names containing slashes/colons must disable Export. At the minimum window height, destination settings and Export should stay visible while adjustments scroll.
- In a sandbox-signed build, export a new file to Downloads and overwrite an existing selected file without a folder grant. Encoding and subtitle files must remain under the project app cache; the destination folder should contain only the selected output. If saving fails, **Choose file and retry…** should open a save panel with the original name/location. With unchanged edits, saving retries reuse the finished video. Canceling the dialog keeps editing available. Unsigned smoke tests check file permissions and recovery logic; the signed app is still needed to verify macOS sandbox consent.

Projects are saved under `Application Support/<bundle identifier>/VideoEditProjects/<UUID>/project.json`. Source and audio files stay in their original locations; projects retain security-scoped references and a copy of the SRT text. Export completes encoding, subtitle processing, and validation in the project cache, then streams the finished file to the selected destination. Overwriting first backs up the previous bytes in the app cache and restores them on a reported write failure; it is not atomic across a process crash or power loss. The exporter refuses to overwrite source media. Successful exports and project closure remove pending export cache files; if rollback itself fails, the recovery backup is retained in the cache at the path shown in the error. Deleting a project keeps original media and exported files.

The output size card is an estimate against an 80 MB reference; it does not enforce a file size limit. Export currently uses standard quality, caps the output frame rate at 60 fps, and burns subtitles in a second encoding pass. Switchable subtitle appearance depends on the playback app.
