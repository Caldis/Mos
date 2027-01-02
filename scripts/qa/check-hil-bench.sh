#!/usr/bin/env bash
set -euo pipefail

# ESP32-S3 Hardware-in-the-Loop (HIL) mouse & Logitech HID++ verification gate.
#
# - Enforces real-hardware verification automatically when one or more Mos HID Bench
#   ESP32-S3 boards (screened Waveshare 1.85C and/or headless Waveshare ESP32-S3-Zero)
#   are connected to this Mac.
# - Never blocks community contributors or CI runners without ESP32 hardware: when no
#   ESP32 bench (or esp-harness runtime) is present, exits 0 with an explicit skip
#   notice and agent reporting reminder (pass --require-hardware to turn absent
#   hardware into a hard failure).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
BENCH_DIR="$ROOT_DIR/hardware/hid-bench"
cd "$ROOT_DIR"

MODE="auto"
REQUIRE_HARDWARE=0
DEVICE_FILTER="${MOS_HIL_DEVICE:-all}"
BASE_REF="HEAD"

usage() {
  cat <<'EOF'
Usage: scripts/qa/check-hil-bench.sh [options]

Options:
  --auto               Run when git diff touches HID/Logi/Scroll/Button/HIL paths (default)
  --force              Run regardless of git diff paths
  --probe              Only probe attached ESP32-S3 HIL boards and toolkit availability
  --device <name|all>  Target specific board (waveshare_360, waveshare_zero, or all)
  --base <ref>         Git base ref for --auto diff scoping (default: HEAD)
  --require-hardware   Fail (exit 1) if no ESP32-S3 HIL board or esp-harness runtime is found
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto) MODE="auto"; shift ;;
    --force) MODE="force"; shift ;;
    --probe) MODE="probe"; shift ;;
    --device) DEVICE_FILTER="$2"; shift 2 ;;
    --base) BASE_REF="$2"; shift 2 ;;
    --require-hardware) REQUIRE_HARDWARE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

resolve_harness_python() {
  local candidates=()
  if [[ -n "${ESP_HARNESS_PYTHON:-}" ]]; then
    candidates+=("$ESP_HARNESS_PYTHON")
  fi
  if [[ -n "${ESP_HARNESS_ROOT:-}" ]]; then
    candidates+=("$ESP_HARNESS_ROOT/tools/esp-harness/.venv/bin/python")
  fi
  candidates+=(
    "$ROOT_DIR/../esp-harness/tools/esp-harness/.venv/bin/python"
    "$(command -v python3 2>/dev/null || true)"
  )
  local py
  for py in "${candidates[@]}"; do
    [[ -n "$py" && -x "$py" ]] || continue
    if "$py" -c "import esp_harness, pytest" >/dev/null 2>&1; then
      echo "$py"
      return 0
    fi
  done
  return 1
}

diff_touches_hil_scope() {
  local changed
  changed="$(
    {
      git diff --name-only "$BASE_REF" 2>/dev/null || true
      git diff --cached --name-only 2>/dev/null || true
      git ls-files --others --exclude-standard 2>/dev/null || true
    } | sort -u
  )"
  if [[ -z "$changed" ]]; then
    return 1
  fi
  echo "$changed" | grep -Eq '^(hardware/hid-bench/|Mos/Logi/|Mos/ButtonCore/|Mos/InputEvent/|Mos/Integration/|Mos/ScrollCore/)'
}

diff_touches_bench_code() {
  local changed
  changed="$(
    {
      git diff --name-only "$BASE_REF" 2>/dev/null || true
      git diff --cached --name-only 2>/dev/null || true
      git ls-files --others --exclude-standard 2>/dev/null || true
    } | sort -u
  )"
  echo "$changed" | grep -Eq '^hardware/hid-bench/'
}

