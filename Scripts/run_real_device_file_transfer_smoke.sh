#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 "$ROOT_DIR/Scripts/check_apple_name_writes.py" --root "$ROOT_DIR"
source "$ROOT_DIR/Scripts/signing_entitlements_helpers.sh"
source "$ROOT_DIR/Scripts/xcodebuild_helpers.sh"
source "$ROOT_DIR/Scripts/apple_pqc_sdk_probe.sh"
source "$ROOT_DIR/Scripts/real_device_smoke_redaction.sh"
source "$ROOT_DIR/Scripts/real_device_smoke_performance_gate.sh"
source "$ROOT_DIR/Scripts/real_device_ios_process_ownership.sh"
source "$ROOT_DIR/Scripts/release_candidate_evidence_helpers.sh"
XCODE_SWIFT_BIN="$(skybridge_xcode_swift_executable)" || {
  echo "Selected Xcode Swift executable is unavailable" >&2
  exit 1
}
PROCESS_OWNERSHIP_HELPER="$ROOT_DIR/Scripts/webrtc_smoke_process_ownership.py"
ARTIFACT_DIR="${SKYBRIDGE_SMOKE_ARTIFACT_DIR:-$ROOT_DIR/Artifacts/real_device_file_smoke_$(date +%Y%m%d_%H%M%S)}"
PUBLIC_ARTIFACT_DIR="${SKYBRIDGE_SMOKE_PUBLIC_ARTIFACT_DIR:-${ARTIFACT_DIR}-public-redacted}"
IOS_PROJECT="$ROOT_DIR/SkyBridge Compass iOS/SkyBridgeCompass-iOS.xcodeproj"
IOS_SCHEME="SkyBridgeCompass-iOS"
IOS_DEBUG_ENTITLEMENTS="$ROOT_DIR/SkyBridge Compass iOS/SkyBridgeCompass-iOSDebug.entitlements"
IOS_RELEASE_ENTITLEMENTS="$ROOT_DIR/SkyBridge Compass iOS/SkyBridgeCompass-iOSRelease.entitlements"
IOS_BUNDLE_ID="com.skybridge.compass.ios"
IOS_RELEASE_ARCHIVE_IDENTITY="${SKYBRIDGE_IOS_RELEASE_ARCHIVE_IDENTITY:-}"
IOS_RELEASE_TESTING_IPA="${SKYBRIDGE_IOS_RELEASE_TESTING_IPA:-}"
IOS_FORMAL_EXTRACTED_APP="$ARTIFACT_DIR/ios-release-testing/SkyBridgeCompass-iOS.app"
SMOKE_TIMEOUT_SECONDS="${SKYBRIDGE_SMOKE_TIMEOUT_SECONDS:-180}"
HOST_STARTUP_TIMEOUT_SECONDS="${SKYBRIDGE_SMOKE_HOST_STARTUP_TIMEOUT_SECONDS:-45}"
IOS_LAUNCH_TIMEOUT_SECONDS="${SKYBRIDGE_SMOKE_IOS_LAUNCH_TIMEOUT_SECONDS:-$SMOKE_TIMEOUT_SECONDS}"
DEVICECTL_TIMEOUT_SECONDS="${SKYBRIDGE_DEVICECTL_TIMEOUT_SECONDS:-60}"
HOST_TOTAL_TIMEOUT_SECONDS="${SKYBRIDGE_SMOKE_MAC_HOST_TIMEOUT_SECONDS:-}"
if [[ -z "$HOST_TOTAL_TIMEOUT_SECONDS" ]]; then
  HOST_TOTAL_TIMEOUT_SECONDS=$((IOS_LAUNCH_TIMEOUT_SECONDS + SMOKE_TIMEOUT_SECONDS + HOST_STARTUP_TIMEOUT_SECONDS + 30))
