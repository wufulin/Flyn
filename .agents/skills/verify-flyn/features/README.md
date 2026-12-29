# Flyn verification map

This directory is the maintained source for verifying the user-facing and safety-critical behavior of Flyn offline. Read this index before modifying or verifying Flyn, then follow the matching feature file.

## Baseline preconditions

- Work inside an isolated git worktree of Flyn (never edit the primary checkout directly).
- Run `.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor --run-id "$RUN_ID"` and confirm `status=ready`.
- Keep all `FLYN_LIVE_*` variables unset or `0` (strictly offline: zero desktop `NSWindow` launch, zero live Android/iPhone connection, zero system input injection).
- Keep the verification run isolated using a unique `--run-id` so concurrent agents do not share scratch or artifact paths.

## Driving conventions

- Drive mapped features via `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive <feature> --run-id "$RUN_ID"`.
- Treat real Swift types (`NativeVideoSurfaceView`, `MetalVideoRenderer`, `OfflineWorkspaceController`, `AndroidUsbCastingCoordinator`, `IPhoneMirroringSessionController`) as the primary verification surface.
- Run `make check` before opening any PR to cover prototype consistency, local doc links, full `FlynKit` tests, and unsigned native macOS app compilation.
- Run `.agents/skills/verify-flyn/scripts/verify-flyn.sh cleanup --run-id "$RUN_ID"` after verification; cleanup removes scratch files only and never deletes `/tmp/flyn-verify-evidence-<RUN_ID>`.

## Proof and skip reporting

- Every feature run produces `/tmp/flyn-verify-evidence-<RUN_ID>/<feature>/receipt.json`, `stdout.log`, and `stderr.log`.
- Capture both the action and the observable resulting state (e.g., offscreen GPU pixel markers, `MTKView.delegate` identity, zero dispatched commands on blocked inputs).
- Report real-window macOS visual checks and live physical Android/iPhone checks as **pending local MacBook Pro Pull-Only acceptance** — never report them as verified via offline suites.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behavior. It then uses exactly four H2 sections in this order.

1. `Sub-features` lists short IDs with one line for each behavior.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with verify-flyn` starts with `Preconditions:` and pairs each verification step with an exact command and observable result.
4. `Gotchas` lists traps that can waste or invalidate a verification run.

## Features

- [Native video surface and Metal rendering](./native-video-surface.md) covers aspect-ratio scaling, device switching, offscreen GPU readback, and teardown-to-rebind `MTKView.delegate` recovery.
- [Android USB casting](./android-usb-casting.md) covers USB discovery, fail-closed authorization gating, first-frame display, reconnect generation fencing, and resource cleanup.
- [iPhone mirroring and control boundaries](./iphone-mirroring.md) covers view-only mirroring, session generation isolation, same-device binding verification, and fail-closed input blocking.
- [Workspace windows and standalone prototype](./workspace-and-prototype.md) covers independent borderless windows, console layout geometry, and single-file `Flyn.html` build integrity.
- [Architecture and safety guardrails](./arch-and-safety-guards.md) covers the Swift module DAG, hot-path zero-await rules, production crash bans, verification skill integrity, and the `DeviceCore` permit-model test ruler (`guard-permit-model-ruler` / `make test-flynkit FILTER=ReferencePermitModel` / `make test-flynkit-tsan FILTER=DeviceCoreTests`).
