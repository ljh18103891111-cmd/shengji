#include "store_glue.h"
#include "app_nvs.h"
#include "app_state.h"
#include "esp_log.h"
#include "esp_partition.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/queue.h"
#include "freertos/task.h"
#include <string.h>

static const char *TAG = "store";
static rec_store_t *s_store;
static SemaphoreHandle_t s_lock;
static esp_partition_t *s_meta_part;
static esp_partition_t *s_audio_part;

typedef enum { WRITE_APPEND = 0, WRITE_ACK } write_kind_t;
typedef struct {
    write_kind_t kind;
    rec_item_t item;
    const void *content;
    uint32_t len;
    uint64_t ack_id;
    int result;
} write_req_t;

static QueueHandle_t s_write_q;
static SemaphoreHandle_t s_submit_mutex;
static SemaphoreHandle_t s_write_done;
static write_req_t s_req;
static volatile bool s_writer_ready;

static void store_writer_task(void *arg)
{
    (void)arg;
    write_req_t *req = NULL;
    for (;;) {
        if (xQueueReceive(s_write_q, &req, portMAX_DELAY) != pdTRUE || !req)
            continue;
        store_glue_lock();
        if (req->kind == WRITE_APPEND)
            req->result = rec_store_append(s_store, &req->item, req->content,
                                           req->len);
        else
            req->result = rec_store_ack(s_store, req->ack_id);
        store_glue_unlock();
        if (req->result >= 0 && req->kind == WRITE_APPEND)
            app_refresh_storage_status();
        xSemaphoreGive(s_write_done);
    }
}

static int esp_read(void *ctx, int region, uint32_t off, void *dst, uint32_t len)
{
    (void)ctx;
    esp_partition_t *p = region == REC_BD_META ? s_meta_part : s_audio_part;
    if (!p) return -1;
    return esp_partition_read(p, off, dst, len) == ESP_OK ? 0 : -1;
}

static int esp_write(void *ctx, int region, uint32_t off, const void *src,
                     uint32_t len)
{
    (void)ctx;
    esp_partition_t *p = region == REC_BD_META ? s_meta_part : s_audio_part;
    if (!p) return -1;
    /* ESP-IDF accepts arbitrary lengths, but pad the final word so every
     * physical program is 4-byte aligned. The logical length is unchanged. */
    if ((off & 3u) == 0 && (len & 3u) == 0 &&
        esp_partition_write(p, off, src, len) == ESP_OK)
        return 0;
    uint8_t buf[512];
    uint32_t done = 0;
    while (done < len) {
        uint32_t n = len - done;
        if (n > sizeof(buf)) n = sizeof(buf);
        uint32_t padded = (n + 3u) & ~3u;
        if (padded <= sizeof(buf)) {
            memcpy(buf, (const uint8_t *)src + done, n);
            memset(buf + n, 0xFF, padded - n);
            if (esp_partition_write(p, off + done, buf, padded) != ESP_OK)
                return -1;
        } else {
            /* n is at most 512; padded is at most 512, so this is unreachable */
            return -1;
        }
        done += n;
    }
    return 0;
}

static int esp_erase(void *ctx, int region, uint32_t off, uint32_t len)
{
    (void)ctx;
    esp_partition_t *p = region == REC_BD_META ? s_meta_part : s_audio_part;
    if (!p) return -1;
    return esp_partition_erase_range(p, off, len) == ESP_OK ? 0 : -1;
}