fi
IOS_CONSOLE_TOTAL_TIMEOUT_SECONDS="${SKYBRIDGE_SMOKE_IOS_CONSOLE_TIMEOUT_SECONDS:-$HOST_TOTAL_TIMEOUT_SECONDS}"
IOS_CONSOLE_HANDLE_CAPTURE_TIMEOUT_SECONDS="${SKYBRIDGE_SMOKE_IOS_CONSOLE_HANDLE_CAPTURE_TIMEOUT_SECONDS:-10}"
RUN_ID="${SKYBRIDGE_SMOKE_FILE_TRANSFER_RUN_ID:-$(date +%Y%m%d%H%M%S)}"
skybridge_smoke_require_safe_run_id "$RUN_ID" "SKYBRIDGE_SMOKE_FILE_TRANSFER_RUN_ID"
USER_REALISTIC="${SKYBRIDGE_SMOKE_USER_REALISTIC:-0}"
MAC_HOST_MODE="${SKYBRIDGE_SMOKE_MAC_HOST_MODE:-}"
USE_OOB_QR_BOOTSTRAP="${SKYBRIDGE_SMOKE_USE_OOB_QR_BOOTSTRAP:-0}"
REQUIRE_SIGNED_KEM_REFRESH="${SKYBRIDGE_SMOKE_REQUIRE_SIGNED_KEM_REFRESH:-0}"
FORCE_SIGNED_KEM_REFRESH="${SKYBRIDGE_SMOKE_FORCE_SIGNED_KEM_REFRESH:-$REQUIRE_SIGNED_KEM_REFRESH}"
ALLOW_PERSISTENT_TRUST_MUTATION="${SKYBRIDGE_SMOKE_ALLOW_PERSISTENT_TRUST_MUTATION:-0}"
ALLOW_UNNOTARIZED_DMG_FOR_LAB="${SKYBRIDGE_SMOKE_ALLOW_UNNOTARIZED_DMG_FOR_LAB:-0}"
PIB_APPROVAL_TIMEOUT_SECONDS="${SKYBRIDGE_SMOKE_PIB_APPROVAL_TIMEOUT_SECONDS:-$SMOKE_TIMEOUT_SECONDS}"
PREFERRED_SUITE="${SB_PQC_PREFERRED_SUITE:-xwing}"
HOST_PREFERRED_SUITE="${SB_PQC_HOST_PREFERRED_SUITE:-$PREFERRED_SUITE}"
IOS_PREFERRED_SUITE="${SB_PQC_IOS_PREFERRED_SUITE:-$PREFERRED_SUITE}"
EXPECTED_TARGET_SUITE="${SKYBRIDGE_SMOKE_EXPECT_TARGET_SUITE:-X-Wing}"
DEFAULT_EXPECT_PQC_REKEY="0"
EXPECT_PQC_REKEY="${SKYBRIDGE_SMOKE_EXPECT_PQC_REKEY:-$DEFAULT_EXPECT_PQC_REKEY}"
PRESERVE_INSTALL="${SKYBRIDGE_SMOKE_PRESERVE_INSTALL:-1}"
REQUIRE_MAC_INITIATED_RECONNECT="${SKYBRIDGE_SMOKE_REQUIRE_MAC_INITIATED_RECONNECT:-1}"
SWIFTPM_CACHE_DIR="${SKYBRIDGE_SWIFTPM_CACHE_DIR:-$ROOT_DIR/.swiftpm-cache}"
SWIFT_MODULE_CACHE_DIR="${SKYBRIDGE_SWIFT_MODULE_CACHE_DIR:-$ROOT_DIR/.swiftpm-module-cache}"
SMOKE_BUILD_DIR="${SKYBRIDGE_FILE_TRANSFER_SMOKE_BUILD_DIR:-$ROOT_DIR/.build/real-device-file-transfer-smoke}"
if [[ "$SMOKE_BUILD_DIR" != /* ]]; then
  SMOKE_BUILD_DIR="$ROOT_DIR/$SMOKE_BUILD_DIR"
fi

if [[ -z "$MAC_HOST_MODE" ]]; then
  if [[ "$USER_REALISTIC" == "1" ]]; then
    MAC_HOST_MODE="signed-app"
  else
    MAC_HOST_MODE="swiftpm-host"
  fi
fi

case "$USER_REALISTIC" in
  0|1) ;;
  *)
    echo "Unsupported SKYBRIDGE_SMOKE_USER_REALISTIC=$USER_REALISTIC (expected 0 or 1)" >&2
    exit 2
    ;;
esac

case "$MAC_HOST_MODE" in
  signed-app|swiftpm-host) ;;
  *)
    echo "Unsupported SKYBRIDGE_SMOKE_MAC_HOST_MODE=$MAC_HOST_MODE (expected signed-app or swiftpm-host)" >&2
    exit 2
    ;;
esac

case "$USE_OOB_QR_BOOTSTRAP" in
  0|1) ;;
  *)
    echo "Unsupported SKYBRIDGE_SMOKE_USE_OOB_QR_BOOTSTRAP=$USE_OOB_QR_BOOTSTRAP (expected 0 or 1)" >&2
    exit 2
    ;;
esac

if [[ "$USE_OOB_QR_BOOTSTRAP" == "1" ]]; then
  echo "SKYBRIDGE_SMOKE_USE_OOB_QR_BOOTSTRAP has been removed: P2P KEM recovery must use PIB-1 SAS binding followed by SKR-1 signed LAN KEM refresh, not QR bootstrap." >&2
  exit 2
fi

case "$REQUIRE_SIGNED_KEM_REFRESH" in
  0|1) ;;
  *)
    echo "Unsupported SKYBRIDGE_SMOKE_REQUIRE_SIGNED_KEM_REFRESH=$REQUIRE_SIGNED_KEM_REFRESH (expected 0 or 1)" >&2
    exit 2
    ;;
esac

case "$FORCE_SIGNED_KEM_REFRESH" in
  0|1) ;;
  *)
    echo "Unsupported SKYBRIDGE_SMOKE_FORCE_SIGNED_KEM_REFRESH=$FORCE_SIGNED_KEM_REFRESH (expected 0 or 1)" >&2
    exit 2
    ;;
esac

case "$ALLOW_PERSISTENT_TRUST_MUTATION" in
  0|1) ;;
  *)
    echo "Unsupported SKYBRIDGE_SMOKE_ALLOW_PERSISTENT_TRUST_MUTATION=$ALLOW_PERSISTENT_TRUST_MUTATION (expected 0 or 1)" >&2
    exit 2
    ;;
esac

if [[ "$REQUIRE_SIGNED_KEM_REFRESH" != "$FORCE_SIGNED_KEM_REFRESH" ]]; then
  echo "SKYBRIDGE_SMOKE_REQUIRE_SIGNED_KEM_REFRESH and SKYBRIDGE_SMOKE_FORCE_SIGNED_KEM_REFRESH must both be 0 or both be 1." >&2
  exit 2
fi
if [[ "$FORCE_SIGNED_KEM_REFRESH" == "1" && "$ALLOW_PERSISTENT_TRUST_MUTATION" != "1" ]]; then
  echo "Forced signed KEM refresh mutates persistent trust and requires explicit SKYBRIDGE_SMOKE_ALLOW_PERSISTENT_TRUST_MUTATION=1." >&2
  exit 2
fi

case "$ALLOW_UNNOTARIZED_DMG_FOR_LAB" in
  0|1) ;;
  *)
    echo "Unsupported SKYBRIDGE_SMOKE_ALLOW_UNNOTARIZED_DMG_FOR_LAB=$ALLOW_UNNOTARIZED_DMG_FOR_LAB (expected 0 or 1)" >&2
    exit 2
    ;;
esac

if [[ "$EXPECT_PQC_REKEY" == "1" ]]; then
  echo "Real-device file-transfer smoke no longer supports SKYBRIDGE_SMOKE_EXPECT_PQC_REKEY=1 because strict PQC forbids classic bootstrap fallback/rekey as a success path." >&2
  echo "Use the default direct PQC path with injected lab trust, or SKYBRIDGE_SMOKE_USER_REALISTIC=1 with existing persisted user trust." >&2
  exit 2
fi

if [[ "$USER_REALISTIC" == "1" ]]; then
  if [[ "$MAC_HOST_MODE" != "signed-app" ]]; then
    echo "Realistic file-transfer smoke requires SKYBRIDGE_SMOKE_MAC_HOST_MODE=signed-app; use non-realistic mode for SwiftPM host diagnostics." >&2
    exit 2
  fi
  if [[ "$PRESERVE_INSTALL" != "1" ]]; then
    echo "Realistic file-transfer smoke requires SKYBRIDGE_SMOKE_PRESERVE_INSTALL=1 so Local Network/TCC and user trust state are not reset." >&2
    exit 2
  fi
fi

mkdir -p "$ARTIFACT_DIR"
chmod 0700 "$ARTIFACT_DIR"
mkdir -p "$SWIFTPM_CACHE_DIR" "$SWIFT_MODULE_CACHE_DIR"

pick_real_device_id() {
  python3 - <<'PY'
import json
import subprocess
import sys
import tempfile

def load_devicectl_device_list():
    with tempfile.NamedTemporaryFile(prefix="skybridge-file-transfer-devices-", suffix=".json") as handle:
        try:
            result = subprocess.run(
                ["xcrun", "devicectl", "list", "devices", "--json-output", handle.name],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=30,
            )
            if result.returncode != 0:
                print("devicectl JSON device list failed while selecting the real file-transfer target.", file=sys.stderr)
                raise SystemExit(1)
            handle.seek(0)
            return json.load(handle)
        except subprocess.TimeoutExpired as exc:
            print("devicectl JSON device list timed out while selecting the real file-transfer target.", file=sys.stderr)
            raise SystemExit(1)
        except (OSError, json.JSONDecodeError) as exc:
            print(f"devicectl JSON device list could not be read while selecting the real file-transfer target: {exc}", file=sys.stderr)
            raise SystemExit(1)

def installable_physical_ios_identifiers(payload):
    result = payload.get("result", {}) if isinstance(payload, dict) else {}
    devices = result.get("devices", []) if isinstance(result, dict) else []
    candidates = []
    for device in devices:
        if not isinstance(device, dict):
            continue
        if not is_connected_devicectl_device(device):
            continue
        if not is_physical_devicectl_device(device):
            continue
        if not is_ios_family_device(device):
            continue
        if not has_install_application_capability(device):
            continue
        identifier = (
            string_value(device.get("identifier"))
            or string_value(nested_value(device, "hardwareProperties", "udid"))
            or string_value(nested_value(device, "deviceProperties", "udid"))
        )
        if identifier:
            candidates.append((0 if is_ipad_devicectl_device(device) else 1, identifier))
    return [identifier for _, identifier in sorted(candidates)]

def is_connected_devicectl_device(device):
    connection = device.get("connectionProperties", {})
    if not isinstance(connection, dict):
        return False
    tunnel_state = string_value(connection.get("tunnelState")).lower()
    pairing_state = string_value(connection.get("pairingState")).lower()
    return tunnel_state == "connected" or pairing_state == "paired"

def is_physical_devicectl_device(device):
    hardware_reality = string_value(nested_value(device, "hardwareProperties", "reality")).lower()
    properties_reality = string_value(nested_value(device, "properties", "hardware", "reality")).lower()
    visibility_class = string_value(device.get("visibilityClass")).lower()
    provider = string_value(nested_value(device, "deviceProperties", "provider"))
    return (
        "physical" in {hardware_reality, properties_reality}
        and visibility_class != "simulators"
        and provider != "com.apple.CoreSimulator.SimulatorCoreDevicePlugin"
    )

def is_ios_family_device(device):
    hardware = device.get("hardwareProperties", {})
    platform = string_value(hardware.get("platform") if isinstance(hardware, dict) else "")
    return platform == "iOS" or is_ipad_devicectl_device(device) or is_iphone_devicectl_device(device)

def is_ipad_devicectl_device(device):
    return device_type(device).startswith("ipad")

def is_iphone_devicectl_device(device):
    return device_type(device).startswith("iphone")

def device_type(device):
    hardware = device.get("hardwareProperties", {})
    evidence = [
        hardware.get("deviceType") if isinstance(hardware, dict) else None,
        hardware.get("productType") if isinstance(hardware, dict) else None,
        hardware.get("marketingName") if isinstance(hardware, dict) else None,
    ]
    return " ".join(string_value(value).lower() for value in evidence)

def has_install_application_capability(device):
    capabilities = device.get("capabilities", [])
    if not isinstance(capabilities, list):
        return False
    return any(
        isinstance(capability, dict)
        and capability.get("featureIdentifier") == "com.apple.coredevice.feature.installapp"
        for capability in capabilities
    )

def nested_value(value, *keys):
    for key in keys:
        if not isinstance(value, dict):
            return None
        value = value.get(key)
    return value

def string_value(value):
    return value.strip() if isinstance(value, str) else ""

candidates = installable_physical_ios_identifiers(load_devicectl_device_list())
if candidates:
    print(candidates[0])
    raise SystemExit(0)

raise SystemExit("No connected installable physical iOS device found.")
PY
}

IOS_DEVICE_ID="${SKYBRIDGE_REAL_DEVICE_ID:-$(pick_real_device_id)}"
IOS_DEVICE_LABEL="$(skybridge_smoke_hash_label "$IOS_DEVICE_ID")"
SYSTEM_NAME_CHECK=(python3 "$ROOT_DIR/Scripts/check_apple_device_names.py" --device "$IOS_DEVICE_ID")
SYSTEM_NAMES_BEFORE=""
MAC_TARGET_NAME="${SKYBRIDGE_SMOKE_MAC_TARGET_NAME:-$(scutil --get ComputerName 2>/dev/null || hostname)}"
HOST_STATUS="$ARTIFACT_DIR/mac.status.log"
HOST_PQC_REPORT="$ARTIFACT_DIR/mac.pqc.json"
HOST_STDOUT="$ARTIFACT_DIR/mac.stdout.log"
HOST_STDERR="$ARTIFACT_DIR/mac.stderr.log"
IOS_STATUS_NAME="ios-real-device-${RUN_ID}.status.log"
IOS_STATUS_LOCAL="$ARTIFACT_DIR/$IOS_STATUS_NAME"
IOS_BUILD_LOG="$ARTIFACT_DIR/ios-build.log"
DEVICE_INFO_JSON="$ARTIFACT_DIR/device-info.json"
LAUNCH_RESULT_JSON="$ARTIFACT_DIR/ios-launch.json"
IOS_PROCESS_CLEANUP_RECEIPT="$ARTIFACT_DIR/ios-process-cleanup.json"
HOST_PID=""
IOS_CONSOLE_PID=""
IOS_CONSOLE_HANDLE_STARTED=0
IOS_CONSOLE_HANDLE_CAPTURED=0
PROCESS_OWNERSHIP_PRIVATE_DIR=""
MAC_PROCESS_IDENTITY=""
IOS_PROCESS_IDENTITY=""
IOS_CONSOLE_HANDLE_IDENTITY=""
IOS_CONSOLE_STDOUT=""
IOS_CONSOLE_STDERR=""
IOS_CONSOLE_CAPTURE_DIAGNOSTIC=""

initialize_process_ownership_session() {
  if [[ -n "$PROCESS_OWNERSHIP_PRIVATE_DIR" ]]; then
    echo "Private file-transfer process-ownership directory was initialized more than once." >&2
    return 1
  fi
  rm -f -- "$IOS_PROCESS_CLEANUP_RECEIPT"
  PROCESS_OWNERSHIP_PRIVATE_DIR="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/skybridge-file-transfer-process-ownership.XXXXXX")"
  MAC_PROCESS_IDENTITY="$PROCESS_OWNERSHIP_PRIVATE_DIR/mac-process-identity.json"
  IOS_PROCESS_IDENTITY="$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-process-identity.json"
  IOS_CONSOLE_HANDLE_IDENTITY="$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console-handle-identity.json"
  IOS_CONSOLE_STDOUT="$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console.stdout"
  IOS_CONSOLE_STDERR="$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console.stderr"
  IOS_CONSOLE_CAPTURE_DIAGNOSTIC="$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console-capture.log"
  chmod 0700 "$PROCESS_OWNERSHIP_PRIVATE_DIR"
}

destroy_process_ownership_session() {
  local cleanup_failed=0
  if [[ -n "$PROCESS_OWNERSHIP_PRIVATE_DIR" ]]; then
    local private_path
    for private_path in \
      "$MAC_PROCESS_IDENTITY" \
      "$IOS_PROCESS_IDENTITY" \
      "$IOS_CONSOLE_HANDLE_IDENTITY" \
      "$IOS_CONSOLE_STDOUT" \
      "$IOS_CONSOLE_STDERR" \
      "$IOS_CONSOLE_CAPTURE_DIAGNOSTIC"; do
      case "$private_path" in
        "$PROCESS_OWNERSHIP_PRIVATE_DIR/mac-process-identity.json"|\
        "$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-process-identity.json"|\
        "$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console-handle-identity.json"|\
        "$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console.stdout"|\
        "$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console.stderr"|\
        "$PROCESS_OWNERSHIP_PRIVATE_DIR/ios-console-capture.log")
          if [[ -e "$private_path" || -L "$private_path" ]] \
            && ! rm -f -- "$private_path"; then
            echo "Unable to remove a private file-transfer process-ownership record." >&2
            cleanup_failed=1
          fi
          ;;
        *)
          echo "Refusing to remove an unexpected file-transfer process-ownership path." >&2
          cleanup_failed=1
          ;;
      esac
    done
    if ! rmdir -- "$PROCESS_OWNERSHIP_PRIVATE_DIR" 2>/dev/null; then
      echo "Private file-transfer process-ownership directory is not empty or could not be removed." >&2
      cleanup_failed=1
    fi
  fi
  return "$cleanup_failed"
}

cleanup() {
  local original_status=$?
  local cleanup_status=0
  local ownership_cleanup_safe=1
  trap - EXIT

  if [[ "$IOS_CONSOLE_HANDLE_STARTED" == "1" ]] && ! terminate_ios_smoke_app; then
    cleanup_status=1
    ownership_cleanup_safe=0
    echo "failed stage=cleanup phase=ios-process reason=exact-process-exit-unverified" >&2
  fi
  if [[ -n "$HOST_PID" ]] && ! skybridge_mac_terminate_owned_process \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$HOST_PID" \
    "$MAC_PROCESS_IDENTITY" \
    "macOS file-transfer host"; then
    cleanup_status=1
    ownership_cleanup_safe=0
    echo "failed stage=cleanup phase=mac-process reason=exact-process-exit-unverified" >&2
  fi
  if (( ownership_cleanup_safe == 1 )); then
    if ! destroy_process_ownership_session; then
      cleanup_status=1
    fi
  else
    echo "Preserving private file-transfer process ownership diagnostics after unverifiable cleanup: $PROCESS_OWNERSHIP_PRIVATE_DIR" >&2
  fi

  if [[ -n "$SYSTEM_NAMES_BEFORE" ]] && ! "${SYSTEM_NAME_CHECK[@]}" --compare "$SYSTEM_NAMES_BEFORE"; then
    cleanup_status=1
  fi
  if (( original_status == 0 && cleanup_status != 0 )); then
    exit "$cleanup_status"
  fi
  if (( original_status != 0 )); then
    exit "$original_status"
  fi
}
trap cleanup EXIT

capture_host_context() {
  local label="$1"
  local safe_label
  safe_label="$(printf '%s' "$label" | tr -cs 'A-Za-z0-9_.-' '_')"

  echo "---- macOS host status tail ($HOST_STATUS) ----" >&2
  skybridge_smoke_tail_redacted "$IOS_DEVICE_LABEL" 120 "$HOST_STATUS" "$IOS_DEVICE_ID" >&2 || true
  echo "---- macOS host stdout tail ($HOST_STDOUT) ----" >&2
  skybridge_smoke_tail_redacted "$IOS_DEVICE_LABEL" 120 "$HOST_STDOUT" "$IOS_DEVICE_ID" >&2 || true
  echo "---- macOS host stderr tail ($HOST_STDERR) ----" >&2
  skybridge_smoke_tail_redacted "$IOS_DEVICE_LABEL" 120 "$HOST_STDERR" "$IOS_DEVICE_ID" >&2 || true

  if command -v log >/dev/null 2>&1; then
    local log_path="$ARTIFACT_DIR/mac-host-${safe_label}.system.log"
    local process_name="LocalLanInteropHost"
    if [[ "$MAC_HOST_MODE" == "signed-app" ]]; then
      process_name="SkyBridgeCompassApp"
    fi
    log show --style compact --last 2m --predicate "process == \"${process_name}\" || subsystem == \"com.skybridge.transfer\" || subsystem == \"com.skybridge.compass\"" >"$log_path" 2>/dev/null || true
    echo "---- macOS host system log tail ($log_path) ----" >&2
    skybridge_smoke_tail_redacted "$IOS_DEVICE_LABEL" 80 "$log_path" "$IOS_DEVICE_ID" >&2 || true
  fi

  if [[ -n "${HOST_PID:-}" ]] && skybridge_mac_owned_process_status \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$HOST_PID" \
    "$MAC_PROCESS_IDENTITY" >/dev/null 2>&1; then
    local sample_path="$ARTIFACT_DIR/mac-host-${safe_label}.sample.txt"
    sample "$HOST_PID" 2 -file "$sample_path" >/dev/null 2>&1 || true
    echo "    macOS host sample: $sample_path" >&2
  fi
}

host_process_running() {
  if [[ -z "${HOST_PID:-}" ]]; then
    return 0
  fi
  local ownership_status
  if skybridge_mac_owned_process_status \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$HOST_PID" \
    "$MAC_PROCESS_IDENTITY"; then
    ownership_status=0
  else
    ownership_status=$?
  fi
  if (( ownership_status != 0 )); then
    return 1
  fi

  local state
  state="$(ps -p "$HOST_PID" -o stat= 2>/dev/null | tr -d '[:space:]' || true)"
  [[ -n "$state" && "$state" != Z* ]]
}

host_completed_file_transfer_smoke() {
  [[ -f "$HOST_STATUS" ]] || return 1
  if [[ "$REQUIRE_MAC_INITIATED_RECONNECT" == "1" ]]; then
    grep -qE 'success .*fileTransfer=1 .*macInitiatedTransfer=1 .*macReconnectRoute=(control:[^[:space:]]+|bonjour-transfer)' "$HOST_STATUS"
  else
    grep -qE 'success .*fileTransfer=1' "$HOST_STATUS"
  fi
}

open_supports_env() {
  local help_text
  help_text="$(open -h 2>&1 || true)"
  grep -q -- '--env' <<<"$help_text"
}

has_file_transfer_failure_without_phase() {
  local path="$1"
  [[ -f "$path" ]] || return 1
  awk '/failed stage=file-transfer/ && $0 !~ /phase=/ { found=1 } END { exit found ? 0 : 1 }' "$path"
}

print_ios_status_tail() {
  skybridge_smoke_tail_redacted "$IOS_DEVICE_LABEL" 120 "$IOS_STATUS_LOCAL" "$IOS_DEVICE_ID" >&2 || true
}

wait_for_file_pattern() {
  local path="$1"
  local pattern="$2"
  local timeout_seconds="$3"
  local label="$4"
  local started_at
  started_at="$(date +%s)"
  while true; do
    copy_ios_status
    if [[ "$IOS_CONSOLE_HANDLE_STARTED" == "1" ]] \
      && ! ios_console_handle_is_exact_and_running; then
      echo "Exact iOS console launch handle exited or became unverifiable before ${label}." >&2
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE 'failed stage=file-transfer phase=unknown' "$IOS_STATUS_LOCAL"; then
      echo "Detected file-transfer instrumentation gap while waiting for ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if has_file_transfer_failure_without_phase "$IOS_STATUS_LOCAL"; then
      echo "Detected file-transfer missing phase while waiting for ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE 'failed stage=' "$IOS_STATUS_LOCAL"; then
      echo "Detected iOS failure while waiting for ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$path" ]] && grep -qE 'failed stage=file-transfer phase=unknown' "$path"; then
      echo "Detected file-transfer instrumentation gap while waiting for ${label}: ${path}" >&2
      echo "---- iOS status tail ($IOS_STATUS_LOCAL) ----" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if has_file_transfer_failure_without_phase "$path"; then
      echo "Detected file-transfer missing phase while waiting for ${label}: ${path}" >&2
      echo "---- iOS status tail ($IOS_STATUS_LOCAL) ----" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$path" ]] && grep -qE 'failed stage=' "$path"; then
      echo "Detected failure while waiting for ${label}: ${path}" >&2
      echo "---- iOS status tail ($IOS_STATUS_LOCAL) ----" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$path" ]] && grep -qE "$pattern" "$path"; then
      return 0
    fi
    if ! host_process_running; then
      echo "macOS host exited before ${label}: ${path}" >&2
      copy_ios_status
      echo "---- iOS status tail ($IOS_STATUS_LOCAL) ----" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if (( "$(date +%s)" - started_at >= timeout_seconds )); then
      echo "Timed out waiting for ${label}: ${path}" >&2
      copy_ios_status
      echo "---- iOS status tail ($IOS_STATUS_LOCAL) ----" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    sleep 1
  done
}

copy_ios_status() {
  rm -f "$IOS_STATUS_LOCAL"
  xcrun devicectl device copy from \
    --device "$IOS_DEVICE_ID" \
    --domain-type appDataContainer \
    --domain-identifier "$IOS_BUNDLE_ID" \
    --source "Library/Caches/$IOS_STATUS_NAME" \
    --destination "$IOS_STATUS_LOCAL" >/dev/null 2>&1 || true
}

wait_for_ios_status_pattern() {
  local pattern="$1"
  local timeout_seconds="$2"
  local label="$3"
  local started_at
  started_at="$(date +%s)"
  while true; do
    copy_ios_status
    if [[ "$IOS_CONSOLE_HANDLE_STARTED" == "1" ]] \
      && ! ios_console_handle_is_exact_and_running; then
      echo "Exact iOS console launch handle exited or became unverifiable before ${label}." >&2
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE 'failed stage=file-transfer phase=unknown' "$IOS_STATUS_LOCAL"; then
      echo "Detected file-transfer instrumentation gap while waiting for ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if has_file_transfer_failure_without_phase "$IOS_STATUS_LOCAL"; then
      echo "Detected file-transfer missing phase while waiting for ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE 'failed stage=' "$IOS_STATUS_LOCAL"; then
      echo "Detected iOS failure while waiting for ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE "$pattern" "$IOS_STATUS_LOCAL"; then
      return 0
    fi
    if ! host_process_running; then
      if host_completed_file_transfer_smoke; then
        if (( "$(date +%s)" - started_at >= timeout_seconds )); then
          echo "Timed out waiting for ${label} after macOS host completed file-transfer smoke: ${IOS_STATUS_LOCAL}" >&2
          print_ios_status_tail
          capture_host_context "$label"
          return 1
        fi
        sleep 2
        continue
      fi
      echo "macOS host exited before ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    if (( "$(date +%s)" - started_at >= timeout_seconds )); then
      echo "Timed out waiting for ${label}: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "$label"
      return 1
    fi
    sleep 2
  done
}

print_pib1_operator_code() {
  local ios_line=""
  local host_line=""
  local code=""
  local fingerprint=""

  if [[ -f "$IOS_STATUS_LOCAL" ]]; then
    ios_line="$(grep -E 'PIB-1 protocol identity binding signature verified: .*code=[0-9]{6}' "$IOS_STATUS_LOCAL" 2>/dev/null | tail -n 1 || true)"
  fi
  if [[ -f "$HOST_STATUS" ]]; then
    host_line="$(grep -E 'PIB-1 (requester protocol identity approval required|requester protocol identity pinned|protocol identity binding served): .*code=[0-9]{6}' "$HOST_STATUS" 2>/dev/null | tail -n 1 || true)"
  fi

  code="$(printf '%s\n%s\n' "$ios_line" "$host_line" | sed -nE 's/.*code=([0-9]{6}).*/\1/p' | head -n 1)"
  fingerprint="$(printf '%s\n%s\n' "$ios_line" "$host_line" | sed -nE 's/.*fingerprint=([0-9A-Fa-f]+).*/\1/p' | head -n 1)"

  if [[ -n "$code" ]]; then
    echo "==> PIB-1 SAS code: ${code}. Compare the same six digits on Mac and iOS; approve on Mac first if prompted, then approve on iOS within ${PIB_APPROVAL_TIMEOUT_SECONDS}s."
    if [[ -n "$fingerprint" ]]; then
      echo "==> PIB-1 protocol identity fingerprint: ${fingerprint}"
    fi
  fi
}

wait_for_optional_protocol_identity_binding() {
  local timeout_seconds="$1"
  local started_at
  local ios_skr_pinned_protocol_identity_pattern='SKR-1 signed LAN KEM refresh (smoke-evidence: .*source=signed_lan_kem_refresh .*pinnedProtocolIdentity=1 .*signature=verified .*requestHash=bound|verified and imported: .*pinnedProtocolIdentity=1 .*signature=verified .*requestHash=bound)'
  started_at="$(date +%s)"
  while true; do
    copy_ios_status
    if [[ "$IOS_CONSOLE_HANDLE_STARTED" == "1" ]] \
      && ! ios_console_handle_is_exact_and_running; then
      echo "Exact iOS console launch handle exited or became unverifiable while waiting for SKR-1 or PIB-1 evidence." >&2
      capture_host_context "SKR-1 or PIB-1"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE 'failed stage=file-transfer phase=unknown' "$IOS_STATUS_LOCAL"; then
      echo "Detected file-transfer instrumentation gap while waiting for SKR-1 or PIB-1: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "SKR-1 or PIB-1"
      return 1
    fi
    if has_file_transfer_failure_without_phase "$IOS_STATUS_LOCAL"; then
      echo "Detected file-transfer missing phase while waiting for SKR-1 or PIB-1: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "SKR-1 or PIB-1"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE 'failed stage=' "$IOS_STATUS_LOCAL"; then
      echo "Detected iOS failure while waiting for SKR-1 or PIB-1: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "SKR-1 or PIB-1"
      return 1
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] && grep -qE 'PIB-1 protocol identity binding request: .*lifecycle=identity-oob>request' "$IOS_STATUS_LOCAL"; then
      echo "==> PIB-1 protocol identity binding required; waiting for Mac requester pin, SAS verification, and iOS protocol identity pin"
      wait_for_file_pattern "$HOST_STATUS" 'PIB-1 (requester protocol identity approval required: .*lifecycle=identity-oob>awaiting-requester-approval|requester protocol identity pinned: .*lifecycle=identity-oob>requester-pinned|protocol identity binding served: .*lifecycle=identity-oob>served)' "$timeout_seconds" "macOS PIB-1 requester approval prompt"
      copy_ios_status
      print_pib1_operator_code
      wait_for_file_pattern "$HOST_STATUS" 'PIB-1 requester protocol identity pinned: .*lifecycle=identity-oob>requester-pinned' "$timeout_seconds" "macOS PIB-1 requester pinned"
      wait_for_file_pattern "$HOST_STATUS" 'PIB-1 protocol identity binding served: .*lifecycle=identity-oob>served' "$timeout_seconds" "macOS PIB-1 served"
      wait_for_ios_status_pattern "(PIB-1 protocol identity binding signature verified: .*lifecycle=identity-oob>verified|${ios_skr_pinned_protocol_identity_pattern})" "$timeout_seconds" "iOS PIB-1 signature verified or SKR-1 pinned identity proof"
      copy_ios_status
      print_pib1_operator_code
      wait_for_ios_status_pattern "(PIB-1 protocol identity binding (pinned|operator approved): .*lifecycle=identity-oob>pinned|${ios_skr_pinned_protocol_identity_pattern})" "$timeout_seconds" "iOS PIB-1 pinned or SKR-1 pinned identity proof"
      return 0
    fi
    if [[ -f "$IOS_STATUS_LOCAL" ]] \
      && grep -qE 'SKR-1 signed LAN KEM refresh request: .*lifecycle=missing-kem>request' "$IOS_STATUS_LOCAL" \
      && [[ -f "$HOST_STATUS" ]] \
      && grep -qE 'SKR-1 signed LAN KEM refresh served: .*lifecycle=request>served' "$HOST_STATUS"; then
      return 0
    fi
    if ! host_process_running; then
      echo "macOS host exited before SKR-1 or PIB-1 evidence: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "SKR-1 or PIB-1"
      return 1
    fi
    if (( "$(date +%s)" - started_at >= timeout_seconds )); then
      echo "Timed out waiting for SKR-1 or PIB-1 evidence: ${IOS_STATUS_LOCAL}" >&2
      print_ios_status_tail
      capture_host_context "SKR-1 or PIB-1"
      return 1
    fi
    sleep 2
  done
}

