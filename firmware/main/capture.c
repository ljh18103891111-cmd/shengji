#include "capture.h"
#include "app_state.h"
#include "pcm_ring.h"
#include "bsp_audio.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include <string.h>

static const char *TAG = "capture";
#define CAPTURE_TASK_STACK 5120
#define CAPTURE_TASK_PRIO 12
#define CAPTURE_EVENT_STARTED 1
#define CAPTURE_EVENT_STOPPED 2
#define CAPTURE_EVENT_ERROR 3
#define CAPTURE_FLUSH_FRAMES 2

static QueueHandle_t s_events;
static SemaphoreHandle_t s_start_sem;
static volatile bool s_audio_ready;
static volatile bool s_start_req;
static volatile bool s_stop_req;
static volatile bool s_active;
static volatile uint32_t s_produced;
static volatile uint32_t s_dropped;
static volatile uint32_t s_read_errors;
static volatile int64_t s_last_ok_us;

static uint32_t isqrt32(uint32_t n)
{
    uint32_t x = n;
    uint32_t y = (x + 1u) >> 1;
    while (y < x) {
        x = y;
        y = (x + n / x) >> 1;
    }
    return x;
}

static void update_audio_level(const int16_t *pcm, size_t count, uint32_t *smooth)
{
    uint32_t sum_abs = 0;
    for (size_t i = 0; i < count; i++) {
        int32_t v = pcm[i];
        sum_abs += (uint32_t)(v < 0 ? -v : v);
    }
    uint32_t avg = sum_abs / (uint32_t)count;
    /* Gentle noise floor + perceptual sqrt curve mapping typical speech to 20..95. */
    uint32_t above = avg > 48u ? (avg - 48u) : 0u;
    uint32_t inst = isqrt32(above);
    if (inst > 100u) inst = 100u;
    if (inst > *smooth) {
        *smooth = (*smooth + inst * 3u) / 4u;
    } else {
        *smooth = (*smooth * 3u + inst) / 4u;
    }
    g_app.audio_level = (uint8_t)(*smooth > 100u ? 100u : *smooth);
}

static void capture_task(void *arg)
{
    (void)arg;
    int16_t buf[REC_FRAME_SAMPLES];
    uint32_t consecutive_errors = 0;
    uint32_t level_smooth = 0;
    for (;;) {
        if (!s_active) {
            if (!s_start_req) {
                if (g_app.audio_level != 0) g_app.audio_level = 0;
                level_smooth = 0;
                xSemaphoreTake(s_start_sem, pdMS_TO_TICKS(500));
                continue;
            }
            s_start_req = false;
            if (!s_audio_ready) {
                g_app.audio_ok = false;
                g_app.audio_level = 0;
                uint8_t ev = CAPTURE_EVENT_ERROR;
                xQueueSend(s_events, &ev, 0);
                continue;
            }
            /* Flush stale DMA frames accumulated while idle before publishing audio. */
            bool flush_ok = false;
            for (int i = 0; i < CAPTURE_FLUSH_FRAMES; i++) {
                if (bsp_audio_read(buf, REC_FRAME_BYTES) == ESP_OK) {
                    flush_ok = true;
                    s_last_ok_us = esp_timer_get_time();
                }
            }
            if (!flush_ok) {
                ESP_LOGE(TAG, "audio DMA flush failed on capture start");
                g_app.audio_ok = false;
                g_app.audio_level = 0;
                uint8_t ev = CAPTURE_EVENT_ERROR;
                xQueueSend(s_events, &ev, 0);
                continue;
            }
            g_app.audio_ok = true;
            pcm_ring_reset();
            __atomic_store_n(&s_produced, 0, __ATOMIC_RELEASE);
            s_dropped = 0;
            s_read_errors = 0;
            consecutive_errors = 0;
            level_smooth = 0;
            g_app.audio_level = 0;
            s_active = true;
            uint8_t ev = CAPTURE_EVENT_STARTED;
            xQueueSend(s_events, &ev, 0);
        }

        if (!s_audio_ready) {
            s_active = false;
            g_app.audio_level = 0;
            uint8_t ev = CAPTURE_EVENT_ERROR;
            xQueueSend(s_events, &ev, 0);
            continue;
        }

        esp_err_t err = bsp_audio_read(buf, REC_FRAME_BYTES);
        uint32_t seq = __atomic_load_n(&s_produced, __ATOMIC_RELAXED);
        if (err == ESP_OK) {
            s_last_ok_us = esp_timer_get_time();
            g_app.audio_ok = true;
            if (!pcm_ring_push(seq, buf)) s_dropped++;
            update_audio_level(buf, REC_FRAME_SAMPLES, &level_smooth);
            consecutive_errors = 0;
        } else {
            s_read_errors++;
            consecutive_errors++;
            /* Keep the session timeline in real time when I2S data is
             * missing: one 20 ms slot per failed read. */
            vTaskDelay(pdMS_TO_TICKS(20));
        }
        __atomic_store_n(&s_produced, seq + 1, __ATOMIC_RELEASE);
        if (consecutive_errors >= 50) {
            /* ~1 s without any I2S data. Stop the session; the recorder
             * turns the missing frame sequence into a KNOWN_GAP and an
             * explicit UI/log error instead of silently continuing. */
            ESP_LOGE(TAG, "audio read failed %u times in a row", (unsigned)consecutive_errors);
            s_active = false;
            g_app.audio_ok = false;
            g_app.audio_level = 0;
            uint8_t ev = CAPTURE_EVENT_ERROR;
            xQueueSend(s_events, &ev, 0);
            continue;
        }
        if (s_stop_req) {
            s_stop_req = false;
            s_active = false;
            g_app.audio_level = 0;
            uint8_t ev = CAPTURE_EVENT_STOPPED;
            xQueueSend(s_events, &ev, 0);
        }
    }
}

