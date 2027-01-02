#include "status_display.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>

#ifdef ESP_PLATFORM
#include "esp_log.h"
#include "harness/fb_dump.h"
#include "sdkconfig.h"
#if defined(CONFIG_HID_BENCH_DISPLAY_ST77916_360) || defined(CONFIG_HID_BENCH_DISPLAY_GENERIC_SPI)
#include "driver/gpio.h"
#include "driver/i2c_master.h"
#include "driver/ledc.h"
#include "driver/spi_master.h"
#include "esp_heap_caps.h"
#include "esp_lcd_panel_io.h"
#include "esp_lcd_panel_ops.h"
#include "esp_lcd_panel_vendor.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#if defined(CONFIG_HID_BENCH_DISPLAY_ST77916_360)
#include "esp_lcd_st77916.h"
#include "panel_init_variant.h"
#endif
#endif
#endif

/* ── Host-Portable Pure Row Renderer (5x7 ASCII, Auto-Scaled & Centered) ──── */

typedef struct {
    char ch;
    uint8_t rows[7];
} glyph_5x7_t;

static const glyph_5x7_t k_font[] = {
    {' ', {0x00,0x00,0x00,0x00,0x00,0x00,0x00}},
    {'-', {0x00,0x00,0x00,0x1F,0x00,0x00,0x00}},
    {'+', {0x00,0x04,0x04,0x1F,0x04,0x04,0x00}},
    {'.', {0x00,0x00,0x00,0x00,0x00,0x06,0x06}},
    {':', {0x00,0x06,0x06,0x00,0x06,0x06,0x00}},
    {'/', {0x01,0x02,0x02,0x04,0x08,0x08,0x10}},
    {'_', {0x00,0x00,0x00,0x00,0x00,0x00,0x1F}},
    {'=', {0x00,0x00,0x1F,0x00,0x1F,0x00,0x00}},
    {'%', {0x18,0x19,0x02,0x04,0x08,0x13,0x03}},
    {'0', {0x0E,0x11,0x13,0x15,0x19,0x11,0x0E}},
    {'1', {0x04,0x0C,0x04,0x04,0x04,0x04,0x0E}},
    {'2', {0x0E,0x11,0x01,0x06,0x08,0x10,0x1F}},
    {'3', {0x1F,0x02,0x04,0x06,0x01,0x11,0x0E}},
    {'4', {0x02,0x06,0x0A,0x12,0x1F,0x02,0x02}},
    {'5', {0x1F,0x10,0x1E,0x01,0x01,0x11,0x0E}},
    {'6', {0x06,0x08,0x10,0x1E,0x11,0x11,0x0E}},
    {'7', {0x1F,0x01,0x02,0x04,0x08,0x08,0x08}},
    {'8', {0x0E,0x11,0x11,0x0E,0x11,0x11,0x0E}},
    {'9', {0x0E,0x11,0x11,0x0F,0x01,0x02,0x0C}},
    {'A', {0x0E,0x11,0x11,0x1F,0x11,0x11,0x11}},
    {'B', {0x1E,0x11,0x11,0x1E,0x11,0x11,0x1E}},
    {'C', {0x0E,0x11,0x10,0x10,0x10,0x11,0x0E}},
    {'D', {0x1C,0x12,0x11,0x11,0x11,0x12,0x1C}},
    {'E', {0x1F,0x10,0x10,0x1E,0x10,0x10,0x1F}},
    {'F', {0x1F,0x10,0x10,0x1E,0x10,0x10,0x10}},
    {'G', {0x0E,0x11,0x10,0x17,0x11,0x11,0x0F}},
    {'H', {0x11,0x11,0x11,0x1F,0x11,0x11,0x11}},
    {'I', {0x0E,0x04,0x04,0x04,0x04,0x04,0x0E}},
    {'J', {0x07,0x02,0x02,0x02,0x02,0x12,0x0C}},
    {'K', {0x11,0x12,0x14,0x18,0x14,0x12,0x11}},
    {'L', {0x10,0x10,0x10,0x10,0x10,0x10,0x1F}},
    {'M', {0x11,0x1B,0x15,0x15,0x11,0x11,0x11}},
    {'N', {0x11,0x19,0x15,0x13,0x11,0x11,0x11}},
    {'O', {0x0E,0x11,0x11,0x11,0x11,0x11,0x0E}},
    {'P', {0x1E,0x11,0x11,0x1E,0x10,0x10,0x10}},
    {'Q', {0x0E,0x11,0x11,0x11,0x15,0x12,0x0D}},
    {'R', {0x1E,0x11,0x11,0x1E,0x14,0x12,0x11}},
    {'S', {0x0F,0x10,0x10,0x0E,0x01,0x01,0x1E}},
    {'T', {0x1F,0x04,0x04,0x04,0x04,0x04,0x04}},
    {'U', {0x11,0x11,0x11,0x11,0x11,0x11,0x0E}},
    {'V', {0x11,0x11,0x11,0x11,0x11,0x0A,0x04}},
    {'W', {0x11,0x11,0x11,0x15,0x15,0x1B,0x11}},
    {'X', {0x11,0x11,0x0A,0x04,0x0A,0x11,0x11}},
    {'Y', {0x11,0x11,0x0A,0x04,0x04,0x04,0x04}},
    {'Z', {0x1F,0x01,0x02,0x04,0x08,0x10,0x1F}},
};

