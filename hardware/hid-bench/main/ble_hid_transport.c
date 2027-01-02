#include "ble_hid_transport.h"

#include <stdio.h>
#include <string.h>

#include "esp_bt.h"
#include "esp_hidd.h"
#include "esp_log.h"
#include "esp_mac.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/task.h"
#include "host/ble_hs.h"
#include "host/ble_store.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "services/gap/ble_svc_gap.h"

static const char *TAG = "ble_hid";

#define BLE_REPORT_ID_MOUSE 0x01u
#define BLE_REPORT_ID_KBD   0x02u
#define BLE_REPORT_ID_HIDPP 0x11u
#define GATT_SVC_HID_UUID   0x1812u
#define GATT_CHR_HID_RPT_UUID 0x2A4Du
#define GATT_DSC_HID_RPT_REF_UUID 0x2908u
#define HID_RPT_TYPE_OUTPUT 0x02u

/* BLE standard Mouse report map (Report ID 0x01: 8 buttons, 16-bit XY, Wheel, AC Pan). */
static const uint8_t k_ble_mouse_map[] = {
    0x05, 0x01,        /* Usage Page (Generic Desktop) */
    0x09, 0x02,        /* Usage (Mouse) */
    0xA1, 0x01,        /* Collection (Application) */
    0x85, BLE_REPORT_ID_MOUSE,
    0x09, 0x01,        /*   Usage (Pointer) */
    0xA1, 0x00,        /*   Collection (Physical) */
    0x05, 0x09,        /*     Usage Page (Button) */
    0x19, 0x01,        /*     Usage Minimum (1) */
    0x29, 0x08,        /*     Usage Maximum (8) */
    0x15, 0x00,        /*     Logical Minimum (0) */
    0x25, 0x01,        /*     Logical Maximum (1) */
    0x95, 0x08,        /*     Report Count (8) */
    0x75, 0x01,        /*     Report Size (1) */
    0x81, 0x02,        /*     Input (Data,Var,Abs) */
    0x05, 0x01,        /*     Usage Page (Generic Desktop) */
    0x09, 0x30,        /*     Usage (X) */
    0x09, 0x31,        /*     Usage (Y) */
    0x16, 0x01, 0x80,  /*     Logical Minimum (-32767) */
    0x26, 0xFF, 0x7F,  /*     Logical Maximum (32767) */
    0x75, 0x10,        /*     Report Size (16) */
    0x95, 0x02,        /*     Report Count (2) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0x09, 0x38,        /*     Usage (Wheel) */
    0x15, 0x81,        /*     Logical Minimum (-127) */
    0x25, 0x7F,        /*     Logical Maximum (127) */
    0x75, 0x08,        /*     Report Size (8) */
    0x95, 0x01,        /*     Report Count (1) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0x05, 0x0C,        /*     Usage Page (Consumer) */
    0x0A, 0x38, 0x02,  /*     Usage (AC Pan) */
    0x15, 0x81,        /*     Logical Minimum (-127) */
    0x25, 0x7F,        /*     Logical Maximum (127) */
    0x75, 0x08,        /*     Report Size (8) */
    0x95, 0x01,        /*     Report Count (1) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0xC0,              /*   End Collection */
    0xC0,              /* End Collection */
};

/* BLE Logitech Direct report map:
 * Primary collection is Mouse (0x01/0x02) so macOS sets PrimaryUsagePage=0x0001,
 * PrimaryUsage=0x0002, Transport="Bluetooth Low Energy" (matching LogiDeviceSession.isHIDPPCandidate).
 * Vendor 0xFF43 Report ID 0x11 (19-byte payload) rides in the same HID GATT service. */