launch_result_indicates_ios_profile_trust_failure() {
  { [[ -f "$LAUNCH_RESULT_JSON" ]] \
      && grep -qE 'invalid code signature|inadequate entitlements|profile has not been explicitly trusted' "$LAUNCH_RESULT_JSON"; } \
    || { [[ -f "$IOS_CONSOLE_STDERR" ]] \
      && grep -qE 'invalid code signature|inadequate entitlements|profile has not been explicitly trusted' "$IOS_CONSOLE_STDERR"; }
}

launch_result_indicates_locked_device() {
  { [[ -f "$LAUNCH_RESULT_JSON" ]] \
      && grep -qE 'Locked|could not be unlocked|device.*locked|Device.*locked' "$LAUNCH_RESULT_JSON"; } \
    || { [[ -f "$IOS_CONSOLE_STDERR" ]] \
      && grep -qE 'Locked|could not be unlocked|device.*locked|Device.*locked' "$IOS_CONSOLE_STDERR"; }
}

ios_console_handle_is_exact_and_running() {
  local handle_state=0
  [[ "$IOS_CONSOLE_HANDLE_CAPTURED" == "1" ]] || return 1
  if skybridge_ios_console_handle_status \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$IOS_CONSOLE_PID" \
    "$IOS_CONSOLE_HANDLE_IDENTITY" >/dev/null 2>&1; then
    handle_state=1
  fi
  [[ "$handle_state" == "1" ]]
}

