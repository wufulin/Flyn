# iPhone mirroring and control boundaries

iPhone mirroring streams frames into an isolated per-device session generation, keeps input strictly blocked whenever the session is view-only, locked, unverifiable, or lacking same-device binding proof, and keeps mirroring alive even if the control channel faults.

## Sub-features

- `iphone-view-only-mirroring` renders verified iPhone stream frames with zero input dispatch when no verified control channel is attached.
- `iphone-binding-gate` requires explicit same-device binding proof and matching active session generation before allowing any declared input capability.
- `iphone-generation-isolation` drops late frames and stale input permits across disconnect, reconnect, lockscreen, or view-only toggles.
- `iphone-fault-decoupling` keeps video mirroring operational if control channel health degrades while immediately halting input.

## How to get to it (user POV)

- Open an iPhone device window in Flyn (`AppleBridge` / `IPhoneMirroringSessionController`).
- Toggle view-only mode, lock the iPhone, disconnect/reconnect Wi-Fi or CoreDevice tunnel, or experience a control channel fault while mirroring.

## Driving it with verify-flyn

Preconditions:

- `.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor --run-id "$RUN_ID"` exits `0` with `status=ready`.
- `FLYN_LIVE_IPHONE_SMOKE=0` (strictly offline; never touch real iPhone pairing records or CoreDevice tunnels).

- **Run AppleBridge offline integration suite.** Execute `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive iphone-mirroring-offline --run-id "$RUN_ID"`. Exit code is `0` and `receipt.json` reports `"passed": true`.
- **Confirm zero-leakage control invariants.** Check `stdout.log` for passing `AppleBridgeTests`, `CoreDeviceDriverTests`, and `IPhoneMirroringClientIntegrationTests`, verifying view-only and unverified states dispatch zero control commands.
- **Clean up scratch state.** Run `.agents/skills/verify-flyn/scripts/verify-flyn.sh cleanup --run-id "$RUN_ID"` and confirm `/tmp/flyn-verify-evidence-$RUN_ID/iphone-mirroring-offline/receipt.json` survives.

## Gotchas

- Never assume `DeviceSession` and `IPhoneMirroringSessionController` lock/view-only states stay in sync automatically if a caller mutates `DeviceSession` directly; always test cross-layer state synchronization.
- Live wireless CoreDevice tunnel recovery and physical iPhone sleep/lock validation remain local MacBook Pro Pull-Only acceptance items.