static const uint8_t k_ble_logi_map[] = {
    0x05, 0x01,        /* Usage Page (Generic Desktop) */
    0x09, 0x02,        /* Usage (Mouse) */
    0xA1, 0x01,        /* Collection (Application) */
    0x85, BLE_REPORT_ID_MOUSE,
    0x09, 0x01,        /*   Usage (Pointer) */
    0xA1, 0x00,        /*   Collection (Physical) */
    0x05, 0x09,        /*     Usage Page (Button) */
    0x19, 0x01,        /*     Usage Minimum (1) */
    0x29, 0x08,        /*     Usage Maximum (8) */
    0x15, 0x00,        /*     Logical Minimum (0) */
    0x25, 0x01,        /*     Logical Maximum (1) */
    0x95, 0x08,        /*     Report Count (8) */
    0x75, 0x01,        /*     Report Size (1) */
    0x81, 0x02,        /*     Input (Data,Var,Abs) */
    0x05, 0x01,        /*     Usage Page (Generic Desktop) */
    0x09, 0x30,        /*     Usage (X) */
    0x09, 0x31,        /*     Usage (Y) */
    0x16, 0x01, 0x80,  /*     Logical Minimum (-32767) */
    0x26, 0xFF, 0x7F,  /*     Logical Maximum (32767) */
    0x75, 0x10,        /*     Report Size (16) */
    0x95, 0x02,        /*     Report Count (2) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0x09, 0x38,        /*     Usage (Wheel) */
    0x15, 0x81,        /*     Logical Minimum (-127) */
    0x25, 0x7F,        /*     Logical Maximum (127) */
    0x75, 0x08,        /*     Report Size (8) */
    0x95, 0x01,        /*     Report Count (1) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0x05, 0x0C,        /*     Usage Page (Consumer) */
    0x0A, 0x38, 0x02,  /*     Usage (AC Pan) */
    0x15, 0x81,        /*     Logical Minimum (-127) */
    0x25, 0x7F,        /*     Logical Maximum (127) */
    0x75, 0x08,        /*     Report Size (8) */
    0x95, 0x01,        /*     Report Count (1) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0xC0,              /*   End Collection */
    0xC0,              /* End Collection */

    /* Vendor HID++ Long Report (0x11) inside same BLE HOGP Report Map */
    0x06, 0x43, 0xFF,  /* Usage Page (Vendor 0xFF43) */
    0x0A, 0x02, 0x02,  /* Usage (0x0202) */
    0xA1, 0x01,        /* Collection (Application) */
    0x85, BLE_REPORT_ID_HIDPP,
    0x75, 0x08,        /*   Report Size (8) */
    0x95, 0x13,        /*   Report Count (19) */
    0x15, 0x00,        /*   Logical Minimum (0) */
    0x26, 0xFF, 0x00,  /*   Logical Maximum (255) */
    0x09, 0x02,        /*   Usage (0x02) */
    0x81, 0x00,        /*   Input (Data,Array,Abs) */
    0x09, 0x02,        /*   Usage (0x02) */
    0x91, 0x00,        /*   Output (Data,Array,Abs) */
    0xC0,              /* End Collection */
};

/* BLE Logitech Keyboard-Primary composite mouse report map (M720 Triathlon / MX Master 3 style):
 * Top-level Application Collection 1 is Keyboard (0x01/0x06) so macOS sets
 * PrimaryUsagePage=0x0001, PrimaryUsage=0x0006 while DeviceUsagePairs includes
 * Mouse (0x01/0x02), Pointer (0x01/0x01), and Vendor HID++ (0xFF43/0x0202).
 * Exercises Mos PR #1064 / issue #1063 attach & isHIDPPCandidate rules. */
