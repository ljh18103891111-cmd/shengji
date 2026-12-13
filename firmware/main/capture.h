#pragma once
#include "esp_err.h"
#include <stdbool.h>
#include <stdint.h>

/* Audio path: ES8311 + I2S via the official BSP. While idle the capture task
 * blocks on a semaphore instead of polling I2S at 50 Hz; on start it flushes
 * stale DMA frames and begins recording fresh 16 kHz mono audio. */
esp_err_t capture_init(void);
esp_err_t capture_start(void);
esp_err_t capture_stop(void);
bool capture_is_active(void);
uint32_t capture_produced_frames(void);
uint32_t capture_produced_samples(void);
uint32_t capture_dropped_frames(void);
bool capture_audio_ok(void);