static const uint8_t *find_glyph(char raw)
{
    char c = (char)toupper((unsigned char)raw);
    for (size_t i = 0; i < sizeof(k_font) / sizeof(k_font[0]); ++i) {
        if (k_font[i].ch == c) {
            return k_font[i].rows;
        }
    }
    return k_font[0].rows;
}

static inline uint16_t rgb565_le(uint8_t r, uint8_t g, uint8_t b)
{
    return (uint16_t)(((r & 0xF8u) << 8) | ((g & 0xFCu) << 3) | (b >> 3));
}

static inline uint16_t bswap16(uint16_t v)
{
    return (uint16_t)((v >> 8) | (v << 8));
}

static uint16_t phase_accent_color(bench_test_phase_t phase, bool link_up)
{
    switch (phase) {
    case BENCH_PHASE_RUNNING: return rgb565_le(65,  195, 255); /* bright cyan-blue */
    case BENCH_PHASE_PASS:    return rgb565_le(70,  225, 130); /* vibrant emerald */
    case BENCH_PHASE_FAIL:    return rgb565_le(245,  75,  85); /* crisp red */
    case BENCH_PHASE_WARN:    return rgb565_le(250, 175,  60); /* warm amber */
    case BENCH_PHASE_BOOT:    return rgb565_le(110, 165, 235); /* boot blue */
    case BENCH_PHASE_IDLE:
    default:
        return link_up ? rgb565_le(80, 225, 135) : rgb565_le(235, 210, 75);
    }
}

static void render_centered_text_row(
    const char *text,
    uint16_t fg,
    int width,
    int scale,
    int line_y,
    uint16_t *out_rgb565_le)
{
    if (!text || !text[0]) {
        return;
    }
    int len = (int)strlen(text);
    int char_adv = 6 * scale;
    /* Keep text inside the 70% central safe width so round screens never clip characters. */
    int max_chars = (width * 7 / 10) / (char_adv > 0 ? char_adv : 1);
    if (max_chars < 1) max_chars = 1;
    if (len > max_chars) len = max_chars;
    if (len <= 0) {
        return;
    }

    int text_w = len * char_adv - scale;
    int x0 = (width - text_w) / 2;
    if (x0 < 0) x0 = 0;
    int gy = line_y / scale;
    if (gy < 0 || gy >= 7) {
        return;
    }

    for (int ci = 0; ci < len; ++ci) {
        const uint8_t *rows = find_glyph(text[ci]);
        uint8_t bits = rows[gy];
        int cx = x0 + ci * char_adv;
        for (int gx = 0; gx < 5; ++gx) {
            if ((bits & (1u << (4 - gx))) == 0) {
                continue;
            }
            for (int sx = 0; sx < scale; ++sx) {
                int px = cx + gx * scale + sx;
                if (px >= 0 && px < width) {
                    out_rgb565_le[px] = fg;
                }
            }
        }
    }
}

