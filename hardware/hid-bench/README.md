# Mos HID Bench (ESP32-S3 HIL Test Device)

Headless-first ESP32-S3 hardware-in-the-loop (HIL) mouse and Logitech HID++ 2.0 simulator built on `esp-harness` v4. Supports running a single board or simultaneous screened + headless boards on the same Mac.

> Community contributors without ESP32 hardware do NOT need this bench. `scripts/qa/check-hil-bench.sh --auto` detects absent hardware and exits 0 cleanly with fallback instructions (`MosTests` / `mouse-input-qa.py`).

## Architecture

- Zero-LVGL firmware core; all automation, assertions, and fault injection run over `esp-harness-console` (`OK:` / `ERR:` / `EVT:`).
- Unified test progress state machine (`main/bench_state.c`, `bench state <phase> [step total] [label]`) mirrored to serial telemetry (`?app`, `bench status`), optional screen UI, and optional onboard RGB LED.
- Optional zero-LVGL centered progress dashboard (`main/status_display.c`): auto-scales a 5-band layout (profile/link, phase + step ratio, pixel progress bar, active test step label, live HID/HID++ counters) across any resolution (`360x360`, `466x466`, `240x320`, `128x128`) with DMA-synchronized strip flushes and `?dump` (`esp-harness-fb`) visual verification. Compiles out completely under `CONFIG_HID_BENCH_DISPLAY_NONE=y`.
- Optional onboard WS2812 RGB status LED (`main/status_led.c`, zero managed components, native ESP-IDF RMT TX 10 MHz bytes encoder): enabled on `Waveshare ESP32-S3-Zero` (GPIO21, RGB byte order per Waveshare FAQ) and disabled (`-1`) on `Waveshare 1.85C` where GPIO21 is ST77916 QSPI CS. Desk-safe brightness (`<= 16/255`) aligned with local `esp32-vehicle-dashboard` `bridge_led` conventions:
  - `boot`: solid blue `(0, 0, 12)` (auto-exits after 1.5s if host link stays down)
  - `waiting` (unmounted / USB suspended / macOS-unauthorized / BLE disconnected): 1 Hz slow-blinking yellow `(10, 10, 0)` (overrides stale `idle` and `pass`)
  - `ready` / `pass` (host link active): solid green `(0, 14, 0)`
  - `running`: 2s smoothstep breathing blue `(0, 0, 0..12)`
  - `warn` (quirk / fault-injection): double-flash amber `(16, 6, 0)`
  - `fail`: solid red `(16, 0, 0)`
- Supports all 6 mouse morphologies on one ESP32-S3 board via NVS-persisted runtime profiles (`profile set <name>`):
  - `usb_mouse`: Standard wired USB mouse (16-bit XY, 8 buttons, Wheel, AC Pan, 1000 Hz)
  - `usb_bolt`: Logitech Bolt-style USB receiver (`VID=0x046D`, Mouse + Vendor `0xFF43` HID++, 6 slots, dual-channel divert routing)
  - `usb_unifying`: Logitech Unifying-style USB receiver (`VID=0x046D`, Vendor `0xFF00` HID++)
  - `ble_mouse`: Standard BLE HOGP mouse (USB stays USB-Serial-JTAG)
  - `ble_logi`: Logitech BLE Direct mouse (`VID=0x046D`, `kIOHIDTransportKey="Bluetooth Low Energy"`, Mouse + Vendor `0xFF43` Report ID `0x11`)
  - `ble_logi_kbd`: Logitech BLE M720-style composite mouse (`VID=0x046D`, `PID=0xBEE4`, Keyboard `0x01/0x06` primary collection + Mouse `0x01/0x02` + Vendor `0xFF43` Report ID `0x11`)

## Board Presets & Dual-Device Coexistence

- Base (`sdkconfig.defaults`): strictly headless (`DISPLAY_NONE`, `STATUS_LED_GPIO=-1`), 4 MB flash compatible (`--target headless`).
- `sdkconfig.defaults.waveshare_185c`: Waveshare ESP32-S3-Touch-LCD-1.85C V2 (360x360 ST77916 QSPI display, 16 MB flash, LED disabled to protect GPIO21 QSPI CS).
- `sdkconfig.defaults.s3_zero`: Waveshare ESP32-S3-Zero (headless 4 MB flash + GPIO21 WS2812 RGB LED in RGB order).
- `sdkconfig.defaults.dual_usb`: ESP32-S3-DevKitC Dual-USB (UART0 console + pure USB-OTG HID).

