#pragma once
#include <stdbool.h>
#include <stdint.h>
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"

typedef enum {
    APP_PHASE_IDLE = 0,
    APP_PHASE_STARTING = 1,
    APP_PHASE_RECORDING = 2,
    APP_PHASE_STOPPING = 3,
} app_phase_t;

typedef enum {
    APP_NOTICE_NONE = 0,
    APP_NOTICE_STORAGE_ALERT,
    APP_NOTICE_STORAGE_FULL,
    APP_NOTICE_AUDIO_ERROR,
    APP_NOTICE_STORAGE_ERROR,
    APP_NOTICE_RECOVERED,
} app_notice_t;

typedef struct {
    volatile uint32_t phase;
    volatile uint32_t markers;
    volatile uint32_t elapsed_s;
    volatile uint32_t pending;
    volatile uint32_t free_audio;
    volatile uint32_t total_audio;
    volatile uint32_t gap_samples;
    volatile uint32_t overruns;
    volatile uint32_t corrupt_items;
    volatile uint8_t battery_pct;      /* 255 unknown */
    volatile int battery_mv;
    volatile uint8_t audio_level;      /* 0..100 smoothed mic level while recording */
    volatile uint8_t reset_reason;     /* esp_reset_reason_t */
    volatile uint16_t ble_mtu;         /* negotiated ATT MTU */
    volatile bool storage_alert;
    volatile bool storage_full;
    volatile bool ble_connected;
    volatile bool ble_encrypted;
    volatile bool ble_subscribed;
    volatile bool ble_advertising;
    volatile bool ble_ready;
    volatile bool time_synced;
    volatile bool screen_on;
    volatile bool audio_ok;
    volatile bool diag_page;
    volatile uint32_t pair_code;       /* zero when not pairing */
    volatile uint32_t notice;
} app_status_t;

extern app_status_t g_app;
extern QueueHandle_t g_rec_cmd_queue;

typedef enum {
    REC_CMD_START = 0,
    REC_CMD_STOP,
    REC_CMD_MARKER,
} rec_cmd_type_t;

typedef struct {
    rec_cmd_type_t type;
    uint64_t marker_offset;   /* session samples at the physical press */
} rec_cmd_t;

void app_state_init(void);
bool app_post_cmd(const rec_cmd_t *cmd);
uint32_t app_phase_get(void);
void app_set_phase(app_phase_t phase);
void app_refresh_storage_status(void);
const char *app_notice_text(uint32_t notice);
const char *app_reset_reason_str(uint8_t reason);