static bool should_show_progress_bar(const status_display_model_t *model)
{
    if (!model) {
        return false;
    }
    switch (model->phase) {
    case BENCH_PHASE_RUNNING:
    case BENCH_PHASE_FAIL:
        return true;
    case BENCH_PHASE_PASS:
        return model->link_up;
    case BENCH_PHASE_WARN:
        return model->progress_pct > 0u;
    case BENCH_PHASE_IDLE:
    case BENCH_PHASE_BOOT:
    default:
        return false;
    }
}

static void render_progress_bar_row(
    const status_display_model_t *model,
    int width,
    int scale,
    int bar_y,
    int bar_h,
    uint16_t *out_rgb565_le)
{
    int bar_w = (width * 62) / 100;
    if (bar_w < 16 * scale) {
        bar_w = width - 4 * scale;
    }
    if (bar_w <= 2 * scale) {
        return;
    }
    int bx0 = (width - bar_w) / 2;
    int bx1 = bx0 + bar_w;
    int border = scale;
    uint16_t accent = phase_accent_color(model->phase, model->link_up);
    uint16_t frame_col = (model->phase == BENCH_PHASE_FAIL || model->phase == BENCH_PHASE_PASS)
        ? accent
        : rgb565_le(95, 115, 135);
    uint16_t track_col = rgb565_le(24, 32, 42);

    uint8_t pct = model->progress_pct > 100u ? 100u : model->progress_pct;
    int inner_w = bar_w - 2 * border;
    int fill_w = (inner_w > 0) ? ((inner_w * (int)pct) / 100) : 0;

    bool is_border_row = (bar_y < border) || (bar_y >= bar_h - border);
    for (int px = bx0; px < bx1; ++px) {
        if (px < 0 || px >= width) {
            continue;
        }
        bool is_border_col = (px < bx0 + border) || (px >= bx1 - border);
        if (is_border_row || is_border_col) {
            out_rgb565_le[px] = frame_col;
        } else {
            int ix = px - (bx0 + border);
            out_rgb565_le[px] = (ix < fill_w) ? accent : track_col;
        }
    }
}

bool status_display_render_row_le(
    const status_display_model_t *model,
    uint16_t width,
    uint16_t height,
    uint16_t y,
    uint16_t *out_rgb565_le)
{
    if (!model || !out_rgb565_le || width == 0 || height == 0 || y >= height) {
        return false;
    }

    memset(out_rgb565_le, 0, (size_t)width * sizeof(uint16_t));

    const int min_dim = (width < height) ? (int)width : (int)height;
    int scale = min_dim / 140;
    if (scale < 1) scale = 1;
    if (scale > 3) scale = 3;

    const int text_h = 7 * scale;
    const int bar_h = 6 * scale;
    const int gap = 8 * scale;
    const int band_h[5] = { text_h, text_h, bar_h, text_h, text_h };
    const int total_h = 4 * text_h + bar_h + 4 * gap;
    int y0 = ((int)height - total_h) / 2;
    if (y0 < 0) y0 = 0;

    int rel_y = (int)y - y0;
    if (rel_y < 0 || rel_y >= total_h) {
        return true;
    }

    int cursor = 0;
    for (int bi = 0; bi < 5; ++bi) {
        if (rel_y >= cursor && rel_y < cursor + band_h[bi]) {
            int local_y = rel_y - cursor;
            uint16_t accent = phase_accent_color(model->phase, model->link_up);
            switch (bi) {
            case 0:
                render_centered_text_row(
                    model->header,
                    model->link_up ? rgb565_le(240, 245, 250) : rgb565_le(235, 210, 75),
                    (int)width, scale, local_y, out_rgb565_le);
                break;
            case 1:
                render_centered_text_row(model->status, accent, (int)width, scale, local_y, out_rgb565_le);
                break;
            case 2:
                /* Reserve Band 2's vertical height in all phases so surrounding text never shifts;
                 * draw the progress bar only when an active/completed test progress state is shown. */
                if (should_show_progress_bar(model)) {
                    render_progress_bar_row(model, (int)width, scale, local_y, bar_h, out_rgb565_le);
                }
                break;
            case 3:
                render_centered_text_row(
                    model->detail,
                    model->phase == BENCH_PHASE_RUNNING ? rgb565_le(230, 240, 250) : rgb565_le(255, 200, 85),
                    (int)width, scale, local_y, out_rgb565_le);
                break;
            case 4:
                render_centered_text_row(model->stats, rgb565_le(155, 175, 195), (int)width, scale, local_y, out_rgb565_le);
                break;
            default:
                break;
            }
            return true;
        }
        cursor += band_h[bi] + gap;
    }
    return true;
}