static const uint8_t k_ble_logi_kbd_map[] = {
    /* Collection 1: Keyboard (0x01/0x06) — Report ID 0x02 */
    0x05, 0x01,        /* Usage Page (Generic Desktop) */
    0x09, 0x06,        /* Usage (Keyboard) */
    0xA1, 0x01,        /* Collection (Application) */
    0x85, BLE_REPORT_ID_KBD,
    0x05, 0x07,        /*   Usage Page (Keyboard/Keypad) */
    0x19, 0xE0,        /*   Usage Minimum (Left Control) */
    0x29, 0xE7,        /*   Usage Maximum (Right GUI) */
    0x15, 0x00,        /*   Logical Minimum (0) */
    0x25, 0x01,        /*   Logical Maximum (1) */
    0x75, 0x01,        /*   Report Size (1) */
    0x95, 0x08,        /*   Report Count (8) */
    0x81, 0x02,        /*   Input (Data,Var,Abs) */
    0x95, 0x01,        /*   Report Count (1) */
    0x75, 0x08,        /*   Report Size (8) */
    0x81, 0x01,        /*   Input (Const) */
    0x95, 0x05,        /*   Report Count (5) */
    0x75, 0x01,        /*   Report Size (1) */
    0x05, 0x08,        /*   Usage Page (LEDs) */
    0x19, 0x01,        /*   Usage Minimum (Num Lock) */
    0x29, 0x05,        /*   Usage Maximum (Kana) */
    0x91, 0x02,        /*   Output (Data,Var,Abs) */
    0x95, 0x01,        /*   Report Count (1) */
    0x75, 0x03,        /*   Report Size (3) */
    0x91, 0x01,        /*   Output (Const) */
    0x95, 0x06,        /*   Report Count (6) */
    0x75, 0x08,        /*   Report Size (8) */
    0x15, 0x00,        /*   Logical Minimum (0) */
    0x25, 0x65,        /*   Logical Maximum (101) */
    0x05, 0x07,        /*   Usage Page (Keyboard/Keypad) */
    0x19, 0x00,        /*   Usage Minimum (0) */
    0x29, 0x65,        /*   Usage Maximum (101) */
    0x81, 0x00,        /*   Input (Data,Array,Abs) */
    0xC0,              /* End Collection */

    /* Collection 2: Mouse (0x01/0x02) — Report ID 0x01 */
    0x05, 0x01,        /* Usage Page (Generic Desktop) */
    0x09, 0x02,        /* Usage (Mouse) */
    0xA1, 0x01,        /* Collection (Application) */
    0x85, BLE_REPORT_ID_MOUSE,
    0x09, 0x01,        /*   Usage (Pointer) */
    0xA1, 0x00,        /*   Collection (Physical) */
    0x05, 0x09,        /*     Usage Page (Button) */
    0x19, 0x01,        /*     Usage Minimum (1) */
    0x29, 0x08,        /*     Usage Maximum (8) */
    0x15, 0x00,        /*     Logical Minimum (0) */
    0x25, 0x01,        /*     Logical Maximum (1) */
    0x95, 0x08,        /*     Report Count (8) */
    0x75, 0x01,        /*     Report Size (1) */
    0x81, 0x02,        /*     Input (Data,Var,Abs) */
    0x05, 0x01,        /*     Usage Page (Generic Desktop) */
    0x09, 0x30,        /*     Usage (X) */
    0x09, 0x31,        /*     Usage (Y) */
    0x16, 0x01, 0x80,  /*     Logical Minimum (-32767) */
    0x26, 0xFF, 0x7F,  /*     Logical Maximum (32767) */
    0x75, 0x10,        /*     Report Size (16) */
    0x95, 0x02,        /*     Report Count (2) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0x09, 0x38,        /*     Usage (Wheel) */
    0x15, 0x81,        /*     Logical Minimum (-127) */
    0x25, 0x7F,        /*     Logical Maximum (127) */
    0x75, 0x08,        /*     Report Size (8) */
    0x95, 0x01,        /*     Report Count (1) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0x05, 0x0C,        /*     Usage Page (Consumer) */
    0x0A, 0x38, 0x02,  /*     Usage (AC Pan) */
    0x15, 0x81,        /*     Logical Minimum (-127) */
    0x25, 0x7F,        /*     Logical Maximum (127) */
    0x75, 0x08,        /*     Report Size (8) */
    0x95, 0x01,        /*     Report Count (1) */
    0x81, 0x06,        /*     Input (Data,Var,Rel) */
    0xC0,              /*   End Collection */
    0xC0,              /* End Collection */

    /* Collection 3: Vendor HID++ Long Report (0x11) inside same BLE HOGP Report Map */
    0x06, 0x43, 0xFF,  /* Usage Page (Vendor 0xFF43) */
    0x0A, 0x02, 0x02,  /* Usage (0x0202) */
    0xA1, 0x01,        /* Collection (Application) */
    0x85, BLE_REPORT_ID_HIDPP,
    0x75, 0x08,        /*   Report Size (8) */
    0x95, 0x13,        /*   Report Count (19) */
    0x15, 0x00,        /*   Logical Minimum (0) */
    0x26, 0xFF, 0x00,  /*   Logical Maximum (255) */
    0x09, 0x02,        /*   Usage (0x02) */
    0x81, 0x00,        /*   Input (Data,Array,Abs) */
    0x09, 0x02,        /*   Usage (0x02) */
    0x91, 0x00,        /*   Output (Data,Array,Abs) */
    0xC0,              /* End Collection */
};

