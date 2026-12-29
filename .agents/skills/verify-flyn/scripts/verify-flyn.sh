#!/usr/bin/env bash
# Executable offline verification harness for Flyn (.agents/skills/verify-flyn).
# Enforces FLYN_LIVE_*=0 isolation, writes durable proof receipts, and preserves evidence on cleanup.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"

RUN_ID=""
FEATURE=""
CMD="${1:-help}"
shift || true

while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-id)
      RUN_ID="$2"
      shift 2
      ;;
    --*)
      echo "Unknown flag: $1" >&2
      exit 2
      ;;
    *)
      if [[ -z "$FEATURE" ]]; then
        FEATURE="$1"
      else
        echo "Unexpected positional argument: $1" >&2
        exit 2
      fi
      shift
      ;;
  esac
done

if [[ -z "$RUN_ID" ]]; then
  RUN_ID="run-$(date +%Y%m%d-%H%M%S)-$$"
fi

SCRATCH_DIR="/tmp/flyn-verify-scratch-${RUN_ID}"
EVIDENCE_ROOT="/tmp/flyn-verify-evidence-${RUN_ID}"

offline_env() {
  env \
    -u FLYN_LIVE_ANDROID_SMOKE \
    -u FLYN_LIVE_IPHONE_SMOKE \
    -u FLYN_LIVE_DESKTOP_METAL_VALIDATION \
    -u FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE \
    -u FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED \
    -u FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR \
    -u FLYN_LIVE_ANDROID_TARGET_FINGERPRINT \
    -u FLYN_LIVE_ANDROID_RUN_FULL_SUITE \
    FLYN_LIVE_ANDROID_SMOKE=0 \
    FLYN_LIVE_IPHONE_SMOKE=0 \
    FLYN_LIVE_DESKTOP_METAL_VALIDATION=0 \
    FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0 \
    "$@"
}

cmd_list() {
  cat <<'EOF'
Available Flyn offline verification features:
  video-surface              Real NativeVideoSurfaceView + Metal offscreen rendering + teardown/rebind delegate recovery
  android-usb-offline        Android USB discovery, authorization fail-closed gating, reconnect & resource cleanup
  iphone-mirroring-offline   iPhone mirroring session generation isolation, binding verification & view-only guards
  workspace-and-prototype    Independent borderless windows, console banner layout & standalone Flyn.html prototype
  arch-guardrails            Module DAG, import isolation, hot-path zero-await, crash guard & Feature Map contract
  native-build               Unsigned macOS Debug arm64 xcodebuild verification
EOF
}

