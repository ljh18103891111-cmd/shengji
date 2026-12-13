#include "ui.h"
#include "app_state.h"
#include "capture.h"
#include "font5x7.h"
#include "font_cjk.h"
#include "bsp_battery.h"
#include "bsp_button.h"
#include "bsp_display.h"
#include "esp_app_desc.h"
#include "esp_lcd_panel_ops.h"
#include "esp_lcd_panel_io.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include <stdio.h>
#include <string.h>

static const char *TAG = "ui";
#define UI_W 240
#define UI_H 320
#define UI_LINE_H 32
#define UI_LINES (UI_H / UI_LINE_H)
#define UI_SCREEN_TIMEOUT_US (20LL * 1000 * 1000)
#define UI_MARKER_FLASH_US   (1500LL * 1000)
#define UI_BACKLIGHT_ON 80

/* ST7789 via esp_lcd defaults to LCD_RGB_DATA_ENDIAN_BIG (0), so each 16-bit
 * RGB565 pixel must be byte-swapped on little-endian ESP32-C3 RISC-V. */
static inline uint16_t rgb565(uint8_t r, uint8_t g, uint8_t b)
{
    uint16_t v = (uint16_t)(((uint16_t)(r & 0xF8u) << 8) |
                            ((uint16_t)(g & 0xFCu) << 3) |
                            ((uint16_t)b >> 3));
    return (uint16_t)((v >> 8) | (v << 8));
}

#define RGB565_RAW(r, g, b) \
    ((uint16_t)(((uint16_t)((r) & 0xF8u) << 8) | \
                ((uint16_t)((g) & 0xFCu) << 3) | \
                ((uint16_t)(b) >> 3)))
#define RGB565_BE(r, g, b) \
    ((uint16_t)((RGB565_RAW(r, g, b) >> 8) | (RGB565_RAW(r, g, b) << 8)))

/* "森绿 + 暖金 (声记)" Flagship Palette (byte-swapped RGB565 for ST7789) */
#define C_BG        RGB565_BE(0x10, 0x17, 0x13) /* #101713 Deep Forest BG */
#define C_CARD      RGB565_BE(0x1A, 0x24, 0x1E) /* #1A241E Elevated Card */
#define C_TRACK     RGB565_BE(0x13, 0x1B, 0x16) /* #131B16 Recessed Track */
#define C_BORDER    RGB565_BE(0x2B, 0x34, 0x2F) /* #2B342F Hairline Border */
#define C_PAPER     RGB565_BE(0xF3, 0xF0, 0xE8) /* #F3F0E8 Warm Paper */
#define C_MUTED     RGB565_BE(0xA7, 0xAF, 0xA8) /* #A7AFA8 Muted Sage */
#define C_DIM       RGB565_BE(0x66, 0x72, 0x6A) /* #66726A Subtle Hint */
#define C_GOLD      RGB565_BE(0xD8, 0xB5, 0x6B) /* #D8B56B Champagne Gold */
#define C_GOLD_BG   RGB565_BE(0x31, 0x29, 0x19) /* #312919 Gold Pill Tint */
#define C_SAGE      RGB565_BE(0x84, 0xD3, 0xA1) /* #84D3A1 Sage Green */
#define C_SAGE_BG   RGB565_BE(0x1B, 0x32, 0x25) /* #1B3225 Sage Pill Tint */
#define C_CORAL     RGB565_BE(0xE3, 0x8C, 0x8C) /* #E38C8C Coral Red */
#define C_CORAL_BG  RGB565_BE(0x38, 0x1F, 0x21) /* #381F21 Coral Pill Tint */
#define C_REC_DOT   RGB565_BE(0xF2, 0x64, 0x64) /* #F26464 Vivid Active Dot */

static uint16_t s_strip[UI_W * UI_LINE_H];
static int s_strip_y;
static uint32_t s_strip_hash[UI_LINES];
static uint16_t s_valid_lines;

static esp_lcd_panel_handle_t s_panel;
static bool s_ready;
static volatile bool s_dirty = true;
static volatile bool s_wake_req;
static int64_t s_last_activity;
static bool s_diag_page;
static bool s_wake_consumed;
static QueueHandle_t s_btn_q;
static volatile uint32_t s_ok_press_samples;
static bool s_ok_long_fired;
static SemaphoreHandle_t s_flush_done;
static bool s_flush_cb_ok;

static uint32_t s_last_seen_markers;
static uint32_t s_marker_flash_num;
static int64_t s_marker_flash_until;
static uint32_t s_anim_tick;

typedef struct {
    uint8_t btn;
    uint8_t ev;
} btn_event_t;

typedef struct {
    const char *line1;
    const char *line2;
} splash_ctx_t;

static void render(void);

/* ---- Panel I/O & strip hashing ---- */

static bool flush_done_cb(esp_lcd_panel_io_handle_t io,
                          esp_lcd_panel_io_event_data_t *edata, void *ctx)
{
    (void)io; (void)edata; (void)ctx;
    BaseType_t woken = pdFALSE;
    if (s_flush_done) xSemaphoreGiveFromISR(s_flush_done, &woken);
    return woken == pdTRUE;
}

