# Android USB casting

Android USB casting discovers attached devices via ADB tracking, enforces fail-closed authorization gating so unauthorized or revoked devices never start video, displays the first frame in the bound native surface, handles rotation and reconnects without stale frames, and releases only session-owned resources on exit.

## Sub-features

- `android-discovery-auth` distinguishes authorized vs unauthorized/offline ADB states and guarantees zero video start calls while unauthorized.
- `android-revocation-fencing` advances monotonic event sequences and authorization epochs synchronously on revocation or unplug so in-flight starts cannot resurrect a disconnected device.
- `android-reconnect-isolation` drops stale frames from prior generations before and after the new session's first frame arrives.
- `android-resource-cleanup` releases only the processes, forwards, and sockets owned by the terminating session without touching sibling devices.

## How to get to it (user POV)

- Connect an Android USB device and select or auto-start casting from the Flyn macOS console (`AndroidUsbCastingCoordinator`).
- Revoke USB debugging authorization, unplug/replug the cable, rotate the phone, or close the device window.

## Driving it with verify-flyn

Preconditions:

- `.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor --run-id "$RUN_ID"` exits `0` with `status=ready`.
- `FLYN_LIVE_ANDROID_SMOKE=0` and `FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0` (zero real `adb` server restarts or live phone touches).

- **Run Android offline bridge & integration suite.** Execute `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive android-usb-offline --run-id "$RUN_ID"`. Exit code is `0` and `receipt.json` reports `"passed": true`.
- **Confirm fail-closed auth and reconnect regressions.** Check `stdout.log` for passing `AndroidUsbNativeIntegrationOfflineTests`, `AndroidControlledInputOfflineTests`, and `AndroidProtocolReplayTests`, confirming unauthorized/revoked sessions emit zero start calls and zero stale inputs.
- **Clean up scratch state.** Run `.agents/skills/verify-flyn/scripts/verify-flyn.sh cleanup --run-id "$RUN_ID"` and confirm `/tmp/flyn-verify-evidence-$RUN_ID/android-usb-offline/receipt.json` survives.

## Gotchas

- Never restart or kill a shared host `adb server` during verification; all offline suites must use injected mock/replay transports.
- Real USB cable plug/unplug and live `scrcpy-server` soak metrics are not covered by offline suites and must be reported as pending local MacBook Pro Pull-Only verification.