write_ios_process_cleanup_receipt() {
  python3 - "$IOS_PROCESS_CLEANUP_RECEIPT" <<'PY'
import json
import os
import pathlib
import tempfile
import sys

output = pathlib.Path(sys.argv[1])
payload = {
    "cleanupComplete": True,
    "exactConsoleHandle": True,
    "pidOnlySignal": False,
    "remoteAbsenceProven": True,
    "schemaVersion": 1,
}
descriptor, temporary_name = tempfile.mkstemp(prefix=f".{output.name}.", dir=output.parent)
temporary = pathlib.Path(temporary_name)
try:
    os.fchmod(descriptor, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8", closefd=True) as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, output)
finally:
    if temporary.exists():
        temporary.unlink()
PY
}

terminate_ios_smoke_app() {
  local exited_ios_pid

  if [[ "$IOS_CONSOLE_HANDLE_CAPTURED" != "1" ]] \
    || [[ -z "$IOS_CONSOLE_PID" ]] \
    || [[ ! -f "$IOS_CONSOLE_HANDLE_IDENTITY" ]]; then
    echo "Refusing iOS file-transfer cleanup because exact console-handle ownership was not captured." >&2
    return 1
  fi

  local handle_status
  if skybridge_ios_console_handle_status \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$IOS_CONSOLE_PID" \
    "$IOS_CONSOLE_HANDLE_IDENTITY"; then
    handle_status=0
  else
    handle_status=$?
  fi
  case "$handle_status" in
    0)
      if ! skybridge_ios_signal_console_handle \
        "$PROCESS_OWNERSHIP_HELPER" \
        "$IOS_CONSOLE_PID" \
        "$IOS_CONSOLE_HANDLE_IDENTITY"; then
        echo "Failed to signal the exact iOS file-transfer console launch handle." >&2
        return 1
      fi
      ;;
    1)
      wait "$IOS_CONSOLE_PID" >/dev/null 2>&1 || true
      ;;
    *)
      echo "Refusing iOS file-transfer cleanup because the console launch handle is unverifiable." >&2
      return 1
      ;;
  esac

  if ! skybridge_ios_wait_console_handle_exit \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$IOS_CONSOLE_PID" \
    "$IOS_CONSOLE_HANDLE_IDENTITY" \
    15; then
    return 1
  fi
  if ! skybridge_ios_capture_exited_console_identity \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$LAUNCH_RESULT_JSON" \
    "$IOS_APP_PATH" \
    "$IOS_PROCESS_IDENTITY"; then
    echo "Unable to capture the exited iOS file-transfer launch identity." >&2
    return 1
  fi
  if ! exited_ios_pid="$(python3 "$PROCESS_OWNERSHIP_HELPER" identity-pid \
    --platform ios \
    --identity "$IOS_PROCESS_IDENTITY")" \
    || ! [[ "$exited_ios_pid" =~ ^[1-9][0-9]*$ ]]; then
    echo "Unable to read the exited iOS file-transfer launch PID evidence." >&2
    return 1
  fi
  if ! skybridge_ios_require_app_absent_after_handle_exit \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$IOS_DEVICE_ID" \
    "$IOS_APP_PATH" \
    "$PROCESS_OWNERSHIP_PRIVATE_DIR" \
    "$DEVICECTL_TIMEOUT_SECONDS"; then
    return 1
  fi
  if ! write_ios_process_cleanup_receipt; then
    echo "Unable to write the iOS file-transfer process-cleanup receipt." >&2
    return 1
  fi

  IOS_CONSOLE_HANDLE_STARTED=0
  IOS_CONSOLE_HANDLE_CAPTURED=0
  return 0
}

