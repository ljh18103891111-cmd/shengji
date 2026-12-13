#include "recorder.h"
#include "app_nvs.h"
#include "app_state.h"
#include "capture.h"
#include "pcm_ring.h"
#include "rec_proto.h"
#include "rec_segmenter.h"
#include "store_glue.h"
#include "timebase.h"
#include "ui.h"
#include "esp_log.h"
#include "esp_heap_caps.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/task.h"
#include <string.h>

static const char *TAG = "recorder";
/* Fixed-point Opus SILK pitch analysis exceeded the 16 KiB task stack on C3. */
#define RECORDER_STACK (28 * 1024)
#define RECORDER_PRIO 11
#define OPUS_COMPLEXITY 0
#define AUDIO_SLOT_RESERVE 4u
#define META_SLOT_RESERVE 8u
#define WM_SAVE_INTERVAL_SEGS 8u

static uint8_t s_seg_buf[REC_SEGMENT_CAPACITY];
static rec_segmenter_t *s_seg;
static uint64_t s_session_id;
static uint64_t s_session_start_utc;
static int64_t s_session_start_uptime_us;
static uint64_t s_last_end;
static uint32_t s_expected_seq;
static uint32_t s_seg_since_wm;
static bool s_segment_open;
static bool s_stop_commanded;
static uint64_t s_start_item_id;
static uint64_t s_encode_total_us;
static uint32_t s_encode_count;
static uint32_t s_encode_peak_us;

static uint32_t free_audio_slots(void)
{
    store_glue_lock();
    uint32_t n = rec_store_free_audio_slots(store_glue_get());
    store_glue_unlock();
    return n;
}

static uint32_t free_meta_slots(void)
{
    store_glue_lock();
    uint32_t n = rec_store_free_meta_slots(store_glue_get());
    store_glue_unlock();
    return n;
}

static uint64_t utc_for_offset(uint64_t sample_offset)
{
    if (!s_session_start_utc) return 0;
    return s_session_start_utc + (sample_offset * 1000ull) / 16000ull;
}

static esp_err_t append_item_with_id(uint64_t id, uint8_t type,
                                     uint64_t sample_offset,
                                     uint32_t sample_count,
                                     const void *content, uint32_t content_len,
                                     uint32_t crc)
{
    rec_item_t item;
    memset(&item, 0, sizeof(item));
    item.item_id = id;
    item.session_id = s_session_id;
    item.type = type;
    item.start_utc_ms = utc_for_offset(sample_offset);
    item.sample_offset = sample_offset;
    item.sample_count = sample_count;
    item.content_length = content_len;
    item.content_crc32 = crc;
    return store_glue_append(&item, content, content_len);
}

static esp_err_t append_new_item(uint8_t type, uint64_t sample_offset,
                                 uint32_t sample_count, const void *content,
                                 uint32_t content_len, uint32_t crc)
{
    uint64_t id = 0;
    esp_err_t err = app_nvs_alloc_item_id(&id);
    if (err != ESP_OK) return err;
    return append_item_with_id(id, type, sample_offset, sample_count, content,
                               content_len, crc);
}

static bool begin_segment(uint64_t start_sample)
{
    if (free_audio_slots() <= AUDIO_SLOT_RESERVE ||
        free_meta_slots() <= META_SLOT_RESERVE) {
        ESP_LOGW(TAG, "not starting segment: storage reserve reached");
        g_app.notice = APP_NOTICE_STORAGE_FULL;
        return false;
    }
    uint64_t utc = utc_for_offset(start_sample);
    uint32_t serial = (uint32_t)(s_session_id ^ (s_session_id >> 32) ^
                                 start_sample ^ 0x464F4C54u);
    if (serial == 0) serial = 1;
    int rc = rec_segmenter_start(s_seg, start_sample, utc, serial);
    if (rc) {
        ESP_LOGE(TAG, "segmenter start: %d", rc);
        return false;
    }
    s_segment_open = true;
    return true;
}