extern void ble_store_config_init(void);

static esp_hidd_dev_t *s_ble_dev = NULL;
static esp_hid_raw_report_map_t s_report_maps[1];
static esp_hid_device_config_t s_hid_cfg;
static ble_uuid16_t s_hid_uuid = BLE_UUID16_INIT(GATT_SVC_HID_UUID);
static struct ble_hs_adv_fields s_adv_fields;
static struct ble_hs_adv_fields s_rsp_fields;

static bench_profile_t s_profile = BENCH_PROFILE_BLE_LOGI;
static uint8_t s_addr_salt = 0;
static uint8_t s_own_addr_type = BLE_OWN_ADDR_RANDOM;
static uint8_t s_static_addr_le[6] = {0};
static char s_ble_addr_str[20] = "";
static uint16_t s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
static volatile bool s_connected = false;
static ble_hid_rx_cb_t s_rx_cb = NULL;
static ble_hid_conn_cb_t s_conn_cb = NULL;
static char s_serial_buf[32] = "MOS-HID-BENCH";

typedef struct {
    uint8_t report_id;
    uint8_t data[20];
    uint8_t len;
} ble_tx_msg_t;

typedef struct {
    uint8_t data[24];
    uint8_t len;
} ble_rx_msg_t;

static QueueHandle_t s_tx_queue = NULL;
static QueueHandle_t s_rx_queue = NULL;

/* ESP-IDF v6 nimble_hidd.c does not emit ESP_HIDD_OUTPUT_EVENT on GATT Output Report writes.
 * Intercept Report ID 0x11 Output characteristic writes via gatts_register_cb -> access_cb. */
static ble_gatt_register_fn *s_prev_gatts_reg_cb = NULL;
static ble_gatt_access_fn *s_orig_hid_rpt_access_cb = NULL;
static uint16_t s_hidpp_out_val_handle = 0;

static int ble_hid_rpt_access_wrapper(
    uint16_t conn_handle,
    uint16_t attr_handle,
    struct ble_gatt_access_ctxt *ctxt,
    void *arg)
{
    if (ctxt && ctxt->op == BLE_GATT_ACCESS_OP_WRITE_CHR &&
        s_hidpp_out_val_handle != 0 && attr_handle == s_hidpp_out_val_handle &&
        bench_profile_is_logi(s_profile) && s_rx_queue != NULL) {
        uint8_t raw[24] = {0};
        uint16_t raw_len = 0;
        if (ble_hs_mbuf_to_flat(ctxt->om, raw, sizeof(raw), &raw_len) == 0 && raw_len > 0) {
            ble_rx_msg_t msg;
            if (raw[0] != BLE_REPORT_ID_HIDPP) {
                msg.data[0] = BLE_REPORT_ID_HIDPP;
                size_t copy = raw_len > 23u ? 23u : (size_t)raw_len;
                memcpy(msg.data + 1, raw, copy);
                msg.len = (uint8_t)(copy + 1u);
            } else {
                size_t copy = raw_len > 24u ? 24u : (size_t)raw_len;
                memcpy(msg.data, raw, copy);
                msg.len = (uint8_t)copy;
            }
            (void)xQueueSend(s_rx_queue, &msg, 0);
        }
    }
    if (s_orig_hid_rpt_access_cb) {
        return s_orig_hid_rpt_access_cb(conn_handle, attr_handle, ctxt, arg);
    }
    return 0;
}

