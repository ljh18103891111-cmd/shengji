#pragma once
#include "esp_err.h"
#include <stdbool.h>
#include <stdint.h>

typedef enum {
    SESSION_CLOSED = 0,
    SESSION_OPEN = 1,
    SESSION_CLOSING = 2,
} session_phase_t;

typedef struct {
    session_phase_t phase;
    uint64_t session_id;
    uint64_t start_item;
    uint64_t stop_item;
    uint64_t watermark;    /* last persisted sample offset (exclusive) */
} session_state_t;

esp_err_t app_nvs_init(void);
esp_err_t app_nvs_alloc_item_id(uint64_t *id);
esp_err_t app_nvs_alloc_session_id(uint64_t *id);
esp_err_t app_nvs_ensure_counters(uint64_t next_item, uint64_t next_session);
esp_err_t app_nvs_save_session(const session_state_t *st);
esp_err_t app_nvs_load_session(session_state_t *st);
esp_err_t app_nvs_get_format_version(uint8_t *ver);
esp_err_t app_nvs_set_format_version(uint8_t ver);