launch_ios_smoke_app() {
  local started_at
  local attempt=1
  local handle_status

  started_at="$(date +%s)"
  while true; do
    if ! skybridge_ios_require_fresh_app_launch \
      "$PROCESS_OWNERSHIP_HELPER" \
      "$IOS_DEVICE_ID" \
      "$IOS_APP_PATH" \
      "$PROCESS_OWNERSHIP_PRIVATE_DIR" \
      "$DEVICECTL_TIMEOUT_SECONDS"; then
      return 1
    fi
    skybridge_ios_start_console_launch \
      "$IOS_DEVICE_ID" \
      "$IOS_BUNDLE_ID" \
      "$IOS_ENV_JSON" \
      "$IOS_CONSOLE_TOTAL_TIMEOUT_SECONDS" \
      "$LAUNCH_RESULT_JSON" \
      "$IOS_CONSOLE_STDOUT" \
      "$IOS_CONSOLE_STDERR" \
      IOS_CONSOLE_PID
    IOS_CONSOLE_HANDLE_STARTED=1

    if skybridge_ios_capture_console_handle \
      "$PROCESS_OWNERSHIP_HELPER" \
      "$IOS_CONSOLE_PID" \
      "$IOS_CONSOLE_HANDLE_IDENTITY" \
      "$IOS_CONSOLE_CAPTURE_DIAGNOSTIC" \
      "$IOS_CONSOLE_HANDLE_CAPTURE_TIMEOUT_SECONDS"; then
      IOS_CONSOLE_HANDLE_CAPTURED=1
      sleep 0.5
      if skybridge_ios_console_handle_status \
        "$PROCESS_OWNERSHIP_HELPER" \
        "$IOS_CONSOLE_PID" \
        "$IOS_CONSOLE_HANDLE_IDENTITY" >/dev/null 2>&1; then
        return 0
      fi
      handle_status=$?
      echo "iOS console launch handle exited or became unverifiable during startup: status=$handle_status" >&2
    elif kill -0 "$IOS_CONSOLE_PID" >/dev/null 2>&1; then
      echo "iOS console launch handle is alive but exact ownership capture failed; refusing PID-only cleanup." >&2
      return 1
    else
      wait "$IOS_CONSOLE_PID" >/dev/null 2>&1 || true
      IOS_CONSOLE_HANDLE_STARTED=0
    fi

    if launch_result_indicates_ios_profile_trust_failure; then
      echo "iOS smoke app launch failed at launch stage: code signature/profile/trust rejected by device." >&2
      echo "This is a real-device precondition failure, not a file-transfer/network pass." >&2
      skybridge_smoke_cat_redacted "$IOS_DEVICE_LABEL" "$LAUNCH_RESULT_JSON" "$IOS_DEVICE_ID" >&2 || true
      capture_host_context "iOS app launch signing"
      return 1
    fi

    if launch_result_indicates_locked_device; then
      if (( "$(date +%s)" - started_at >= IOS_LAUNCH_TIMEOUT_SECONDS )); then
        echo "Timed out launching iOS smoke app because the real device stayed locked for ${IOS_LAUNCH_TIMEOUT_SECONDS}s." >&2
        echo "Unlock the iPad/iPhone and rerun the same CLI command; this is a real-device precondition, not a transfer pass." >&2
        skybridge_smoke_cat_redacted "$IOS_DEVICE_LABEL" "$LAUNCH_RESULT_JSON" "$IOS_DEVICE_ID" >&2 || true
        capture_host_context "iOS app launch locked"
        return 1
      fi

      echo "    iOS launch attempt ${attempt} was denied because the device is locked; unlock the device, keeping it on the home screen, and waiting..." >&2
      attempt=$((attempt + 1))
      IOS_CONSOLE_HANDLE_CAPTURED=0
      rm -f -- "$IOS_CONSOLE_HANDLE_IDENTITY"
      sleep 5
      continue
    fi

    echo "iOS smoke app launch failed before transfer validation." >&2
    skybridge_smoke_cat_redacted "$IOS_DEVICE_LABEL" "$LAUNCH_RESULT_JSON" "$IOS_DEVICE_ID" >&2 || true
    capture_host_context "iOS app launch"
    return 1
  done
}

capture_device_info() {
  local attempts="${SKYBRIDGE_SMOKE_DEVICE_INFO_ATTEMPTS:-3}"
  local attempt
  for attempt in $(seq 1 "$attempts"); do
    if skybridge_smoke_write_redacted_devicectl_devices "$IOS_DEVICE_LABEL" "$DEVICE_INFO_JSON" "$IOS_DEVICE_ID"; then
      return 0
    fi
    echo "    devicectl JSON device list failed (${attempt}/${attempts})" >&2
    sleep 2
  done

  echo "    warning: continuing after devicectl JSON device list failed" >&2
  xcrun devicectl list devices 2>&1 \
    | skybridge_smoke_redact_stream "$IOS_DEVICE_LABEL" "$IOS_DEVICE_ID" \
      >"$ARTIFACT_DIR/device-info.txt" || true
  python3 - "$DEVICE_INFO_JSON" <<'PY'
import json
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump({"deviceInfoCapture": "failed"}, handle)
PY
}

SYSTEM_NAMES_BEFORE="$("${SYSTEM_NAME_CHECK[@]}")"
initialize_process_ownership_session

echo "==> Artifacts: $ARTIFACT_DIR"
echo "==> Real device: $IOS_DEVICE_LABEL"
echo "==> Run ID: $RUN_ID"
echo "==> Host preferred suite: $HOST_PREFERRED_SUITE"
echo "==> iOS preferred suite: $IOS_PREFERRED_SUITE"
echo "==> Mac host mode: $MAC_HOST_MODE"
if [[ "$USER_REALISTIC" == "1" ]]; then
  echo "==> Mode: user-realistic (persistent keychain, SKR-1 signed LAN KEM refresh, no raw peer trust injection, no auto-approval, no compatibility preference mutation)"
else
  echo "==> Mode: lab smoke (in-memory keychain and injected KEM material; unpinned PIB-1 approval remains manual)"
fi
echo "==> Signed KEM refresh required: $REQUIRE_SIGNED_KEM_REFRESH"
echo "==> Force signed KEM refresh by clearing KEM cache: $FORCE_SIGNED_KEM_REFRESH (explicit trust mutation approval: $ALLOW_PERSISTENT_TRUST_MUTATION)"
echo "==> OOB QR KEM bootstrap: removed (PIB-1 SAS + SKR-1 only)"
if [[ -n "$EXPECTED_TARGET_SUITE" ]]; then
  echo "==> Expected negotiated suite: $EXPECTED_TARGET_SUITE"
fi
echo "==> Expect PQC rekey: $EXPECT_PQC_REKEY"
echo "==> Require macOS-initiated reconnect: $REQUIRE_MAC_INITIATED_RECONNECT"
echo "==> Preserve installed app: $PRESERVE_INSTALL"
echo "==> Allow unnotarized DMG for lab diagnostics: $ALLOW_UNNOTARIZED_DMG_FOR_LAB"
echo "==> Host startup timeout: ${HOST_STARTUP_TIMEOUT_SECONDS}s"
echo "==> iOS launch timeout: ${IOS_LAUNCH_TIMEOUT_SECONDS}s"
echo "==> Mac host total timeout: ${HOST_TOTAL_TIMEOUT_SECONDS}s"

echo "==> Inspecting connected device"
capture_device_info

