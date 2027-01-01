#include "usb_hid_transport.h"

#include <string.h>

#include "class/hid/hid_device.h"
#include "esp_log.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/stream_buffer.h"
#include "freertos/task.h"
#include "harness/console_protocol.h"
#include "sdkconfig.h"
#include "soc/rtc_cntl_reg.h"
#include "soc/rtc_cntl_struct.h"
#if CONFIG_IDF_TARGET_ESP32S3
#include "esp32s3/rom/usb/chip_usb_dw_wrapper.h"
#include "hal/usb_serial_jtag_ll.h"
#endif
#include "tinyusb.h"
#include "tinyusb_cdc_acm.h"
#include "tinyusb_default_config.h"
#include "tusb.h"

static const char *TAG = "usb_hid";

#if defined(CONFIG_HARNESS_CONSOLE_TRANSPORT_UART)
#define USE_TUSB_CDC 0
#else
#define USE_TUSB_CDC 1
#endif

/* HID instance indices */
#define HID_INST_MOUSE 0
#if USE_TUSB_CDC
/* Single-USB ESP32-S3 has 4 non-zero IN endpoints:
 * 0x81 (CDC notif), 0x82 (CDC data), 0x83 (HID Mouse), 0x84 (HID Logi Vendor). */
#define HID_INST_LOGI  1
#define HAS_SEPARATE_KB_ITF 0
#else
/* Dual-USB (UART0 console) frees 0x81/0x82 -> expose all 3 receiver HID interfaces:
 * 0x81 (HID Mouse), 0x82 (HID Keyboard), 0x83 (HID Logi Vendor). */
#define HID_INST_KB    1
#define HID_INST_LOGI  2
#define HAS_SEPARATE_KB_ITF 1
#endif

/* 16-bit relative Mouse HID Report Descriptor (no Report ID, 7 bytes):
 *   [buttons:8, dX:16, dY:16, wheel:8, acPan:8]
 * Uses 8 buttons (Left, Right, Middle, Back, Forward, 6, 7, 8). */
