# Audio drift verification

## Confirmed code defects and scope

The previous microphone normalizer built PTS from the number of produced samples, only catching positive differences above 20 ms. A regression test running the original `origin/main` normalizer fails at buffer 1 with a source rate ratio of 0.9998: the actual source timestamp is replaced. This proves loss of timing information, not the hardware-specific root cause of the user's original call.

AVCapture output timestamps are on `AVCaptureSession.synchronizationClock` (documented in Apple's SDK header), whereas the process tap uses host time. Microphone PTS and end PTS are now converted to host time. The normalizer preserves source PTS instead of inventing a sample-count clock.

Both writers encode zero-based, contiguous PCM and separately retain its mapping to host time. The final mix uses each source's own mapping in approximately ten-second pieces, preserving start offsets and real gaps. It does not equalize the two file durations. Changes above ±2% are rejected and leave recovery files; smaller changes use high-quality AVAudioConverter resampling into a bounded, streaming PCM mix, followed by AAC encoding. Filter context from neighboring continuous segments avoids artificial boundaries; no context is borrowed across a real gap. Nominal duration extrapolation is limited to the final input buffer of each uninterrupted segment. Within each piece the mapping assumes approximately linear drift; sudden clock resets fail explicitly.

Backpressure now retains owned buffers in order, retries asynchronously, and drains before finalization. Limits: 16 MiB or 2,048 queued buffers per source; two seconds without writer progress. A limit/stall fails explicitly, counts the unwritten buffers and retains recovery files. No busy waiting in capture callbacks.

## Automated evidence (Apple Silicon, 2026-10-12)

- `bash Tools/run_audio_selftest.sh`: source-clock preservation, 1→3→1 channels, sample-rate changes, PCM layout/ownership, actual AAC writing/decoding. The previous OSStatus -39 test failure was a fixture reading beyond AVAudioFile.length; the test now reads only remaining frames.
- `bash Tools/run_audio_drift_selftest.sh`: 5/30/60-minute simulated timelines at -200/0/+200 ppm, dropped-source gaps, invalid clock resets, temporary/permanent backpressure, memory limit, concurrent finish, short two-source mix with 44.1/48-kHz inputs and independent clocks/start offsets/gap, continuous tone across segment boundaries, and actual normalizer→AAC writer→mix→AAC decoder marker checks.
- At 60 simulated minutes, ±200 ppm corresponds to ±720 ms of uncorrected drift. Mapped endpoint residual < 0.000001 s. This is a timeline simulation, not a 60-minute hardware recording.
- Actual 30-second encoded/exported signals at ratios 0.998, 1 and 1.002: markers near 1 and 28 seconds differ from their expected host positions by at most one 48-kHz sample after decoding (acceptance bound 8 ms); decoded duration within 25 ms. These accelerated tests exercise both compression and expansion.
- A continuous 997-Hz tone spanning segment boundaries has decoded RMS error 0.0013–0.0023 against the expected waveform (amplitude 0.25).
- XCTest wrappers are included; local Command Line Tools lack XCTest, so the standalone runners execute the same checks.

The final exporter avoids AVAssetExportSession time-scaled multi-track compositions: repeated testing reproduced a stalled Core Media mixer on this Mac. Direct PCM resampling/mixing completed the same cases; cancellation propagates to the background worker and leaves raw recovery tracks intact.

## Real-call acceptance — pending

User will test with headphones/AirPods. Issue #10 must remain open until hardware evidence supports its acceptance criteria. No microphone or personal calls were recorded by the automated tests.

1. Launch the newly built app, choose the intended input/output devices, and make a controlled test call.
2. Record a 5-minute control, then 30 and 60 minutes. Include identifiable, short speech or agreed sound markers from both parties near the start and end. A shared reference signal is preferable to conversational response latency when measuring drift.
3. Note Mac/macOS, devices, call app, call duration, format/device changes and any interruption. Repeat with internal microphone/speaker when available; include an AirPods profile/format change if reproducible.
4. Compare the change in relative timing between start and end. Record actual measured milliseconds and the measurement method; do not infer synchronization from equal file durations.
5. Preserve the associated timing JSON from `<selected root>/.intermediate-recordings/Diagnostics/` (legacy libraries may use `.zwischenaufnahmen/Diagnostics/`). Finder's “Go to Folder” accepts this path. Files are named with recording start date and session UUID and contain timing/counts only, no recorded audio or transcript. Rename of an audio file does not rename these diagnostic files.
6. On failure, the per-source M4A files, `timing.json` and `diagnostics.json` remain in the session's recovery directory. The raw M4A files now contain contiguous PCM; consult diagnostic segments to reconstruct gaps and clock drift.

| Device setup | 5 min | 30 min | 60 min | Start/end offset measurements |
| --- | --- | --- | --- | --- |
| Headphones/AirPods | pending | pending | pending | pending |
| Internal microphone/speaker | pending | pending | pending | pending |

Timing diagnostics include accepted samples/buffers, PCM duration, first/last/end host PTS, normalized sample rate, source format-change count, source discontinuities, writer not-ready observations and dropped buffers. The `notReadyCount` counts retry observations, not unique lost buffers. Successful backpressure recovery must have zero dropped buffers.