if [[ "$MAC_HOST_MODE" == "swiftpm-host" ]]; then
  echo "==> Checking Apple PQC SDK gate for macOS file-transfer host"
  skybridge_configure_optional_apple_pqc_sdk_compile_gate macosx
  if [[ "${SKYBRIDGE_ENABLE_APPLE_PQC_SDK:-0}" != "1" ]]; then
    echo "Apple PQC SDK symbol probe failed for the macOS file-transfer host; refusing to build an X-Wing smoke host without HAS_APPLE_PQC_SDK." >&2
    echo "probeMode=${SKYBRIDGE_PQC_PROBE_MODE:-unknown} sdk=${SKYBRIDGE_PQC_SDK_VER:-unknown} target=${SKYBRIDGE_PQC_SWIFT_TARGET:-unknown} error=${SKYBRIDGE_PQC_PROBE_ERROR:-}" >&2
    exit 1
  fi
  echo "==> Apple PQC SDK gate passed: mode=${SKYBRIDGE_PQC_PROBE_MODE:-unknown} sdk=${SKYBRIDGE_PQC_SDK_VER:-unknown} target=${SKYBRIDGE_PQC_SWIFT_TARGET:-unknown}"

  echo "==> Building macOS LAN host"
  (
    cd "$ROOT_DIR"
    SWIFTPM_CACHE_PATH="$SWIFTPM_CACHE_DIR" \
    CLANG_MODULE_CACHE_PATH="$SWIFT_MODULE_CACHE_DIR" \
    SWIFT_MODULE_CACHE_PATH="$SWIFT_MODULE_CACHE_DIR" \
    "$XCODE_SWIFT_BIN" build \
      --disable-dependency-cache \
      --manifest-cache local \
      --scratch-path "$SMOKE_BUILD_DIR" \
      -Xswiftc -warnings-as-errors \
      --product LocalLanInteropHost
  ) >"$ARTIFACT_DIR/macos-build.log"

  MAC_APP_BIN="$SMOKE_BUILD_DIR/debug/LocalLanInteropHost"
  if [[ ! -x "$MAC_APP_BIN" ]]; then
    echo "macOS LAN host executable not found: $MAC_APP_BIN" >&2
    exit 1
  fi
else
  MAC_APP_BUNDLE="${SKYBRIDGE_SMOKE_MAC_APP_PATH:-$ROOT_DIR/dist/SkyBridge Compass Pro.app}"
  MAC_APP_BIN="$MAC_APP_BUNDLE/Contents/MacOS/SkyBridgeCompassApp"
  if [[ ! -x "$MAC_APP_BIN" ]]; then
    echo "Signed macOS app host not found: $MAC_APP_BIN" >&2
    echo "Build and notarize the DMG first, or set SKYBRIDGE_SMOKE_MAC_HOST_MODE=swiftpm-host for lab diagnostics." >&2
    exit 2
  fi
  echo "==> Verifying signed macOS app host"
  codesign --verify --strict --deep --verbose=2 "$MAC_APP_BUNDLE" >"$ARTIFACT_DIR/macos-host-codesign.log" 2>&1
  if [[ "$USER_REALISTIC" == "1" ]]; then
    echo "==> Verifying signed macOS app host against release DMG"
    readiness_args=(
      --app-path "$MAC_APP_BUNDLE"
      --package-integrity-only
    )
    if [[ "$ALLOW_UNNOTARIZED_DMG_FOR_LAB" != "1" ]]; then
      readiness_args+=(--require-notarization)
    fi
    if [[ -n "${SKYBRIDGE_SMOKE_MAC_DMG_PATH:-}" ]]; then
      readiness_args+=(--dmg-path "$SKYBRIDGE_SMOKE_MAC_DMG_PATH")
    fi
    if [[ "$ALLOW_UNNOTARIZED_DMG_FOR_LAB" == "1" ]]; then
      echo "    release readiness notarization failure is allowed for this lab run only"
    fi
    "$ROOT_DIR/Scripts/check_macos_release_readiness.sh" "${readiness_args[@]}" >"$ARTIFACT_DIR/macos-release-readiness.log" 2>&1
  fi
  skybridge_bind_macos_release_candidate_evidence \
    "$ROOT_DIR" \
    "$MAC_APP_BUNDLE" \
    "$ARTIFACT_DIR" \
    "$((1 - USER_REALISTIC))"
  if [[ "$USER_REALISTIC" == "1" ]]; then
    echo "Formal file-transfer evidence is unavailable until the normal SkyBridgeCompassApp product UI owns the measured transfer session without DEBUG or SKYBRIDGE_TESTING." >&2
    echo "LocalP2PFileTransferSmokeHarness remains diagnostic-only and cannot produce release evidence." >&2
    exit 2
  fi
fi

echo "==> Starting macOS LAN host"
HOST_ROLE="mac-host"
if [[ "$MAC_HOST_MODE" == "signed-app" ]]; then
  HOST_ROLE="mac-p2p-host"
fi
HOST_ENV=(
  "SB_PQC_PREFERRED_SUITE=$HOST_PREFERRED_SUITE"
  "SKYBRIDGE_SMOKE_ROLE=$HOST_ROLE"
  "SKYBRIDGE_SMOKE_STATUS_FILE=$HOST_STATUS"
  "SKYBRIDGE_SMOKE_PQC_REPORT_FILE=$HOST_PQC_REPORT"
  "SKYBRIDGE_SMOKE_EXPECT_FILE_TRANSFER=1"
  "SKYBRIDGE_SMOKE_EXPECT_PQC_REKEY=$EXPECT_PQC_REKEY"
  "SKYBRIDGE_SMOKE_EXPECT_TARGET_SUITE=$EXPECTED_TARGET_SUITE"
  "SKYBRIDGE_SMOKE_FILE_TRANSFER_RUN_ID=$RUN_ID"
  "SKYBRIDGE_SMOKE_REQUIRE_MAC_INITIATED_RECONNECT=$REQUIRE_MAC_INITIATED_RECONNECT"
  "SKYBRIDGE_SMOKE_REQUIRE_SIGNED_KEM_REFRESH=$REQUIRE_SIGNED_KEM_REFRESH"
  "SKYBRIDGE_SMOKE_TIMEOUT_SECONDS=$HOST_TOTAL_TIMEOUT_SECONDS"
  "LLVM_PROFILE_FILE=$ARTIFACT_DIR/mac-host-%p.profraw"
)
if [[ "$MAC_HOST_MODE" == "signed-app" ]]; then
  HOST_ENV+=(
    "SKYBRIDGE_SMOKE_AUTO_EXIT=1"
  )
fi
if [[ "$USER_REALISTIC" != "1" ]]; then
  HOST_ENV+=(
    "SKYBRIDGE_KEYCHAIN_IN_MEMORY=1"
    "SKYBRIDGE_SMOKE_ENABLE_COMPATIBILITY_MODE=1"
  )
fi
if [[ "$MAC_HOST_MODE" == "signed-app" ]]; then
  echo "    launching signed app bundle through LaunchServices"
  printf 'launch signed-app method=LaunchServices bundle=%s\n' "$MAC_APP_BUNDLE" >>"$HOST_STATUS"
  if ! skybridge_mac_require_executable_absent \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$MAC_APP_BIN" \
    "signed macOS file-transfer host"; then
    exit 1
  fi
  if ! open_supports_env; then
    echo "This macOS open(1) does not support --env, so signed-app smoke cannot launch through LaunchServices with a realistic environment." >&2
    echo "Use a newer macOS/Xcode toolchain or add an app-level smoke config file reader before running signed-app smoke." >&2
    exit 2
  fi
  if [[ "$USER_REALISTIC" == "1" ]]; then
    echo "    foregrounding signed app so PIB-1 requester approval is visible"
    printf 'launch signed-app approvalSurface=foreground\n' >>"$HOST_STATUS"
    OPEN_ARGS=(--stdout "$HOST_STDOUT" --stderr "$HOST_STDERR")
  else
    OPEN_ARGS=(-g --stdout "$HOST_STDOUT" --stderr "$HOST_STDERR")
  fi
  for pair in "${HOST_ENV[@]}"; do
    OPEN_ARGS+=(--env "$pair")
  done
  OPEN_ARGS+=("$MAC_APP_BUNDLE")
  if ! open "${OPEN_ARGS[@]}"; then
    echo "LaunchServices failed to open signed macOS app host: $MAC_APP_BUNDLE" >&2
    capture_host_context "macOS host LaunchServices start"
    exit 1
  fi
  if ! skybridge_mac_wait_for_single_exact_process \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$MAC_APP_BIN" \
    "$HOST_STARTUP_TIMEOUT_SECONDS" \
    HOST_PID \
    "signed macOS file-transfer host"; then
    echo "Timed out waiting for signed macOS app host process after LaunchServices open" >&2
    capture_host_context "macOS host process start"
    exit 1
  fi
  echo "    signed app host pid: $HOST_PID"
else
  if ! skybridge_mac_require_executable_absent \
    "$PROCESS_OWNERSHIP_HELPER" \
    "$MAC_APP_BIN" \
    "macOS file-transfer diagnostic host"; then
    exit 1
  fi
  env "${HOST_ENV[@]}" "$MAC_APP_BIN" >"$HOST_STDOUT" 2>"$HOST_STDERR" &
  HOST_PID="$!"
fi
if ! skybridge_mac_capture_owned_process \
  "$PROCESS_OWNERSHIP_HELPER" \
  "$HOST_PID" \
  "$MAC_APP_BIN" \
  "$MAC_PROCESS_IDENTITY" \
  "macOS file-transfer host"; then
  exit 1
fi

wait_for_file_pattern "$HOST_STATUS" 'identity ready device=' "$HOST_STARTUP_TIMEOUT_SECONDS" "macOS host identity"
wait_for_file_pattern "$HOST_STATUS" 'ready discovery=_skybridge._tcp' "$HOST_STARTUP_TIMEOUT_SECONDS" "macOS host ready"
wait_for_file_pattern "$HOST_PQC_REPORT" '"deviceId"' "$HOST_STARTUP_TIMEOUT_SECONDS" "macOS PQC report"
MAC_QR_CONNECT_LINK=""

echo "==> Parsing macOS PQC report"
REPORT_DATA="$(python3 - "$HOST_PQC_REPORT" <<'PY'
import json
import sys