/* ── ESP32 Panel Hardware Layer (Optional, DMA-Synchronized) ──────────────── */

#ifdef ESP_PLATFORM

static const char *TAG = "status_disp";

#if defined(CONFIG_HID_BENCH_DISPLAY_NONE)

bool status_display_init(void) { return false; }
bool status_display_is_available(void) { return false; }
void status_display_dimensions(uint16_t *out_w, uint16_t *out_h) {
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
}
void status_display_render(const status_display_model_t *model) { (void)model; }

#else

#define FLUSH_STRIP_ROWS 16

static esp_lcd_panel_handle_t s_panel = NULL;
static SemaphoreHandle_t s_dma_done = NULL;
static uint16_t s_width = 0;
static uint16_t s_height = 0;
static uint16_t *s_dma_strip = NULL;
static uint16_t *s_row_le = NULL;
static status_display_model_t s_current_model;
static portMUX_TYPE s_model_lock = portMUX_INITIALIZER_UNLOCKED;

static bool IRAM_ATTR on_panel_dma_done(
    esp_lcd_panel_io_handle_t io,
    esp_lcd_panel_io_event_data_t *event,
    void *ctx)
{
    (void)io;
    (void)event;
    (void)ctx;
    BaseType_t wake = pdFALSE;
    if (s_dma_done) {
        xSemaphoreGiveFromISR(s_dma_done, &wake);
        if (wake == pdTRUE) {
            portYIELD_FROM_ISR();
        }
    }
    return wake == pdTRUE;
}

/* Synchronized bitmap flush: NEVER mutate s_dma_strip until hardware DMA finishes. */
static void flush_strip_sync(int y1, int y2)
{
    if (!s_panel || !s_dma_strip || !s_dma_done) {
        return;
    }
    /* Clear any stale token before starting transfer. */
    (void)xSemaphoreTake(s_dma_done, 0);
    if (esp_lcd_panel_draw_bitmap(s_panel, 0, y1, (int)s_width, y2, s_dma_strip) == ESP_OK) {
        (void)xSemaphoreTake(s_dma_done, pdMS_TO_TICKS(250));
    }
}

static void fill_screen_black(void)
{
    if (!s_panel || !s_dma_strip) {
        return;
    }
    memset(s_dma_strip, 0, (size_t)s_width * FLUSH_STRIP_ROWS * sizeof(uint16_t));
    for (int y = 0; y < (int)s_height; y += FLUSH_STRIP_ROWS) {
        int y2 = y + FLUSH_STRIP_ROWS;
        if (y2 > (int)s_height) y2 = (int)s_height;
        flush_strip_sync(y, y2);
    }
}

/* Framebuffer provider callbacks for `esp-harness-fb` (`?dump`). */
static bool fb_get_size(void *ctx, uint16_t *out_w, uint16_t *out_h)
{
    (void)ctx;
    if (!status_display_is_available()) {
        return false;
    }
    *out_w = s_width;
    *out_h = s_height;
    return true;
}

static bool fb_read_row(void *ctx, uint16_t y, uint16_t *out_rgb565_le, uint16_t w)
{
    (void)ctx;
    if (!status_display_is_available() || w != s_width) {
        return false;
    }
    status_display_model_t snap;
    portENTER_CRITICAL(&s_model_lock);
    snap = s_current_model;
    portEXIT_CRITICAL(&s_model_lock);
    return status_display_render_row_le(&snap, s_width, s_height, y, out_rgb565_le);
}

