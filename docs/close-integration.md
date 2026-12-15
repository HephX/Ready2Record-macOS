# Name recordings with Close CRM data

Ready2Record can use the lead and contact associated with an outgoing call to name the recording. A typical filename is `Example Company – Alex Example – 2026-10-21 14-30-00.m4a`.

## Connect your account

1. In Close, open **Settings → Developer → API Keys** and create a key for the same user who makes calls in the browser.
2. In Ready2Record, open **Settings → Close**, enter the key, and connect.
3. Configure Close to log external calls using another calling app. Start a manual recording or arm a native call session separately. The integration only handles naming.

You can disable or remove the connection in Settings.

## How matching works

Ready2Record checks outgoing external call activities for the connected user twice, five seconds apart. It looks for activity from 90 seconds before recording started through five seconds afterward. Activity and creation timestamps must be within 15 seconds of each other.

A unique contact ID takes priority. Otherwise, Ready2Record looks for a unique international phone number. It never guesses from local numbers or picks the first contact by default.

When the lead is known but the contact is ambiguous, the app saves the file with the lead and timestamp, then offers a choice of named contacts. Choosing a contact renames the recording, transcript, and note together. You can keep the lead and timestamp instead. The prompt lasts only for the current app session. Quitting preserves the recording.

## Limitations

Timing is a heuristic. A single unrelated activity in the same time window can match. Delayed answers, late logging, and other call routes can cause missed matches. Multiple candidate activities, missing lead names, and network errors leave the timestamp-based filename in place. A short recording may wait for pending queries after capture ends.

Ready2Record keeps a bounded list of recently matched call IDs to avoid reusing an activity. It never automatically renames older recordings.

## Data and security

The API key is stored in macOS Keychain. Preferences contain the integration state, user ID, and recent matched call IDs. Ad hoc signed builds may trigger additional Keychain prompts.

The integration makes GET requests only to `https://api.close.com/api/v1/` in short-lived sessions without cookies or response caching. It rejects redirects. It never writes to Close or sends recordings, transcripts, or notes. The key itself may grant more permissions than the app uses. Diagnostic logs exclude names and keys.

## Test the integration

Run `bash Tools/run_close_integration_selftest.sh` to test user and time filters, ambiguous matches, contact selection, safe filenames, read-only requests, credential isolation, cancellation, rate limiting, and paired renaming with operation locks. The test uses simulated HTTP responses and temporary files. It requires no API key or live call.