report = json.load(open(sys.argv[1], "r", encoding="utf-8"))
keys = {
    int(entry.get("suiteWireId", -1)): entry.get("publicKeyBase64", "")
    for entry in report.get("keys", [])
}
print(report.get("deviceId", ""))
print(keys.get(0x0001, ""))
print(keys.get(0x0101, ""))
print(keys.get(0x0102, ""))
PY
)"

MAC_PQC_DEVICE_ID="$(printf '%s\n' "$REPORT_DATA" | sed -n '1p')"
MAC_PQC_XWING_PUBLIC_KEY_BASE64="$(printf '%s\n' "$REPORT_DATA" | sed -n '2p')"
MAC_PQC_MLKEM768_PUBLIC_KEY_BASE64="$(printf '%s\n' "$REPORT_DATA" | sed -n '3p')"
MAC_PQC_MLKEM768FS_PUBLIC_KEY_BASE64="$(printf '%s\n' "$REPORT_DATA" | sed -n '4p')"

if [[ -z "$MAC_PQC_DEVICE_ID" ]]; then
  echo "PQC report is missing deviceId: $HOST_PQC_REPORT" >&2
  exit 1
fi

if [[ -z "$MAC_PQC_XWING_PUBLIC_KEY_BASE64" && -z "$MAC_PQC_MLKEM768_PUBLIC_KEY_BASE64" && -z "$MAC_PQC_MLKEM768FS_PUBLIC_KEY_BASE64" ]]; then
  echo "PQC report has no KEM public keys; refusing a fake pass: $HOST_PQC_REPORT" >&2
  exit 1
fi

case "$(printf '%s' "$HOST_PREFERRED_SUITE" | tr '[:upper:]' '[:lower:]')" in
  xwing|x-wing|hybrid|x-wing+mldsa65|x-wing+ml-dsa-65)
    if [[ -z "$MAC_PQC_XWING_PUBLIC_KEY_BASE64" ]]; then
      echo "Host preferred suite is X-Wing, but macOS PQC report is missing suite 0x0001 key: $HOST_PQC_REPORT" >&2
      exit 1
    fi
    ;;
  mlkem|ml-kem|ml-kem-768|mlkem768)
    if [[ -z "$MAC_PQC_MLKEM768_PUBLIC_KEY_BASE64" && -z "$MAC_PQC_MLKEM768FS_PUBLIC_KEY_BASE64" ]]; then
      echo "Host preferred suite is ML-KEM, but macOS PQC report is missing suite 0x0101/0x0102 key: $HOST_PQC_REPORT" >&2
      exit 1
    fi
    ;;
esac

if [[ "$USER_REALISTIC" == "1" ]]; then
  if [[ -z "$IOS_RELEASE_ARCHIVE_IDENTITY" || -z "$IOS_RELEASE_TESTING_IPA" ]]; then
    echo "Formal file-transfer evidence requires SKYBRIDGE_IOS_RELEASE_ARCHIVE_IDENTITY and SKYBRIDGE_IOS_RELEASE_TESTING_IPA." >&2
    exit 2
  fi
  mkdir -m 0700 "$(dirname "$IOS_FORMAL_EXTRACTED_APP")"
  echo "==> Preparing the sealed release-testing IPA without rebuilding"
  IOS_APP_PATH="$(
    python3 "$ROOT_DIR/Scripts/ios_physical_release_acceptance.py" prepare-product \
      --identity "$IOS_RELEASE_ARCHIVE_IDENTITY" \
      --release-testing-ipa "$IOS_RELEASE_TESTING_IPA" \
      --destination-app "$IOS_FORMAL_EXTRACTED_APP"
  )"
  IOS_EXPECTED_ENTITLEMENTS="$IOS_RELEASE_ENTITLEMENTS"
  printf 'formal iOS product source=sealed-release-testing-ipa build=not-performed\n' >"$IOS_BUILD_LOG"
else
  echo "==> Building diagnostic iOS app for real device"
  skybridge_detect_apple_pqc_sdk iphoneos
  if ! skybridge_apple_pqc_sdk_probe_succeeded; then
    echo "Apple PQC SDK symbol probe failed for the diagnostic file-transfer iOS app; refusing an X-Wing smoke target without HAS_APPLE_PQC_SDK." >&2
    echo "probeMode=${SKYBRIDGE_PQC_PROBE_MODE:-unknown} sdk=${SKYBRIDGE_PQC_SDK_VER:-unknown} target=${SKYBRIDGE_PQC_SWIFT_TARGET:-unknown} error=${SKYBRIDGE_PQC_PROBE_ERROR:-}" >&2
    exit 1
  fi
  echo "==> iOS Apple PQC SDK gate passed: mode=${SKYBRIDGE_PQC_PROBE_MODE:-unknown} sdk=${SKYBRIDGE_PQC_SDK_VER:-unknown} target=${SKYBRIDGE_PQC_SWIFT_TARGET:-unknown}"
  SKYBRIDGE_XCODE_WARNINGS_AS_ERRORS=1 skybridge_run_xcodebuild \
    -project "$IOS_PROJECT" \
    -scheme "$IOS_SCHEME" \
    -configuration Debug \
    -destination "id=$IOS_DEVICE_ID" \
    -derivedDataPath "$ARTIFACT_DIR/DerivedData-ios" \
    SKYBRIDGE_APPLE_PQC_SDK_CONDITION=HAS_APPLE_PQC_SDK \
    build >"$IOS_BUILD_LOG"
  IOS_APP_PATH="$ARTIFACT_DIR/DerivedData-ios/Build/Products/Debug-iphoneos/SkyBridgeCompass-iOS.app"
  IOS_EXPECTED_ENTITLEMENTS="$IOS_DEBUG_ENTITLEMENTS"
fi
if [[ ! -d "$IOS_APP_PATH" ]]; then
  echo "iOS app bundle not found: $IOS_APP_PATH" >&2
  exit 1
fi

IOS_EMBEDDED_PROFILE="$IOS_APP_PATH/embedded.mobileprovision"
if ! skybridge_profile_supports_requested_profile_backed_entitlements \
  "$IOS_EMBEDDED_PROFILE" \
  "$IOS_EXPECTED_ENTITLEMENTS"; then
  echo "iOS app provisioning profile does not cover requested entitlements; refusing a smoke run that would hide a signing mismatch." >&2
  echo "profile=<redacted-profile-path> entitlements=<redacted-entitlements-path>" >&2
  exit 1
fi

echo "==> Installing iOS app on real device"
if [[ "$PRESERVE_INSTALL" != "1" ]]; then
  xcrun devicectl device uninstall app --device "$IOS_DEVICE_ID" "$IOS_BUNDLE_ID" >/dev/null 2>&1 || true
else
  echo "    preserving existing install to keep Local Network/TCC grants when possible"
fi
xcrun devicectl device install app --device "$IOS_DEVICE_ID" "$IOS_APP_PATH" >/dev/null

echo "==> Launching iOS smoke app"
echo "    if the iPad shows a Local Network permission alert, tap Allow"
echo "    keep the iPad unlocked and verify/approve any PIB-1 pairing code prompt"
IOS_PQC_PEER_DEVICE_ID="$MAC_PQC_DEVICE_ID"
IOS_PQC_PEER_XWING_PUBLIC_KEY_BASE64="$MAC_PQC_XWING_PUBLIC_KEY_BASE64"
IOS_PQC_PEER_MLKEM768_PUBLIC_KEY_BASE64="$MAC_PQC_MLKEM768_PUBLIC_KEY_BASE64"
IOS_PQC_PEER_MLKEM768FS_PUBLIC_KEY_BASE64="$MAC_PQC_MLKEM768FS_PUBLIC_KEY_BASE64"
if [[ "$USER_REALISTIC" == "1" ]]; then
  IOS_PQC_PEER_DEVICE_ID=""
  IOS_PQC_PEER_XWING_PUBLIC_KEY_BASE64=""
  IOS_PQC_PEER_MLKEM768_PUBLIC_KEY_BASE64=""
  IOS_PQC_PEER_MLKEM768FS_PUBLIC_KEY_BASE64=""
fi
IOS_ENV_JSON="$(
  SKYBRIDGE_SMOKE_TARGET_DEVICE_ID="$MAC_PQC_DEVICE_ID" \
  SKYBRIDGE_SMOKE_TARGET_NAME="$MAC_TARGET_NAME" \
  SKYBRIDGE_SMOKE_TIMEOUT_SECONDS="$SMOKE_TIMEOUT_SECONDS" \
  SKYBRIDGE_SMOKE_STATUS_BASENAME="$IOS_STATUS_NAME" \
	  SKYBRIDGE_SMOKE_FILE_TRANSFER_RUN_ID="$RUN_ID" \
	  SKYBRIDGE_SMOKE_EXPECT_PQC_REKEY="$EXPECT_PQC_REKEY" \
	  SKYBRIDGE_SMOKE_EXPECT_TARGET_SUITE="$EXPECTED_TARGET_SUITE" \
	  SKYBRIDGE_SMOKE_EXPECT_MAC_INITIATED_RECONNECT="$REQUIRE_MAC_INITIATED_RECONNECT" \
	  SKYBRIDGE_SMOKE_USER_REALISTIC="$USER_REALISTIC" \
	  SKYBRIDGE_SMOKE_REQUIRE_SIGNED_KEM_REFRESH="$REQUIRE_SIGNED_KEM_REFRESH" \
	  SKYBRIDGE_SMOKE_FORCE_SIGNED_KEM_REFRESH="$FORCE_SIGNED_KEM_REFRESH" \
	  SKYBRIDGE_SMOKE_ALLOW_PERSISTENT_TRUST_MUTATION="$ALLOW_PERSISTENT_TRUST_MUTATION" \
		  SKYBRIDGE_SMOKE_USE_OOB_QR_BOOTSTRAP="$USE_OOB_QR_BOOTSTRAP" \
		  SKYBRIDGE_PIB_APPROVAL_TIMEOUT_SECONDS="$PIB_APPROVAL_TIMEOUT_SECONDS" \
		  SKYBRIDGE_SMOKE_CONNECT_LINK="$MAC_QR_CONNECT_LINK" \
		  SB_PQC_PREFERRED_SUITE="$IOS_PREFERRED_SUITE" \
  SKYBRIDGE_PQC_PEER_DEVICE_ID="$IOS_PQC_PEER_DEVICE_ID" \
  SKYBRIDGE_PQC_PEER_XWING_PUBLIC_KEY_BASE64="$IOS_PQC_PEER_XWING_PUBLIC_KEY_BASE64" \
  SKYBRIDGE_PQC_PEER_MLKEM768_PUBLIC_KEY_BASE64="$IOS_PQC_PEER_MLKEM768_PUBLIC_KEY_BASE64" \
  SKYBRIDGE_PQC_PEER_MLKEM768FS_PUBLIC_KEY_BASE64="$IOS_PQC_PEER_MLKEM768FS_PUBLIC_KEY_BASE64" \
  python3 - <<'PY'
