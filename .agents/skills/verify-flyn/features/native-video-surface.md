# Native video surface and Metal rendering

The native video surface renders a device's stream inside a macOS `MTKView` while preserving aspect ratio across portrait/landscape rotations and window resizes, clearing stale frames on device switch or close/reopen, and restoring Metal rendering cleanly after surface teardown and rebind.

## Sub-features

- `surface-aspect-ratio` keeps rendered content proportional to the active frame's display size across initial display, zoom-in, zoom-out, and aspect-locked window resizes.
- `surface-device-switch` clears Device A immediately when switching to Device B and ignores late Device A frames arriving before or after Device B's first frame.
- `surface-teardown-rebind` restores `MTKView.delegate === renderer` on `bindToSession` after `teardownSurface` cleared `delegate = nil`, supporting both same-session window reopen and cross-generation reconnect while rejecting pre-close/stale frames.
- `surface-offscreen-proof` rasterizes real BGRA pixel markers via `MetalVideoRenderer` offscreen without opening desktop windows.

## How to get to it (user POV)

- Open a device's independent borderless window or solo view in the Flyn macOS app (`App/Flyn/DeviceMetalSurfaceView.swift` / `NativeVideoSurfaceView`).
- Resize or rotate a streaming device window, switch the active device in solo mode, or close and reopen a device window.

## Driving it with verify-flyn

Preconditions:

- `.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor --run-id "$RUN_ID"` exits `0` with `status=ready`.
- Metal system default device is available on macOS and all `FLYN_LIVE_*` variables are `0`.

- **Run surface & Metal regression suite.** Execute `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive video-surface --run-id "$RUN_ID"`. Exit code is `0` and `receipt.json` reports `"passed": true`.
- **Verify teardown-to-rebind delegate recovery (`F-092`).** Confirm `stdout.log` passes `f092_nativeVideoSurfaceViewRestoresMTKViewDelegateAfterTeardownAndRebind`, proving `surface.delegate` is cleared to `nil` on teardown, restored to `surface.renderer` on both same-session (`gen1 -> gen1`) and cross-generation (`gen1 -> gen2`) `bindToSession`, rejects pre-close/stale frames, and renders fresh post-reopen pixel markers.
- **Verify aspect-ratio and offscreen GPU markers.** Confirm `stdout.log` logs all six `[FLY-004 AC-02]` landscape/portrait observation points and passes `ac03_switchFromDeviceAToDeviceBClearsAAndIgnoresLateAFramesBeforeAndAfterBFirstFrame`.
- **Clean up scratch state.** Run `.agents/skills/verify-flyn/scripts/verify-flyn.sh cleanup --run-id "$RUN_ID"` and confirm `/tmp/flyn-verify-evidence-$RUN_ID/video-surface/receipt.json` survives.

## Gotchas

- Testing only `renderCommitRecords` or calling `renderer.renderOffscreen` directly will miss a detached `MTKView.delegate` (the exact `F-092` failure mode); always assert `surface.delegate === renderer` after `teardownSurface` + `bindToSession`.
- Never enable `FLYN_LIVE_DESKTOP_METAL_VALIDATION=1` on headless Mac mini or automated runs; real `NSWindow` visual inspection belongs in local MacBook Pro Pull-Only acceptance.
