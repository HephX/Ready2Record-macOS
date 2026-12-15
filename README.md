# Ready2Record

Record your microphone and system audio together on macOS, capture a meeting window, and transcribe recordings locally with Whisper. Keep recordings, editable transcripts, and notes together in a folder you choose.

**macOS 14.2 or later** · [Build from source](#build-from-source) · [Changelog](CHANGELOG.md) · [AGPL v3](LICENSE)

English is the default interface language. To switch between English and German, open **Settings → General → Language**.

## Build from source

Install the Apple Command Line Tools and make sure you have an internet connection. In Terminal, run the following commands.

```sh
git clone https://github.com/HephX/Ready2Record-macOS.git
cd Ready2Record-macOS
./build.sh
open build/Ready2Record.app
```

The build produces an ad hoc signed app for local testing on the build Mac’s architecture. Apple Silicon has been tested. Intel builds still need separate verification. The build uses the included app icon and requires no image conversion.

To update a local checkout, run `git pull --ff-only`, quit the running app, then repeat the build and open commands.

## Record a conversation

Get everyone’s consent before recording. Grant microphone and system audio permissions when macOS prompts you. Video capture also requires screen recording permission.

| Mode | How it works |
| --- | --- |
| Manual audio | Start a recording from the bottom of the sidebar. Ready2Record saves your microphone and system audio together as an M4A file. |
| Meeting video | Open the arrow next to manual recording and choose video. If Ready2Record finds one Teams or Google Meet window, it starts immediately. Otherwise, choose a window. Stop recording or close the window to save an MP4. |
| Native calls | Start a session to monitor Phone or FaceTime audio activity. A red dot means monitoring is active. The recording status shows when capture actually begins. [Detection limits and tests](docs/native-call-session.md) |

**For browser meetings, use a dedicated window.** Switching tabs changes what appears in the video. The recording can include sound from other tabs in the same browser. Muting yourself in the meeting leaves Ready2Record’s microphone active.

You can cancel while waiting for audio. During capture, stop to save or cancel and confirm to discard. The session indicator stays still when Reduce Motion is enabled.

## Transcribe and take notes

1. Select a recording and choose the transcription action. The first time, confirm the Whisper model download from Hugging Face. Transcription starts automatically once setup finishes.
2. Follow progress in the transcript panel. The indicator reaches 100% once the transcript has been saved.
3. Use the pencil to edit, the circular arrow to transcribe again, or the copy button to copy the entire transcript, even when collapsed.

If you already have a transcript, choose the paste action, press **⌘V**, edit the text, and save. This works without a speech model. Cancel to discard the draft.

Write notes below the transcript and click the save icon. Unsaved drafts survive selection changes. Use the save icon’s context menu to discard changes. Notes and transcripts collapse independently. Pending note edits lock the recording’s location and file associations.

### What stays on your Mac

Speech recognition runs locally. The transcription helper never uploads your recordings. The app checks for updates through Sparkle. The optional [Close integration](docs/close-integration.md) queries CRM records to suggest filenames.

The app bundles Python 3.12 and its dependencies. Running the built app requires no separate Python installation or developer tools. Before every transcription, Ready2Record verifies the model and checks the runtime offline. Retry interrupted downloads to reuse verified files. Setup can also reuse matching files from the default Hugging Face cache after checksum verification. It leaves older virtual environments untouched.

Model and setup files live under `~/Library/Application Support/Ready2Record/` in `models/` and `transcription/`.

## Manage your library

New recordings appear in the inbox. Create nested folders in the sidebar. Folder counts distinguish direct recordings from totals including subfolders. Sort by name, longest duration, or newest first. The sort order persists across launches.

- **Find recordings.** Search by name and select individual days across months. Dots mark days with matching recordings in the current folder. Apply filters to the current window. Starting a new recording or switching storage locations resets search and filters.
- **Filter by duration.** The range starts at 10 seconds, with 10-second steps up to 2 minutes, 30-second steps up to 10 minutes, then one-minute steps. Both bounds are inclusive. The 20+ setting leaves the upper bound open. Move both handles all the way right for recordings over 20 minutes. Clear the duration filter to keep selected dates and include shorter recordings. With a duration filter active, files appear once their duration is known.
- **Select and move.** Enter selection mode to mark multiple rows or select all visible recordings. Outside this mode, selection stays single even with ⌘ or Shift. Drag a marked row to move the selection, or an unmarked row to move only that recording. Drop onto a folder or the inbox. You can also use the folder icon or context menu. Finishing selection mode keeps one recording selected.
- **Manage folders.** Right-click a custom folder to open it in Finder, rename it, or move it and its contents to the Trash after confirmation. The inbox and library root are protected.

Recordings, transcripts, and notes move and rename together. Conflicting filenames block the move. Moves are disabled during recording and transcription.

### Storage

The default root is `~/Music/Ready2Record/`. Choose a different root in Settings or restore the default at any time outside an active operation.

| Folder | Contents |
| --- | --- |
| `Audio/` | M4A and MP4 recordings |
| `Transcripts/` | UTF-8 transcripts with matching filenames and subfolders |
| `Notes/` | Optional UTF-8 notes |
| `.intermediate-recordings/` | Recovery files and timing diagnostics |

Existing libraries keep their legacy folder names where present (`Transkripte`, `Notizen`, and `.zwischenaufnahmen`). Switching roots recreates the folder structure, including empty folders. Existing files stay in place. Select the previous root to see them again.

If the saved location becomes unavailable or read-only, reconnect it or choose another location before recording. The app never silently switches destinations. Recording, model setup, and transcription temporarily lock the location.

### Automatically discard short recordings

This option is off by default. In recording and storage settings, choose a threshold from 5 seconds to 5 minutes in 5-second steps. The default is 15 seconds.

Only new recordings shorter than the threshold go to the macOS Trash. A recording exactly 15 seconds long stays in the library at the default setting. The rule uses the finished file’s duration and covers manual audio, automatic calls, and meeting video. If the duration is unknown or the Trash is unavailable, the app keeps the file and shows a warning.

## Troubleshooting

Enable extended diagnostics in Settings, reproduce the problem, then export the JSONL log. Logging is off by default. The preference persists across launches. Turning it off stops new entries immediately. Clear the logs separately to remove existing entries.

Ready2Record keeps up to two files of about 1 MB each in `~/Library/Logs/Ready2Record/`. They include timestamps, app and macOS versions, architecture, events, error codes, and source locations. They exclude recording names, full paths, audio, transcripts, notes, and raw transcription output. Logs are never uploaded automatically. Recovery timing files are managed separately.

## Development and testing

Set `R2R_RECORDINGS_DIR` to a temporary directory to isolate test recordings. This disables the location picker for that process and preserves the saved preference.

```sh
bash Tools/run_audio_selftest.sh
bash Tools/run_audio_drift_selftest.sh
bash Tools/run_call_session_selftest.sh
bash Tools/run_close_integration_selftest.sh
```

The audio self-test uses synthetic buffers to check PCM format, frame counts, timestamps, channel data after the input buffers are released, invalid layouts, and decoding both channels of a file written by TrackWriter. It cleans up temporary files and returns a nonzero status on failure. Run `swift test` with an XCTest-capable SDK for the full suite.

For a hardware check, record your voice alongside audio from another app, listen to the result, and start a second recording. This exercises the real process tap, permissions, and restart behavior. See [audio drift verification](docs/audio-drift-verification.md) for long-session tests.

The build runs `scripts/package-transcription.sh` to download a SHA-256-pinned standalone Python distribution and install binary wheels pinned in `transcriber/requirements.txt`. Missing wheels fail the build. Developers can run `setup_transcription.sh` after building to invoke the bundled helper.

The helper uses faster-whisper small on CPU with int8 quantization, a beam size of 5, and voice activity detection. To extend post-save behavior, see `Recorder.onRecordingSaved` in [Recorder.swift](Sources/Ready2Record/Recorder.swift).

## License and credits

Ready2Record is distributed under the [GNU Affero General Public License v3](LICENSE). The recording approach is derived from [QuickRecorder](https://github.com/lihaoyun6/QuickRecorder) by lihaoyun6. The transcription helper was adapted from [HephX/transcripter](https://github.com/HephX/transcripter). See the [third-party notices](transcriber/THIRD-PARTY-NOTICES.txt) for bundled transcription dependencies.