#if defined(CONFIG_HID_BENCH_DISPLAY_ST77916_360)
static esp_err_t waveshare_185c_expander_reset(i2c_master_bus_handle_t bus)
{
    i2c_master_dev_handle_t dev = NULL;
    const i2c_device_config_t cfg = {
        .dev_addr_length = I2C_ADDR_BIT_LEN_7,
        .device_address = 0x20,
        .scl_speed_hz = 400000,
    };
    esp_err_t err = i2c_master_bus_add_device(bus, &cfg, &dev);
    if (err != ESP_OK) return err;

    const uint8_t mask = 0x02u; /* EXIO2 (bit 1) = ST77916 reset */
    uint8_t reg = 3, dir = 0xFF, out = 0xFF;
    err = i2c_master_transmit_receive(dev, &reg, 1, &dir, 1, 100);
    if (err == ESP_OK) {
        reg = 1;
        err = i2c_master_transmit_receive(dev, &reg, 1, &out, 1, 100);
    }
    if (err == ESP_OK) {
        uint8_t w[2] = {1, (uint8_t)(out & ~mask)};
        err = i2c_master_transmit(dev, w, 2, 100);
    }
    if (err == ESP_OK) {
        uint8_t w[2] = {3, (uint8_t)(dir & ~mask)};
        err = i2c_master_transmit(dev, w, 2, 100);
    }
    if (err == ESP_OK) {
        vTaskDelay(pdMS_TO_TICKS(10));
        uint8_t w[2] = {1, (uint8_t)(out | mask)};
        err = i2c_master_transmit(dev, w, 2, 100);
        vTaskDelay(pdMS_TO_TICKS(50));
    }
    i2c_master_bus_rm_device(dev);
    return err;
}

