# Workspace windows and standalone prototype

Flyn's workspace manages independent borderless multi-device windows, stable console banner geometry, and the standalone offline HTML prototype (`docs/prototype/Flyn.html`) built from `docs/prototype/Source/`.

## Sub-features

- `workspace-borderless-windows` arranges multi-device borderless windows without overlap, preserving manual window positions and HUD avoidance.
- `workspace-console-banner` keeps the console height stable (`0 pt` layout shift) when banners appear, clear, or reopen single/all windows.
- `prototype-single-file-build` rebuilds `docs/prototype/Source/` in a temp directory and verifies byte-for-byte parity with checked-in `docs/prototype/Flyn.html` with no unexpanded template markers or external `<script src=...>`.

## How to get to it (user POV)

- Open the Flyn desktop console, toggle solo/grid views, close/reopen device windows, or change per-page device count.
- Open `docs/prototype/Flyn.html` directly in a browser as a zero-server standalone preview.

## Driving it with verify-flyn

Preconditions:

- `.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor --run-id "$RUN_ID"` exits `0` with `status=ready`.
- Node.js and Swift 6 toolchains are installed.

- **Run workspace and prototype verification.** Execute `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive workspace-and-prototype --run-id "$RUN_ID"`. Exit code is `0` and `receipt.json` reports `"passed": true`.
- **Confirm standalone HTML parity and layout tests.** Verify `stdout.log` reports `Standalone build and local document links passed` plus passing `IndependentBorderlessWindowsTests`, `FLYN006*`, and `OfflineDualWindowRegressionTests`.
- **Verify native macOS app compiles cleanly.** Execute `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive native-build --run-id "$RUN_ID"`. Exit code is `0` with unsigned arm64 Debug build succeeding.
- **Clean up scratch state.** Run `.agents/skills/verify-flyn/scripts/verify-flyn.sh cleanup --run-id "$RUN_ID"` and confirm proof receipts survive.

## Gotchas

- Editing files under `docs/prototype/Source/` without running `node docs/prototype/Source/build.cjs` and committing `docs/prototype/Flyn.html` causes `check-prototype.cjs` to fail immediately.
- Pure layout math tests verify logical points (`296 pt`, `0 pt` shift), while live AppKit `NSHostingController` rendering on a physical display remains a local desktop visual check.
