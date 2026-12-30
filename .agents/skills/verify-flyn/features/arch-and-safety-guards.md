# Architecture and safety guardrails

Flyn enforces its module DAG, hot-path concurrency boundaries, fail-closed input safety invariants, production crash bans, documentation link integrity, and verification skill contract mechanically during `make check` and CI.

## Sub-features

- `guard-module-dag` verifies `DeviceCore -> Media -> AndroidBridge / AppleBridge` dependency direction in `Package.swift` and Swift imports, with zero cross-bridge coupling and zero direct subprocess spawns from `App/Flyn/`.
- `guard-hot-path-sync` rejects `await`, `async`, and `Task` spawns inside input critical sections and video decode/render hot paths (ADR 0006).
- `guard-crash-ban` rejects `try!` and unexpected `fatalError(` outside `init(coder:)` across both `Packages/FlynKit/Sources/` and `App/Flyn/`.
- `guard-no-main-or-core-blocking` rejects `Thread.sleep`, POSIX `sleep`/`usleep`/`nanosleep`, `DispatchQueue.main.sync`, `DispatchSemaphore`, `waitUntilExit()`, and `RunLoop.run()` inside `App/Flyn/`, and rejects synchronous sleep calls and `DispatchQueue.main` coupling inside `Packages/FlynKit/Sources/DeviceCore/`.
- `guard-docs-and-skill-map` validates all local Markdown relative links and verifies `.agents/skills/verify-flyn/` frontmatter, executable helper, and 4-section Feature Map contract.
- `guard-permit-model-anti-bypass` rejects any reintroduction of deleted legacy permit shims (`AtomicInputPermitBox`, `SynchronousInputTransport`, `VerifiedInputCommand`, `ReplayInputTransport`, `InputPermit`, `revokePermitAndDrain`, `setTransport`, `updateControl`), bans `@available(*, deprecated)` compatibility shims inside `DeviceCore`, forbids public writable `ControlConnection` / `inputTransport` exposure on bridge drivers, and ensures `CommitWriteCapability` remains `internal init` only.
- `guard-permit-model-ruler` verifies the standalone pure-value `ReferencePermitModel`, 7 standalone invariants, symbolic Delta-Debugging shrinker, Wing-Gong short-history linearizability checker, 10 mandatory safety mutations, real `DevicePermitStateMachine` differential fuzzing (`DevicePermitStateMachineVerification`), atomic `ControlDetachReceipt` concurrency invariants, and local ThreadSanitizer (`make test-flynkit-tsan`) concurrency baseline.

## How to get to it (user POV)

- Run `make check` locally or open any PR on GitHub (`verify` and `build-and-test` CI checks).
- Run `make test-flynkit FILTER=ReferencePermitModel`, `make test-flynkit FILTER=DevicePermitStateMachineVerification`, and `make test-flynkit-tsan FILTER=DeviceCoreTests` locally to verify permit-model invariants, real kernel differential compliance, and TSan concurrency hygiene.

## Driving it with verify-flyn

Preconditions:

- `.agents/skills/verify-flyn/scripts/verify-flyn.sh doctor --run-id "$RUN_ID"` exits `0` with `status=ready`.

- **Run mechanical guardrails.** Execute `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive arch-guardrails --run-id "$RUN_ID"`. Exit code is `0` and `receipt.json` reports `"passed": true`.
- **Inspect guardrail results.** Confirm `stdout.log` reports `Local document links passed` and all `@Test` cases in `ArchitectureBoundaryAndInvariantGuardTests` pass (including parser self-check, DAG, ADR 0006 hot path, capability/reconnect safety, crash ban, and Feature Map contract).
- **Clean up scratch state.** Run `.agents/skills/verify-flyn/scripts/verify-flyn.sh cleanup --run-id "$RUN_ID"` and confirm `/tmp/flyn-verify-evidence-$RUN_ID/arch-guardrails/receipt.json` survives.

## Gotchas

- Never weaken or comment out a guardrail test to make a feature PR pass; fix the underlying layer violation or update the ADR/architecture spec with explicit human approval first.
- Every new feature added to `.agents/skills/verify-flyn/features/README.md` must exist on disk and keep the exact four H2 headings in order, or `verificationSkillAndFeatureMapContract` will fail `make check`.
- On Xcode 27.3 / Swift 6.4+, `AppleBridgeTests` currently symlinks `App/Flyn/WorkspaceViewModel.swift` (which imports `AndroidBridge`), so `verify-flyn.sh` automatically passes `--build-system native` to `swift test` until that test helper is decoupled into its own target.
