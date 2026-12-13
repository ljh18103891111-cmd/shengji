#include "app_nvs.h"
#include "nvs.h"
#include "nvs_flash.h"
#include "esp_log.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include <string.h>

static const char *TAG = "rec_nvs";
static const char *NS = "rec";
#define ITEM_ID_BLOCK 64ull

static nvs_handle_t s_nvs;
static SemaphoreHandle_t s_lock;
static bool s_open;
static uint64_t s_item_cur;
static uint64_t s_item_limit;

static void lock(void)
{
    if (s_lock) xSemaphoreTake(s_lock, portMAX_DELAY);
}

static void unlock(void)
{
    if (s_lock) xSemaphoreGive(s_lock);
}

esp_err_t app_nvs_init(void)
{
    if (!s_lock) s_lock = xSemaphoreCreateMutex();
    if (!s_lock) return ESP_ERR_NO_MEM;
    esp_err_t err = nvs_flash_init_partition("rec_state");
    if (err == ESP_ERR_NVS_NO_FREE_PAGES || err == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_LOGW(TAG, "formatting only rec_state (%s)", esp_err_to_name(err));
        ESP_ERROR_CHECK(nvs_flash_erase_partition("rec_state"));
        err = nvs_flash_init_partition("rec_state");
    }
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs_flash_init_partition(rec_state): %s", esp_err_to_name(err));
        return err;
    }
    err = nvs_open_from_partition("rec_state", NS, NVS_READWRITE, &s_nvs);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs_open rec: %s", esp_err_to_name(err));
        return err;
    }
    s_item_cur = 0;
    s_item_limit = 0;
    s_open = true;
    return ESP_OK;
}

static esp_err_t get_u64(const char *key, uint64_t *out)
{
    if (!s_open) return ESP_ERR_INVALID_STATE;
    return nvs_get_u64(s_nvs, key, out);
}

static esp_err_t put_u64(const char *key, uint64_t v)
{
    if (!s_open) return ESP_ERR_INVALID_STATE;
    esp_err_t err = nvs_set_u64(s_nvs, key, v);
    if (err == ESP_OK) err = nvs_commit(s_nvs);
    return err;
}

esp_err_t app_nvs_alloc_item_id(uint64_t *id)
{
    if (!id) return ESP_ERR_INVALID_ARG;
    if (!s_open) return ESP_ERR_INVALID_STATE;
    lock();
    if (s_item_cur == 0 || s_item_cur >= s_item_limit) {
        uint64_t persisted = 1;
        esp_err_t err = get_u64("next_item", &persisted);
        if (err == ESP_ERR_NVS_NOT_FOUND) persisted = 1;
        else if (err != ESP_OK) {
            unlock();
            return err;
        }
        if (persisted == 0) persisted = 1;
        uint64_t base = s_item_cur > persisted ? s_item_cur : persisted;
        uint64_t block_end = base + ITEM_ID_BLOCK;
        /* Persist the block upper bound before handing out any id from it.
         * Monotonicity across hard crashes is 100% preserved (worst case skips
         * <= 63 ids) while cutting NVS flash writes by >98%. */
        err = put_u64("next_item", block_end);
        if (err != ESP_OK) {
            unlock();
            return err;
        }
        s_item_cur = base;
        s_item_limit = block_end;
    }
    *id = s_item_cur++;
    unlock();
    return ESP_OK;
}

esp_err_t app_nvs_alloc_session_id(uint64_t *id)
{
    if (!id) return ESP_ERR_INVALID_ARG;
    if (!s_open) return ESP_ERR_INVALID_STATE;
    lock();
    uint64_t next = 1;
    esp_err_t err = get_u64("next_sess", &next);
    if (err == ESP_ERR_NVS_NOT_FOUND) next = 1;
    else if (err != ESP_OK) {
        unlock();
        return err;
    }
    if (next == 0) next = 1;
    err = put_u64("next_sess", next + 1);
    unlock();
    if (err != ESP_OK) return err;
    *id = next;
    return ESP_OK;
}