static void panel_flush(int y)
{
    if (!s_ready) return;
    esp_lcd_panel_draw_bitmap(s_panel, 0, y, UI_W, y + UI_LINE_H, s_strip);
    if (s_flush_cb_ok && s_flush_done)
        xSemaphoreTake(s_flush_done, pdMS_TO_TICKS(100));
}

static uint32_t hash_strip(void)
{
    const uint32_t *w = (const uint32_t *)s_strip;
    const size_t n = (UI_W * UI_LINE_H) / 2u;
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < n; ++i) {
        h ^= w[i];
        h *= 16777619u;
    }
    return h;
}

static void fill_strip(uint16_t color)
{
    for (int i = 0; i < UI_W * UI_LINE_H; ++i) s_strip[i] = color;
}

/* ---- Strip-clipped 2D canvas primitives ---- */

static inline void px(int x, int y, uint16_t color)
{
    if (x < 0 || x >= UI_W) return;
    int ly = y - s_strip_y;
    if (ly < 0 || ly >= UI_LINE_H) return;
    s_strip[ly * UI_W + x] = color;
}

static void fill_rect(int x, int y, int w, int h, uint16_t color)
{
    if (w <= 0 || h <= 0) return;
    int x0 = x < 0 ? 0 : x;
    int x1 = x + w > UI_W ? UI_W : x + w;
    int y0 = y < s_strip_y ? s_strip_y : y;
    int y1 = y + h > s_strip_y + UI_LINE_H ? s_strip_y + UI_LINE_H : y + h;
    if (x0 >= x1 || y0 >= y1) return;
    for (int py = y0; py < y1; ++py) {
        uint16_t *row = &s_strip[(py - s_strip_y) * UI_W + x0];
        for (int i = 0; i < x1 - x0; ++i) row[i] = color;
    }
}

static void draw_hline(int x, int y, int w, uint16_t color)
{
    fill_rect(x, y, w, 1, color);
}

static void draw_vline(int x, int y, int h, uint16_t color)
{
    fill_rect(x, y, 1, h, color);
}

static int corner_inset(int dy, int r)
{
    /* dy is distance from circle center along y (0..r). Returns horizontal inset
     * from outer edge so corner pixels satisfy dx*dx + dy*dy <= r*r. */
    if (r <= 0 || dy <= 0) return 0;
    int r2 = r * r;
    int y2 = dy * dy;
    int dx = r;
    while (dx > 0 && dx * dx + y2 > r2) --dx;
    return r - dx;
}

static void fill_rrect(int x, int y, int w, int h, int r, uint16_t color)
{
    if (w <= 0 || h <= 0) return;
    if (r * 2 > w) r = w / 2;
    if (r * 2 > h) r = h / 2;
    int y0 = y < s_strip_y ? s_strip_y : y;
    int y1 = y + h > s_strip_y + UI_LINE_H ? s_strip_y + UI_LINE_H : y + h;
    for (int py = y0; py < y1; ++py) {
        int inset = 0;
        if (py < y + r) inset = corner_inset((y + r) - py, r);
        else if (py >= y + h - r) inset = corner_inset(py - (y + h - 1 - r), r);
        fill_rect(x + inset, py, w - inset * 2, 1, color);
    }
}

static void draw_rrect_border(int x, int y, int w, int h, int r, uint16_t color)
{
    if (w <= 1 || h <= 1) return;
    if (r * 2 > w) r = w / 2;
    if (r * 2 > h) r = h / 2;
    int y0 = y < s_strip_y ? s_strip_y : y;
    int y1 = y + h > s_strip_y + UI_LINE_H ? s_strip_y + UI_LINE_H : y + h;
    for (int py = y0; py < y1; ++py) {
        int inset = 0;
        if (py < y + r) inset = corner_inset((y + r) - py, r);
        else if (py >= y + h - r) inset = corner_inset(py - (y + h - 1 - r), r);
        if (py == y || py == y + h - 1) {
            fill_rect(x + inset, py, w - inset * 2, 1, color);
        } else {
            int prev = inset;
            if (py < y + r) prev = corner_inset((y + r) - (py - 1), r);
            else if (py >= y + h - r) prev = corner_inset((py + 1) - (y + h - 1 - r), r);
            int span = prev > inset ? (prev - inset) : 1;
            fill_rect(x + inset, py, span, 1, color);
            fill_rect(x + w - inset - span, py, span, 1, color);
        }
    }
}

static void draw_card(int x, int y, int w, int h, int r, uint16_t bg, uint16_t border)
{
    fill_rrect(x, y, w, h, r, bg);
    draw_rrect_border(x, y, w, h, r, border);
}

static void fill_circle(int cx, int cy, int r, uint16_t color)
{
    int r2 = r * r;
    int y0 = cy - r < s_strip_y ? s_strip_y : cy - r;
    int y1 = cy + r + 1 > s_strip_y + UI_LINE_H ? s_strip_y + UI_LINE_H : cy + r + 1;
    for (int py = y0; py < y1; ++py) {
        int dy = py - cy;
        int dx = r;
        while (dx >= 0 && dx * dx + dy * dy > r2) --dx;
        if (dx >= 0) fill_rect(cx - dx, py, dx * 2 + 1, 1, color);
    }
}

/* ---- Icons ---- */