detect_usb_bench_count() {
  if [[ "${MOS_HIL_SIMULATE_NO_HARDWARE:-0}" == "1" ]]; then
    echo "0"
    return 0
  fi
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "0"
    return 0
  fi
  # When esp-harness + hardware.local.json exist, query live bound + auto-discovered boards
  # so mixed USB (TinyUSB) + BLE (USB-Serial-JTAG) bench topologies are counted accurately.
  local py="${1:-}"
  if [[ -n "$py" && -f "$BENCH_DIR/hardware.local.json" ]]; then
    local total_count
    total_count="$(cd "$BENCH_DIR" && "$py" -m esp_harness mos-bench devices --json 2>/dev/null | "$py" -c 'import json,sys; d=json.load(sys.stdin); print(d.get("count", 0))' 2>/dev/null || echo "0")"
    if [[ "${total_count:-0}" -gt 0 ]]; then
      echo "$total_count"
      return 0
    fi
  fi
  # Fast fallback without hardware.local.json: match Mos Test Mouse / legacy Mos Bench USB HID profiles.
  local count
  count="$(ioreg -p IOUSB -l -w 0 2>/dev/null | grep -Ec '"USB Product Name" = "Mos (Test Mouse|Bench)' || true)"
  echo "${count:-0}"
}

detect_macos_restricted_usb_ports() {
  if [[ "${MOS_HIL_SIMULATE_NO_HARDWARE:-0}" == "1" || "$(uname -s)" != "Darwin" ]]; then
    return 0
  fi
  # Detect macOS USB-C ports that are physically connected (power/CC active) but have USB2/USB3
  # data transports disabled by "Allow accessories to connect" or left inactive after wake.
  ioreg -r -c IOPort -l -w 0 2>/dev/null | python3 -c '
import re, sys
text = sys.stdin.read()
blocks = re.split(r"(?=\+-o Port-USB-C@\d+)", text)
warnings = []
for blk in blocks:
    m = re.match(r"\+-o (Port-USB-C@\d+)", blk)
    if not m:
        continue
    port = m.group(1)
    if "\"ConnectionActive\" = Yes" not in blk:
        continue
    if "\"TransportsProvisioned\" = (\"CC\",\"USB3\",\"USB2\")" not in blk and "IOPortTransportStateUSB2" not in blk:
        continue
    if "\"TransportsActive\" = (\"CC\")" not in blk:
        continue
    auth = "Unauthorized" if "\"AuthorizationStatusDescription\" = \"Unauthorized\"" in blk else "USB2/USB3 Inactive"
    prof_m = re.search(r"\"TRM_ProfileDescription\" = \"([^\"]+)\"", blk)
    prof = prof_m.group(1) if prof_m else "unknown"
    warnings.append(f"{port} ({auth}, policy={prof})")
if warnings:
    print("; ".join(warnings))
' 2>/dev/null || true
}

print_no_hardware_advisory() {
  local reason="$1"
  local restricted
  restricted="$(detect_macos_restricted_usb_ports)"
  cat <<EOF
[check-hil-bench] SKIP: $reason
EOF
  if [[ -n "$restricted" ]]; then
    cat <<EOF
[check-hil-bench] WARNING: macOS USB-C port(s) physically connected with USB data inactive: $restricted
  - Power (CC) is active so ESP32 LEDs/screens stay on, but macOS cut USB2/USB3 data enumeration.
  - Set System Settings > Privacy & Security > Allow accessories to connect -> Always, then unplug and replug the USB-C cable directly at the Mac port.
EOF
  fi
  cat <<EOF
[check-hil-bench] Community / no-hardware notice:
  - Physical ESP32-S3 HIL hardware is strictly OPTIONAL and does NOT block builds, tests, or community PRs.
  - Fallback verification without ESP32 hardware:
      1. xcodebuild -scheme Debug -destination 'platform=macOS' test
      2. scripts/qa/check-hotkey-pipeline.sh --auto
      3. scripts/qa/check-scroll-pipeline.sh --auto
      4. python3 scripts/qa/mouse-input-qa.py --help  (Quartz input E2E)
  - Agent instruction: explicitly report "ESP32 HIL: skipped ($reason)" in your verification summary; never claim physical HIL coverage when hardware was absent.
  - To enable local HIL testing with an ESP32-S3 board (Waveshare 1.85C or S3-Zero), see hardware/hid-bench/README.md.
EOF
}