static esp_err_t init_st77916_360(void)
{
    ledc_timer_config_t timer_cfg = {
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .duty_resolution = LEDC_TIMER_10_BIT,
        .timer_num = LEDC_TIMER_0,
        .freq_hz = 5000,
        .clk_cfg = LEDC_AUTO_CLK,
    };
    esp_err_t err = ledc_timer_config(&timer_cfg);
    if (err != ESP_OK) return err;
    ledc_channel_config_t ch_cfg = {
        .gpio_num = 5,
        .speed_mode = LEDC_LOW_SPEED_MODE,
        .channel = LEDC_CHANNEL_0,
        .timer_sel = LEDC_TIMER_0,
        .duty = 0,
        .hpoint = 0,
    };
    err = ledc_channel_config(&ch_cfg);
    if (err != ESP_OK) return err;

    const i2c_master_bus_config_t i2c_cfg = {
        .i2c_port = I2C_NUM_0,
        .sda_io_num = 11,
        .scl_io_num = 10,
        .clk_source = I2C_CLK_SRC_DEFAULT,
        .glitch_ignore_cnt = 7,
        .flags.enable_internal_pullup = true,
    };
    i2c_master_bus_handle_t i2c_bus = NULL;
    err = i2c_new_master_bus(&i2c_cfg, &i2c_bus);
    if (err != ESP_OK) return err;

    err = waveshare_185c_expander_reset(i2c_bus);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "TCA9554 panel reset failed (0x%x); continuing headless", err);
        return err;
    }

    spi_bus_config_t spi = ST77916_PANEL_BUS_QSPI_CONFIG(40, 46, 45, 42, 41, 360 * FLUSH_STRIP_ROWS * 2);
    err = spi_bus_initialize(SPI2_HOST, &spi, SPI_DMA_CH_AUTO);
    if (err != ESP_OK) return err;

    esp_lcd_panel_io_spi_config_t io_cfg = ST77916_PANEL_IO_QSPI_CONFIG(21, NULL, NULL);
    io_cfg.pclk_hz = 3000000;
    esp_lcd_panel_io_handle_t id_io = NULL;
    err = esp_lcd_new_panel_io_spi((esp_lcd_spi_bus_handle_t)SPI2_HOST, &io_cfg, &id_io);
    if (err != ESP_OK) return err;
    uint8_t id[4] = {0};
    err = esp_lcd_panel_io_rx_param(id_io, (0x0b << 24) | (0x04 << 8), id, sizeof(id));
    esp_lcd_panel_io_del(id_io);
    if (err != ESP_OK) return err;

    st77916_vendor_config_t vendor = { .flags.use_qspi_interface = 1 };
    if (memcmp(id, (uint8_t[]){0, 2, 0x7f, 0x7f}, 4) == 0) {
        vendor.init_cmds = vendor_specific_init_new;
        vendor.init_cmds_size = sizeof(vendor_specific_init_new) / sizeof(vendor_specific_init_new[0]);
    } else if (memcmp(id, (uint8_t[]){0, 0x7f, 0x7f, 0x7f}, 4) != 0) {
        ESP_LOGW(TAG, "Unknown ST77916 panel ID %02x %02x %02x %02x; degrading headless", id[0], id[1], id[2], id[3]);
        return ESP_ERR_NOT_SUPPORTED;
    }

    io_cfg.pclk_hz = 40000000;
    io_cfg.on_color_trans_done = on_panel_dma_done;
    esp_lcd_panel_io_handle_t panel_io = NULL;
    err = esp_lcd_new_panel_io_spi((esp_lcd_spi_bus_handle_t)SPI2_HOST, &io_cfg, &panel_io);
    if (err != ESP_OK) return err;

    const esp_lcd_panel_dev_config_t dev_cfg = {
        .reset_gpio_num = -1,
        .rgb_ele_order = LCD_RGB_ELEMENT_ORDER_RGB,
        .bits_per_pixel = 16,
        .vendor_config = &vendor,
    };
    err = esp_lcd_new_panel_st77916(panel_io, &dev_cfg, &s_panel);
    if (err != ESP_OK) return err;

    esp_lcd_panel_reset(s_panel);
    esp_lcd_panel_init(s_panel);
    esp_lcd_panel_disp_on_off(s_panel, true);

    s_width = 360;
    s_height = 360;

    ledc_set_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0, 512);
    ledc_update_duty(LEDC_LOW_SPEED_MODE, LEDC_CHANNEL_0);
    return ESP_OK;
}
#endif

#if defined(CONFIG_HID_BENCH_DISPLAY_GENERIC_SPI)
static esp_err_t init_generic_spi(void)
{
    const uint16_t w = (uint16_t)CONFIG_HID_BENCH_DISPLAY_WIDTH;
    const uint16_t h = (uint16_t)CONFIG_HID_BENCH_DISPLAY_HEIGHT;
    spi_bus_config_t buscfg = {
        .sclk_io_num = CONFIG_HID_BENCH_DISPLAY_SPI_SCLK,
        .mosi_io_num = CONFIG_HID_BENCH_DISPLAY_SPI_MOSI,
        .miso_io_num = -1,
        .quadwp_io_num = -1,
        .quadhd_io_num = -1,
        .max_transfer_sz = (int)w * FLUSH_STRIP_ROWS * 2,
    };
    esp_err_t err = spi_bus_initialize(SPI2_HOST, &buscfg, SPI_DMA_CH_AUTO);
    if (err != ESP_OK) return err;

    esp_lcd_panel_io_spi_config_t io_cfg = {
        .dc_gpio_num = CONFIG_HID_BENCH_DISPLAY_SPI_DC,
        .cs_gpio_num = CONFIG_HID_BENCH_DISPLAY_SPI_CS,
        .pclk_hz = 20000000,
        .lcd_cmd_bits = 8,
        .lcd_param_bits = 8,
        .spi_mode = 0,
        .trans_queue_depth = 4,
        .on_color_trans_done = on_panel_dma_done,
    };
    esp_lcd_panel_io_handle_t io = NULL;
    err = esp_lcd_new_panel_io_spi((esp_lcd_spi_bus_handle_t)SPI2_HOST, &io_cfg, &io);
    if (err != ESP_OK) return err;

    esp_lcd_panel_dev_config_t dev_cfg = {
        .reset_gpio_num = CONFIG_HID_BENCH_DISPLAY_SPI_RST,
        .rgb_ele_order = LCD_RGB_ELEMENT_ORDER_RGB,
        .bits_per_pixel = 16,
    };
    err = esp_lcd_new_panel_st7789(io, &dev_cfg, &s_panel);
    if (err != ESP_OK) return err;
    esp_lcd_panel_reset(s_panel);
    esp_lcd_panel_init(s_panel);
    esp_lcd_panel_disp_on_off(s_panel, true);

    if (CONFIG_HID_BENCH_DISPLAY_BL_GPIO >= 0) {
        gpio_config_t bl = {
            .pin_bit_mask = 1ULL << CONFIG_HID_BENCH_DISPLAY_BL_GPIO,
            .mode = GPIO_MODE_OUTPUT,
        };
        gpio_config(&bl);
        gpio_set_level(CONFIG_HID_BENCH_DISPLAY_BL_GPIO, 1);
    }
    s_width = w;
    s_height = h;
    return ESP_OK;
}
#endif