static const uint8_t k_desc_hid_mouse[] = {
    0x05, 0x01,        /* Usage Page (Generic Desktop) */
    0x09, 0x02,        /* Usage (Mouse) */
    0xA1, 0x01,        /* Collection (Application) */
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

#if HAS_SEPARATE_KB_ITF
/* Standard 6-KRO Keyboard descriptor (exercises Mos LogiSessionManager issue #948 skip). */
static const uint8_t k_desc_hid_kb[] = {
    TUD_HID_REPORT_DESC_KEYBOARD()
};
#endif

/* Logitech Vendor HID++ descriptor (Bolt 0xFF43 / Unifying 0xFF00):
 * Report ID 0x10 = 6 bytes payload (7B total), Report ID 0x11 = 19 bytes payload (20B total). */
static uint8_t s_desc_hid_logi[] = {
    0x06, 0x43, 0xFF,  /* Usage Page (Vendor 0xFF43; patched to 0xFF00 for Unifying) */
    0x0A, 0x01, 0x02,  /* Usage (0x0201) */
    0xA1, 0x01,        /* Collection (Application) */
    0x85, 0x10,        /*   Report ID (0x10) - HID++ Short */
    0x75, 0x08,        /*   Report Size (8) */
    0x95, 0x06,        /*   Report Count (6) */
    0x15, 0x00,        /*   Logical Minimum (0) */
    0x26, 0xFF, 0x00,  /*   Logical Maximum (255) */
    0x09, 0x01,        /*   Usage (0x01) */
    0x81, 0x00,        /*   Input (Data,Array,Abs) */
    0x09, 0x01,        /*   Usage (0x01) */
    0x91, 0x00,        /*   Output (Data,Array,Abs) */
    0x85, 0x11,        /*   Report ID (0x11) - HID++ Long */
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

/* Configuration descriptors */
#if USE_TUSB_CDC
#define CFG_MOUSE_ONLY_LEN (TUD_CONFIG_DESC_LEN + TUD_CDC_DESC_LEN + TUD_HID_DESC_LEN)
static const uint8_t k_cfg_mouse_only[] = {
    TUD_CONFIG_DESCRIPTOR(1, 3, 0, CFG_MOUSE_ONLY_LEN, TUSB_DESC_CONFIG_ATT_REMOTE_WAKEUP, 100),
    TUD_CDC_DESCRIPTOR(0, 4, 0x81, 8, 0x02, 0x82, 64),
    TUD_HID_DESCRIPTOR(2, 5, HID_ITF_PROTOCOL_NONE, sizeof(k_desc_hid_mouse), 0x83, 16, 1),
};

#define CFG_LOGI_RECV_LEN (TUD_CONFIG_DESC_LEN + TUD_CDC_DESC_LEN + TUD_HID_DESC_LEN + TUD_HID_INOUT_DESC_LEN)
static const uint8_t k_cfg_logi_recv[] = {
    TUD_CONFIG_DESCRIPTOR(1, 4, 0, CFG_LOGI_RECV_LEN, TUSB_DESC_CONFIG_ATT_REMOTE_WAKEUP, 100),
    TUD_CDC_DESCRIPTOR(0, 4, 0x81, 8, 0x02, 0x82, 64),
    TUD_HID_DESCRIPTOR(2, 5, HID_ITF_PROTOCOL_NONE, sizeof(k_desc_hid_mouse), 0x83, 16, 4),
    TUD_HID_INOUT_DESCRIPTOR(3, 6, HID_ITF_PROTOCOL_NONE, sizeof(s_desc_hid_logi), 0x04, 0x84, 32, 1),
};
#else
#define CFG_MOUSE_ONLY_LEN (TUD_CONFIG_DESC_LEN + TUD_HID_DESC_LEN)
static const uint8_t k_cfg_mouse_only[] = {
    TUD_CONFIG_DESCRIPTOR(1, 1, 0, CFG_MOUSE_ONLY_LEN, TUSB_DESC_CONFIG_ATT_REMOTE_WAKEUP, 100),
    TUD_HID_DESCRIPTOR(0, 5, HID_ITF_PROTOCOL_NONE, sizeof(k_desc_hid_mouse), 0x81, 16, 1),
};

#define CFG_LOGI_RECV_LEN (TUD_CONFIG_DESC_LEN + TUD_HID_DESC_LEN + TUD_HID_DESC_LEN + TUD_HID_INOUT_DESC_LEN)
static const uint8_t k_cfg_logi_recv[] = {
    TUD_CONFIG_DESCRIPTOR(1, 3, 0, CFG_LOGI_RECV_LEN, TUSB_DESC_CONFIG_ATT_REMOTE_WAKEUP, 100),
    TUD_HID_DESCRIPTOR(0, 5, HID_ITF_PROTOCOL_NONE, sizeof(k_desc_hid_mouse), 0x81, 16, 4),
    TUD_HID_DESCRIPTOR(1, 7, HID_ITF_PROTOCOL_KEYBOARD, sizeof(k_desc_hid_kb), 0x82, 16, 8),
    TUD_HID_INOUT_DESCRIPTOR(2, 6, HID_ITF_PROTOCOL_NONE, sizeof(s_desc_hid_logi), 0x03, 0x83, 32, 1),
};
#endif

static tusb_desc_device_t s_dev_desc = {
    .bLength            = sizeof(tusb_desc_device_t),
    .bDescriptorType    = TUSB_DESC_DEVICE,
    .bcdUSB             = 0x0200,
#if USE_TUSB_CDC
    .bDeviceClass       = TUSB_CLASS_MISC,
    .bDeviceSubClass    = MISC_SUBCLASS_COMMON,
    .bDeviceProtocol    = MISC_PROTOCOL_IAD,
#else
    .bDeviceClass       = 0x00,
    .bDeviceSubClass    = 0x00,
    .bDeviceProtocol    = 0x00,
#endif
    .bMaxPacketSize0    = CFG_TUD_ENDPOINT0_SIZE,
    .idVendor           = 0x046D,
    .idProduct          = 0xBEE2,
    .bcdDevice          = 0x0100,
    .iManufacturer      = 0x01,
    .iProduct           = 0x02,
    .iSerialNumber      = 0x03,
    .bNumConfigurations = 0x01,
};

static char s_serial_buf[32] = "MOS-HID-BENCH";
static const char *s_strings[] = {
    (const char[]){0x09, 0x04}, /* 0: English (0x0409) */
    "Mos HIL",                  /* 1: Manufacturer */
    "Mos Bench Bolt Receiver",  /* 2: Product */
    s_serial_buf,               /* 3: Serial (ESP32 factory MAC for stable matching) */
    "Mos Bench Console",        /* 4: CDC Interface */
    "Mos Bench Mouse",          /* 5: HID Mouse */
    "Mos Bench HID++",          /* 6: HID Vendor */
    "Mos Bench Keyboard",       /* 7: HID Keyboard */
};

static bench_profile_t s_profile = BENCH_PROFILE_USB_BOLT;
static usb_hid_rx_cb_t s_rx_cb = NULL;
static usb_hid_mount_cb_t s_mount_cb = NULL;
static volatile bool s_mounted = false;
static volatile bool s_suspended = false;
static volatile bool s_usb_installed = false;
static volatile bool s_shutting_down = false;

typedef struct {
    uint8_t inst;
    uint8_t report_id;
    uint8_t data[24];
    uint8_t len;
} usb_tx_msg_t;

typedef struct {
    uint8_t data[24];
    uint8_t len;
} usb_rx_msg_t;

static QueueHandle_t s_tx_queue = NULL;
static QueueHandle_t s_rx_queue = NULL;

#if USE_TUSB_CDC
static StreamBufferHandle_t s_cdc_rx_stream = NULL;
static uint8_t s_cdc_tmp_rx[CONFIG_TINYUSB_CDC_RX_BUFSIZE + 1];

static void on_cdc_rx(int itf, cdcacm_event_t *event)
{
    (void)event;
    if (s_shutting_down) {
        return;
    }
    size_t rx_size = 0;
    if (tinyusb_cdcacm_read(itf, s_cdc_tmp_rx, CONFIG_TINYUSB_CDC_RX_BUFSIZE, &rx_size) == ESP_OK && rx_size > 0) {
        if (s_cdc_rx_stream) {
            xStreamBufferSend(s_cdc_rx_stream, s_cdc_tmp_rx, rx_size, 0);
        }
    }
}

static void cdc_rom_boot_task(void *arg)
{
    (void)arg;
    vTaskDelay(pdMS_TO_TICKS(50));
    usb_hid_enter_rom_bootloader();
    vTaskDelete(NULL);
}

static void on_cdc_line_coding(int itf, cdcacm_event_t *event)
{
    (void)itf;
    if (event && event->line_coding_changed_data.p_line_coding) {
        /* 1200-bps touch provides a host-initiated ROM bootloader fallback if console is busy.
         * Defer teardown out of the TinyUSB callback task to avoid deadlocking tinyusb_task_stop(). */
        if (event->line_coding_changed_data.p_line_coding->bit_rate == 1200u && !s_shutting_down) {
            xTaskCreate(cdc_rom_boot_task, "cdc_rom_boot", 3072, NULL, 5, NULL);
        }
    }
}

static bool cdc_console_init(void *ctx)
{
    (void)ctx;
    return true;
}

static int cdc_console_read(void *ctx, uint8_t *buf, size_t len, uint32_t timeout_ms)
{
    (void)ctx;
    if (!s_cdc_rx_stream || !buf || len == 0) {
        vTaskDelay(pdMS_TO_TICKS(timeout_ms));
        return 0;
    }
    size_t got = xStreamBufferReceive(s_cdc_rx_stream, buf, len, pdMS_TO_TICKS(timeout_ms));
    return (int)got;
}

static bool cdc_console_write(void *ctx, const char *data, size_t len, uint32_t timeout_ms)
{
    (void)ctx;
    if (s_shutting_down || !tud_cdc_n_ready(TINYUSB_CDC_ACM_0)) {
        return true; /* Drop silently when USB CDC endpoints are not ready. */
    }
    if (timeout_ms > 50u) {
        timeout_ms = 50u;
    }
    size_t offset = 0;
    while (offset < len) {
        size_t queued = tinyusb_cdcacm_write_queue(
            TINYUSB_CDC_ACM_0,
            (const uint8_t *)(data + offset),
            len - offset);
        if (queued == 0) {
            /* Only wait when the 512B TX FIFO is actually full (e.g. during ?dump streaming);
             * if no host process is draining CDC, drop cleanly after timeout_ms instead of stalling HID++. */
            if (tinyusb_cdcacm_write_flush(TINYUSB_CDC_ACM_0, pdMS_TO_TICKS(timeout_ms)) != ESP_OK) {
                return false;
            }
            continue;
        }
        offset += queued;
    }
    /* Non-blocking kick submits the USB IN packet immediately without stalling when no reader is attached. */
    (void)tinyusb_cdcacm_write_flush(TINYUSB_CDC_ACM_0, 0);
    return true;
}
#endif

static void usb_rx_task(void *arg)
{
    (void)arg;
    usb_rx_msg_t msg;
    while (1) {
        if (xQueueReceive(s_rx_queue, &msg, portMAX_DELAY) != pdTRUE) {
            continue;
        }
        if (s_shutting_down || !s_rx_cb) {
            continue;
        }
        s_rx_cb(msg.data, msg.len);
    }
}

static void usb_tx_task(void *arg)
{
    (void)arg;
    usb_tx_msg_t msg;
    while (1) {
        if (xQueueReceive(s_tx_queue, &msg, portMAX_DELAY) != pdTRUE) {
            continue;
        }
        if (s_shutting_down || !s_usb_installed || !tud_mounted()) {
            continue;
        }
        /* Wait briefly for the previous IN transfer to complete (1ms USB polling). */
        int retries = 50;
        while (!s_shutting_down && !tud_hid_n_ready(msg.inst) && retries-- > 0) {
            vTaskDelay(pdMS_TO_TICKS(1));
        }
        if (!s_shutting_down && tud_hid_n_ready(msg.inst)) {
            tud_hid_n_report(msg.inst, msg.report_id, msg.data, msg.len);
        } else if (!s_shutting_down) {
            ESP_LOGW(TAG, "USB HID IN endpoint %u busy; dropped report", (unsigned)msg.inst);
        }
    }
}

/* TinyUSB callbacks */
uint8_t const *tud_hid_descriptor_report_cb(uint8_t instance)
{
    if (instance == HID_INST_MOUSE) {
        return k_desc_hid_mouse;
    }
#if HAS_SEPARATE_KB_ITF
    if (instance == HID_INST_KB) {
        return k_desc_hid_kb;
    }
#endif
    if (instance == HID_INST_LOGI) {
        return s_desc_hid_logi;
    }
    return k_desc_hid_mouse;
}

uint16_t tud_hid_get_report_cb(
    uint8_t instance,
    uint8_t report_id,
    hid_report_type_t report_type,
    uint8_t *buffer,
    uint16_t reqlen)
{
    (void)instance;
    (void)report_id;
    (void)report_type;
    (void)buffer;
    (void)reqlen;
    return 0;
}

void tud_hid_set_report_cb(
    uint8_t instance,
    uint8_t report_id,
    hid_report_type_t report_type,
    uint8_t const *buffer,
    uint16_t bufsize)
{
    (void)report_type;
    if (s_shutting_down || !bench_profile_is_logi(s_profile) || instance != HID_INST_LOGI || !s_rx_queue || !buffer) {
        return;
    }
    usb_rx_msg_t msg;
    if (report_id != 0 && (bufsize == 0 || buffer[0] != report_id)) {
        msg.data[0] = report_id;
        size_t copy = bufsize > 23u ? 23u : bufsize;
        memcpy(msg.data + 1, buffer, copy);
        msg.len = (uint8_t)(copy + 1u);
    } else {
        size_t copy = bufsize > 24u ? 24u : bufsize;
        memcpy(msg.data, buffer, copy);
        msg.len = (uint8_t)copy;
    }
    /* Decouple from tusb_tsk so HID++ handlers can emit CDC EVT lines without
     * blocking tinyusb_cdcacm_write_flush() inside the TinyUSB device task. */
    (void)xQueueSend(s_rx_queue, &msg, 0);
}

static void on_tinyusb_event(tinyusb_event_t *event, void *arg)
{
    (void)arg;
    if (!event) {
        return;
    }
    if (event->id == TINYUSB_EVENT_ATTACHED) {
        s_mounted = true;
        s_suspended = false;
        if (s_mount_cb) {
            s_mount_cb(true);
        }
    } else if (event->id == TINYUSB_EVENT_DETACHED) {
        s_mounted = false;
        s_suspended = false;
        if (s_mount_cb) {
            s_mount_cb(false);
        }
#ifdef CONFIG_TINYUSB_SUSPEND_CALLBACK
    } else if (event->id == TINYUSB_EVENT_SUSPENDED) {
        s_suspended = true;
        if (s_mount_cb) {
            s_mount_cb(false);
        }
#endif
#ifdef CONFIG_TINYUSB_RESUME_CALLBACK
    } else if (event->id == TINYUSB_EVENT_RESUMED) {
        s_suspended = false;
        if (s_mount_cb) {
            s_mount_cb(s_mounted || tud_mounted());
        }
#endif
    }
}

bool usb_hid_transport_init(
    const bench_nvs_cfg_t *cfg,
    const char *serial_str,
    usb_hid_rx_cb_t on_logi_rx,
    usb_hid_mount_cb_t on_mount_change)
{
    if (!cfg) {
        return false;
    }
    s_profile = (bench_profile_t)cfg->profile;
    s_rx_cb = on_logi_rx;
    s_mount_cb = on_mount_change;

    if (serial_str && serial_str[0]) {
        strncpy(s_serial_buf, serial_str, sizeof(s_serial_buf) - 1);
        s_serial_buf[sizeof(s_serial_buf) - 1] = '\0';
    }

    s_dev_desc.idVendor = bench_profile_vendor_id(s_profile);
    s_dev_desc.idProduct = bench_profile_effective_pid(cfg);
    s_strings[1] = bench_profile_is_logi(s_profile) ? "Logitech" : "Mos HIL";
    s_strings[2] = bench_profile_product_name(s_profile);

    /* Patch Logitech vendor usage page: 0xFF43 for Bolt, 0xFF00 for Unifying. */
    s_desc_hid_logi[1] = (s_profile == BENCH_PROFILE_USB_UNIFYING) ? 0x00u : 0x43u;

    s_tx_queue = xQueueCreate(24, sizeof(usb_tx_msg_t));
    s_rx_queue = xQueueCreate(16, sizeof(usb_rx_msg_t));
    if (!s_tx_queue || !s_rx_queue) {
        return false;
    }
    xTaskCreate(usb_tx_task, "usb_hid_tx", 3072, NULL, 6, NULL);
    xTaskCreate(usb_rx_task, "usb_hid_rx", 4096, NULL, 6, NULL);

    tinyusb_config_t tusb_cfg = TINYUSB_DEFAULT_CONFIG();
    tusb_cfg.event_cb = on_tinyusb_event;
    tusb_cfg.descriptor.device = &s_dev_desc;
    tusb_cfg.descriptor.full_speed_config =
        bench_profile_is_logi(s_profile) ? k_cfg_logi_recv : k_cfg_mouse_only;
    tusb_cfg.descriptor.string = s_strings;
    tusb_cfg.descriptor.string_count = (int)(sizeof(s_strings) / sizeof(s_strings[0]));

    esp_err_t err = tinyusb_driver_install(&tusb_cfg);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "tinyusb_driver_install failed: 0x%x", err);
        return false;
    }
    s_usb_installed = true;
    s_shutting_down = false;

#if USE_TUSB_CDC
    s_cdc_rx_stream = xStreamBufferCreate(2048, 1);
    tinyusb_config_cdcacm_t acm_cfg = {
        .cdc_port = TINYUSB_CDC_ACM_0,
        .callback_rx = &on_cdc_rx,
        .callback_rx_wanted_char = NULL,
        .callback_line_state_changed = NULL,
        .callback_line_coding_changed = &on_cdc_line_coding,
    };
    err = tinyusb_cdcacm_init(&acm_cfg);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "tinyusb_cdcacm_init failed: 0x%x", err);
        return false;
    }
    static const console_transport_ops_t cdc_ops = {
        .init = cdc_console_init,
        .read_bytes = cdc_console_read,
        .write_bytes = cdc_console_write,
        .ctx = NULL,
    };
    console_protocol_set_transport(&cdc_ops);