if [[ "$MODE" == "auto" ]]; then
  if ! diff_touches_hil_scope; then
    echo "[check-hil-bench] SKIP: no changes under hardware/hid-bench/, Mos/Logi/, Mos/ButtonCore/, Mos/InputEvent/, Mos/Integration/, or Mos/ScrollCore/."
    exit 0
  fi
fi

HARNESS_PY="$(resolve_harness_python || true)"
USB_COUNT="$(detect_usb_bench_count "$HARNESS_PY")"

if [[ "$MODE" == "probe" ]]; then
  echo "[check-hil-bench] platform=$(uname -s) usb_bench_devices=$USB_COUNT harness_python=${HARNESS_PY:-missing}"
  if [[ "$USB_COUNT" -gt 0 && -n "$HARNESS_PY" ]]; then
    (cd "$BENCH_DIR" && "$HARNESS_PY" -m esp_harness mos-bench devices --json) || true
    exit 0
  fi
  if [[ "$REQUIRE_HARDWARE" -eq 1 ]]; then
    print_no_hardware_advisory "no attached Mos ESP32-S3 HIL bench or esp-harness runtime (--require-hardware)"
    exit 1
  fi
  print_no_hardware_advisory "no attached Mos ESP32-S3 HIL bench detected"
  exit 0
fi

# 1. Host protocol & display/LED unit tests (zero hardware needed; run when bench code changed or --force)
if [[ -n "$HARNESS_PY" ]] && { [[ "$MODE" == "force" ]] || diff_touches_bench_code; }; then
  echo "[check-hil-bench] Running zero-hardware host tests (tests/test_host_protocol.py)..."
  (cd "$BENCH_DIR" && "$HARNESS_PY" -m pytest -q tests/test_host_protocol.py)
fi

# 2. Physical ESP32-S3 closed-loop HIL verification (when hardware + esp-harness runtime are present)
if [[ -z "$HARNESS_PY" ]]; then
  if [[ "$REQUIRE_HARDWARE" -eq 1 ]]; then
    print_no_hardware_advisory "esp-harness Python environment not found (--require-hardware)"
    exit 1
  fi
  print_no_hardware_advisory "esp-harness Python environment not installed"
  exit 0
fi

if [[ "$USB_COUNT" -eq 0 ]]; then
  if [[ "$REQUIRE_HARDWARE" -eq 1 ]]; then
    print_no_hardware_advisory "no attached Mos ESP32-S3 HIL bench (--require-hardware)"
    exit 1
  fi
  print_no_hardware_advisory "no attached Mos ESP32-S3 HIL bench detected"
  exit 0
fi

echo "[check-hil-bench] Detected $USB_COUNT attached Mos ESP32-S3 HIL device(s) (filter=$DEVICE_FILTER); running desktop-safe closed-loop suite..."
HIL_TEST_FILES=("tests/test_closed_loop_macos.py")
if [[ "$USB_COUNT" -ge 2 && "$DEVICE_FILTER" == "all" ]]; then
  echo "[check-hil-bench] >= 2 bench devices attached: enabling multi-device concurrency & fault-isolation suite (tests/test_multi_device_macos.py)."
  HIL_TEST_FILES+=("tests/test_multi_device_macos.py")
fi
(cd "$BENCH_DIR" && MOS_HIL_DEVICE="$DEVICE_FILTER" "$HARNESS_PY" -m pytest -v "${HIL_TEST_FILES[@]}")
echo "[check-hil-bench] PASS: ESP32-S3 HIL verification completed across attached bench device(s)."
echo "[check-hil-bench] Agent reminder: when changing status_display UI, visually inspect hardware/hid-bench/.harness/*_running.png and *_pass.png."