static bool seal_segment(void)
{
    if (!s_segment_open) return true;
    s_segment_open = false;
    if (rec_segmenter_frames(s_seg) == 0) return true;
    rec_segment_t seg;
    int rc = rec_segmenter_seal(s_seg, &seg);
    if (rc) {
        ESP_LOGE(TAG, "segment seal: %d", rc);
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
        return false;
    }
    esp_err_t err = append_new_item(REC_ITEM_AUDIO, seg.start_sample, seg.samples,
                                    seg.data, (uint32_t)seg.len, seg.crc32);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "audio append failed: %s", esp_err_to_name(err));
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
        /* Preserve the timeline: the captured audio itself could not be
         * stored, so tell the phone this interval is known-missing. */
        (void)append_new_item(REC_ITEM_KNOWN_GAP, seg.start_sample, seg.samples,
                              NULL, 0, 0);
        return false;
    }
    s_last_end = seg.start_sample + seg.samples;
    s_seg_since_wm++;
    if (s_seg_since_wm >= WM_SAVE_INTERVAL_SEGS) {
        s_seg_since_wm = 0;
        session_state_t st = { .phase = SESSION_OPEN, .session_id = s_session_id,
                               .start_item = s_start_item_id, .stop_item = 0,
                               .watermark = s_last_end };
        (void)app_nvs_save_session(&st);
    }
    return true;
}

static bool append_gap(uint64_t offset, uint32_t samples)
{
    if (samples == 0) return true;
    esp_err_t err = append_new_item(REC_ITEM_KNOWN_GAP, offset, samples,
                                    NULL, 0, 0);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "gap append failed: %s", esp_err_to_name(err));
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
        return false;
    }
    s_last_end = offset + samples;
    g_app.gap_samples += samples;
    ESP_LOGW(TAG, "known gap: %u samples at offset %llu", (unsigned)samples,
             (unsigned long long)offset);
    g_app.overruns = capture_dropped_frames();
    s_seg_since_wm = 0;
    session_state_t st = { .phase = SESSION_OPEN, .session_id = s_session_id,
                           .start_item = s_start_item_id, .stop_item = 0,
                           .watermark = s_last_end };
    (void)app_nvs_save_session(&st);
    return true;
}

static bool process_frame(const pcm_frame_t *f)
{
    if (f->seq > s_expected_seq) {
        uint32_t missing_frames = f->seq - s_expected_seq;
        if (!seal_segment()) return false;
        if (!append_gap((uint64_t)s_expected_seq * REC_FRAME_SAMPLES,
                        missing_frames * REC_FRAME_SAMPLES))
            return false;
        s_expected_seq = f->seq;
    } else if (f->seq < s_expected_seq) {
        return true;  /* stale duplicate, ignore */
    }

    if (!s_segment_open) {
        if (!begin_segment((uint64_t)s_expected_seq * REC_FRAME_SAMPLES))
            return false;
    }
    if (!rec_segmenter_can_add(s_seg)) {
        if (!seal_segment()) return false;
        if (!begin_segment((uint64_t)s_expected_seq * REC_FRAME_SAMPLES))
            return false;
    }
    int64_t encode_start = esp_timer_get_time();
    int rc = rec_segmenter_add(s_seg, f->samples);
    uint32_t encode_us = (uint32_t)(esp_timer_get_time() - encode_start);
    s_encode_total_us += encode_us;
    ++s_encode_count;
    if (encode_us > s_encode_peak_us) s_encode_peak_us = encode_us;
    if (rc) {
        ESP_LOGE(TAG, "opus encode failed: %d", rc);
        g_app.notice = APP_NOTICE_AUDIO_ERROR;
        return false;
    }
    s_expected_seq++;
    g_app.elapsed_s = (uint32_t)(((uint64_t)s_expected_seq * REC_FRAME_SAMPLES) / 16000);
    return true;
}

static void refresh_time_anchor(void)
{
    if (!s_session_start_utc) {
        uint64_t utc = 0;
        if (timebase_utc_for_uptime_us(s_session_start_uptime_us, &utc))
            s_session_start_utc = utc;
    }
}