#endif

    ESP_LOGI(
        TAG,
        "USB HID ready: profile=%s vid=0x%04X pid=0x%04X cdc=%d",
        bench_profile_name(s_profile),
        (unsigned)s_dev_desc.idVendor,
        (unsigned)s_dev_desc.idProduct,
        USE_TUSB_CDC);
    return true;
}

bool usb_hid_transport_is_suspended(void)
{
    if (s_shutting_down || !s_usb_installed) {
        return false;
    }
    return s_suspended || tud_suspended();
}

bool usb_hid_transport_is_mounted(void)
{
    if (s_shutting_down || !s_usb_installed) {
        return false;
    }
    if (s_suspended || tud_suspended()) {
        return false;
    }
    return s_mounted || tud_mounted();
}

bool usb_hid_transport_send_mouse(uint8_t buttons, int16_t dx, int16_t dy, int16_t wheel, int16_t pan)
{
    if (!s_tx_queue || !usb_hid_transport_is_mounted()) {
        return false;
    }
    int8_t w8 = (wheel < -127) ? -127 : (wheel > 127 ? 127 : (int8_t)wheel);
    int8_t p8 = (pan < -127) ? -127 : (pan > 127 ? 127 : (int8_t)pan);
    usb_tx_msg_t msg = {
        .inst = HID_INST_MOUSE,
        .report_id = 0,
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

bool usb_hid_transport_send_logi_report(const uint8_t *report, size_t len)
{
    if (!s_tx_queue || !bench_profile_is_logi(s_profile) || !report || len < 7 || len > 20) {
        return false;
    }
    if (!usb_hid_transport_is_mounted()) {
        return false;
    }
    usb_tx_msg_t msg = {
        .inst = HID_INST_LOGI,
        .report_id = report[0],
        .len = (uint8_t)(len - 1u),
    };
    memcpy(msg.data, report + 1, len - 1u);
    return xQueueSend(s_tx_queue, &msg, pdMS_TO_TICKS(20)) == pdTRUE;
}

bool usb_hid_transport_soft_replug(uint32_t detach_ms)
{
    if (detach_ms < 50u) {
        detach_ms = 50u;
    }
    if (detach_ms > 5000u) {
        detach_ms = 5000u;
    }
    tud_disconnect();
    vTaskDelay(pdMS_TO_TICKS(detach_ms));
    tud_connect();
    return true;
}

static void restore_usb_serial_jtag_phy(void)
{
#if CONFIG_IDF_TARGET_ESP32S3
    int __DECLARE_RCC_ATOMIC_ENV __attribute__((unused));
    /* Hand the shared internal FSLS PHY back from USB-OTG to USB-Serial-JTAG so
     * ROM download mode (0x303A:0x1001) and BLE-profile console enumerate cleanly. */
    usb_serial_jtag_ll_enable_bus_clock(true);
    usb_serial_jtag_ll_reset_register();
    usb_serial_jtag_ll_phy_enable_external(false);
    usb_serial_jtag_ll_phy_enable_pad(true);
    RTCCNTL.usb_conf.sw_hw_usb_phy_sel = 0;
    RTCCNTL.usb_conf.sw_usb_phy_sel = 0;
    chip_usb_set_persist_flags(0);
#endif
}

void usb_hid_transport_prepare_for_restart(void)
{
    if (!s_usb_installed || s_shutting_down) {
        return;
    }
    s_shutting_down = true;
    s_mounted = false;
    vTaskDelay(pdMS_TO_TICKS(30));
    /* Force an SE0 USB bus disconnect so macOS drops the active HID/CDC node. */
    tud_disconnect();
    vTaskDelay(pdMS_TO_TICKS(180));
    tinyusb_driver_uninstall();
    s_usb_installed = false;
    restore_usb_serial_jtag_phy();
    vTaskDelay(pdMS_TO_TICKS(20));
}

void usb_hid_enter_rom_bootloader(void)
{
    usb_hid_transport_prepare_for_restart();
    /* Force ROM USB-Serial-JTAG download mode across software reset (ESP32-S3). */
    REG_WRITE(RTC_CNTL_OPTION1_REG, RTC_CNTL_FORCE_DOWNLOAD_BOOT);
    vTaskDelay(pdMS_TO_TICKS(20));
    esp_restart();
}