import json
import os

keys = [
    "SKYBRIDGE_SMOKE_TARGET_DEVICE_ID",
    "SKYBRIDGE_SMOKE_TARGET_NAME",
    "SKYBRIDGE_SMOKE_TIMEOUT_SECONDS",
    "SKYBRIDGE_SMOKE_STATUS_BASENAME",
    "SKYBRIDGE_SMOKE_FILE_TRANSFER_RUN_ID",
	    "SKYBRIDGE_SMOKE_EXPECT_PQC_REKEY",
	    "SKYBRIDGE_SMOKE_EXPECT_TARGET_SUITE",
	    "SKYBRIDGE_SMOKE_EXPECT_MAC_INITIATED_RECONNECT",
	    "SKYBRIDGE_SMOKE_USER_REALISTIC",
	    "SKYBRIDGE_SMOKE_REQUIRE_SIGNED_KEM_REFRESH",
	    "SKYBRIDGE_SMOKE_FORCE_SIGNED_KEM_REFRESH",
	    "SKYBRIDGE_SMOKE_ALLOW_PERSISTENT_TRUST_MUTATION",
		    "SKYBRIDGE_SMOKE_USE_OOB_QR_BOOTSTRAP",
		    "SKYBRIDGE_PIB_APPROVAL_TIMEOUT_SECONDS",
		    "SKYBRIDGE_SMOKE_CONNECT_LINK",
	    "SB_PQC_PREFERRED_SUITE",
    "SKYBRIDGE_PQC_PEER_DEVICE_ID",
    "SKYBRIDGE_PQC_PEER_XWING_PUBLIC_KEY_BASE64",
    "SKYBRIDGE_PQC_PEER_MLKEM768_PUBLIC_KEY_BASE64",
    "SKYBRIDGE_PQC_PEER_MLKEM768FS_PUBLIC_KEY_BASE64",
]

env = {
    "SKYBRIDGE_SMOKE_ROLE": "ios-p2p-client",
    "SKYBRIDGE_SMOKE_EXPECT_FILE_TRANSFER": "1",
}
if os.environ.get("SKYBRIDGE_SMOKE_USER_REALISTIC") != "1":
    env["SKYBRIDGE_KEYCHAIN_IN_MEMORY"] = "1"
for key in keys:
    value = os.environ.get(key)
    if value:
        env[key] = value

if env.get("SKYBRIDGE_SMOKE_USER_REALISTIC") == "1":
    for key in [
        "SKYBRIDGE_PQC_PEER_DEVICE_ID",
        "SKYBRIDGE_PQC_PEER_XWING_PUBLIC_KEY_BASE64",
        "SKYBRIDGE_PQC_PEER_MLKEM768_PUBLIC_KEY_BASE64",
        "SKYBRIDGE_PQC_PEER_MLKEM768FS_PUBLIC_KEY_BASE64",
    ]:
        env.pop(key, None)

print(json.dumps(env, ensure_ascii=False))
PY
)"

launch_ios_smoke_app

echo "==> Waiting for iOS smoke status"
wait_for_ios_status_pattern 'boot role=ios-p2p-client' "$IOS_LAUNCH_TIMEOUT_SECONDS" "iOS smoke boot status"

if [[ "$REQUIRE_SIGNED_KEM_REFRESH" == "1" ]]; then
  echo "==> Waiting for PIB-1/SKR-1 signed trust refresh evidence"
  wait_for_optional_protocol_identity_binding "$SMOKE_TIMEOUT_SECONDS"
  echo "==> Waiting for SKR-1 signed KEM refresh evidence"
  wait_for_ios_status_pattern 'SKR-1 signed LAN KEM refresh request: .*lifecycle=missing-kem>request' "$SMOKE_TIMEOUT_SECONDS" "iOS SKR-1 request"
  wait_for_file_pattern "$HOST_STATUS" 'SKR-1 signed LAN KEM refresh served: .*lifecycle=request>served' "$SMOKE_TIMEOUT_SECONDS" "macOS SKR-1 served"
  wait_for_ios_status_pattern 'SKR-1 signed LAN KEM refresh verified and imported: .*signature=verified .*requestHash=bound .*lifecycle=served>verified' "$SMOKE_TIMEOUT_SECONDS" "iOS SKR-1 verified import"
fi

echo "==> Waiting for macOS inbound transfer"
wait_for_file_pattern "$HOST_STATUS" 'file-transfer inbound-complete name=ios-smoke-'"$RUN_ID"'.txt' "$SMOKE_TIMEOUT_SECONDS" "macOS inbound transfer"

echo "==> Waiting for iOS inbound transfer"
wait_for_ios_status_pattern 'file-transfer inbound-complete name=mac-smoke-'"$RUN_ID"'.txt' "$SMOKE_TIMEOUT_SECONDS" "iOS inbound transfer"

if [[ "$REQUIRE_MAC_INITIATED_RECONNECT" == "1" ]]; then
  echo "==> Waiting for macOS-initiated reconnect transfer"
  wait_for_file_pattern "$HOST_STATUS" 'mac-reconnect outbound-complete name=mac-reconnect-smoke-'"$RUN_ID"'.txt' "$SMOKE_TIMEOUT_SECONDS" "macOS reconnect outbound transfer"
  wait_for_ios_status_pattern 'mac-reconnect inbound-complete name=mac-reconnect-smoke-'"$RUN_ID"'.txt' "$SMOKE_TIMEOUT_SECONDS" "iOS reconnect inbound transfer"
fi

if [[ "$REQUIRE_SIGNED_KEM_REFRESH" == "1" ]]; then
  echo "==> Waiting for SKR-1 signed KEM refresh smoke proof"
  wait_for_ios_status_pattern "SKR-1 signed LAN KEM refresh (smoke-evidence: .*source=signed_lan_kem_refresh .*signature=verified .*requestHash=bound .*strictXWingEstablished=1|verified and imported: .*suites=.*${EXPECTED_TARGET_SUITE}.*pinnedProtocolIdentity=1 .*signature=verified .*requestHash=bound)" "$SMOKE_TIMEOUT_SECONDS" "iOS SKR-1 ${EXPECTED_TARGET_SUITE} smoke proof"
fi

echo "==> Waiting for smoke success markers"
if [[ -z "$EXPECTED_TARGET_SUITE" ]]; then
  echo "Strict file-transfer smoke requires SKYBRIDGE_SMOKE_EXPECT_TARGET_SUITE to resolve to a concrete suite." >&2
  exit 2
fi
if [[ "$REQUIRE_MAC_INITIATED_RECONNECT" == "1" ]]; then
  wait_for_file_pattern "$HOST_STATUS" "success .*suite=${EXPECTED_TARGET_SUITE} .*fileTransfer=1 .*macInitiatedTransfer=1 .*macReconnectRoute=(control:[^[:space:]]+|bonjour-transfer)" "$SMOKE_TIMEOUT_SECONDS" "macOS file-transfer reconnect success"
  wait_for_ios_status_pattern "success .*suite=${EXPECTED_TARGET_SUITE} .*fileTransfer=1 .*macReconnect=1" "$SMOKE_TIMEOUT_SECONDS" "iOS file-transfer reconnect success"
else
  wait_for_file_pattern "$HOST_STATUS" "success .*suite=${EXPECTED_TARGET_SUITE} .*fileTransfer=1" "$SMOKE_TIMEOUT_SECONDS" "macOS file-transfer success"
  wait_for_ios_status_pattern "success .*suite=${EXPECTED_TARGET_SUITE} .*fileTransfer=1" "$SMOKE_TIMEOUT_SECONDS" "iOS file-transfer success"
fi

echo "==> Closing the exact iOS console launch handle and proving remote app absence"
terminate_ios_smoke_app

echo "==> Running Rust CLI file-transfer performance artifact gate"
skybridge_smoke_check_performance_gate "$ROOT_DIR" file-transfer "$ARTIFACT_DIR"
# Close the test sessions and verify system names before publishing the result.
cleanup
echo "==> Materializing redacted public file-transfer smoke artifacts"
skybridge_smoke_materialize_public_artifacts "$IOS_DEVICE_LABEL" "$ARTIFACT_DIR" "$PUBLIC_ARTIFACT_DIR" "$IOS_DEVICE_ID"
skybridge_verify_public_macos_release_candidate_evidence \
  "$ROOT_DIR" \
  "$ARTIFACT_DIR" \
  "$PUBLIC_ARTIFACT_DIR"
skybridge_smoke_check_public_artifacts "$PUBLIC_ARTIFACT_DIR" "$IOS_DEVICE_ID"
echo "==> Redacted public artifacts: $PUBLIC_ARTIFACT_DIR"

echo "==> Real-device bidirectional file transfer smoke succeeded"
echo "    mac status: $HOST_STATUS"
echo "    ios status: $IOS_STATUS_LOCAL"
echo "    host stdout: $HOST_STDOUT"
echo "    host stderr: $HOST_STDERR"