static bool append_marker(uint64_t offset)
{
    if (free_meta_slots() <= META_SLOT_RESERVE) {
        g_app.notice = APP_NOTICE_STORAGE_ALERT;
        return false;
    }
    esp_err_t err = append_new_item(REC_ITEM_MARKER, offset, 0, NULL, 0, 0);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "marker append failed: %s", esp_err_to_name(err));
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
        return false;
    }
    g_app.markers++;
    ui_force_refresh();
    return true;
}

static void finish_session(bool failed)
{
    /* Drain whatever the capture task already produced. */
    pcm_frame_t f;
    bool ok = !failed;
    while (pcm_ring_pop(&f, 0)) {
        if (!process_frame(&f)) { ok = false; break; }
    }
    uint32_t produced = capture_produced_frames();
    if (produced > s_expected_seq) {
        uint32_t missing = produced - s_expected_seq;
        if (!append_gap((uint64_t)s_expected_seq * REC_FRAME_SAMPLES,
                        missing * REC_FRAME_SAMPLES))
            ok = false;
        s_expected_seq = produced;
    }
    if (!seal_segment()) ok = false;

    uint64_t stop_id = 0;
    esp_err_t err = app_nvs_alloc_item_id(&stop_id);
    if (err == ESP_OK) {
        session_state_t st = { .phase = SESSION_CLOSING,
                               .session_id = s_session_id,
                               .start_item = s_start_item_id,
                               .stop_item = stop_id,
                               .watermark = s_last_end };
        (void)app_nvs_save_session(&st);
        err = append_item_with_id(stop_id, REC_ITEM_SESSION_STOP, s_last_end,
                                  0, NULL, 0, 0);
    }
    if (err == ESP_OK) {
        session_state_t closed = { .phase = SESSION_CLOSED };
        (void)app_nvs_save_session(&closed);
    } else {
        ESP_LOGE(TAG, "SESSION_STOP append failed; recovery will retry");
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
    }
    if (!ok && g_app.notice == APP_NOTICE_NONE)
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
    app_set_phase(APP_PHASE_IDLE);
    s_segment_open = false;
    app_refresh_storage_status();
    ESP_LOGI(TAG, "session end: pending=%u free_audio=%u gap=%u stack=%u heap=%u encode_avg_us=%u encode_peak_us=%u",
             (unsigned)g_app.pending, (unsigned)g_app.free_audio,
             (unsigned)g_app.gap_samples,
             (unsigned)uxTaskGetStackHighWaterMark(NULL),
             (unsigned)esp_get_free_heap_size(),
             (unsigned)(s_encode_count ? s_encode_total_us / s_encode_count : 0),
             (unsigned)s_encode_peak_us);
    ui_force_refresh();
}

static void do_stop(bool failed)
{
    app_set_phase(APP_PHASE_STOPPING);
    s_stop_commanded = false;
    esp_err_t err = capture_stop();
    if (err != ESP_OK) ESP_LOGW(TAG, "capture stop: %s", esp_err_to_name(err));
    finish_session(failed);
}