static void draw_ble_icon(int x, int y, uint16_t color)
{
    /* Crisp 10x14 Bluetooth rune centered at x+4, y..y+13. */
    draw_vline(x + 4, y, 14, color);
    for (int i = 0; i < 4; ++i) {
        px(x + 5 + i, y + 1 + i, color);
        px(x + 8 - i, y + 4 + i, color);
        px(x + 5 + i, y + 7 + i, color);
        px(x + 8 - i, y + 10 + i, color);
    }
    px(x + 1, y + 4, color); px(x + 2, y + 5, color); px(x + 3, y + 6, color);
    px(x + 1, y + 10, color); px(x + 2, y + 9, color); px(x + 3, y + 8, color);
}

static void draw_battery_icon(int x, int y, uint8_t pct)
{
    uint16_t frame = C_MUTED;
    uint16_t fill = C_SAGE;
    if (pct == 255) {
        fill = C_DIM;
    } else if (pct < 20) {
        frame = C_CORAL;
        fill = C_CORAL;
    } else if (pct <= 35) {
        fill = C_GOLD;
    }
    draw_rrect_border(x, y, 22, 12, 2, frame);
    fill_rect(x + 22, y + 3, 2, 6, frame);
    if (pct != 255) {
        int max_w = 18;
        int fw = (int)((uint32_t)pct * (uint32_t)max_w + 50u) / 100u;
        if (pct > 0 && fw == 0) fw = 1;
        if (fw > max_w) fw = max_w;
        fill_rect(x + 2, y + 2, fw, 8, fill);
    }
}

/* ---- UTF-8 & Text Rendering ---- */

static uint16_t next_glyph(const char **text)
{
    const uint8_t *p = (const uint8_t *)*text;
    ++*text;
    if (p[0] < 0x80) return p[0];
    if ((p[0] & 0xE0) == 0xC0 && (p[1] & 0xC0) == 0x80) {
        *text += 1;
        return (uint16_t)(((p[0] & 0x1Fu) << 6) | (p[1] & 0x3Fu));
    }
    if ((p[0] & 0xF0) == 0xE0 && (p[1] & 0xC0) == 0x80 && (p[2] & 0xC0) == 0x80) {
        *text += 2;
        return (uint16_t)(((p[0] & 0x0Fu) << 12) | ((p[1] & 0x3Fu) << 6) | (p[2] & 0x3Fu));
    }
    return '?';
}

static int glyph_advance(uint16_t cp, int ascii_scale, int cjk_scale)
{
    if (cp == 0x00B7u) return 8 * cjk_scale; /* middle dot '·' */
    if (cp < 128u) {
        if (cp == ' ' && ascii_scale == 2) return 4;
        if (cp == ':' && ascii_scale >= 3) return (FONT5X7_W - 2) * ascii_scale + 2;
        return FONT5X7_W * ascii_scale + (ascii_scale >= 3 ? ascii_scale : 1);
    }
    return FONT_CJK_SIZE * cjk_scale;
}

static int measure_text(const char *text, int ascii_scale, int cjk_scale)
{
    int w = 0;
    const char *p = text;
    while (*p) {
        uint16_t cp = next_glyph(&p);
        w += glyph_advance(cp, ascii_scale, cjk_scale);
    }
    return w;
}

static void draw_text(int x, int y, const char *text, int ascii_scale,
                      int cjk_scale, uint16_t color)
{
    int line_h = FONT_CJK_SIZE * cjk_scale;
    int asc_h = FONT5X7_H * ascii_scale;
    if (asc_h > line_h) line_h = asc_h;
    int asc_off = (line_h - asc_h) / 2;
    int cjk_off = (line_h - FONT_CJK_SIZE * cjk_scale) / 2;

    if (y >= s_strip_y + UI_LINE_H || y + line_h <= s_strip_y) return;

    while (*text) {
        uint16_t cp = next_glyph(&text);
        int adv = glyph_advance(cp, ascii_scale, cjk_scale);
        if (x >= UI_W) break;
        if (cp == 0x00B7u) {
            int dot = cjk_scale >= 2 ? 4 : 2;
            fill_rect(x + (adv - dot) / 2, y + (line_h - dot) / 2, dot, dot, color);
        } else if (cp < 128u) {
            int idx = font5x7_char_index((char)cp);
            if (idx >= 0) {
                int gx = x;
                if (cp == ':' && ascii_scale >= 3) gx -= ascii_scale;
                for (int col = 0; col < FONT5X7_W; ++col) {
                    uint8_t bits = font5x7[idx][col];
                    if (!bits) continue;
                    for (int row = 0; row < FONT5X7_H; ++row) {
                        if (bits & (1u << row)) {
                            fill_rect(gx + col * ascii_scale,
                                      y + asc_off + row * ascii_scale,
                                      ascii_scale, ascii_scale, color);
                        }
                    }
                }
            }
        } else {
            const uint16_t *rows = font_cjk_lookup(cp);
            if (rows) {
                for (int row = 0; row < FONT_CJK_SIZE; ++row) {
                    uint16_t bits = rows[row];
                    if (!bits) continue;
                    int py = y + cjk_off + row * cjk_scale;
                    if (py + cjk_scale <= s_strip_y || py >= s_strip_y + UI_LINE_H)
                        continue;
                    for (int col = 0; col < FONT_CJK_SIZE; ++col) {
                        if (bits & (0x8000u >> col)) {
                            fill_rect(x + col * cjk_scale, py,
                                      cjk_scale, cjk_scale, color);
                        }
                    }
                }
            }
        }
        x += adv;
    }
}

