#include "logi_hidpp.h"

#include <stdlib.h>
#include <string.h>

static void init_mouse_controls(logi_slot_t *slot)
{
    static const logi_control_t k_controls[LOGI_MAX_CONTROLS] = {
        { .cid = 0x0050u, .task_id = 0x0038u, .flags = 0x0001u, .native_btn_bit = 0x01u, .reporting_flags = 0 }, /* Left */
        { .cid = 0x0051u, .task_id = 0x0039u, .flags = 0x0001u, .native_btn_bit = 0x02u, .reporting_flags = 0 }, /* Right */
        { .cid = 0x0052u, .task_id = 0x003Au, .flags = 0x0030u, .native_btn_bit = 0x04u, .reporting_flags = 0 }, /* Middle */
        { .cid = 0x0053u, .task_id = 0x003Cu, .flags = 0x0030u, .native_btn_bit = 0x08u, .reporting_flags = 0 }, /* Back */
        { .cid = 0x0056u, .task_id = 0x003Eu, .flags = 0x0030u, .native_btn_bit = 0x10u, .reporting_flags = 0 }, /* Forward */
        { .cid = 0x00C4u, .task_id = 0x009Du, .flags = 0x0030u, .native_btn_bit = 0x00u, .reporting_flags = 0 }, /* Smart Shift */
        { .cid = 0x00D7u, .task_id = 0x00B4u, .flags = 0x0030u, .native_btn_bit = 0x00u, .reporting_flags = 0 }, /* Virtual Gesture */
    };
    slot->control_count = LOGI_MAX_CONTROLS;
    memcpy(slot->controls, k_controls, sizeof(k_controls));
}

void logi_hidpp_init(logi_hidpp_state_t *st, logi_mode_t mode)
{
    if (!st) {
        return;
    }
    memset(st, 0, sizeof(*st));
    st->mode = mode;

    /* Slot 1 (also BLE direct target): MX Master 3S mouse profile */
    st->slots[0].online = true;
    st->slots[0].is_mouse = true;
    st->slots[0].wireless_pid = 0xB037u;
    strncpy(st->slots[0].name, "Bench MX 3S", sizeof(st->slots[0].name) - 1);
    st->slots[0].dpi = 1000u;
    st->slots[0].smartshift_mode = 2u; /* ratchet */
    init_mouse_controls(&st->slots[0]);

    /* Slot 2 (offline by default; toggleable via `logi slot 2 online` for multi-device tests): keyboard */
    st->slots[1].online = false;
    st->slots[1].is_mouse = false;
    st->slots[1].wireless_pid = 0x408Au;
    strncpy(st->slots[1].name, "Bench MX Keys", sizeof(st->slots[1].name) - 1);
    st->slots[1].dpi = 0;
    st->slots[1].smartshift_mode = 0;
    st->slots[1].control_count = 0;

    /* Slot 3 (offline by default): secondary mouse for receiver multi-mouse handoff tests */
    st->slots[2].online = false;
    st->slots[2].is_mouse = true;
    st->slots[2].wireless_pid = 0xB038u;
    strncpy(st->slots[2].name, "Bench Anywhere", sizeof(st->slots[2].name) - 1);
    st->slots[2].dpi = 1200u;
    st->slots[2].smartshift_mode = 2u;
    init_mouse_controls(&st->slots[2]);
}

void logi_hidpp_set_hooks(logi_hidpp_state_t *st, const logi_hidpp_hooks_t *hooks)
{
    if (!st) {
        return;
    }
    if (!hooks) {
        memset(&st->hooks, 0, sizeof(st->hooks));
        return;
    }
    st->hooks = *hooks;
}

static logi_slot_t *resolve_slot(logi_hidpp_state_t *st, uint8_t dev_idx)
{
    if (!st) {
        return NULL;
    }
    if (st->mode == LOGI_MODE_BLE_DIRECT) {
        if (dev_idx == 0xFFu || dev_idx == 0x01u) {
            return &st->slots[0];
        }
        return NULL;
    }
    if (dev_idx >= 1u && dev_idx <= LOGI_MAX_SLOTS) {
        return &st->slots[dev_idx - 1u];
    }
    return NULL;
}