static esp_err_t start_session(void)
{
    if (app_phase_get() != APP_PHASE_IDLE)
        return ESP_ERR_INVALID_STATE;
    app_set_phase(APP_PHASE_STARTING);
    ui_force_refresh();
    session_state_t prior;
    if (app_nvs_load_session(&prior) == ESP_OK && prior.phase != SESSION_CLOSED) {
        ESP_LOGE(TAG, "previous session is not closed; refusing a new session");
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
        app_set_phase(APP_PHASE_IDLE);
        return ESP_ERR_INVALID_STATE;
    }
    if (!capture_audio_ok()) {
        g_app.notice = APP_NOTICE_AUDIO_ERROR;
        app_set_phase(APP_PHASE_IDLE);
        return ESP_ERR_INVALID_STATE;
    }
    if (free_audio_slots() <= AUDIO_SLOT_RESERVE ||
        free_meta_slots() <= META_SLOT_RESERVE) {
        g_app.notice = APP_NOTICE_STORAGE_FULL;
        app_set_phase(APP_PHASE_IDLE);
        return ESP_ERR_NO_MEM;
    }

    uint64_t session_id = 0, start_id = 0;
    esp_err_t err = app_nvs_alloc_session_id(&session_id);
    if (err == ESP_OK) err = app_nvs_alloc_item_id(&start_id);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs allocate session: %s", esp_err_to_name(err));
        app_set_phase(APP_PHASE_IDLE);
        return err;
    }
    s_session_id = session_id;
    s_session_start_utc = 0;
    s_expected_seq = 0;
    s_last_end = 0;
    s_seg_since_wm = 0;
    s_segment_open = false;
    s_start_item_id = start_id;
    s_encode_total_us = 0;
    s_encode_count = 0;
    s_encode_peak_us = 0;

    session_state_t st = { .phase = SESSION_OPEN, .session_id = session_id,
                           .start_item = start_id, .stop_item = 0,
                           .watermark = 0 };
    err = app_nvs_save_session(&st);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "save open session: %s", esp_err_to_name(err));
        app_set_phase(APP_PHASE_IDLE);
        return err;
    }
    /* Capture first so the first sample is not delayed by NVS/Flash writes.
     * The PCM ring (0.96 s) covers those writes; START is still published
     * before any audio item can be sealed. */
    err = capture_start();
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "capture start: %s", esp_err_to_name(err));
        session_state_t closed = { .phase = SESSION_CLOSED };
        (void)app_nvs_save_session(&closed);
        g_app.notice = APP_NOTICE_AUDIO_ERROR;
        app_set_phase(APP_PHASE_IDLE);
        return err;
    }
    s_session_start_uptime_us = timebase_uptime_us();
    uint64_t utc = 0;
    if (timebase_utc_for_uptime_us(s_session_start_uptime_us, &utc))
        s_session_start_utc = utc;
    err = append_item_with_id(start_id, REC_ITEM_SESSION_START, 0, 0, NULL, 0, 0);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "SESSION_START append: %s", esp_err_to_name(err));
        (void)capture_stop();
        session_state_t closed = { .phase = SESSION_CLOSED };
        (void)app_nvs_save_session(&closed);
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
        app_set_phase(APP_PHASE_IDLE);
        return err;
    }
    g_app.markers = 0;
    g_app.gap_samples = 0;
    g_app.overruns = 0;
    g_app.elapsed_s = 0;
    g_app.notice = APP_NOTICE_NONE;
    app_set_phase(APP_PHASE_RECORDING);
    app_refresh_storage_status();
    ui_force_refresh();
    ESP_LOGI(TAG, "session %llu started", (unsigned long long)session_id);
    return ESP_OK;
}

static void recorder_task(void *arg)
{
    (void)arg;
    rec_cmd_t cmd;
    pcm_frame_t f;
    for (;;) {
        uint32_t phase = app_phase_get();
        if (phase == APP_PHASE_IDLE) {
            if (xQueueReceive(g_rec_cmd_queue, &cmd, pdMS_TO_TICKS(500)) == pdTRUE) {
                if (cmd.type == REC_CMD_START) {
                    (void)start_session();
                }
            }
            refresh_time_anchor();
            continue;
        }
        if (phase != APP_PHASE_RECORDING) {
            vTaskDelay(pdMS_TO_TICKS(20));
            continue;
        }

        while (xQueueReceive(g_rec_cmd_queue, &cmd, 0) == pdTRUE) {
            if (cmd.type == REC_CMD_MARKER) {
                uint64_t produced = capture_produced_samples();
                if (cmd.marker_offset > produced) cmd.marker_offset = produced;
                (void)append_marker(cmd.marker_offset);
            } else if (cmd.type == REC_CMD_STOP) {
                s_stop_commanded = true;
            }
        }

        if (s_stop_commanded || !capture_is_active()) {
            bool fault = !s_stop_commanded;
            if (fault) {
                g_app.notice = APP_NOTICE_AUDIO_ERROR;
                ESP_LOGE(TAG, "capture stopped unexpectedly");
            }
            do_stop(fault);
            continue;
        }

        refresh_time_anchor();
        if (pcm_ring_pop(&f, 20)) {
            if (!process_frame(&f)) {
                ESP_LOGE(TAG, "recording pipeline failed; stopping explicitly");
                do_stop(true);
            }
        }
    }
}

