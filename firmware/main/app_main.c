#include "app_nvs.h"
#include "app_state.h"
#include "ble_service.h"
#include "bsp_battery.h"
#include "capture.h"
#include "recorder.h"
#include "store_glue.h"
#include "rec_store.h"
#include "timebase.h"
#include "ui.h"
#include "esp_log.h"
#include "esp_heap_caps.h"
#include "esp_system.h"
#include "esp_app_desc.h"
#include "nvs_flash.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

static const char *TAG = "app";

void app_main(void)
{
    esp_reset_reason_t rst = esp_reset_reason();
    ESP_LOGI(TAG, "FoloToy AI Passport recorder %s boot",
             esp_app_get_description()->version);
    app_state_init();
    g_app.reset_reason = (uint8_t)rst;
    if (rst == ESP_RST_PANIC || rst == ESP_RST_INT_WDT ||
        rst == ESP_RST_TASK_WDT || rst == ESP_RST_WDT ||
        rst == ESP_RST_BROWNOUT || rst == ESP_RST_PWR_GLITCH ||
        rst == ESP_RST_CPU_LOCKUP) {
        ESP_LOGW(TAG, "=== ABNORMAL RESET REASON: %s (%d) ===",
                 app_reset_reason_str((uint8_t)rst), (int)rst);
    } else {
        ESP_LOGI(TAG, "=== RESET REASON: %s (%d) ===",
                 app_reset_reason_str((uint8_t)rst), (int)rst);
    }
    timebase_init();

    /* Default NVS holds the factory namespace and NimBLE bonds. Never erase it
     * here: the full-flash backup is the only supported recovery path. */
    esp_err_t err = nvs_flash_init();
    if (err != ESP_OK)
        ESP_LOGE(TAG, "default nvs init: %s (factory data left untouched)",
                 esp_err_to_name(err));

    err = app_nvs_init();
    if (err != ESP_OK) ESP_LOGE(TAG, "rec_state nvs init: %s", esp_err_to_name(err));

    err = ui_init();
    if (err != ESP_OK) ESP_LOGE(TAG, "display/button init: %s", esp_err_to_name(err));
    ui_splash("声记", "正在检查存储");

    err = bsp_battery_init();
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "CW2017 unavailable: %s", esp_err_to_name(err));
        g_app.battery_pct = 255;
    }

    bool formatted_now = false;
    err = store_glue_init(&formatted_now);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "store init failed: %s", esp_err_to_name(err));
        ui_splash("存储异常", "请查看串口日志");
    } else if (formatted_now) {
        ui_splash("存储已就绪", "首次启动");
    }
    if (store_glue_get()) {
        uint64_t max_item = 0, max_sess = 0;
        store_glue_lock();
        (void)rec_store_max_ids(store_glue_get(), &max_item, &max_sess);
        store_glue_unlock();
        err = app_nvs_ensure_counters(max_item + 1, max_sess + 1);
        if (err != ESP_OK)
            ESP_LOGW(TAG, "could not advance id counters: %s", esp_err_to_name(err));
    }
    app_refresh_storage_status();

    err = recorder_init();
    if (err != ESP_OK) ESP_LOGE(TAG, "recorder init: %s", esp_err_to_name(err));

    err = capture_init();
    if (err != ESP_OK) ESP_LOGE(TAG, "capture init: %s", esp_err_to_name(err));

    if (store_glue_get()) {
        err = recorder_recover_pending();
        if (err != ESP_OK)
            ESP_LOGW(TAG, "pending session recovery: %s", esp_err_to_name(err));
    }

    app_refresh_storage_status();
    ui_task_start();

    err = ble_service_init();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "BLE init failed: %s", esp_err_to_name(err));
        g_app.ble_advertising = false;
    }
    ui_force_refresh();

    ESP_LOGI(TAG, "boot complete: pending=%u free_audio=%u audio=%s heap=%u largest=%u",
             (unsigned)g_app.pending, (unsigned)g_app.free_audio,
             g_app.audio_ok ? "ready" : "FAILED",
             (unsigned)esp_get_free_heap_size(),
             (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
}
