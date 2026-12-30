#pragma once

/*
 * logi_hidpp — pure host-portable Logitech HID++ 1.0/2.0 firmware state machine.
 *
 * Implements the exact protocol surface exercised by Mos's LogiDeviceSession:
 *   - Receiver HID++ 1.0 enumeration (devIdx=0xFF, reg 0xB5 infoType 0x20/0x40)
 *   - Multi-slot DeviceConnection notifications (0x41) with divert loss on disconnect
 *   - IRoot (0x0000): Ping (4.5) & GetFeature
 *   - DeviceNameType (0x0005 at index 0x03): GetDeviceType
 *   - REPROG_CONTROLS_V4 (0x1B04 at index 0x0A): 7 controls, Get/SetControlReporting
 *   - AdjustableDPI (0x2201 at index 0x0B): sensor count, DPI list, get/set DPI
 *   - SmartShiftEnhanced (0x2111 at index 0x0C): get/set ratchet/freewheel mode
 *   - True dual-channel button routing: diverted -> HID++ 0x11; non-diverted -> native USB/BLE mouse bit
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LOGI_MAX_SLOTS        6
#define LOGI_MAX_CONTROLS     7
#define LOGI_MAX_ACTIVE_CIDS  4

#define LOGI_FEAT_IDX_NAME_TYPE   0x03u
#define LOGI_FEAT_IDX_REPROG_V4   0x0Au
#define LOGI_FEAT_IDX_DPI         0x0Bu
#define LOGI_FEAT_IDX_SMARTSHIFT  0x0Cu

typedef enum {
    LOGI_MODE_RECEIVER = 0,
    LOGI_MODE_BLE_DIRECT = 1,
} logi_mode_t;

typedef struct {
    uint16_t cid;
    uint16_t task_id;
    uint16_t flags;
    uint8_t  native_btn_bit; /* 0 if HID++-only (e.g. SmartShift 0x00C4, Gesture 0x00D7) */
    uint8_t  reporting_flags; /* bit0 = diverted */
} logi_control_t;

typedef struct {
    bool           online;
    bool           is_mouse;
    uint16_t       wireless_pid;
    char           name[16];
    uint16_t       dpi;
    uint8_t        smartshift_mode; /* 1 = freewheel, 2 = ratchet */
    uint8_t        control_count;
    logi_control_t controls[LOGI_MAX_CONTROLS];
    uint16_t       active_diverted_cids[LOGI_MAX_ACTIVE_CIDS];
    uint8_t        active_diverted_count;
    uint8_t        native_buttons_mask;
} logi_slot_t;

typedef struct {
    void (*on_divert)(void *ctx, uint8_t dev_idx, uint16_t cid, bool diverted);
    void (*on_dpi)(void *ctx, uint8_t dev_idx, uint16_t dpi);
    void (*on_smartshift)(void *ctx, uint8_t dev_idx, uint8_t mode);
    void *ctx;
} logi_hidpp_hooks_t;

typedef struct {
    logi_mode_t        mode;
    logi_slot_t        slots[LOGI_MAX_SLOTS]; /* slots[0] = slot 1 (also BLE direct target) */
    bool               quirk_b5_fail;
    uint8_t            quirk_drop_acks;
    uint32_t           rx_count;
    uint32_t           tx_count;
    logi_hidpp_hooks_t hooks;
} logi_hidpp_state_t;

typedef enum {
    LOGI_BTN_ROUTE_NONE = 0,
    LOGI_BTN_ROUTE_NATIVE = 1,
    LOGI_BTN_ROUTE_HIDPP = 2,
} logi_btn_route_t;

typedef struct {
    logi_btn_route_t route;
    uint8_t          native_buttons_mask;
    uint8_t          hidpp_report[20];
    size_t           hidpp_len;
} logi_btn_action_t;

void logi_hidpp_init(logi_hidpp_state_t *st, logi_mode_t mode);
void logi_hidpp_set_hooks(logi_hidpp_state_t *st, const logi_hidpp_hooks_t *hooks);

/* Handle incoming host -> device HID++ report (report[0] must be 0x10 or 0x11).
 * Returns true if `reply_out` (size `reply_len`) should be dispatched back to host. */
bool logi_hidpp_handle_rx(
    logi_hidpp_state_t *st,
    const uint8_t *req,
    size_t req_len,
    uint8_t *reply_out,
    size_t *reply_len);

/* Route a physical button press/release on `slot` (1..6, or 0xFF/1 for BLE) by CID. */
bool logi_hidpp_set_button(
    logi_hidpp_state_t *st,
    uint8_t slot,
    uint16_t cid,
    bool pressed,
    logi_btn_action_t *out_action);

/* Toggle receiver slot online/offline; resets divert state on disconnect and fills 0x41 notif. */
bool logi_hidpp_set_slot_online(
    logi_hidpp_state_t *st,
    uint8_t slot,
    bool online,
    uint8_t notif_out[7],
    size_t *notif_len);

/* Query divert bit for a CID on slot (1..6 or 0xFF). */
bool logi_hidpp_is_diverted(const logi_hidpp_state_t *st, uint8_t slot, uint16_t cid);

/* Resolve friendly name or hex string (e.g. "back", "smartshift", "gesture", "0x00C4") to CID. */
bool logi_hidpp_parse_cid(const char *token, uint16_t *out_cid);

#ifdef __cplusplus
}
#endif
