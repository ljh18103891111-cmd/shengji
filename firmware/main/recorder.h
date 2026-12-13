#pragma once
#include "esp_err.h"

esp_err_t recorder_init(void);

/* Called once after store_glue_init(), before BLE starts. If a previous
 * session was interrupted, append the missing SESSION_STOP and clear the NVS
 * session state. Pending audio is never deleted. */
esp_err_t recorder_recover_pending(void);