static const logi_slot_t *resolve_slot_const(const logi_hidpp_state_t *st, uint8_t dev_idx)
{
    if (!st) {
        return NULL;
    }
    if (st->mode == LOGI_MODE_BLE_DIRECT) {
        if (dev_idx == 0xFFu || dev_idx == 0x01u) {
            return &st->slots[0];
        }
        return NULL;
    }
    if (dev_idx >= 1u && dev_idx <= LOGI_MAX_SLOTS) {
        return &st->slots[dev_idx - 1u];
    }
    return NULL;
}

static logi_control_t *find_control(logi_slot_t *slot, uint16_t cid)
{
    if (!slot) {
        return NULL;
    }
    for (uint8_t i = 0; i < slot->control_count; ++i) {
        if (slot->controls[i].cid == cid) {
            return &slot->controls[i];
        }
    }
    return NULL;
}

static void write_hidpp10_error(
    uint8_t *out,
    size_t *out_len,
    uint8_t dev_idx,
    uint8_t sub_id,
    uint8_t address,
    uint8_t err_code)
{
    memset(out, 0, 7);
    out[0] = 0x10u;
    out[1] = dev_idx;
    out[2] = 0x8Fu;
    out[3] = sub_id;
    out[4] = address;
    out[5] = err_code;
    *out_len = 7;
}