static void ble_hid_gatts_register_cb(struct ble_gatt_register_ctxt *ctxt, void *arg)
{
    if (s_prev_gatts_reg_cb) {
        s_prev_gatts_reg_cb(ctxt, arg);
    }
    if (!ctxt) {
        return;
    }
    if (ctxt->op == BLE_GATT_REGISTER_OP_CHR && ctxt->chr.chr_def && ctxt->chr.chr_def->uuid) {
        if (ble_uuid_u16(ctxt->chr.chr_def->uuid) == GATT_CHR_HID_RPT_UUID &&
            (ctxt->chr.chr_def->flags & (BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP)) != 0 &&
            (ctxt->chr.chr_def->flags & BLE_GATT_CHR_F_NOTIFY) == 0) {
            struct ble_gatt_chr_def *mut_chr = (struct ble_gatt_chr_def *)ctxt->chr.chr_def;
            if (mut_chr->access_cb != ble_hid_rpt_access_wrapper) {
                s_orig_hid_rpt_access_cb = mut_chr->access_cb;
                mut_chr->access_cb = ble_hid_rpt_access_wrapper;
            }
        }
    } else if (ctxt->op == BLE_GATT_REGISTER_OP_DSC && ctxt->dsc.dsc_def && ctxt->dsc.dsc_def->uuid) {
        if (ble_uuid_u16(ctxt->dsc.dsc_def->uuid) == GATT_DSC_HID_RPT_REF_UUID && ctxt->dsc.dsc_def->arg) {
            struct os_mbuf *om = NULL;
            if (ble_att_svr_read_local(ctxt->dsc.handle, &om) == 0 && om != NULL) {
                uint16_t report_info = 0;
                if (ble_hs_mbuf_to_flat(om, &report_info, sizeof(report_info), NULL) == 0) {
                    uint8_t report_id = (uint8_t)(report_info & 0x00FFu);
                    uint8_t report_type = (uint8_t)((report_info >> 8) & 0x00FFu);
                    uint16_t report_handle = *(uint16_t *)(ctxt->dsc.dsc_def->arg);
                    if (report_id == BLE_REPORT_ID_HIDPP && report_type == HID_RPT_TYPE_OUTPUT) {
                        s_hidpp_out_val_handle = report_handle;
                        ESP_LOGI(TAG, "Hooked BLE HID++ Output Report 0x11 val_handle=%u", (unsigned)report_handle);
                    }
                }
                os_mbuf_free_chain(om);
            }
        }
    }
}

static void ble_rx_task(void *arg)
{
    (void)arg;
    ble_rx_msg_t msg;
    while (1) {
        if (xQueueReceive(s_rx_queue, &msg, portMAX_DELAY) != pdTRUE) {
            continue;
        }
        if (s_rx_cb && msg.len > 0) {
            s_rx_cb(msg.data, msg.len);
        }
    }
}

static void start_advertising(void);

static int gap_event_cb(struct ble_gap_event *event, void *arg)
{
    (void)arg;
    struct ble_gap_conn_desc desc;
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (event->connect.status == 0) {
            s_conn_handle = event->connect.conn_handle;
            ESP_LOGI(TAG, "BLE peer connected (handle=%u); initiating Just Works encryption/bonding", (unsigned)s_conn_handle);
            int sec_rc = ble_gap_security_initiate(s_conn_handle);
            if (sec_rc != 0 && sec_rc != BLE_HS_EALREADY) {
                ESP_LOGW(TAG, "ble_gap_security_initiate rc=%d", sec_rc);
            }
        } else {
            s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
            start_advertising();
        }
        return 0;

    case BLE_GAP_EVENT_DISCONNECT:
        ESP_LOGI(TAG, "BLE peer disconnected (reason=%d)", event->disconnect.reason);
        s_conn_handle = BLE_HS_CONN_HANDLE_NONE;
        s_connected = false;
        if (s_conn_cb) {
            s_conn_cb(false);
        }
        start_advertising();
        return 0;

    case BLE_GAP_EVENT_ADV_COMPLETE:
        if (s_conn_handle == BLE_HS_CONN_HANDLE_NONE) {
            start_advertising();
        }
        return 0;

    case BLE_GAP_EVENT_ENC_CHANGE:
        ESP_LOGI(
            TAG,
            "BLE encryption change (handle=%u status=%d)",
            (unsigned)event->enc_change.conn_handle,
            event->enc_change.status);
        return 0;

    case BLE_GAP_EVENT_REPEAT_PAIRING:
        if (ble_gap_conn_find(event->repeat_pairing.conn_handle, &desc) == 0) {
            ble_store_util_delete_peer(&desc.peer_id_addr);
        }
        return BLE_GAP_REPEAT_PAIRING_RETRY;

    default:
        return 0;
    }
}

