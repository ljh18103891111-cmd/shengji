#include "app_state.h"
#include "rec_store.h"
#include "store_glue.h"
#include "esp_system.h"
#include <string.h>

app_status_t g_app;
QueueHandle_t g_rec_cmd_queue;

void app_state_init(void)
{
    memset(&g_app, 0, sizeof(g_app));
    g_app.battery_pct = 255;
    g_app.ble_mtu = 23;
    g_app.screen_on = true;
    g_app.total_audio = 0;
    if (!g_rec_cmd_queue)
        g_rec_cmd_queue = xQueueCreate(8, sizeof(rec_cmd_t));
}

bool app_post_cmd(const rec_cmd_t *cmd)
{
    if (!g_rec_cmd_queue || !cmd) return false;
    return xQueueSend(g_rec_cmd_queue, cmd, 0) == pdTRUE;
}

uint32_t app_phase_get(void)
{
    return g_app.phase;
}

void app_set_phase(app_phase_t phase)
{
    g_app.phase = phase;
}

void app_refresh_storage_status(void)
{
    rec_store_t *s = store_glue_get();
    if (!s) return;
    store_glue_lock();
    uint32_t free_audio = rec_store_free_audio_slots(s);
    uint32_t total = rec_store_audio_slot_count(s);
    uint32_t pending = rec_store_pending_count(s);
    uint32_t corrupt = rec_store_corrupt_count(s);
    store_glue_unlock();
    g_app.free_audio = free_audio;
    g_app.total_audio = total;
    g_app.pending = pending;
    g_app.corrupt_items = corrupt;
    g_app.storage_alert = total > 0 && free_audio <= (total / 5u);
    g_app.storage_full = total > 0 && free_audio <= 4u;
    if (g_app.storage_full) g_app.notice = APP_NOTICE_STORAGE_FULL;
    else if (g_app.storage_alert) {
        if (g_app.notice == APP_NOTICE_NONE ||
            g_app.notice == APP_NOTICE_STORAGE_FULL)
            g_app.notice = APP_NOTICE_STORAGE_ALERT;
    } else if (g_app.notice == APP_NOTICE_STORAGE_ALERT ||
               g_app.notice == APP_NOTICE_STORAGE_FULL) {
        g_app.notice = APP_NOTICE_NONE;
    }
}

const char *app_notice_text(uint32_t notice)
{
    switch (notice) {
    case APP_NOTICE_STORAGE_ALERT: return "空间不足 请同步";
    case APP_NOTICE_STORAGE_FULL: return "空间已满 录音已停";
    case APP_NOTICE_AUDIO_ERROR: return "麦克风异常";
    case APP_NOTICE_STORAGE_ERROR: return "存储异常";
    case APP_NOTICE_RECOVERED: return "已恢复待同步录音";
    default: return "";
    }
}

const char *app_reset_reason_str(uint8_t reason)
{
    switch ((esp_reset_reason_t)reason) {
    case ESP_RST_POWERON:    return "PWRON";
    case ESP_RST_EXT:        return "EXT";
    case ESP_RST_SW:         return "SW";
    case ESP_RST_PANIC:      return "PANIC";
    case ESP_RST_INT_WDT:    return "IWDT";
    case ESP_RST_TASK_WDT:   return "TWDT";
    case ESP_RST_WDT:        return "WDT";
    case ESP_RST_DEEPSLEEP:  return "DSLP";
    case ESP_RST_BROWNOUT:   return "BROWN";
    case ESP_RST_SDIO:       return "SDIO";
    case ESP_RST_USB:        return "USB";
    case ESP_RST_JTAG:       return "JTAG";
    case ESP_RST_EFUSE:      return "EFUSE";
    case ESP_RST_PWR_GLITCH: return "GLITCH";
    case ESP_RST_CPU_LOCKUP: return "LOCKUP";
    default:                 return "UNK";
    }
}