bool logi_hidpp_handle_rx(
    logi_hidpp_state_t *st,
    const uint8_t *req,
    size_t req_len,
    uint8_t *reply_out,
    size_t *reply_len)
{
    if (!st || !req || !reply_out || !reply_len || req_len < 7) {
        return false;
    }
    if (req[0] != 0x10u && req[0] != 0x11u) {
        return false;
    }

    st->rx_count++;
    const uint8_t dev_idx = req[1];
    const uint8_t feat_idx = req[2];
    const uint8_t func_byte = req[3];
    const uint8_t func_id = (uint8_t)(func_byte >> 4);
    const uint8_t sw_id = (uint8_t)(func_byte & 0x0Fu);

    /* Receiver HID++ 1.0 register access (devIdx=0xFF, subId=0x81/0x83, reg=0xB5) */
    if (st->mode == LOGI_MODE_RECEIVER && dev_idx == 0xFFu && (feat_idx == 0x81u || feat_idx == 0x83u)) {
        if (st->quirk_b5_fail || func_byte != 0xB5u || req_len < 6) {
            write_hidpp10_error(reply_out, reply_len, 0xFFu, feat_idx, func_byte, 0x02u); /* InvalidSubID */
            st->tx_count++;
            return true;
        }
        memset(reply_out, 0, 20);
        reply_out[0] = 0x11u;
        reply_out[1] = 0xFFu;
        reply_out[2] = feat_idx;
        reply_out[3] = 0xB5u;

        /* Format A (Mos / Bolt-Unifying two-byte selector): req[4]=entityIdx (0..5), req[5]=0x20|0x40 */
        if (req[4] < LOGI_MAX_SLOTS && (req[5] == 0x20u || req[5] == 0x40u)) {
            uint8_t sidx = req[4];
            uint8_t info_type = req[5];
            if (st->slots[sidx].online) {
                reply_out[4] = sidx;
                reply_out[5] = info_type;
                if (info_type == 0x20u) {
                    /* [entityIdx, 0x20, destId, reportInterval, wirelessPID_hi, wirelessPID_lo, deviceType, ...] */
                    reply_out[6] = (uint8_t)(sidx + 1u);
                    reply_out[7] = 0x08u;
                    reply_out[8] = (uint8_t)(st->slots[sidx].wireless_pid >> 8);
                    reply_out[9] = (uint8_t)(st->slots[sidx].wireless_pid & 0xFFu);
                    reply_out[10] = st->slots[sidx].is_mouse ? 0x02u : 0x01u; /* 2=Mouse, 1=Keyboard */
                } else {
                    /* [entityIdx, 0x40, nameLen, char0, ...] */
                    size_t nlen = strlen(st->slots[sidx].name);
                    if (nlen > 13u) {
                        nlen = 13u;
                    }
                    reply_out[6] = (uint8_t)nlen;
                    memcpy(&reply_out[7], st->slots[sidx].name, nlen);
                }
                *reply_len = 20;
                st->tx_count++;
                return true;
            }
        }

        /* Format B (legacy Unifying single-byte selector): req[4]=0x20+slot or 0x40+slot */
        uint8_t legacy_type = req[4];
        reply_out[4] = legacy_type;
        if (legacy_type >= 0x20u && legacy_type < (0x20u + LOGI_MAX_SLOTS)) {
            uint8_t sidx = (uint8_t)(legacy_type - 0x20u);
            if (st->slots[sidx].online) {
                reply_out[5] = 0x00u;
                reply_out[6] = (uint8_t)(st->slots[sidx].wireless_pid >> 8);
                reply_out[7] = (uint8_t)(st->slots[sidx].wireless_pid & 0xFFu);
                reply_out[8] = (uint8_t)(st->slots[sidx].wireless_pid >> 8);
                reply_out[9] = (uint8_t)(st->slots[sidx].wireless_pid & 0xFFu);
                reply_out[10] = st->slots[sidx].is_mouse ? 0x02u : 0x01u;
                *reply_len = 20;
                st->tx_count++;
                return true;
            }
        }
        if (legacy_type >= 0x40u && legacy_type < (0x40u + LOGI_MAX_SLOTS)) {
            uint8_t sidx = (uint8_t)(legacy_type - 0x40u);
            if (st->slots[sidx].online) {
                size_t nlen = strlen(st->slots[sidx].name);
                if (nlen > 14u) {
                    nlen = 14u;
                }
                reply_out[5] = (uint8_t)nlen;
                memcpy(&reply_out[6], st->slots[sidx].name, nlen);
                *reply_len = 20;
                st->tx_count++;
                return true;
            }
        }
        write_hidpp10_error(reply_out, reply_len, 0xFFu, feat_idx, func_byte, 0x03u); /* InvalidValue */
        st->tx_count++;
        return true;
    }

    logi_slot_t *slot = resolve_slot(st, dev_idx);
    if (!slot || !slot->online) {
        if (st->mode == LOGI_MODE_RECEIVER) {
            write_hidpp10_error(reply_out, reply_len, dev_idx, feat_idx, func_byte, 0x08u); /* UnknownDevice */
            st->tx_count++;
            return true;
        }
        return false;
    }

    memset(reply_out, 0, 20);
    reply_out[0] = 0x11u;
    reply_out[1] = dev_idx;
    reply_out[2] = feat_idx;
    reply_out[3] = (uint8_t)((func_id << 4) | sw_id);
    *reply_len = 20;

    /* Feature 0x00: IRoot */
    if (feat_idx == 0x00u) {
        if (func_id == 1u) {
            /* Ping -> HID++ 4.5 */
            reply_out[4] = 4u;
            reply_out[5] = 5u;
            reply_out[6] = req[6];
            st->tx_count++;
            return true;
        }
        if (func_id == 0u && req_len >= 6) {
            /* GetFeature */
            uint16_t fid = (uint16_t)(((uint16_t)req[4] << 8) | req[5]);
            uint8_t idx = 0x00u;
            if (fid == 0x0005u) {
                idx = LOGI_FEAT_IDX_NAME_TYPE;
            } else if (slot->is_mouse) {
                if (fid == 0x1B04u) {
                    idx = LOGI_FEAT_IDX_REPROG_V4;
                } else if (fid == 0x2201u) {
                    idx = LOGI_FEAT_IDX_DPI;
                } else if (fid == 0x2111u) {
                    idx = LOGI_FEAT_IDX_SMARTSHIFT;
                }
            }
            reply_out[4] = idx;
            st->tx_count++;
            return true;
        }
        return false;
    }

    /* Feature 0x0005: DeviceNameType at idx 0x03 */
    if (feat_idx == LOGI_FEAT_IDX_NAME_TYPE) {
        if (func_id == 0u) {
            /* GetCount -> name byte length */
            reply_out[4] = (uint8_t)strlen(slot->name);
            st->tx_count++;
            return true;
        }
        if (func_id == 1u) {
            /* GetDeviceName(offset) */
            size_t off = req[4];
            size_t nlen = strlen(slot->name);
            if (off < nlen) {
                size_t chunk = nlen - off;
                if (chunk > 16u) {
                    chunk = 16u;
                }
                memcpy(&reply_out[4], slot->name + off, chunk);
            }
            st->tx_count++;
            return true;
        }
        if (func_id == 2u) {
            /* GetDeviceType: 0x00=Keyboard, 0x03=Mouse (HID++ 2.0 0x0005 enum) */
            reply_out[4] = slot->is_mouse ? 0x03u : 0x00u;
            st->tx_count++;
            return true;
        }
        return false;
    }

    /* Feature 0x1B04: REPROG_CONTROLS_V4 at idx 0x0A */
    if (feat_idx == LOGI_FEAT_IDX_REPROG_V4 && slot->is_mouse) {
        switch (func_id) {
        case 0u: /* GetControlCount */
            reply_out[4] = slot->control_count;
            st->tx_count++;
            return true;
        case 1u: { /* GetControlInfo */
            uint8_t ci = req[4];
            if (ci >= slot->control_count) {
                return false;
            }
            const logi_control_t *c = &slot->controls[ci];
            reply_out[4] = (uint8_t)(c->cid >> 8);
            reply_out[5] = (uint8_t)(c->cid & 0xFFu);
            reply_out[6] = (uint8_t)(c->task_id >> 8);
            reply_out[7] = (uint8_t)(c->task_id & 0xFFu);
            reply_out[8] = (uint8_t)(c->flags & 0xFFu);
            reply_out[12] = (uint8_t)(c->flags >> 8);
            st->tx_count++;
            return true;
        }
        case 2u: { /* GetControlReporting */
            uint16_t cid = (uint16_t)(((uint16_t)req[4] << 8) | req[5]);
            const logi_control_t *c = find_control(slot, cid);
            reply_out[4] = req[4];
            reply_out[5] = req[5];
            reply_out[6] = c ? c->reporting_flags : 0u;
            st->tx_count++;
            return true;
        }
        case 3u: { /* SetControlReporting */
            if (st->quirk_drop_acks > 0u) {
                st->quirk_drop_acks--;
                return false; /* fault injection: intentionally drop ACK */
            }
            uint16_t cid = (uint16_t)(((uint16_t)req[4] << 8) | req[5]);
            uint8_t flags_byte = req[6];
            logi_control_t *c = find_control(slot, cid);
            if (c && (flags_byte & 0x02u) != 0u) { /* bit1 = dvalid */
                if ((flags_byte & 0x01u) != 0u) {
                    c->reporting_flags |= 0x01u;
                } else {
                    c->reporting_flags &= (uint8_t)(~0x01u);
                }
                if (st->hooks.on_divert) {
                    st->hooks.on_divert(st->hooks.ctx, dev_idx, cid, (c->reporting_flags & 0x01u) != 0u);
                }
            }
            reply_out[4] = req[4];
            reply_out[5] = req[5];
            reply_out[6] = flags_byte;
            if (req_len >= 9) {
                reply_out[7] = req[7];
                reply_out[8] = req[8];
            }
            st->tx_count++;
            return true;
        }
        default:
            return false;
        }
    }

    /* Feature 0x2201: AdjustableDPI at idx 0x0B */
    if (feat_idx == LOGI_FEAT_IDX_DPI && slot->is_mouse) {
        switch (func_id) {
        case 0u: /* GetSensorCount */
            reply_out[4] = 1u;
            st->tx_count++;
            return true;
        case 1u: /* GetSensorDPIList: [400, step=50 (0xE032), 8000, 0x0000] */
            reply_out[4] = req[4]; /* sensorIdx */
            reply_out[5] = 0x01u; reply_out[6] = 0x90u; /* 400 */
            reply_out[7] = 0xE0u; reply_out[8] = 0x32u; /* step 50 */
            reply_out[9] = 0x1Fu; reply_out[10] = 0x40u; /* 8000 */
            reply_out[11] = 0x00u; reply_out[12] = 0x00u; /* end */
            st->tx_count++;
            return true;
        case 2u: /* GetSensorDPI */
            reply_out[4] = req[4];
            reply_out[5] = (uint8_t)(slot->dpi >> 8);
            reply_out[6] = (uint8_t)(slot->dpi & 0xFFu);
            reply_out[7] = 0x03u; /* default DPI 1000 */
            reply_out[8] = 0xE8u;
            st->tx_count++;
            return true;
        case 3u: { /* SetSensorDPI */
            uint16_t dpi = (uint16_t)(((uint16_t)req[5] << 8) | req[6]);
            if (dpi >= 400u && dpi <= 8000u) {
                slot->dpi = dpi;
                if (st->hooks.on_dpi) {
                    st->hooks.on_dpi(st->hooks.ctx, dev_idx, dpi);
                }
            }
            reply_out[4] = req[4];
            reply_out[5] = (uint8_t)(slot->dpi >> 8);
            reply_out[6] = (uint8_t)(slot->dpi & 0xFFu);
            st->tx_count++;
            return true;
        }
        default:
            return false;
        }
    }

    /* Feature 0x2111: SmartShiftEnhanced at idx 0x0C */
    if (feat_idx == LOGI_FEAT_IDX_SMARTSHIFT && slot->is_mouse) {
        if (func_id == 0u) { /* getCapabilities */
            reply_out[4] = 0x01u; /* bit0 = tunable torque supported */
            reply_out[5] = 20u;   /* autoDisengageDefault */
            reply_out[6] = 50u;   /* defaultTunableTorque */
            st->tx_count++;
            return true;
        }
        if (func_id == 1u) { /* getRatchetControlMode */
            reply_out[4] = slot->smartshift_mode;
            reply_out[5] = 20u; /* autoDisengage */
            reply_out[6] = 50u; /* torque (1..100) */
            st->tx_count++;
            return true;
        }
        if (func_id == 2u) { /* setRatchetControlMode */
            uint8_t mode = req[4];
            if (mode == 1u || mode == 2u) {
                slot->smartshift_mode = mode;
                if (st->hooks.on_smartshift) {
                    st->hooks.on_smartshift(st->hooks.ctx, dev_idx, mode);
                }
            }
            reply_out[4] = slot->smartshift_mode;
            reply_out[5] = req[5];
            reply_out[6] = req[6] ? req[6] : 50u;
            st->tx_count++;
            return true;
        }
    }

    return false;
}

