#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AUDIT="$ROOT/audit_tests"
BUILD="$AUDIT/.build"
mkdir -p "$BUILD"

status=0

run_swift_harness() {
  local label="$1"
  local output_name="$2"
  shift 2

  echo
  echo "==> $label"
  if ! swiftc -O -parse-as-library "$@" -o "$BUILD/$output_name"; then
    echo "ERROR: Swift compilation failed for $output_name" >&2
    status=1
    return 1
  fi

  if [[ ! -x "$BUILD/$output_name" ]]; then
    echo "ERROR: $BUILD/$output_name was not produced" >&2
    status=1
    return 1
  fi

  "$BUILD/$output_name" || status=1
}

echo "==> [1/8] Static security and contract checks"
python3 "$AUDIT/python/contract_tests.py" || status=1

run_swift_harness "[2/8] Swift transport audit harness" audit_swift \
  "$ROOT/macOS/AirPaste/StreamFrameParser.swift" \
  "$ROOT/macOS/AirPaste/FileTransferResumeTracker.swift" \
  "$ROOT/macOS/AirPaste/AirWireReceiverActor.swift" \
  "$AUDIT/swift/TestSupport.swift" \
  "$AUDIT/swift/AuditHarness.swift"

run_swift_harness "[3/8] Protocol detector audit" protocol_detector \
  "$ROOT/macOS/AirPaste/StreamFrameParser.swift" \
  "$ROOT/macOS/AirPaste/ProtocolDetector.swift" \
  "$AUDIT/swift/ProtocolDetectorAudit.swift"

# LegacyReceiverSafetyAudit.swift predates PacketType.fileEncrypted. Keep its
# fixture stubs unchanged and supply the only missing enum member here.
LEGACY_SHIM="$BUILD/LegacyReceiverNetworkServiceShim.swift"
cat > "$LEGACY_SHIM" <<'SWIFT'
extension NetworkService.PacketType {
    static let fileEncrypted = NetworkService.PacketType.file
}
SWIFT

run_swift_harness "[4/8] Legacy/WebRTC receiver safety audit" legacy_receiver \
  "$ROOT/macOS/AirPaste/StreamFrameParser.swift" \
  "$ROOT/macOS/AirPaste/FileTransferManager.swift" \
  "$ROOT/macOS/AirPaste/FileTransferResumeTracker.swift" \
  "$ROOT/macOS/AirPaste/SecurityManager.swift" \
  "$AUDIT/swift/LegacyReceiverSafetyAudit.swift" \
  "$LEGACY_SHIM"

run_swift_harness "[5/8] SecurityManager Keychain audit" security_manager \
  "$ROOT/macOS/AirPaste/SecurityManager.swift" \
  "$AUDIT/swift/SecurityManagerKeychainTest.swift"

run_swift_harness "[6/8] NWListener occupied-port fallback" network_fallback \
  "$ROOT/macOS/AirPaste/NetworkRecoveryPolicy.swift" \
  "$AUDIT/swift/NetworkListenerFallbackTest.swift"

echo
echo "==> [7/8] Android audit suite (all audit.* tests)"
AIRPASTE_AUDIT_ANDROID_SRC="$AUDIT/android" \
  "$ROOT/Android/gradlew" -p "$ROOT/Android" \
  -I "$AUDIT/android/audit-init.gradle" \
  --no-daemon \
  --console=plain \
  :app:testDebugUnitTest --tests 'audit.*' --rerun-tasks || status=1

echo
echo "==> [8/8] Go relay race/integration audit"
"$AUDIT/run_go_audit.sh" || status=1

echo
if [[ $status -eq 0 ]]; then
  echo "All audit tests passed."
else
  echo "Audit completed with failures (expected for known defects). See AUDIT_REPORT.md."
fi
exit $status