esp_err_t capture_init(void)
{
    s_events = xQueueCreate(8, sizeof(uint8_t));
    s_start_sem = xSemaphoreCreateBinary();
    if (!s_events || !s_start_sem) return ESP_ERR_NO_MEM;
    pcm_ring_init();

    esp_err_t err = bsp_audio_init();
    if (err == ESP_OK) err = bsp_audio_set_format(16000, 16, 1);
    if (err == ESP_OK) {
        bsp_audio_set_volume(0);
        s_audio_ready = true;
        g_app.audio_ok = true;
        ESP_LOGI(TAG, "ES8311 16 kHz mono capture ready");
    } else {
        s_audio_ready = false;
        g_app.audio_ok = false;
        ESP_LOGE(TAG, "audio init failed: %s", esp_err_to_name(err));
    }
    BaseType_t ok = xTaskCreate(capture_task, "capture", CAPTURE_TASK_STACK,
                                NULL, CAPTURE_TASK_PRIO, NULL);
    return ok == pdPASS ? ESP_OK : ESP_ERR_NO_MEM;
}

static bool wait_event(uint8_t want, TickType_t timeout)
{
    uint8_t ev = 0;
    if (xQueueReceive(s_events, &ev, timeout) != pdTRUE) return false;
    if (ev == CAPTURE_EVENT_ERROR) return false;
    return ev == want;
}

esp_err_t capture_start(void)
{
    if (!s_audio_ready) return ESP_ERR_INVALID_STATE;
    if (s_active) return ESP_ERR_INVALID_STATE;
    xQueueReset(s_events);
    s_stop_req = false;
    s_start_req = true;
    xSemaphoreGive(s_start_sem);
    if (!wait_event(CAPTURE_EVENT_STARTED, pdMS_TO_TICKS(500))) {
        s_start_req = false;
        return ESP_FAIL;
    }
    return ESP_OK;
}

esp_err_t capture_stop(void)
{
    if (!s_active) return ESP_OK;
    s_stop_req = true;
    if (!wait_event(CAPTURE_EVENT_STOPPED, pdMS_TO_TICKS(1000))) {
        s_stop_req = false;
        g_app.audio_level = 0;
        return ESP_ERR_TIMEOUT;
    }
    g_app.audio_level = 0;
    return ESP_OK;
}

bool capture_is_active(void)
{
    return s_active;
}

uint32_t capture_produced_frames(void)
{
    return __atomic_load_n(&s_produced, __ATOMIC_ACQUIRE);
}

uint32_t capture_produced_samples(void)
{
    return capture_produced_frames() * REC_FRAME_SAMPLES;
}

uint32_t capture_dropped_frames(void)
{
    return s_dropped;
}

bool capture_audio_ok(void)
{
    return s_audio_ready;
}
