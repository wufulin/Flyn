---
name: verify-flyn
description: "Verify Flyn offline surfaces (macOS native FlynKit real-object pipeline, offscreen Metal rendering, single-file HTML prototype, and architecture/safety guardrails) without touching live devices or desktop windows. Reach for this skill before claiming any Flyn feature or bugfix works."
---

# Verify Flyn

Flyn is a macOS native multi-device screen-mirroring and controlled-input workbench (`App/Flyn/`, `Packages/FlynKit/`) paired with a standalone offline HTML prototype (`docs/prototype/Flyn.html`).

This skill gives agents a deterministic, isolated, zero-live-window way to prove real Flyn behavior on Mac mini or MacBook Pro without opening desktop `NSWindow`s, stealing focus, or touching physical Android/iPhone devices.

**Hard safety boundary:** Never enable `FLYN_LIVE_*` environment variables, launch desktop GUI windows, or connect to real phones unless the human explicitly authorizes a local MacBook Pro Pull-Only acceptance session.

## Launch

Flyn's offline verification harness does not keep a shared daemon running; each verification run uses an isolated temp scratch dir (`/tmp/flyn-verify-scratch-<RUN_ID>`) and writes durable proof artifacts to `/tmp/flyn-verify-evidence-<RUN_ID>`.

Build and verify prerequisites once per worktree from the repository root:

```sh
RUN_ID="run-$(date +%s)-$$"
.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor --run-id "$RUN_ID"
```

Ready means `doctor` exits `0`, prints `status=ready`, confirms `swift`, `xcodebuild`, `node`, clean offline env overrides (`FLYN_LIVE_*=0`), and confirms `Packages/FlynKit/Package.swift` and `Flyn.xcodeproj` exist in the current worktree.

## Doctor

Run the read-only health check first whenever starting verification or debugging a failed run:

```sh
.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor
```

It verifies:
- Current directory is a valid Flyn checkout/worktree (`Packages/FlynKit/Package.swift` + `Makefile` + `Flyn.xcodeproj`);
- Toolchain availability (`swift`, `xcodebuild`, `node`) and versions;
- No conflicting `FLYN_LIVE_*=1` flags leaked into the shell environment.

## Drive

Read the [Feature Map](./features/README.md) first, then drive the mapped feature(s) matching your change using `.agents/skills/verify-flyn/scripts/verify-flyn.sh`:

```sh
# Drive a mapped feature (captures command, stdout/stderr, exit code, and JSON proof receipt)
.agents/skills/verify-flyn/scripts/verify-flyn.sh drive video-surface --run-id "$RUN_ID"
.agents/skills/verify-flyn/scripts/verify-flyn.sh drive android-usb-offline --run-id "$RUN_ID"
.agents/skills/verify-flyn/scripts/verify-flyn.sh drive iphone-mirroring-offline --run-id "$RUN_ID"
.agents/skills/verify-flyn/scripts/verify-flyn.sh drive workspace-and-prototype --run-id "$RUN_ID"
.agents/skills/verify-flyn/scripts/verify-flyn.sh drive arch-guardrails --run-id "$RUN_ID"
.agents/skills/verify-flyn/scripts/verify-flyn.sh drive native-build --run-id "$RUN_ID"
```

Full gate before opening a PR:

```sh
make check
```

## Evidence

Every `drive` invocation writes durable proof artifacts to `/tmp/flyn-verify-evidence-<RUN_ID>/<feature>/`:
- `receipt.json` — feature ID, exact command, git HEAD SHA, exit code, duration, and offline-env proof (`FLYN_LIVE_*=0`);
- `stdout.log` and `stderr.log` — raw captured command output showing real test executions and pixel/layout/invariant assertions.

Proof standards:
- Exercise real objects (`NativeVideoSurfaceView`, `MetalVideoRenderer`, `OfflineWorkspaceController`, `AndroidUsbCastingCoordinator`, `IPhoneMirroringSessionController`), not trivial mock setters;
- Always distinguish **offline verified** vs **real-window / live-device pending** — never report a real-window or physical-phone check as verified through an offline run;
- When a lifecycle path (like `teardownSurface` -> `bindToSession`) touches AppKit/Metal wiring (`MTKView.delegate`), assert the live object property AND rendered output.

## Cleanup

Clean up temporary scratch state after driving while **preserving** the proof evidence directory:

```sh
.agents/skills/verify-flyn/scripts/verify-flyn.sh cleanup --run-id "$RUN_ID"
```

Verify that `/tmp/flyn-verify-evidence-<RUN_ID>/<feature>/receipt.json` still exists after cleanup. Never kill unrelated processes by name.

## Helpers

- `.agents/skills/verify-flyn/scripts/verify-flyn.sh` — executable Bash/Node/Swift verification wrapper supporting `doctor`, `drive <feature>`, `list`, and `cleanup`.
- Feature recipes live in [features/README.md](./features/README.md).