static void draw_text_center(int cx, int y, const char *text, int ascii_scale,
                             int cjk_scale, uint16_t color)
{
    int w = measure_text(text, ascii_scale, cjk_scale);
    draw_text(cx - w / 2, y, text, ascii_scale, cjk_scale, color);
}

static void draw_text_right(int rx, int y, const char *text, int ascii_scale,
                            int cjk_scale, uint16_t color)
{
    int w = measure_text(text, ascii_scale, cjk_scale);
    draw_text(rx - w, y, text, ascii_scale, cjk_scale, color);
}

/* ---- Views (drawn in full-screen 240x320 coords per strip) ---- */

static uint16_t ble_icon_color(void)
{
    if (g_app.ble_ready) return C_SAGE;
    if (g_app.ble_connected) return C_GOLD;
    if (g_app.ble_advertising) return C_MUTED;
    return C_CORAL;
}

static void draw_header(const char *title)
{
    char batt[12];
    draw_text(18, 15, title, 2, 1, C_GOLD);
    draw_ble_icon(146, 16, ble_icon_color());
    draw_battery_icon(164, 17, g_app.battery_pct);
    if (g_app.battery_pct == 255)
        snprintf(batt, sizeof(batt), "--");
    else
        snprintf(batt, sizeof(batt), "%u%%", (unsigned)g_app.battery_pct);
    uint16_t bc = (g_app.battery_pct < 20 && g_app.battery_pct != 255) ? C_CORAL : C_PAPER;
    draw_text(192, 16, batt, 1, 1, bc);
    draw_hline(14, 38, UI_W - 28, C_BORDER);
}

static void draw_audio_meter(int x, int y, int w, int h)
{
    /* 16 symmetric animated equalizer bars driven by g_app.audio_level (0..100). */
    static const uint8_t k_shape[16] = {
        36, 52, 68, 82, 92, 98, 100, 96, 96, 100, 98, 92, 82, 68, 52, 36
    };
    const int nbars = 16;
    const int bar_w = 7;
    const int pitch = 12;
    int total_w = (nbars - 1) * pitch + bar_w;
    int bx0 = x + (w - total_w) / 2;
    int y_mid = y + h / 2;
    uint32_t lvl = g_app.audio_level;

    for (int i = 0; i < nbars; ++i) {
        /* Lightweight deterministic wave modulation so steady voice still feels alive. */
        uint32_t phase = (s_anim_tick + (uint32_t)i * 3u) & 7u;
        uint32_t mod = (phase < 4u) ? (76u + phase * 8u) : (100u - (phase - 4u) * 8u);
        uint32_t eff = (lvl * k_shape[i] * mod) / 10000u;
        int bh = (int)((eff * (uint32_t)(h - 4)) / 100u);
        if (bh < 4) bh = 4;
        if (bh > h) bh = h;
        int bx = bx0 + i * pitch;
        int by = y_mid - bh / 2;

        /* Inactive subtle track */
        fill_rect(bx, y_mid - 2, bar_w, 4, C_TRACK);
        uint16_t col = C_DIM;
        if (lvl > 2u) {
            if (eff >= 72u) col = C_CORAL;
            else if (eff >= 38u) col = C_GOLD;
            else col = C_SAGE;
        }
        fill_rrect(bx, by, bar_w, bh, 2, col);
    }
}

