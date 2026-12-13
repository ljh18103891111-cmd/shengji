#pragma once
#include "rec_store.h"
#include "esp_err.h"
#include <stdbool.h>

/* One store instance shared by the recorder (appends) and the BLE scheduler
 * (reads, ACKs). All multi-operation access must hold store_glue_lock(). */
esp_err_t store_glue_init(bool *formatted_now);
rec_store_t *store_glue_get(void);
void store_glue_lock(void);
void store_glue_unlock(void);
esp_err_t store_glue_append(const rec_item_t *item, const void *content,
                            uint32_t len);
/* ACK through the same serialized Flash writer; suitable as a
 * rec_transfer_ack_fn. */
int store_glue_ack(rec_store_t *store, uint64_t item_id);
uint32_t store_glue_pending(void);
void store_glue_refresh(void);