cmd_doctor() {
  local head_sha branch swift_ver node_ver xcode_ver
  [[ -f "$REPO_ROOT/Packages/FlynKit/Package.swift" ]] || { echo "ERROR: missing Packages/FlynKit/Package.swift" >&2; exit 1; }
  [[ -f "$REPO_ROOT/Makefile" ]] || { echo "ERROR: missing Makefile" >&2; exit 1; }
  [[ -d "$REPO_ROOT/Flyn.xcodeproj" ]] || { echo "ERROR: missing Flyn.xcodeproj" >&2; exit 1; }

  command -v swift >/dev/null || { echo "ERROR: swift not found" >&2; exit 1; }
  command -v node >/dev/null || { echo "ERROR: node not found" >&2; exit 1; }
  command -v xcodebuild >/dev/null || { echo "ERROR: xcodebuild not found" >&2; exit 1; }

  head_sha="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
  branch="$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
  swift_ver="$(swift --version 2>&1 | grep -m1 'Swift version' || swift --version 2>&1 | head -n 1)"
  node_ver="$(node --version)"
  xcode_ver="$(xcodebuild -version 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"

  local leaked=()
  for v in FLYN_LIVE_ANDROID_SMOKE FLYN_LIVE_IPHONE_SMOKE FLYN_LIVE_DESKTOP_METAL_VALIDATION FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE; do
    if [[ "${!v:-0}" != "0" && -n "${!v:-}" ]]; then
      leaked+=("$v=${!v}")
    fi
  done

  echo "status=ready"
  echo "repo=$REPO_ROOT"
  echo "branch=$branch"
  echo "headSha=$head_sha"
  echo "swift=$swift_ver"
  echo "xcode=$xcode_ver"
  echo "node=$node_ver"
  echo "evidenceRoot=$EVIDENCE_ROOT"
  if [[ ${#leaked[@]} -gt 0 ]]; then
    echo "warning=live_env_vars_present_will_be_cleared_on_drive:${leaked[*]}"
  else
    echo "offlineGuard=clean"
  fi
}

cmd_drive() {
  if [[ -z "$FEATURE" ]]; then
    echo "Usage: verify-flyn.sh drive <feature> [--run-id <id>]" >&2
    cmd_list >&2
    exit 2
  fi

  mkdir -p "$SCRATCH_DIR"
  local ev_dir="$EVIDENCE_ROOT/$FEATURE"
  mkdir -p "$ev_dir"
  local stdout_log="$ev_dir/stdout.log"
  local stderr_log="$ev_dir/stderr.log"
  local receipt="$ev_dir/receipt.json"
  local head_sha
  head_sha="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"

  local start_ts end_ts exit_code cmd_desc
  start_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  exit_code=0

  cd "$REPO_ROOT"
  # Swift 6.4+ (and 7+) defaults to SwiftBuild per-target test linking where AppleBridgeTests's
  # WorkspaceViewModel symlink needs --build-system native until decoupled.
  # Use Bash 3.2 set -u safe expansion (${arr[@]+"${arr[@]}"}) for Swift <6.4 hosts (e.g., Mac mini).
  local swift_test_extra=()
  local swift_test_extra_desc=""
  if swift --version 2>&1 | grep -qE "Swift version (6\.([4-9]|[1-9][0-9])|([7-9]|[1-9][0-9]+)\.)"; then
    swift_test_extra=(--build-system native)
    swift_test_extra_desc=" --build-system native"
  fi

  case "$FEATURE" in
    video-surface)
      cmd_desc="swift test${swift_test_extra_desc} --package-path Packages/FlynKit --filter FLY004NativeWindowOfflineRegressionTests|MediaPipelineTests"
      offline_env swift test ${swift_test_extra[@]+"${swift_test_extra[@]}"} --package-path Packages/FlynKit --filter "FLY004NativeWindowOfflineRegressionTests|MediaPipelineTests" >"$stdout_log" 2>"$stderr_log" || exit_code=$?
      ;;
    android-usb-offline)
      cmd_desc="swift test${swift_test_extra_desc} --package-path Packages/FlynKit --filter AndroidBridgeTests"
      offline_env swift test ${swift_test_extra[@]+"${swift_test_extra[@]}"} --package-path Packages/FlynKit --filter "AndroidBridgeTests" >"$stdout_log" 2>"$stderr_log" || exit_code=$?
      ;;
    iphone-mirroring-offline)
      cmd_desc="swift test${swift_test_extra_desc} --package-path Packages/FlynKit --filter AppleBridgeTests"
      offline_env swift test ${swift_test_extra[@]+"${swift_test_extra[@]}"} --package-path Packages/FlynKit --filter "AppleBridgeTests" >"$stdout_log" 2>"$stderr_log" || exit_code=$?
      ;;
    workspace-and-prototype)
      cmd_desc="node scripts/check-prototype.cjs && swift test${swift_test_extra_desc} --package-path Packages/FlynKit --filter IndependentBorderlessWindowsTests|FLYN006|OfflineDualWindowRegressionTests"
      {
        offline_env node scripts/check-prototype.cjs
        offline_env swift test ${swift_test_extra[@]+"${swift_test_extra[@]}"} --package-path Packages/FlynKit --filter "IndependentBorderlessWindowsTests|FLYN006|OfflineDualWindowRegressionTests"
      } >"$stdout_log" 2>"$stderr_log" || exit_code=$?
      ;;
    arch-guardrails)
      cmd_desc="node scripts/check-docs.cjs && swift test${swift_test_extra_desc} --package-path Packages/FlynKit --filter ArchitectureBoundaryAndInvariantGuardTests"
      {
        offline_env node scripts/check-docs.cjs
        offline_env swift test ${swift_test_extra[@]+"${swift_test_extra[@]}"} --package-path Packages/FlynKit --filter "ArchitectureBoundaryAndInvariantGuardTests"
      } >"$stdout_log" 2>"$stderr_log" || exit_code=$?
      ;;
    native-build)
      cmd_desc="make build-native"
      offline_env make build-native >"$stdout_log" 2>"$stderr_log" || exit_code=$?
      ;;
    *)
      echo "Unknown feature: $FEATURE" >&2
      cmd_list >&2
      exit 2
      ;;
  esac

  end_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  node -e '
    const fs = require("node:fs");
    const data = {
      app: "Flyn",
      runId: process.argv[1],
      feature: process.argv[2],
      headSha: process.argv[3],
      command: process.argv[4],
      exitCode: Number(process.argv[5]),
      passed: Number(process.argv[5]) === 0,
      offlineIsolated: true,
      startedAt: process.argv[6],
      endedAt: process.argv[7],
      stdoutLog: process.argv[8],
      stderrLog: process.argv[9]
    };
    fs.writeFileSync(process.argv[10], JSON.stringify(data, null, 2) + "\n");
    console.log(JSON.stringify(data, null, 2));
  ' "$RUN_ID" "$FEATURE" "$head_sha" "$cmd_desc" "$exit_code" "$start_ts" "$end_ts" "$stdout_log" "$stderr_log" "$receipt"

  return "$exit_code"
}

cmd_cleanup() {
  rm -rf "$SCRATCH_DIR"
  echo "cleanedScratch=$SCRATCH_DIR"
  echo "preservedEvidence=$EVIDENCE_ROOT"
  if [[ -d "$EVIDENCE_ROOT" ]]; then
    ls -la "$EVIDENCE_ROOT"
  fi
}

case "$CMD" in
  doctor) cmd_doctor ;;
  drive) cmd_drive ;;
  cleanup) cmd_cleanup ;;
  list) cmd_list ;;
  *)
    echo "Usage: verify-flyn.sh <doctor|list|drive <feature>|cleanup> [--run-id <id>]" >&2
    exit 2
    ;;
esac