static void paint_main_strip(int64_t now)
{
    fill_strip(C_BG);
    draw_header("声记");

    uint32_t phase = g_app.phase;
    bool rec = (phase == APP_PHASE_RECORDING);

    /* 1. Hero Status & Timer Card */
    uint16_t hero_border = rec ? C_CORAL : C_BORDER;
    draw_card(12, 46, UI_W - 24, 98, 12, C_CARD, hero_border);

    /* Status Pill centered inside Hero Card */
    const char *st_text = "待机就绪";
    uint16_t pill_bg = C_SAGE_BG;
    uint16_t pill_fg = C_SAGE;
    bool show_dot = true;
    bool dot_bright = true;
    if (phase == APP_PHASE_RECORDING) {
        st_text = "正在录音";
        pill_bg = C_CORAL_BG;
        pill_fg = C_CORAL;
        dot_bright = ((now / 500000LL) & 1LL) == 0;
    } else if (phase == APP_PHASE_STARTING) {
        st_text = "正在启动";
        pill_bg = C_GOLD_BG;
        pill_fg = C_GOLD;
        show_dot = false;
    } else if (phase == APP_PHASE_STOPPING) {
        st_text = "正在保存";
        pill_bg = C_GOLD_BG;
        pill_fg = C_GOLD;
        show_dot = false;
    }
    int pill_w = 112;
    int pill_x = (UI_W - pill_w) / 2;
    draw_card(pill_x, 56, pill_w, 26, 13, pill_bg, pill_fg);
    if (show_dot) {
        uint16_t dc = rec ? (dot_bright ? C_REC_DOT : C_CORAL_BG) : C_SAGE;
        fill_circle(pill_x + 20, 69, 4, dc);
        draw_text(pill_x + 32, 61, st_text, 2, 1, pill_fg);
    } else {
        draw_text_center(UI_W / 2, 61, st_text, 2, 1, pill_fg);
    }

    /* Giant centered timer 00:00:00 */
    char buf[48];
    uint32_t elapsed = g_app.elapsed_s;
    snprintf(buf, sizeof(buf), "%02u:%02u:%02u",
             (unsigned)(elapsed / 3600u),
             (unsigned)((elapsed / 60u) % 60u),
             (unsigned)(elapsed % 60u));
    uint16_t tc = (rec || elapsed > 0) ? C_PAPER : C_MUTED;
    draw_text_center(UI_W / 2, 98, buf, 4, 1, tc);

    /* 2. Middle Dynamic Card: Live Audio Meter (recording) OR Sync Summary (idle) */
    draw_card(12, 152, UI_W - 24, 48, 10, C_CARD, C_BORDER);
    if (rec) {
        draw_audio_meter(20, 160, UI_W - 40, 32);
    } else {
        const char *ble_txt = "蓝牙未启动";
        uint16_t dot_c = C_CORAL;
        uint16_t txt_c = C_CORAL;
        if (g_app.ble_ready) {
            ble_txt = "手机已连接";
            dot_c = C_SAGE;
            txt_c = C_PAPER;
        } else if (g_app.ble_connected && g_app.ble_encrypted) {
            ble_txt = "等待手机同步";
            dot_c = C_GOLD;
            txt_c = C_GOLD;
        } else if (g_app.ble_connected) {
            ble_txt = "正在蓝牙配对";
            dot_c = C_GOLD;
            txt_c = C_GOLD;
        } else if (g_app.ble_advertising) {
            ble_txt = "等待手机连接";
            dot_c = C_MUTED;
            txt_c = C_MUTED;
        }
        fill_circle(26, 176, 4, dot_c);
        draw_text(38, 168, ble_txt, 2, 1, txt_c);

        const char *t_txt = g_app.time_synced ? "已校时" : "未校时";
        uint16_t t_fg = g_app.time_synced ? C_SAGE : C_DIM;
        uint16_t t_bg = g_app.time_synced ? C_SAGE_BG : C_TRACK;
        draw_card(162, 164, 58, 24, 8, t_bg, g_app.time_synced ? C_SAGE : C_BORDER);
        draw_text_center(191, 168, t_txt, 2, 1, t_fg);
    }

    /* 3. Storage Progress Card */
    uint16_t st_border = (g_app.storage_full || g_app.storage_alert) ? C_CORAL : C_BORDER;
    draw_card(12, 208, UI_W - 24, 56, 10, C_CARD, st_border);

    uint32_t total = g_app.total_audio;
    uint32_t usable_total = total > 4u ? (total - 4u) : total;
    uint32_t usable_free = g_app.free_audio > 4u ? (g_app.free_audio - 4u) : 0u;
    uint32_t rem_min = (usable_free * 4u + 30u) / 60u;
    snprintf(buf, sizeof(buf), "剩余约 %u 分钟", (unsigned)rem_min);
    draw_text(20, 217, buf, 2, 1,
              (g_app.storage_full || g_app.storage_alert) ? C_CORAL : C_PAPER);

    snprintf(buf, sizeof(buf), "待同步 %u", (unsigned)g_app.pending);
    draw_text_right(UI_W - 20, 217, buf, 2, 1,
                    g_app.pending ? C_GOLD : C_MUTED);

    /* Visual Storage Bar */
    int bar_x = 20, bar_y = 244, bar_w = UI_W - 40, bar_h = 8;
    fill_rrect(bar_x, bar_y, bar_w, bar_h, 4, C_TRACK);
    uint32_t used = usable_total > usable_free ? (usable_total - usable_free) : 0u;
    int fill_w = usable_total ? (int)((used * (uint32_t)bar_w) / usable_total) : 0;
    if (used > 0 && fill_w < 8) fill_w = 8;
    if (fill_w > bar_w) fill_w = bar_w;
    uint16_t bar_c = C_SAGE;
    if (g_app.storage_full || g_app.storage_alert) bar_c = C_CORAL;
    else if (usable_total && (used * 100u) / usable_total >= 65u) bar_c = C_GOLD;
    if (fill_w > 0) fill_rrect(bar_x, bar_y, fill_w, bar_h, 4, bar_c);

    /* 4. Notice / Marker Flash Banner */
    if (now < s_marker_flash_until && s_marker_flash_num > 0) {
        snprintf(buf, sizeof(buf), "已打标记 #%u", (unsigned)s_marker_flash_num);
        int pw = 144;
        draw_card((UI_W - pw) / 2, 269, pw, 23, 11, C_GOLD_BG, C_GOLD);
        draw_text_center(UI_W / 2, 272, buf, 2, 1, C_GOLD);
    } else {
        const char *notice = app_notice_text(g_app.notice);
        if (notice[0]) {
            uint16_t nc = (g_app.notice == APP_NOTICE_STORAGE_ALERT ||
                           g_app.notice == APP_NOTICE_RECOVERED) ? C_GOLD : C_CORAL;
            draw_text_center(UI_W / 2, 272, notice, 2, 1, nc);
        } else if (!g_app.audio_ok) {
            draw_text_center(UI_W / 2, 272, "麦克风未就绪", 2, 1, C_CORAL);
        } else if (rec && g_app.markers > 0) {
            snprintf(buf, sizeof(buf), "已打标记 #%u", (unsigned)g_app.markers);
            draw_text_center(UI_W / 2, 272, buf, 2, 1, C_MUTED);
        } else if (g_app.gap_samples > 0) {
            snprintf(buf, sizeof(buf), "缺录 %us", (unsigned)(g_app.gap_samples / 16000u));
            draw_text_center(UI_W / 2, 272, buf, 2, 1, C_CORAL);
        }
    }

    /* 5. Bottom Hint Strip */
    if (rec) {
        draw_text_center(UI_W / 2, 297, "短按标记 · 长按停止", 2, 1, C_MUTED);
    } else {
        draw_text_center(UI_W / 2, 297, "短按开始录音", 2, 1, C_GOLD);
    }
}

