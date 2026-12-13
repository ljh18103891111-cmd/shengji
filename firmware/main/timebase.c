#include "timebase.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"

static portMUX_TYPE s_lock = portMUX_INITIALIZER_UNLOCKED;
static bool s_valid;
static uint64_t s_utc_at_sync;
static int64_t s_uptime_at_sync_us;

void timebase_init(void)
{
    portENTER_CRITICAL(&s_lock);
    s_valid = false;
    s_utc_at_sync = 0;
    s_uptime_at_sync_us = 0;
    portEXIT_CRITICAL(&s_lock);
}

void timebase_set_utc(uint64_t utc_ms)
{
    int64_t now = esp_timer_get_time();
    portENTER_CRITICAL(&s_lock);
    s_utc_at_sync = utc_ms;
    s_uptime_at_sync_us = now;
    s_valid = utc_ms != 0;
    portEXIT_CRITICAL(&s_lock);
}

bool timebase_has_utc(void)
{
    portENTER_CRITICAL(&s_lock);
    bool v = s_valid;
    portEXIT_CRITICAL(&s_lock);
    return v;
}

bool timebase_utc_for_uptime_us(int64_t uptime_us, uint64_t *utc_ms)
{
    if (!utc_ms) return false;
    portENTER_CRITICAL(&s_lock);
    bool valid = s_valid;
    uint64_t base = s_utc_at_sync;
    int64_t anchor = s_uptime_at_sync_us;
    portEXIT_CRITICAL(&s_lock);
    if (!valid) return false;
    int64_t delta_ms = (uptime_us - anchor) / 1000;
    if (delta_ms < 0) {
        uint64_t back = (uint64_t)(-delta_ms);
        *utc_ms = base > back ? base - back : 0;
    } else {
        *utc_ms = base + (uint64_t)delta_ms;
    }
    return true;
}

int64_t timebase_uptime_us(void)
{
    return esp_timer_get_time();
}
