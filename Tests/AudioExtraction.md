# Audio extraction verification

Run `bash Scripts/test-audio-extraction.sh` on macOS. The test creates two synthetic audio streams locally; no downloaded media is used.

The checks cover all source audio tracks and their metadata, stereo waveform generation and cache reuse, stream-copy codec preservation and range duration, separate files for selected tracks, PCM passthrough in an audio-only MOV, WAV fades and sample-accurate cropping, resampling and channel conversion, EBU R128 loudness within 0.5 LU of -23 LUFS, automatic AAC encoding for processed stream copy, processed preview, ALAC and bundled MP3 encoding, output replacement, source-file protection, cancellation, invalid settings, and independent project autosave/rename/reopen/relocation/deletion.

Manual checks:

- Open Edit & Adjust → Audio Extraction. Create a project and confirm its separate window has the same project rename control as Finished Video Editing.
- Import media or drop it into the window. Check the source filename, Info metadata, every audio track, and the real waveform. A failed replacement should preserve existing work.
- Drag both yellow handles, edit In/Out in seconds to three decimal places, click or drag the blue playhead, and zoom the waveform. Check the selected duration, step controls, looping, monitor volume and live level meter.
- Select multiple tracks and use their speaker buttons to audition them individually. Export should produce a separate numbered file for every selected track.
- Enable fades, adjust their duration/curve, and normalize. Listen to the processed preview. Stream Copy should indicate AAC encoding and unlock quality controls; disabling processing restores the selected copy mode.
- Try copy, AAC, ALAC, MP3 and WAV. Copy preserves the source sample rate/channels and locks quality settings. Non-M4A-compatible codecs use an audio-only MOV container; unsupported passthrough reports an error with transcoding choices.
- Choose an output folder and filename, export, and reveal the result in Finder. Existing output requires replacement confirmation. Close/reopen and relaunch to verify source, selected tracks, trim, processing, output destination and project name.
- Open Settings from the toolbar. Check the default output folder, default format and filename suffix on the next media import. Verify English and Simplified Chinese, light/dark appearance, and the minimum window size.

Project JSON and security-scoped media/output bookmarks are saved in Application Support under `AudioExtractionProjects/<UUID>`. Waveforms and temporary media live in the corresponding Caches directory. Processed preview files are removed when replaced or when the project window closes. Deletion cancels work before removing project and cache directories and keeps source media and exported audio.

Stream-copy edits retain encoded packets, so boundaries follow source codec packet timing. Re-encoding is used for decoded sample-accurate output and audio processing. The size shown for lossless compression and stream copy is an estimate.