static void start_advertising(void)
{
    /* Use chip-unique deterministic per-profile static random address so each BLE profile
     * (ble_mouse / ble_logi / ble_logi_kbd) keeps its own macOS GATT cache and NVS bond. */
    if (ble_hs_id_set_rnd(s_static_addr_le) == 0) {
        s_own_addr_type = BLE_OWN_ADDR_RANDOM;
    } else {
        s_own_addr_type = BLE_OWN_ADDR_PUBLIC;
    }

    int rc = ble_gap_adv_set_fields(&s_adv_fields);
    if (rc != 0) {
        ESP_LOGW(TAG, "ble_gap_adv_set_fields rc=%d", rc);
        return;
    }
    rc = ble_gap_adv_rsp_set_fields(&s_rsp_fields);
    if (rc != 0) {
        ESP_LOGW(TAG, "ble_gap_adv_rsp_set_fields rc=%d", rc);
        return;
    }
    struct ble_gap_adv_params params;
    memset(&params, 0, sizeof(params));
    params.conn_mode = BLE_GAP_CONN_MODE_UND;
    params.disc_mode = BLE_GAP_DISC_MODE_GEN;
    params.itvl_min = BLE_GAP_ADV_ITVL_MS(30);
    params.itvl_max = BLE_GAP_ADV_ITVL_MS(50);

    rc = ble_gap_adv_start(s_own_addr_type, NULL, BLE_HS_FOREVER, &params, gap_event_cb, NULL);
    if (rc != 0 && rc != BLE_HS_EALREADY) {
        ESP_LOGW(TAG, "ble_gap_adv_start rc=%d", rc);
    }
}

static void ble_hidd_event_cb(void *handler_args, esp_event_base_t base, int32_t id, void *event_data)
{
    (void)handler_args;
    (void)base;
    esp_hidd_event_t ev = (esp_hidd_event_t)id;
    esp_hidd_event_data_t *param = (esp_hidd_event_data_t *)event_data;

    switch (ev) {
    case ESP_HIDD_START_EVENT:
        ESP_LOGI(TAG, "BLE HIDD started; advertising '%s'", s_hid_cfg.device_name);
        start_advertising();
        break;

    case ESP_HIDD_CONNECT_EVENT:
        s_connected = true;
        if (s_conn_cb) {
            s_conn_cb(true);
        }
        break;

    case ESP_HIDD_DISCONNECT_EVENT:
        s_connected = false;
        if (s_conn_cb) {
            s_conn_cb(false);
        }
        start_advertising();
        break;

    case ESP_HIDD_OUTPUT_EVENT:
        if (bench_profile_is_logi(s_profile) && s_rx_cb && param && param->output.data) {
            uint8_t normalized[24];
            size_t norm_len = 0;
            uint8_t rid = (uint8_t)param->output.report_id;
            size_t len = param->output.length;
            /* Ignore Keyboard LED output reports (Report ID 0x02) on composite ble_logi_kbd profile. */
            if (rid == BLE_REPORT_ID_KBD) {
                break;
            }
            if (rid != 0 && (len == 0 || param->output.data[0] != rid)) {
                normalized[0] = rid;
                size_t copy = len > 23u ? 23u : len;
                memcpy(normalized + 1, param->output.data, copy);
                norm_len = copy + 1u;
            } else {
                size_t copy = len > 24u ? 24u : len;
                memcpy(normalized, param->output.data, copy);
                norm_len = copy;
            }
            s_rx_cb(normalized, norm_len);
        }
        break;

    default:
        break;
    }
}

static void ble_tx_task(void *arg)
{
    (void)arg;
    ble_tx_msg_t msg;
    while (1) {
        if (xQueueReceive(s_tx_queue, &msg, portMAX_DELAY) != pdTRUE) {
            continue;
        }
        if (!s_ble_dev || !s_connected) {
            continue;
        }
        esp_hidd_dev_input_set(s_ble_dev, 0, msg.report_id, msg.data, msg.len);
    }
}

static void nimble_host_task(void *param)
{
    (void)param;
    nimble_port_run();
    nimble_port_freertos_deinit();
}

