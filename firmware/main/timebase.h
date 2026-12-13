#pragma once
#include <stdbool.h>
#include <stdint.h>

void timebase_init(void);
void timebase_set_utc(uint64_t utc_ms);
bool timebase_has_utc(void);
/* Convert a monotonic uptime (esp_timer_get_time) to UTC using the latest
 * phone TIME_SYNC anchor. Returns false if no sync has been received. */
bool timebase_utc_for_uptime_us(int64_t uptime_us, uint64_t *utc_ms);
int64_t timebase_uptime_us(void);
