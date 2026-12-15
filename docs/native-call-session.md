# Native Mac call sessions — issue #5

The intended first target is Apple's normal Mac calling flow: Phone / FaceTime, including calls relayed through an iPhone. WhatsApp, Teams and browser calls are outside this first implementation.

## Behavior

- Session starten explicitly arms observation; it does not immediately record. An already-active call candidate can start recording after two seconds of continuous evidence.
- Session beenden disables observation and finishes an automatically started recording, including if start/permissions are still pending. A separately started manual recording stays under manual control.
- Five seconds of continuously inactive native audio stops/saves the automatic recording and re-arms the session for the next call.
- Manual recording remains available. Manual stop suppresses automatic restart until a confirmed inactive interval precedes a new candidate.
- Session state is shared across windows and never persisted across app launches. Recording visibility, permission handling and the existing recording/transcription/storage pipeline remain in place.
- Errors stop the session instead of repeatedly trying to restart capture. Canceling observation does not cancel an in-flight recording save.

## Detection limits — must be verified with a real native call

CXCallObserver is explicitly unavailable for native macOS in the installed SDK; do not use private CallKit/TelephonyUtilities APIs or promise a universally reliable call-state event.

The implementation polls the public Core Audio process list and input/output IO flags every 500 ms. Phone and FaceTime app bundle identifiers are verified from their installed Info.plist files; Apple's TelephonyUtilities/avconferenced service identifiers are included for delegated audio. Their actual Core Audio attribution during a real call remains to be verified. Other apps and Ready2Record's own PID are excluded.

A native process with both input and output IO is a candidate. One-way IO or an incomplete snapshot is uncertain: no automatic start, and an existing recording continues. Sound volume is never measured; silence alone cannot stop a recording. Two directions of IO are **not proof of a connected call**: dialing, voice messages, some system call features, hold and device changes can differ by macOS version. No contacts, numbers, sound samples or conversation content are inspected by the detector.

Polling gaps of more than two seconds reset debounce evidence, so sleep/wake is not counted as continuous inactivity. No third-party call-app support is claimed.

## Verification

`bash Tools/run_call_session_selftest.sh` compiles the production state machine, classifier and view model with an injected fake recorder. It never opens a microphone. It checks initial active calls, start/end debounce, uncertain/muted states, manual suppression, successive calls, disabled sessions, native/other/self classification, startup/end races, start failure and manual recording fallback. XCTest wraps the same checks.

A read-only baseline on this Mac reported zero native telephony processes, a complete snapshot and inactive status. This establishes the idle path only.

Pending real acceptance:

1. Start a session, then place a normal call using Phone on the Mac. Verify recording begins and both tracks still work.
2. Begin a session during an ongoing call.
3. Test unanswered/canceled outgoing calls and answered/rejected incoming calls; document when audio IO becomes active relative to ringing/connection.
4. Mute, hold, pause speech, switch to/from AirPods and briefly interrupt the connection. Verify there is no false stop; if both IO flags disappear, the current heuristic may consider the call ended after five seconds.
5. Hang up. Verify save and return to waiting; place another call.
6. Manually stop during a call; verify no immediate restart. End the session while starting/finalizing, and exercise a second window.

Do not close issue #5 or describe native call recognition as proven until these hardware checks are available. Keep manual recording usable if the OS does not expose reliable native audio attribution.