esp_err_t recorder_init(void)
{
    s_seg = rec_segmenter_create(s_seg_buf, REC_SEGMENT_CAPACITY, OPUS_COMPLEXITY);
    if (!s_seg) return ESP_ERR_NO_MEM;
    BaseType_t ok = xTaskCreate(recorder_task, "recorder", RECORDER_STACK,
                                NULL, RECORDER_PRIO, NULL);
    return ok == pdPASS ? ESP_OK : ESP_ERR_NO_MEM;
}

static esp_err_t append_recovery_stop(uint64_t stop_id, uint64_t session_id,
                                      uint64_t watermark)
{
    rec_item_t item;
    memset(&item, 0, sizeof(item));
    item.item_id = stop_id;
    item.session_id = session_id;
    item.type = REC_ITEM_SESSION_STOP;
    item.start_utc_ms = 0;
    item.sample_offset = watermark;
    return store_glue_append(&item, NULL, 0);
}

esp_err_t recorder_recover_pending(void)
{
    session_state_t st;
    esp_err_t err = app_nvs_load_session(&st);
    if (err != ESP_OK) return err;
    if (st.phase == SESSION_CLOSED) return ESP_OK;

    rec_stored_item_t found;
    if (st.phase == SESSION_CLOSING && st.stop_item != 0) {
        store_glue_lock();
        int frc = rec_store_find(store_glue_get(), st.stop_item, &found);
        store_glue_unlock();
        if (frc == 0) {
            session_state_t closed = { .phase = SESSION_CLOSED };
            return app_nvs_save_session(&closed);
        }
        uint64_t pending_end = 0;
        store_glue_lock();
        if (rec_store_session_end(store_glue_get(), st.session_id, &pending_end) != 0)
            pending_end = 0;
        store_glue_unlock();
        uint64_t stop_offset = st.watermark > pending_end ? st.watermark : pending_end;
        session_state_t closing = st;
        closing.phase = SESSION_CLOSING;
        closing.watermark = stop_offset;
        (void)app_nvs_save_session(&closing);
        err = append_recovery_stop(st.stop_item, st.session_id, stop_offset);
        if (err == ESP_OK) {
            session_state_t closed = { .phase = SESSION_CLOSED };
            (void)app_nvs_save_session(&closed);
            g_app.notice = APP_NOTICE_RECOVERED;
        }
        return err;
    }

    uint64_t stop_id = 0;
    err = app_nvs_alloc_item_id(&stop_id);
    if (err != ESP_OK) return err;
    uint64_t pending_end = 0;
    store_glue_lock();
    if (rec_store_session_end(store_glue_get(), st.session_id, &pending_end) != 0)
        pending_end = 0;
    store_glue_unlock();
    uint64_t stop_offset = st.watermark > pending_end ? st.watermark : pending_end;
    session_state_t closing = st;
    closing.phase = SESSION_CLOSING;
    closing.stop_item = stop_id;
    closing.watermark = stop_offset;
    err = app_nvs_save_session(&closing);
    if (err != ESP_OK) return err;
    err = append_recovery_stop(stop_id, st.session_id, stop_offset);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "recovery STOP append failed");
        g_app.notice = APP_NOTICE_STORAGE_ERROR;
        return err;
    }
    session_state_t closed = { .phase = SESSION_CLOSED };
    (void)app_nvs_save_session(&closed);
    g_app.notice = APP_NOTICE_RECOVERED;
    ESP_LOGW(TAG, "interrupted session %llu closed at sample %llu",
             (unsigned long long)st.session_id,
             (unsigned long long)st.watermark);
    return ESP_OK;
}