esp_err_t store_glue_init(bool *formatted_now)
{
    if (formatted_now) *formatted_now = false;
    s_meta_part = (esp_partition_t *)esp_partition_find_first(
        ESP_PARTITION_TYPE_DATA, (esp_partition_subtype_t)0x99, "rec_meta");
    s_audio_part = (esp_partition_t *)esp_partition_find_first(
        ESP_PARTITION_TYPE_DATA, (esp_partition_subtype_t)0x99, "rec_audio");
    if (!s_meta_part || !s_audio_part) {
        ESP_LOGE(TAG, "rec_meta/rec_audio partition missing");
        return ESP_ERR_NOT_FOUND;
    }
    if (s_meta_part->size > 0xFFFFu * REC_META_SLOT_SIZE ||
        s_audio_part->size / REC_AUDIO_SLOT_SIZE > REC_MAX_AUDIO_SLOTS) {
        ESP_LOGE(TAG, "partition sizes unsupported");
        return ESP_ERR_INVALID_SIZE;
    }
    if (!s_lock) s_lock = xSemaphoreCreateMutex();
    if (!s_lock) return ESP_ERR_NO_MEM;
    if (!s_write_q) s_write_q = xQueueCreate(1, sizeof(write_req_t *));
    if (!s_submit_mutex) s_submit_mutex = xSemaphoreCreateMutex();
    if (!s_write_done) s_write_done = xSemaphoreCreateBinary();
    if (!s_write_q || !s_submit_mutex || !s_write_done) return ESP_ERR_NO_MEM;

    rec_blockdev_t bd = {
        .ctx = NULL,
        .meta_size = s_meta_part->size,
        .audio_size = s_audio_part->size,
        .read = esp_read,
        .write = esp_write,
        .erase = esp_erase,
    };
    s_store = rec_store_create();
    if (!s_store) return ESP_ERR_NO_MEM;

    uint8_t fmt_ver = 0;
    (void)app_nvs_get_format_version(&fmt_ver);
    int rc = rec_store_init(s_store, &bd);
    if (rc) {
        ESP_LOGE(TAG, "rec_store_init: %d", rc);
        return ESP_FAIL;
    }
    bool need_format = false;
    if (fmt_ver != REC_STORE_FORMAT_VERSION) {
        if (rec_store_pending_count(s_store) > 0) {
            ESP_LOGW(TAG, "existing v%u pending items found; not formatting",
                     (unsigned)REC_STORE_FORMAT_VERSION);
        } else {
            ESP_LOGW(TAG, "store format upgrade/init: v%u -> v%u (slot=%u B, legacy=%u)",
                     (unsigned)fmt_ver, (unsigned)REC_STORE_FORMAT_VERSION,
                     (unsigned)REC_AUDIO_SLOT_SIZE,
                     (unsigned)rec_store_legacy_count(s_store));
            need_format = true;
        }
    } else if (rec_store_legacy_count(s_store) > 0 &&
               rec_store_pending_count(s_store) == 0) {
        ESP_LOGW(TAG, "legacy v1 records detected (%u); reformatting rec_meta/rec_audio",
                 (unsigned)rec_store_legacy_count(s_store));
        need_format = true;
    }
    if (need_format) {
        rc = rec_store_format(s_store, &bd);
        if (rc) {
            ESP_LOGE(TAG, "format failed: %d", rc);
            return ESP_FAIL;
        }
        /* Clear any stale open session from a previous layout while keeping
         * next_item / next_sess monotonic counters strictly intact. */
        session_state_t closed = { .phase = SESSION_CLOSED };
        (void)app_nvs_save_session(&closed);
        if (formatted_now) *formatted_now = true;
    }
    if (fmt_ver != REC_STORE_FORMAT_VERSION)
        (void)app_nvs_set_format_version((uint8_t)REC_STORE_FORMAT_VERSION);

    BaseType_t tok = xTaskCreate(store_writer_task, "store_wr", 4096, NULL, 8, NULL);
    if (tok != pdPASS) {
        ESP_LOGE(TAG, "store writer task create failed");
        return ESP_ERR_NO_MEM;
    }
    s_writer_ready = true;
    ESP_LOGI(TAG, "store ready: v%u meta=%u B audio=%u slots (%u B/slot) pending=%u",
             (unsigned)REC_STORE_FORMAT_VERSION,
             (unsigned)s_meta_part->size,
             (unsigned)rec_store_audio_slot_count(s_store),
             (unsigned)REC_AUDIO_SLOT_SIZE,
             (unsigned)rec_store_pending_count(s_store));
    return ESP_OK;
}

rec_store_t *store_glue_get(void)
{
    return s_store;
}

void store_glue_lock(void)
{
    if (s_lock) xSemaphoreTake(s_lock, portMAX_DELAY);
}

void store_glue_unlock(void)
{
    if (s_lock) xSemaphoreGive(s_lock);
}

/* Serialize all store mutations through the writer task. The request lives on
 * the caller's stack and remains valid because the caller blocks until the
 * writer has completed it. */
static int submit(write_req_t *req)
{
    if (!s_store || !s_writer_ready || !s_write_q || !s_submit_mutex ||
        !s_write_done)
        return -1;
    xSemaphoreTake(s_submit_mutex, portMAX_DELAY);
    s_req = *req;
    write_req_t *p = &s_req;
    if (xQueueSend(s_write_q, &p, portMAX_DELAY) != pdTRUE) {
        xSemaphoreGive(s_submit_mutex);
        return -1;
    }
    xSemaphoreTake(s_write_done, portMAX_DELAY);
    int rc = s_req.result;
    xSemaphoreGive(s_submit_mutex);
    return rc;
}

esp_err_t store_glue_append(const rec_item_t *item, const void *content,
                            uint32_t len)
{
    if (!s_store || !item) return ESP_ERR_INVALID_STATE;
    write_req_t req;
    memset(&req, 0, sizeof(req));
    req.kind = WRITE_APPEND;
    req.item = *item;
    req.content = content;
    req.len = len;
    int rc = submit(&req);
    return rc == 0 ? ESP_OK : ESP_FAIL;
}

int store_glue_ack(rec_store_t *store, uint64_t item_id)
{
    if (!s_store || store != s_store) return -1;
    write_req_t req;
    memset(&req, 0, sizeof(req));
    req.kind = WRITE_ACK;
    req.ack_id = item_id;
    return submit(&req);
}

uint32_t store_glue_pending(void)
{
    if (!s_store) return 0;
    store_glue_lock();
    uint32_t n = rec_store_pending_count(s_store);
    store_glue_unlock();
    return n;
}

void store_glue_refresh(void)
{
    app_refresh_storage_status();
}