bool logi_hidpp_set_button(
    logi_hidpp_state_t *st,
    uint8_t slot_num,
    uint16_t cid,
    bool pressed,
    logi_btn_action_t *out_action)
{
    if (!st || !out_action) {
        return false;
    }
    memset(out_action, 0, sizeof(*out_action));

    logi_slot_t *slot = resolve_slot(st, slot_num);
    if (!slot || !slot->online || !slot->is_mouse) {
        return false;
    }
    logi_control_t *c = find_control(slot, cid);
    if (!c) {
        return false;
    }

    bool diverted = (c->reporting_flags & 0x01u) != 0u;
    if (diverted) {
        /* Update active diverted CID list */
        int found = -1;
        for (uint8_t i = 0; i < slot->active_diverted_count; ++i) {
            if (slot->active_diverted_cids[i] == cid) {
                found = (int)i;
                break;
            }
        }
        if (pressed && found < 0 && slot->active_diverted_count < LOGI_MAX_ACTIVE_CIDS) {
            slot->active_diverted_cids[slot->active_diverted_count++] = cid;
        } else if (!pressed && found >= 0) {
            for (uint8_t i = (uint8_t)found; i + 1u < slot->active_diverted_count; ++i) {
                slot->active_diverted_cids[i] = slot->active_diverted_cids[i + 1u];
            }
            slot->active_diverted_count--;
        }

        out_action->route = LOGI_BTN_ROUTE_HIDPP;
        out_action->hidpp_len = 20;
        out_action->hidpp_report[0] = 0x11u;
        out_action->hidpp_report[1] = (st->mode == LOGI_MODE_BLE_DIRECT) ? 0xFFu : slot_num;
        out_action->hidpp_report[2] = LOGI_FEAT_IDX_REPROG_V4;
        out_action->hidpp_report[3] = 0x00u; /* fn=0, swId=0 -> diverted button event */
        for (uint8_t i = 0; i < slot->active_diverted_count && i < LOGI_MAX_ACTIVE_CIDS; ++i) {
            out_action->hidpp_report[4u + i * 2u] = (uint8_t)(slot->active_diverted_cids[i] >> 8);
            out_action->hidpp_report[5u + i * 2u] = (uint8_t)(slot->active_diverted_cids[i] & 0xFFu);
        }
        st->tx_count++;
        return true;
    }

    /* Non-diverted: standard buttons route over native USB/BLE mouse report; HID++-only buttons emit nothing. */
    if (c->native_btn_bit != 0u) {
        if (pressed) {
            slot->native_buttons_mask |= c->native_btn_bit;
        } else {
            slot->native_buttons_mask &= (uint8_t)(~c->native_btn_bit);
        }
        out_action->route = LOGI_BTN_ROUTE_NATIVE;
        out_action->native_buttons_mask = slot->native_buttons_mask;
        return true;
    }

    out_action->route = LOGI_BTN_ROUTE_NONE;
    return true;
}

