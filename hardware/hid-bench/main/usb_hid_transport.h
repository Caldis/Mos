#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "bench_config.h"
#include "logi_hidpp.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*usb_hid_rx_cb_t)(const uint8_t *report, size_t len);
typedef void (*usb_hid_mount_cb_t)(bool mounted);

/* Install TinyUSB composite driver (optional CDC console on single-USB boards +
 * HID Mouse / Keyboard / Logitech Vendor HID++) and optionally register CDC
 * transport into esp-harness-console BEFORE console_protocol_init(). */
bool usb_hid_transport_init(
    const bench_nvs_cfg_t *cfg,
    const char *serial_str,
    usb_hid_rx_cb_t on_logi_rx,
    usb_hid_mount_cb_t on_mount_change);

bool usb_hid_transport_is_mounted(void);
bool usb_hid_transport_is_suspended(void);
bool usb_hid_transport_send_mouse(uint8_t buttons, int16_t dx, int16_t dy, int16_t wheel, int16_t pan);
bool usb_hid_transport_send_logi_report(const uint8_t *report, size_t len);

/* Software USB disconnect + reconnect (triggers real macOS USB re-enumeration). */
bool usb_hid_transport_soft_replug(uint32_t detach_ms);

/* Detach TinyUSB cleanly and hand the internal USB PHY back to USB-Serial-JTAG
 * before any software reset (required on single-USB ESP32-S3 boards). */
void usb_hid_transport_prepare_for_restart(void);

/* Reboot ESP32-S3 directly into ROM USB Download Mode (no physical BOOT button). */
void usb_hid_enter_rom_bootloader(void);

#ifdef __cplusplus
}
#endif