Both screened (`waveshare_360`) and headless (`waveshare_zero`, `waveshare_zero_2`) boards can remain plugged into the same Mac simultaneously in dual-USB, USB+BLE, or 3-board mixed-morphology mode (`waveshare_360` on `usb_bolt` + `waveshare_zero` on `ble_logi_kbd` + `waveshare_zero_2` on standard non-Logitech `usb_mouse` `0x303A:0x4004`). Each BLE profile derives a chip-unique, deterministic static random BLE MAC (`ble_addr` in `?app`) so macOS preserves independent GATT caches and NVS bond keys across reboots and firmware reflashes (one-time Bluetooth pair in macOS System Settings, zero manual ops afterwards).

## Console & Plugin Commands

- `?ping`, `?app`, `?probe`, `?dump [w=N]`, `?bootloader` (cleanly detaches TinyUSB, restores the shared internal USB-Serial-JTAG PHY, and reboots into ROM download mode without pressing BOOT)
- `bench status | state <boot|idle|running|pass|fail|warn> [step total] [label...] | reset`
- `profile status | set <name> | pid <hex|0> | ble-reseed | replug [ms]`
- `hid ?status | move DX DY | scroll WHEEL [PAN] | down/up/click BTN | release | buttons MASK | burst COUNT DELTA MS [async] | stop`
- `logi status | btn <cid|name> <down|up|click> [slot] | slot <1..6> <online|offline> | quirk <b5_fail|drop_acks> <val>`
- `esp-harness mos-bench devices` / `esp-harness mos-bench --device waveshare_zero bench-status`

## macOS Unattended HIL Setup

Apple Silicon macOS blocks newly seen or changed USB VID:PID devices with a modal `"Allow accessory to connect?"` prompt. For unattended automation:

1. Keep routine HIL runs on the default fixed `usb_bolt` VID:PID (`0x046D:0xBEE2`). Multi-PID profile switching tests are opt-in via `MOS_HIL_ALLOW_REENUM=1`.
2. Desktop-active pointer/scroll/native-button injection tests are opt-in via `MOS_HIL_ALLOW_DESKTOP=1`.
3. Set macOS `System Settings > Privacy & Security > Allow accessories to connect` to `Always` (or `Automatically When Unlocked`).

## Build, Flash, and Verify

> Agent flashing guardrail: Routine HIL verification (`check-hil-bench.sh`) talks to the already-flashed firmware and never flashes boards. Do NOT flash or erase ESP32 devices unprompted. Direct flashing is allowed ONLY when (1) the user explicitly requests flashing, or (2) the user explicitly asks to change firmware behavior on a specific attached bench device AND live `?app` confirms that target board is already running `mos-hid-bench` firmware (never auto-flash blank boards or boards running other projects). In all other cases, ask for explicit user consent first and run `--build-only` + `esp-harness verify` while awaiting approval.

```bash
# Repo-level unified gate (auto-skips cleanly with exit 0 when no ESP32 hardware is attached)
../../scripts/qa/check-hil-bench.sh --auto
../../scripts/qa/check-hil-bench.sh --probe

# Build-only check (safe without user flash consent)
python3 scripts/bench-flash.py --target zero --build-only

# Build and flash isolated board overlays (ONLY after explicit user consent)
python3 scripts/bench-flash.py --target screen
python3 scripts/bench-flash.py --target zero
python3 scripts/bench-flash.py --target all

# Host protocol, LED policy, & multi-resolution display tests (zero hardware required)
esp-harness verify

# List all live connected bench devices
esp-harness mos-bench devices --json

# Real macOS IOHIDManager + single/multi ESP32-S3 closed-loop E2E tests (desktop-safe)
pytest -v tests/test_closed_loop_macos.py
pytest -v tests/test_multi_device_macos.py   # auto-enabled by check-hil-bench.sh when >= 2 boards are attached

# Capture & inspect live status display PNG on screened board (Framework Rule 8)
esp-harness fb-capture --out .harness/device_screen.png --size 180
```