bool logi_hidpp_set_slot_online(
    logi_hidpp_state_t *st,
    uint8_t slot_num,
    bool online,
    uint8_t notif_out[7],
    size_t *notif_len)
{
    if (!st || slot_num < 1u || slot_num > LOGI_MAX_SLOTS) {
        return false;
    }
    logi_slot_t *slot = &st->slots[slot_num - 1u];
    slot->online = online;
    if (!online) {
        /* Real Logitech mice drop volatile divert state on disconnect / power cycle / host switch. */
        for (uint8_t i = 0; i < slot->control_count; ++i) {
            slot->controls[i].reporting_flags = 0;
        }
        slot->active_diverted_count = 0;
        slot->native_buttons_mask = 0;
    }
    if (notif_out && notif_len) {
        memset(notif_out, 0, 7);
        notif_out[0] = 0x10u;
        notif_out[1] = slot_num;
        notif_out[2] = 0x41u; /* DeviceConnection */
        notif_out[3] = 0x04u; /* protocol */
        notif_out[4] = online ? 0x02u : 0x42u; /* bit6 (0x40) = link lost */
        notif_out[5] = (uint8_t)(slot->wireless_pid & 0xFFu);
        notif_out[6] = (uint8_t)(slot->wireless_pid >> 8);
        *notif_len = 7;
        st->tx_count++;
    }
    return true;
}

