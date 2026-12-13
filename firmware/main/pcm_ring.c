#include "pcm_ring.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include <string.h>

static pcm_frame_t s_frames[PCM_RING_FRAMES];
static volatile uint32_t s_head;
static volatile uint32_t s_tail;
static SemaphoreHandle_t s_mutex;
static SemaphoreHandle_t s_count;

void pcm_ring_init(void)
{
    if (!s_mutex) s_mutex = xSemaphoreCreateMutex();
    if (!s_count) s_count = xSemaphoreCreateCounting(PCM_RING_FRAMES, 0);
    pcm_ring_reset();
}

void pcm_ring_reset(void)
{
    if (s_mutex) xSemaphoreTake(s_mutex, portMAX_DELAY);
    s_head = s_tail = 0;
    if (s_mutex) xSemaphoreGive(s_mutex);
    if (s_count) {
        while (xSemaphoreTake(s_count, 0) == pdTRUE) {}
    }
}

bool pcm_ring_push(uint32_t seq, const int16_t *samples)
{
    if (!s_mutex || !s_count || !samples) return false;
    bool ok = false;
    xSemaphoreTake(s_mutex, portMAX_DELAY);
    if (s_head - s_tail < PCM_RING_FRAMES) {
        pcm_frame_t *f = &s_frames[s_head % PCM_RING_FRAMES];
        f->seq = seq;
        memcpy(f->samples, samples, REC_FRAME_BYTES);
        __atomic_store_n(&s_head, s_head + 1, __ATOMIC_RELEASE);
        ok = true;
    }
    xSemaphoreGive(s_mutex);
    if (ok) xSemaphoreGive(s_count);
    return ok;
}

bool pcm_ring_pop(pcm_frame_t *out, uint32_t timeout_ms)
{
    if (!s_mutex || !s_count || !out) return false;
    if (xSemaphoreTake(s_count, pdMS_TO_TICKS(timeout_ms)) != pdTRUE) return false;
    xSemaphoreTake(s_mutex, portMAX_DELAY);
    if (s_tail == s_head) {
        xSemaphoreGive(s_mutex);
        return false;
    }
    memcpy(out, &s_frames[s_tail % PCM_RING_FRAMES], sizeof(*out));
    __atomic_store_n(&s_tail, s_tail + 1, __ATOMIC_RELEASE);
    xSemaphoreGive(s_mutex);
    return true;
}

uint32_t pcm_ring_depth(void)
{
    if (!s_mutex) return 0;
    xSemaphoreTake(s_mutex, portMAX_DELAY);
    uint32_t d = s_head - s_tail;
    xSemaphoreGive(s_mutex);
    return d;
}