bool ble_hid_transport_init(
    const bench_nvs_cfg_t *cfg,
    const char *serial_str,
    ble_hid_rx_cb_t on_logi_rx,
    ble_hid_conn_cb_t on_conn_change)
{
    if (!cfg) {
        return false;
    }
    s_profile = (bench_profile_t)cfg->profile;
    s_addr_salt = cfg->ble_addr_salt;
    s_rx_cb = on_logi_rx;
    s_conn_cb = on_conn_change;
    if (serial_str && serial_str[0]) {
        strncpy(s_serial_buf, serial_str, sizeof(s_serial_buf) - 1);
        s_serial_buf[sizeof(s_serial_buf) - 1] = '\0';
    }

    uint8_t base_mac[6] = {0};
    (void)esp_read_mac(base_mac, ESP_MAC_BT);
    bench_ble_derive_static_addr(base_mac, s_profile, s_addr_salt, s_static_addr_le);
    bench_ble_format_addr_le(s_static_addr_le, s_ble_addr_str, sizeof(s_ble_addr_str));

    s_tx_queue = xQueueCreate(24, sizeof(ble_tx_msg_t));
    s_rx_queue = xQueueCreate(16, sizeof(ble_rx_msg_t));
    if (!s_tx_queue || !s_rx_queue) {
        return false;
    }
    xTaskCreate(ble_tx_task, "ble_hid_tx", 3072, NULL, 6, NULL);
    xTaskCreate(ble_rx_task, "ble_hid_rx", 4096, NULL, 6, NULL);

    esp_err_t err = esp_bt_controller_mem_release(ESP_BT_MODE_CLASSIC_BT);
    if (err != ESP_OK && err != ESP_ERR_INVALID_STATE) {
        ESP_LOGW(TAG, "mem_release rc=0x%x", err);
    }
    /* In ESP-IDF v5+/v6+, nimble_port_init() initializes and enables the BLE controller internally. */
    err = nimble_port_init();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nimble_port_init failed: 0x%x", err);
        return false;
    }

    const char *dev_name = bench_profile_product_name(s_profile);

    /* Primary ADV (14 bytes <= 31B BLE limit): Flags + Appearance + TX Power + 16-bit HID UUID 0x1812.
     * Scan Response (<= 31B): Complete Local Name so long profile names never hit BLE_HS_EMSGSIZE (rc=4). */
    memset(&s_adv_fields, 0, sizeof(s_adv_fields));
    s_adv_fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    s_adv_fields.appearance = ESP_HID_APPEARANCE_MOUSE;
    s_adv_fields.appearance_is_present = 1;
    s_adv_fields.tx_pwr_lvl = BLE_HS_ADV_TX_PWR_LVL_AUTO;
    s_adv_fields.tx_pwr_lvl_is_present = 1;
    s_adv_fields.uuids16 = &s_hid_uuid;
    s_adv_fields.num_uuids16 = 1;
    s_adv_fields.uuids16_is_complete = 1;

    memset(&s_rsp_fields, 0, sizeof(s_rsp_fields));
    s_rsp_fields.name = (const uint8_t *)dev_name;
    s_rsp_fields.name_len = (uint8_t)strlen(dev_name);
    s_rsp_fields.name_is_complete = 1;

    /* Just Works bonding so macOS pairs seamlessly without passkey dialogs. */
    ble_hs_cfg.sm_io_cap = BLE_SM_IO_CAP_NO_IO;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 0;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ID | BLE_SM_PAIR_KEY_DIST_ENC;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ID | BLE_SM_PAIR_KEY_DIST_ENC;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;

    if (s_profile == BENCH_PROFILE_BLE_LOGI_KBD) {
        s_report_maps[0].data = k_ble_logi_kbd_map;
        s_report_maps[0].len = sizeof(k_ble_logi_kbd_map);
    } else if (bench_profile_is_logi(s_profile)) {
        s_report_maps[0].data = k_ble_logi_map;
        s_report_maps[0].len = sizeof(k_ble_logi_map);
    } else {
        s_report_maps[0].data = k_ble_mouse_map;
        s_report_maps[0].len = sizeof(k_ble_mouse_map);
    }

    memset(&s_hid_cfg, 0, sizeof(s_hid_cfg));
    s_hid_cfg.vendor_id = bench_profile_vendor_id(s_profile);
    s_hid_cfg.product_id = bench_profile_effective_pid(cfg);
    /* Non-zero low byte avoids ESP-IDF ble_svc_dis.c strlen() truncation on the 7-byte PnP ID. */
    s_hid_cfg.version = 0x0101;
    s_hid_cfg.device_name = dev_name;
    s_hid_cfg.manufacturer_name = bench_profile_is_logi(s_profile) ? "Logitech" : "Mos HIL";
    s_hid_cfg.serial_number = s_serial_buf;
    s_hid_cfg.report_maps = s_report_maps;
    s_hid_cfg.report_maps_len = 1;

    err = esp_hidd_dev_init(&s_hid_cfg, ESP_HID_TRANSPORT_BLE, ble_hidd_event_cb, &s_ble_dev);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "esp_hidd_dev_init failed: 0x%x", err);
        return false;
    }

    /* Wrap nimble_hidd's gatts_register_cb to hook Report ID 0x11 Output characteristic writes. */
    s_prev_gatts_reg_cb = ble_hs_cfg.gatts_register_cb;
    ble_hs_cfg.gatts_register_cb = ble_hid_gatts_register_cb;

    /* Set GAP name & mouse appearance AFTER esp_hidd_dev_init(), which calls ble_svc_gap_init()
     * and otherwise resets Device Name (0x2A00) back to CONFIG_BT_NIMBLE_SVC_GAP_DEVICE_NAME. */
    (void)ble_svc_gap_device_name_set(dev_name);
    (void)ble_svc_gap_device_appearance_set(ESP_HID_APPEARANCE_MOUSE);

    ble_store_config_init();
    nimble_port_freertos_init(nimble_host_task);

    ESP_LOGI(
        TAG,
        "BLE HID ready: profile=%s vid=0x%04X pid=0x%04X addr=%s salt=%u",
        bench_profile_name(s_profile),
        (unsigned)s_hid_cfg.vendor_id,
        (unsigned)s_hid_cfg.product_id,
        s_ble_addr_str,
        (unsigned)s_addr_salt);
    return true;
}