esp_err_t app_nvs_ensure_counters(uint64_t next_item, uint64_t next_session)
{
    if (!s_open) return ESP_ERR_INVALID_STATE;
    lock();
    uint64_t cur_item = 1, cur_sess = 1;
    esp_err_t e1 = get_u64("next_item", &cur_item);
    esp_err_t e2 = get_u64("next_sess", &cur_sess);
    if (e1 != ESP_OK && e1 != ESP_ERR_NVS_NOT_FOUND) { unlock(); return e1; }
    if (e2 != ESP_OK && e2 != ESP_ERR_NVS_NOT_FOUND) { unlock(); return e2; }
    bool changed = false;
    if (next_item > cur_item) {
        esp_err_t err = nvs_set_u64(s_nvs, "next_item", next_item);
        if (err != ESP_OK) { unlock(); return err; }
        changed = true;
    }
    if (next_item > s_item_cur) {
        /* Force next allocation to reload from NVS at or above next_item. */
        s_item_cur = 0;
        s_item_limit = 0;
    }
    if (next_session > cur_sess) {
        esp_err_t err = nvs_set_u64(s_nvs, "next_sess", next_session);
        if (err != ESP_OK) { unlock(); return err; }
        changed = true;
    }
    esp_err_t ret = changed ? nvs_commit(s_nvs) : ESP_OK;
    unlock();
    return ret;
}

esp_err_t app_nvs_save_session(const session_state_t *st)
{
    if (!st || !s_open) return ESP_ERR_INVALID_STATE;
    lock();
    esp_err_t err = nvs_set_u8(s_nvs, "s_phase", (uint8_t)st->phase);
    if (err == ESP_OK) err = nvs_set_u64(s_nvs, "s_id", st->session_id);
    if (err == ESP_OK) err = nvs_set_u64(s_nvs, "s_start", st->start_item);
    if (err == ESP_OK) err = nvs_set_u64(s_nvs, "s_stop", st->stop_item);
    if (err == ESP_OK) err = nvs_set_u64(s_nvs, "s_wm", st->watermark);
    if (err == ESP_OK) err = nvs_commit(s_nvs);
    unlock();
    return err;
}

esp_err_t app_nvs_load_session(session_state_t *st)
{
    if (!st || !s_open) return ESP_ERR_INVALID_STATE;
    memset(st, 0, sizeof(*st));
    lock();
    uint8_t phase = 0;
    esp_err_t err = nvs_get_u8(s_nvs, "s_phase", &phase);
    if (err == ESP_ERR_NVS_NOT_FOUND) {
        st->phase = SESSION_CLOSED;
        unlock();
        return ESP_OK;
    }
    if (err != ESP_OK) {
        unlock();
        return err;
    }
    st->phase = (session_phase_t)phase;
    if (st->phase > SESSION_CLOSING) st->phase = SESSION_CLOSED;
    (void)get_u64("s_id", &st->session_id);
    (void)get_u64("s_start", &st->start_item);
    (void)get_u64("s_stop", &st->stop_item);
    (void)get_u64("s_wm", &st->watermark);
    unlock();
    return ESP_OK;
}

esp_err_t app_nvs_get_format_version(uint8_t *ver)
{
    if (!ver) return ESP_ERR_INVALID_ARG;
    if (!s_open) return ESP_ERR_INVALID_STATE;
    lock();
    uint8_t v = 0;
    esp_err_t err = nvs_get_u8(s_nvs, "fmt", &v);
    unlock();
    if (err == ESP_ERR_NVS_NOT_FOUND) {
        *ver = 0;
        return ESP_OK;
    }
    if (err != ESP_OK) return err;
    *ver = v;
    return ESP_OK;
}

esp_err_t app_nvs_set_format_version(uint8_t ver)
{
    if (!s_open) return ESP_ERR_INVALID_STATE;
    lock();
    esp_err_t err = nvs_set_u8(s_nvs, "fmt", ver);
    if (err == ESP_OK) err = nvs_commit(s_nvs);
    unlock();
    return err;
}