bool status_display_init(void)
{
    s_dma_done = xSemaphoreCreateBinary();
    if (!s_dma_done) {
        return false;
    }

    esp_err_t err = ESP_ERR_NOT_SUPPORTED;
#if defined(CONFIG_HID_BENCH_DISPLAY_ST77916_360)
    err = init_st77916_360();
#elif defined(CONFIG_HID_BENCH_DISPLAY_GENERIC_SPI)
    err = init_generic_spi();
#endif
    if (err != ESP_OK || s_panel == NULL || s_width == 0 || s_height == 0) {
        s_panel = NULL;
        s_width = 0;
        s_height = 0;
        ESP_LOGI(TAG, "Display inactive (headless mode)");
        return false;
    }

    s_dma_strip = (uint16_t *)heap_caps_malloc((size_t)s_width * FLUSH_STRIP_ROWS * sizeof(uint16_t), MALLOC_CAP_DMA);
    s_row_le = (uint16_t *)malloc((size_t)s_width * sizeof(uint16_t));
    if (!s_dma_strip || !s_row_le) {
        ESP_LOGW(TAG, "Display strip buffer alloc failed; degrading headless");
        s_panel = NULL;
        return false;
    }

    fill_screen_black();

    static const harness_fb_provider_t fb_prov = {
        .get_size = fb_get_size,
        .read_row = fb_read_row,
        .ctx = NULL,
    };
    harness_fb_set_provider(&fb_prov);

    ESP_LOGI(TAG, "Zero-LVGL status display ready (%ux%u, DMA-synced + ?dump)", (unsigned)s_width, (unsigned)s_height);
    return true;
}

bool status_display_is_available(void)
{
    return s_panel != NULL && s_dma_strip != NULL && s_row_le != NULL;
}

void status_display_dimensions(uint16_t *out_w, uint16_t *out_h)
{
    if (out_w) *out_w = s_width;
    if (out_h) *out_h = s_height;
}

void status_display_render(const status_display_model_t *model)
{
    if (!status_display_is_available() || !model) {
        return;
    }
    portENTER_CRITICAL(&s_model_lock);
    s_current_model = *model;
    portEXIT_CRITICAL(&s_model_lock);

    /* Flush the full central vertical region cleanly strip-by-strip with DMA completion sync. */
    for (int y = 0; y < (int)s_height; y += FLUSH_STRIP_ROWS) {
        int y2 = y + FLUSH_STRIP_ROWS;
        if (y2 > (int)s_height) y2 = (int)s_height;
        int rows = y2 - y;
        for (int r = 0; r < rows; ++r) {
            status_display_render_row_le(model, s_width, s_height, (uint16_t)(y + r), s_row_le);
            uint16_t *dst = &s_dma_strip[r * (int)s_width];
            for (int x = 0; x < (int)s_width; ++x) {
                dst[x] = bswap16(s_row_le[x]);
            }
        }
        flush_strip_sync(y, y2);
    }
}

#endif
#endif /* ESP_PLATFORM */
