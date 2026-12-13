#pragma once
#include "esp_err.h"

esp_err_t ui_init(void);
void ui_task_start(void);
void ui_force_refresh(void);
void ui_request_wake(void);
void ui_splash(const char *line1, const char *line2);