bool ble_hid_transport_is_connected(void)
{
    return s_connected && s_ble_dev != NULL;
}

const char *ble_hid_transport_get_addr_str(void)
{
    return s_ble_addr_str;
}

bool ble_hid_transport_send_mouse(uint8_t buttons, int16_t dx, int16_t dy, int16_t wheel, int16_t pan)
{
    if (!s_tx_queue || !ble_hid_transport_is_connected()) {
        return false;
    }
    int8_t w8 = (wheel < -127) ? -127 : (wheel > 127 ? 127 : (int8_t)wheel);
    int8_t p8 = (pan < -127) ? -127 : (pan > 127 ? 127 : (int8_t)pan);
    ble_tx_msg_t msg = {
        .report_id = BLE_REPORT_ID_MOUSE,
        .len = 7,
    };
    msg.data[0] = buttons;
    msg.data[1] = (uint8_t)(dx & 0xFF);
    msg.data[2] = (uint8_t)((dx >> 8) & 0xFF);
    msg.data[3] = (uint8_t)(dy & 0xFF);
    msg.data[4] = (uint8_t)((dy >> 8) & 0xFF);
    msg.data[5] = (uint8_t)w8;
    msg.data[6] = (uint8_t)p8;
    return xQueueSend(s_tx_queue, &msg, pdMS_TO_TICKS(20)) == pdTRUE;
}

bool ble_hid_transport_send_logi_report(const uint8_t *report, size_t len)
{
    if (!s_tx_queue || !bench_profile_is_logi(s_profile) || !report || len < 20) {
        return false;
    }
    if (!ble_hid_transport_is_connected()) {
        return false;
    }
    ble_tx_msg_t msg = {
        .report_id = BLE_REPORT_ID_HIDPP,
        .len = 19,
    };
    memcpy(msg.data, report + 1, 19);
    return xQueueSend(s_tx_queue, &msg, pdMS_TO_TICKS(20)) == pdTRUE;
}

bool ble_hid_transport_disconnect(void)
{
    if (s_conn_handle == BLE_HS_CONN_HANDLE_NONE) {
        return false;
    }
    return ble_gap_terminate(s_conn_handle, BLE_ERR_REM_USER_CONN_TERM) == 0;
}