static void paint_pair_strip(void)
{
    fill_strip(C_BG);
    draw_header("声记");

    draw_card(14, 58, UI_W - 28, 196, 14, C_CARD, C_GOLD);
    draw_text_center(UI_W / 2, 76, "蓝牙安全配对", 2, 1, C_GOLD);
    draw_text_center(UI_W / 2, 104, "请在手机输入配对码", 2, 1, C_MUTED);

    draw_card(28, 136, UI_W - 56, 56, 10, C_TRACK, C_SAGE);
    char code[16];
    snprintf(code, sizeof(code), "%06u", (unsigned)g_app.pair_code);
    draw_text_center(UI_W / 2, 150, code, 4, 1, C_SAGE);

    draw_text_center(UI_W / 2, 210, "配对完成后自动同步", 2, 1, C_MUTED);
    draw_text_center(UI_W / 2, 286, "等待手机确认配对", 2, 1, C_DIM);
}

static void paint_diag_strip(void)
{
    fill_strip(C_BG);
    char buf[48];
    const char *ver = esp_app_get_description()->version;
    draw_text(18, 14, "设备诊断", 2, 1, C_GOLD);
    snprintf(buf, sizeof(buf), "v%.12s", ver ? ver : "0.2.0");
    draw_text_right(UI_W - 18, 17, buf, 1, 1, C_MUTED);
    draw_hline(14, 36, UI_W - 28, C_BORDER);

    /* System & Storage Card */
    draw_card(12, 44, UI_W - 24, 110, 10, C_CARD, C_BORDER);
    snprintf(buf, sizeof(buf), "运行 %llds", (long long)(esp_timer_get_time() / 1000000LL));
    draw_text(20, 52, buf, 2, 1, C_PAPER);
    snprintf(buf, sizeof(buf), "复位 %s", app_reset_reason_str(g_app.reset_reason));
    draw_text_right(UI_W - 20, 52, buf, 2, 1, C_GOLD);

    snprintf(buf, sizeof(buf), "音频槽 %u/%u",
             (unsigned)g_app.free_audio, (unsigned)g_app.total_audio);
    draw_text(20, 78, buf, 2, 1, C_PAPER);

    snprintf(buf, sizeof(buf), "待同步 %u", (unsigned)g_app.pending);
    draw_text(20, 104, buf, 2, 1, g_app.pending ? C_GOLD : C_MUTED);
    snprintf(buf, sizeof(buf), "损坏 %u", (unsigned)g_app.corrupt_items);
    draw_text_right(UI_W - 20, 104, buf, 2, 1, g_app.corrupt_items ? C_CORAL : C_MUTED);

    snprintf(buf, sizeof(buf), "缺录 %u", (unsigned)g_app.gap_samples);
    draw_text(20, 130, buf, 2, 1, g_app.gap_samples ? C_CORAL : C_MUTED);
    snprintf(buf, sizeof(buf), "溢出 %u", (unsigned)g_app.overruns);
    draw_text_right(UI_W - 20, 130, buf, 2, 1, g_app.overruns ? C_CORAL : C_MUTED);

    /* Power & BLE Card */
    draw_card(12, 162, UI_W - 24, 112, 10, C_CARD, C_BORDER);
    if (g_app.battery_pct == 255)
        snprintf(buf, sizeof(buf), "电量 -- %dmV", g_app.battery_mv);
    else
        snprintf(buf, sizeof(buf), "电量 %u%% %dmV",
                 (unsigned)g_app.battery_pct, g_app.battery_mv);
    draw_text(20, 170, buf, 2, 1, C_PAPER);

    snprintf(buf, sizeof(buf), "蓝牙 C%u E%u S%u R%u",
             g_app.ble_connected, g_app.ble_encrypted,
             g_app.ble_subscribed, g_app.ble_ready);
    draw_text(20, 196, buf, 2, 1, g_app.ble_ready ? C_SAGE : C_MUTED);

    snprintf(buf, sizeof(buf), "MTU %u", (unsigned)g_app.ble_mtu);
    draw_text(20, 222, buf, 2, 1, C_PAPER);
    snprintf(buf, sizeof(buf), "音频 %s", g_app.audio_ok ? "OK" : "ERR");
    draw_text_right(UI_W - 20, 222, buf, 2, 1, g_app.audio_ok ? C_SAGE : C_CORAL);

    draw_text(20, 248, g_app.time_synced ? "时间 已同步" : "时间 未同步",
              2, 1, g_app.time_synced ? C_SAGE : C_MUTED);

    draw_text_center(UI_W / 2, 294, "短按上键返回", 2, 1, C_MUTED);
}

