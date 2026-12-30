# Mos HID Bench (ESP32-S3 HIL Test Device)

Headless-first ESP32-S3 hardware-in-the-loop (HIL) mouse and Logitech HID++ simulator built on `esp-harness` v4.

## Architecture

- Zero LVGL firmware core; all automation, assertions, and fault injection run over `esp-harness-console` (`OK:` / `ERR:` / `EVT:`).
- Optional zero-LVGL centered bitmap status screen (`main/status_display.c`) automatically scales to any screen resolution (`360x360`, `466x466`, `240x320`, `128x128`) and degrades silently to headless mode when no panel is attached.
- Supports all 5 mouse morphologies on one ESP32-S3 board via NVS-persisted runtime profiles (`profile set <name>`):
  - `usb_mouse`: Standard wired USB mouse (16-bit XY, 8 buttons, Wheel, AC Pan, 1000 Hz)
  - `usb_bolt`: Logitech Bolt-style USB receiver (`VID=0x046D`, Mouse + Vendor `0xFF43` HID++, 6 slots, dual-channel divert routing)
  - `usb_unifying`: Logitech Unifying-style USB receiver (`VID=0x046D`, Vendor `0xFF00` HID++)
  - `ble_mouse`: Standard BLE HOGP mouse (USB stays USB-Serial-JTAG)
  - `ble_logi`: Logitech BLE Direct mouse (`VID=0x046D`, `kIOHIDTransportKey="Bluetooth Low Energy"`, Mouse + Vendor `0xFF43` Report ID `0x11`)

## Board Presets

- Default (`sdkconfig.defaults`): 4 MB-compatible image with Waveshare 1.85C V2 (360x360 ST77916) optional status display enabled (auto-degrades headless if panel absent).
- Waveshare ESP32-S3-Zero (headless 4 MB): `SDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.defaults.s3_zero"`
- ESP32-S3-DevKitC Dual-USB (UART0 control + pure USB-OTG HID): `SDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.defaults.dual_usb"`
- Waveshare 1.85C V2 explicit 16 MB flash: `SDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.defaults.waveshare_185c"`

## Console & Plugin Commands

- `?ping`, `?app`, `?probe`, `?dump [w=N]`, `?bootloader` (cleanly detaches TinyUSB, restores the shared internal USB-Serial-JTAG PHY, and reboots into ROM download mode without pressing BOOT)
- `profile status | set <name> | pid <hex|0> | ble-reseed | replug [ms]`
- `hid ?status | move DX DY | scroll WHEEL [PAN] | down/up/click BTN | release | buttons MASK | burst COUNT DELTA MS [async] | stop`
- `logi status | btn <cid|name> <down|up|click> [slot] | slot <1..6> <online|offline> | quirk <b5_fail|drop_acks> <val>`

## macOS Unattended HIL Setup

Apple Silicon macOS blocks newly seen or changed USB VID:PID devices with a modal `"Allow accessory to connect?"` prompt. For unattended automation:

1. Keep routine HIL runs on the default fixed `usb_bolt` VID:PID (`0x046D:0xBEE2`). Multi-PID profile switching tests are opt-in via `MOS_HIL_ALLOW_REENUM=1`.
2. Desktop-active pointer/scroll/native-button injection tests are opt-in via `MOS_HIL_ALLOW_DESKTOP=1`.
3. Set macOS `System Settings > Privacy & Security > Allow accessories to connect` to `Always` (or `Automatically When Unlocked`).

## Build, Flash, and Verify

```bash
# Host protocol & multi-resolution display tests (zero hardware required)
esp-harness verify

# Build firmware
esp-harness build

# Flash firmware (auto-handoffs from running TinyUSB HID into ROM 0x303A:0x1001)
esp-harness flash

# Capture & inspect live status display PNG over ?dump (Framework Rule 8)
esp-harness fb-capture --out .harness/device_screen.png --size 180
esp-harness verify --verifier fb-inspect

# Real macOS IOHIDManager + ESP32-S3 closed-loop E2E test (desktop-safe)
pytest -q tests/test_closed_loop_macos.py

# Run Mos's own real-device Logitech suite against the ESP32-S3 Bolt receiver
../../scripts/qa/test-logi-device.sh
```