bool logi_hidpp_is_diverted(const logi_hidpp_state_t *st, uint8_t slot_num, uint16_t cid)
{
    const logi_slot_t *slot = resolve_slot_const(st, slot_num);
    if (!slot) {
        return false;
    }
    for (uint8_t i = 0; i < slot->control_count; ++i) {
        if (slot->controls[i].cid == cid) {
            return (slot->controls[i].reporting_flags & 0x01u) != 0u;
        }
    }
    return false;
}

bool logi_hidpp_parse_cid(const char *token, uint16_t *out_cid)
{
    if (!token || !out_cid) {
        return false;
    }
    if (strcmp(token, "left") == 0)       { *out_cid = 0x0050u; return true; }
    if (strcmp(token, "right") == 0)      { *out_cid = 0x0051u; return true; }
    if (strcmp(token, "middle") == 0)     { *out_cid = 0x0052u; return true; }
    if (strcmp(token, "back") == 0)       { *out_cid = 0x0053u; return true; }
    if (strcmp(token, "forward") == 0)    { *out_cid = 0x0056u; return true; }
    if (strcmp(token, "smartshift") == 0) { *out_cid = 0x00C4u; return true; }
    if (strcmp(token, "gesture") == 0)    { *out_cid = 0x00D7u; return true; }
    char *endp = NULL;
    long v = strtol(token, &endp, 0);
    if (endp == token || *endp != '\0' || v < 0 || v > 0xFFFF) {
        return false;
    }
    *out_cid = (uint16_t)v;
    return true;
}