static void paint_splash_strip(const splash_ctx_t *ctx)
{
    fill_strip(C_BG);
    draw_card(20, 96, UI_W - 40, 128, 14, C_CARD, C_GOLD);
    int w1 = measure_text(ctx->line1, 3, 2);
    if (w1 <= UI_W - 60) {
        draw_text_center(UI_W / 2, 118, ctx->line1, 3, 2, C_GOLD);
    } else {
        draw_text_center(UI_W / 2, 126, ctx->line1, 2, 1, C_GOLD);
    }
    fill_rect(UI_W / 2 - 28, 162, 56, 2, C_GOLD);
    draw_text_center(UI_W / 2, 178, ctx->line2, 2, 1, C_PAPER);
}

static void render(void)
{
    if (!s_ready) return;
    s_dirty = false;
    int64_t now = esp_timer_get_time();
    for (int strip = 0; strip < UI_LINES; ++strip) {
        s_strip_y = strip * UI_LINE_H;
        if (g_app.pair_code) paint_pair_strip();
        else if (s_diag_page) paint_diag_strip();
        else paint_main_strip(now);
        uint32_t h = hash_strip();
        uint16_t bit = (uint16_t)(1u << strip);
        if ((s_valid_lines & bit) && s_strip_hash[strip] == h) continue;
        panel_flush(s_strip_y);
        s_strip_hash[strip] = h;
        s_valid_lines |= bit;
    }
}

/* ---- Power & Wake Management ---- */

static void sleep_screen(void)
{
    g_app.screen_on = false;
    if (s_ready) {
        bsp_display_backlight(0);
        (void)esp_lcd_panel_disp_on_off(s_panel, false);
        (void)esp_lcd_panel_disp_sleep(s_panel, true);
    }
}

static void wake_screen(void)
{
    s_last_activity = esp_timer_get_time();
    g_app.screen_on = true;
    if (s_ready) {
        (void)esp_lcd_panel_disp_sleep(s_panel, false);
        vTaskDelay(pdMS_TO_TICKS(10));
        (void)esp_lcd_panel_disp_on_off(s_panel, true);
        s_valid_lines = 0;
        render();
        bsp_display_backlight(UI_BACKLIGHT_ON);
    }
}

/* ---- Buttons (with anti-accidental-press when waking from screen off) ---- */

static void button_cb(bsp_btn_t btn, bsp_btn_ev_t ev, void *user)
{
    (void)user;
    btn_event_t e = { .btn = (uint8_t)btn, .ev = (uint8_t)ev };
    if (s_btn_q) xQueueSend(s_btn_q, &e, 0);
}

static void handle_button(const btn_event_t *e)
{
    if (e->ev == BSP_BTN_PRESS) {
        if (!g_app.screen_on) {
            /* First press while screen is dark only wakes the display; ignore
             * the matching CLICK / LONG so pocket presses never trigger actions. */
            s_wake_consumed = true;
            wake_screen();
            return;
        }
        s_wake_consumed = false;
        s_last_activity = esp_timer_get_time();
        if (e->btn == BSP_BTN_OK) {
            s_ok_press_samples = capture_produced_samples();
            s_ok_long_fired = false;
        }
        return;
    }
    if (e->ev == BSP_BTN_CLICK) {
        if (s_wake_consumed) {
            s_wake_consumed = false;
            return;
        }
        if (!g_app.screen_on) {
            wake_screen();
            return;
        }
        s_last_activity = esp_timer_get_time();
        if (e->btn == BSP_BTN_UP) {
            s_diag_page = !s_diag_page;
            g_app.diag_page = s_diag_page;
            s_dirty = true;
        } else if (e->btn == BSP_BTN_OK) {
            if (s_ok_long_fired) {
                s_ok_long_fired = false;   /* long-press release must not mark */
                return;
            }
            uint32_t phase = g_app.phase;
            if (phase == APP_PHASE_IDLE) {
                rec_cmd_t cmd = { .type = REC_CMD_START };
                app_post_cmd(&cmd);
            } else if (phase == APP_PHASE_RECORDING) {
                rec_cmd_t cmd = {
                    .type = REC_CMD_MARKER,
                    .marker_offset = s_ok_press_samples,
                };
                app_post_cmd(&cmd);
            }
        }
        return;
    }
    if (e->ev == BSP_BTN_LONG) {
        if (s_wake_consumed) return;
        if (!g_app.screen_on) {
            wake_screen();
            return;
        }
        s_last_activity = esp_timer_get_time();
        if (e->btn == BSP_BTN_OK) {
            s_ok_long_fired = true;
            if (g_app.phase == APP_PHASE_RECORDING) {
                rec_cmd_t cmd = { .type = REC_CMD_STOP };
                app_post_cmd(&cmd);
                s_dirty = true;
            }
        }
    }
}

