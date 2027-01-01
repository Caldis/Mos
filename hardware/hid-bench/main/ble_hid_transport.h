#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "bench_config.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*ble_hid_rx_cb_t)(const uint8_t *report, size_t len);
typedef void (*ble_hid_conn_cb_t)(bool connected);

/* Initialize NimBLE + esp_hidd BLE HOGP mouse (with optional Logitech 0xFF43
 * Report ID 0x11 HID++ pipe under the same primary Mouse collection). */
bool ble_hid_transport_init(
    const bench_nvs_cfg_t *cfg,
    const char *serial_str,
    ble_hid_rx_cb_t on_logi_rx,
    ble_hid_conn_cb_t on_conn_change);

bool ble_hid_transport_is_connected(void);
const char *ble_hid_transport_get_addr_str(void);
bool ble_hid_transport_send_mouse(uint8_t buttons, int16_t dx, int16_t dy, int16_t wheel, int16_t pan);
bool ble_hid_transport_send_logi_report(const uint8_t *report, size_t len);

/* Disconnect current BLE peer and restart advertising (tests macOS BLE reconnect). */
bool ble_hid_transport_disconnect(void);

#ifdef __cplusplus
}
#endif