static void ui_task(void *arg)
{
    (void)arg;
    int64_t last_battery = -30LL * 1000 * 1000; /* sample immediately at boot */
    int64_t last_status_refresh = 0;
    bool was_marker_flashing = false;
    btn_event_t e;
    for (;;) {
        while (xQueueReceive(s_btn_q, &e, 0) == pdTRUE) handle_button(&e);

        int64_t now = esp_timer_get_time();

        /* Detect new marker during recording for 1.5 s gold highlight banner. */
        if (g_app.phase == APP_PHASE_RECORDING) {
            uint32_t m = g_app.markers;
            if (m > s_last_seen_markers) {
                s_last_seen_markers = m;
                s_marker_flash_num = m;
                s_marker_flash_until = now + UI_MARKER_FLASH_US;
                s_dirty = true;
            }
        } else {
            s_last_seen_markers = 0;
        }
        bool flashing = now < s_marker_flash_until;
        if (was_marker_flashing && !flashing) s_dirty = true;
        was_marker_flashing = flashing;

        /* Thread-safe wake request (e.g. BLE passkey display) ALWAYS wakes LCD + BL. */
        if (s_wake_req) {
            s_wake_req = false;
            wake_screen();
            now = esp_timer_get_time();
        }

        bool force_on = g_app.pair_code ||
                        g_app.notice == APP_NOTICE_STORAGE_FULL ||
                        g_app.notice == APP_NOTICE_AUDIO_ERROR ||
                        g_app.notice == APP_NOTICE_STORAGE_ERROR;
        if (force_on && !g_app.screen_on) {
            wake_screen();
            now = esp_timer_get_time();
        }
        if (g_app.screen_on && !force_on &&
            now - s_last_activity > UI_SCREEN_TIMEOUT_US) {
            sleep_screen();
        }

        if (now - last_battery >= 30LL * 1000 * 1000) {
            last_battery = now;
            int soc = bsp_battery_soc();
            int mv = bsp_battery_mv();
            g_app.battery_pct = (soc >= 0 && soc <= 100) ? (uint8_t)soc : 255;
            g_app.battery_mv = mv;
            s_dirty = true;
        }
        if (now - last_status_refresh >= 1000LL * 1000) {
            last_status_refresh = now;
            app_refresh_storage_status();
            s_dirty = true;
        }

        bool active_anim = g_app.screen_on && !g_app.pair_code && !s_diag_page &&
                           g_app.phase == APP_PHASE_RECORDING;
        if (active_anim) {
            s_anim_tick++;
            s_dirty = true;
        }
        if (g_app.screen_on && s_dirty) render();
        vTaskDelay(pdMS_TO_TICKS(active_anim ? 100 : 200));
    }
}

esp_err_t ui_init(void)
{
    s_btn_q = xQueueCreate(16, sizeof(btn_event_t));
    if (!s_btn_q) return ESP_ERR_NO_MEM;
    s_flush_done = xSemaphoreCreateBinary();
    esp_err_t err = bsp_display_init();
    if (err == ESP_OK) {
        s_panel = bsp_display_panel();
        if (s_panel) {
            esp_lcd_panel_io_handle_t io = bsp_display_io();
            esp_lcd_panel_io_callbacks_t cbs = {
                .on_color_trans_done = flush_done_cb,
            };
            if (io && esp_lcd_panel_io_register_event_callbacks(io, &cbs, NULL) == ESP_OK)
                s_flush_cb_ok = true;
            else
                ESP_LOGW(TAG, "LCD flush callback registration failed; drawing unsynchronized");
            s_ready = true;
            s_valid_lines = 0;
            s_last_activity = esp_timer_get_time();
            ui_splash("声记", "正在启动");
            bsp_display_backlight(UI_BACKLIGHT_ON);
        }
    }
    if (err != ESP_OK) ESP_LOGE(TAG, "display init failed: %s", esp_err_to_name(err));
    esp_err_t berr = bsp_button_init(button_cb, NULL);
    if (berr != ESP_OK) ESP_LOGE(TAG, "button init failed: %s", esp_err_to_name(berr));
    return err;
}

void ui_task_start(void)
{
    s_last_activity = esp_timer_get_time();
    g_app.screen_on = true;
    s_valid_lines = 0;
    s_dirty = true;
    if (s_ready) bsp_display_backlight(UI_BACKLIGHT_ON);
    xTaskCreate(ui_task, "ui", 5120, NULL, 4, NULL);
}

void ui_force_refresh(void)
{
    s_dirty = true;
}

void ui_request_wake(void)
{
    s_wake_req = true;
    s_dirty = true;
}

void ui_splash(const char *line1, const char *line2)
{
    if (!s_ready) return;
    splash_ctx_t ctx = {
        .line1 = line1 ? line1 : "",
        .line2 = line2 ? line2 : "",
    };
    for (int strip = 0; strip < UI_LINES; ++strip) {
        s_strip_y = strip * UI_LINE_H;
        paint_splash_strip(&ctx);
        panel_flush(s_strip_y);
    }
    s_valid_lines = 0;
}
