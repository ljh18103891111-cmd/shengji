#include "ble_service.h"
#include "app_state.h"
#include "rec_proto.h"
#include "rec_transfer.h"
#include "store_glue.h"
#include "timebase.h"
#include "ui.h"
#include "esp_log.h"
#include "esp_random.h"
#include "esp_timer.h"
#include "nvs_flash.h"
#include "host/ble_gatt.h"
#include "host/ble_l2cap.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "host/ble_gap.h"
#include "host/ble_hs.h"
#include "host/ble_sm.h"
#include "host/util/util.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"
#include <string.h>

static const char *TAG = "ble";
#define BLE_DEVICE_NAME "FoloToy Passport"
#define CTL_QUEUE_LEN 8
#define TX_TASK_STACK 5632
#define TX_TASK_PRIO 7
#define TX_ATT_PAYLOAD_MAX (512u - 3u)
#define TX_RETRY_PAUSE_MS 15
#define TX_RETRY_TIMEOUT_US 1500000LL
#define STATUS_PERIOD_US (30LL * 1000 * 1000)
#define ACK_RESEND_US (60LL * 1000 * 1000)

/* 128-bit UUIDs are stored little-endian on air. The contract's:
 *   service a6d04120-f803-4aa1-a85a-1a674f6885c0
 *   control a6d04121-...
 *   data    a6d04122-... */
static const ble_uuid128_t s_svc_uuid = BLE_UUID128_INIT(
    0xc0, 0x85, 0x68, 0x4f, 0x67, 0x1a, 0x5a, 0xa8,
    0xa1, 0x4a, 0x03, 0xf8, 0x20, 0x41, 0xd0, 0xa6);
static const ble_uuid128_t s_ctl_uuid = BLE_UUID128_INIT(
    0xc0, 0x85, 0x68, 0x4f, 0x67, 0x1a, 0x5a, 0xa8,
    0xa1, 0x4a, 0x03, 0xf8, 0x21, 0x41, 0xd0, 0xa6);
static const ble_uuid128_t s_data_uuid = BLE_UUID128_INIT(
    0xc0, 0x85, 0x68, 0x4f, 0x67, 0x1a, 0x5a, 0xa8,
    0xa1, 0x4a, 0x03, 0xf8, 0x22, 0x41, 0xd0, 0xa6);

static uint16_t s_ctl_handle;
static uint16_t s_data_handle;
static volatile uint16_t s_conn = BLE_HS_CONN_HANDLE_NONE;
static volatile uint16_t s_mtu = 23;
static volatile bool s_subscribed;
static volatile bool s_hello;
static volatile bool s_time_sync;
static volatile bool s_xfer_reset_req;
static volatile bool s_mtu_req;
static uint8_t s_own_addr_type;
static QueueHandle_t s_ctl_q;
static SemaphoreHandle_t s_wake;
static rec_transfer_t s_xfer;
static bool s_status_due = true;
static int64_t s_last_status_us;
static int64_t s_last_tx_us;
static uint8_t s_status_state;
static uint32_t s_status_pending = UINT32_MAX;
static volatile uint32_t s_pair_started_ms;
static uint32_t s_tx_burst;

typedef struct {
    uint8_t len;
    uint8_t data[16];
} ctl_event_t;

static int gap_event(struct ble_gap_event *event, void *arg);
void ble_store_config_init(void);

static bool link_secured(void)
{
    if (s_conn == BLE_HS_CONN_HANDLE_NONE) return false;
    struct ble_gap_conn_desc desc;
    if (ble_gap_conn_find(s_conn, &desc) != 0) return false;
    return desc.sec_state.encrypted && desc.sec_state.authenticated &&
           desc.sec_state.bonded;
}

static void wake_tx(void)
{
    if (s_wake) xSemaphoreGive(s_wake);
}

static void advertise(void)
{
    if (s_conn != BLE_HS_CONN_HANDLE_NONE) return;
    struct ble_hs_adv_fields fields;
    memset(&fields, 0, sizeof(fields));
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;
    fields.uuids128 = &s_svc_uuid;
    fields.num_uuids128 = 1;
    fields.uuids128_is_complete = 1;
    int rc = ble_gap_adv_set_fields(&fields);
    if (rc != 0) {
        ESP_LOGE(TAG, "adv fields: %d", rc);
        return;
    }
    struct ble_hs_adv_fields rsp;
    memset(&rsp, 0, sizeof(rsp));
    rsp.name = (const uint8_t *)BLE_DEVICE_NAME;
    rsp.name_len = strlen(BLE_DEVICE_NAME);
    rsp.name_is_complete = 1;
    rc = ble_gap_adv_rsp_set_fields(&rsp);
    if (rc != 0) ESP_LOGW(TAG, "scan rsp: %d", rc);

    struct ble_gap_adv_params params;
    memset(&params, 0, sizeof(params));
    params.conn_mode = BLE_GAP_CONN_MODE_UND;
    params.disc_mode = BLE_GAP_DISC_MODE_GEN;
    rc = ble_gap_adv_start(s_own_addr_type, NULL, BLE_HS_FOREVER, &params,
                           gap_event, NULL);
    if (rc != 0 && rc != BLE_HS_EALREADY)
        ESP_LOGE(TAG, "adv start: %d", rc);
    else
        g_app.ble_advertising = true;
    wake_tx();
}

static int ctl_access(uint16_t conn_handle, uint16_t attr_handle,
                      struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    (void)attr_handle;
    (void)arg;
    if (ctxt->op != BLE_GATT_ACCESS_OP_WRITE_CHR) return BLE_ATT_ERR_UNLIKELY;
    struct ble_gap_conn_desc desc;
    if (ble_gap_conn_find(conn_handle, &desc) != 0 ||
        !desc.sec_state.encrypted || !desc.sec_state.authenticated ||
        !desc.sec_state.bonded)
        return BLE_ATT_ERR_INSUFFICIENT_AUTHEN;

    uint16_t len = OS_MBUF_PKTLEN(ctxt->om);
    if (len == 0 || len > 16) return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    ctl_event_t ev;
    memset(&ev, 0, sizeof(ev));
    ev.len = (uint8_t)len;
    uint16_t copied = 0;
    if (ble_hs_mbuf_to_flat(ctxt->om, ev.data, sizeof(ev.data), &copied) != 0)
        return BLE_ATT_ERR_UNLIKELY;
    if (copied < len) return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    if (xQueueSend(s_ctl_q, &ev, 0) != pdTRUE) return BLE_ATT_ERR_INSUFFICIENT_RES;
    wake_tx();
    return 0;
}

static int data_access(uint16_t conn_handle, uint16_t attr_handle,
                       struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    (void)conn_handle;
    (void)attr_handle;
    (void)ctxt;
    (void)arg;
    return BLE_ATT_ERR_UNLIKELY;
}

static const struct ble_gatt_svc_def s_svcs[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &s_svc_uuid.u,
        .characteristics = (struct ble_gatt_chr_def[]){
            {
                .uuid = &s_ctl_uuid.u,
                .access_cb = ctl_access,
                .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_ENC |
                         BLE_GATT_CHR_F_WRITE_AUTHEN,
                .val_handle = &s_ctl_handle,
            },
            {
                .uuid = &s_data_uuid.u,
                .access_cb = data_access,
                .flags = BLE_GATT_CHR_F_NOTIFY |
                         BLE_GATT_CHR_F_NOTIFY_INDICATE_ENC |
                         BLE_GATT_CHR_F_NOTIFY_INDICATE_AUTHEN,
                .val_handle = &s_data_handle,
            },
            { 0 },
        },
    },
    { 0 },
};

static void on_reset(int reason)
{
    ESP_LOGE(TAG, "nimble reset: %d", reason);
    s_conn = BLE_HS_CONN_HANDLE_NONE;
    s_subscribed = false;
    s_hello = false;
    s_time_sync = false;
    s_mtu = 23;
    g_app.ble_mtu = 23;
    g_app.ble_connected = false;
    g_app.ble_encrypted = false;
    g_app.ble_subscribed = false;
    g_app.ble_ready = false;
    g_app.ble_advertising = false;
    g_app.pair_code = 0;
    s_xfer_reset_req = true;
}

static void on_sync(void)
{
    int rc = ble_hs_util_ensure_addr(0);
    if (rc == 0) rc = ble_hs_id_infer_auto(0, &s_own_addr_type);
    if (rc != 0) {
        ESP_LOGE(TAG, "address infer: %d", rc);
        return;
    }
    advertise();
}

static int handle_gap(struct ble_gap_event *event)
{
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT: {
        if (event->connect.status != 0) {
            advertise();
            return 0;
        }
        s_conn = event->connect.conn_handle;
        s_subscribed = false;
        s_hello = false;
        s_time_sync = false;
        s_mtu = 23;
        g_app.ble_mtu = 23;
        g_app.ble_connected = true;
        g_app.ble_encrypted = false;
        g_app.ble_subscribed = false;
        g_app.ble_ready = false;
        g_app.ble_advertising = false;
        s_xfer_reset_req = true;
        s_mtu_req = true;
        ESP_LOGI(TAG, "connected handle=%u", s_conn);
        wake_tx();
        ui_force_refresh();
        return 0;
    }
    case BLE_GAP_EVENT_DISCONNECT: {
        ESP_LOGI(TAG, "disconnected reason=%d", event->disconnect.reason);
        s_conn = BLE_HS_CONN_HANDLE_NONE;
        s_subscribed = false;
        s_hello = false;
        s_time_sync = false;
        s_mtu = 23;
        g_app.ble_mtu = 23;
        g_app.ble_connected = false;
        g_app.ble_encrypted = false;
        g_app.ble_subscribed = false;
        g_app.ble_ready = false;
        g_app.pair_code = 0;
        s_xfer_reset_req = true;
        advertise();
        ui_force_refresh();
        return 0;
    }
    case BLE_GAP_EVENT_ADV_COMPLETE:
        if (s_conn == BLE_HS_CONN_HANDLE_NONE) advertise();
        return 0;
    case BLE_GAP_EVENT_ENC_CHANGE: {
        if (event->enc_change.status == 0) {
            struct ble_gap_conn_desc desc;
            if (ble_gap_conn_find(event->enc_change.conn_handle, &desc) == 0) {
                g_app.ble_encrypted = desc.sec_state.encrypted &&
                                      desc.sec_state.authenticated &&
                                      desc.sec_state.bonded;
                g_app.pair_code = 0;
                ESP_LOGI(TAG, "encrypted=%u authen=%u bonded=%u key=%u",
                         desc.sec_state.encrypted, desc.sec_state.authenticated,
                         desc.sec_state.bonded, desc.sec_state.key_size);
            }
        } else {
            ESP_LOGW(TAG, "encryption change failed: %d", event->enc_change.status);
        }
        wake_tx();
        ui_force_refresh();
        return 0;
    }
    case BLE_GAP_EVENT_PASSKEY_ACTION: {
        struct ble_sm_io io;
        memset(&io, 0, sizeof(io));
        if (event->passkey.params.action == BLE_SM_IOACT_DISP) {
            uint32_t code = 100000u + (esp_random() % 900000u);
            io.action = BLE_SM_IOACT_DISP;
            io.passkey = code;
            g_app.pair_code = code;
            s_pair_started_ms = (uint32_t)(esp_timer_get_time() / 1000);
            int rc = ble_sm_inject_io(event->passkey.conn_handle, &io);
            ESP_LOGI(TAG, "display passkey %06u inject rc=%d", (unsigned)code, rc);
            ui_request_wake();
        } else {
            ESP_LOGW(TAG, "unsupported passkey action %d", event->passkey.params.action);
        }
        return 0;
    }
    case BLE_GAP_EVENT_REPEAT_PAIRING: {
        struct ble_gap_conn_desc desc;
        if (ble_gap_conn_find(event->repeat_pairing.conn_handle, &desc) == 0)
            ble_store_util_delete_peer(&desc.peer_id_addr);
        return BLE_GAP_REPEAT_PAIRING_RETRY;
    }
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (event->subscribe.attr_handle == s_data_handle) {
            s_subscribed = event->subscribe.cur_notify;
            g_app.ble_subscribed = s_subscribed;
            /* A (re)subscription starts a fresh BEGIN cycle. The phone must
             * not be asked to continue a BEGIN..END from before unsubscribe. */
            s_xfer_reset_req = true;
            wake_tx();
            ui_force_refresh();
        }
        return 0;
    case BLE_GAP_EVENT_MTU:
        if (event->mtu.channel_id == BLE_L2CAP_CID_ATT) {
            s_mtu = event->mtu.value;
            g_app.ble_mtu = s_mtu;
            s_mtu_req = true;
            ESP_LOGI(TAG, "ATT MTU %u", s_mtu);
            wake_tx();
            ui_force_refresh();
        }
        return 0;
    case BLE_GAP_EVENT_CONN_UPDATE: {
        struct ble_gap_conn_desc desc;
        if (event->conn_update.status == 0 &&
            ble_gap_conn_find(event->conn_update.conn_handle, &desc) == 0) {
            ESP_LOGI(TAG, "conn params: itvl=%u (%.2fms) lat=%u to=%u",
                     desc.conn_itvl, desc.conn_itvl * 1.25f,
                     desc.conn_latency, desc.supervision_timeout);
        }
        return 0;
    }
    case BLE_GAP_EVENT_PHY_UPDATE_COMPLETE:
        ESP_LOGI(TAG, "PHY updated: status=%d tx=%u rx=%u",
                 event->phy_updated.status,
                 event->phy_updated.tx_phy,
                 event->phy_updated.rx_phy);
        return 0;
    default:
        return 0;
    }
}

static int gap_event(struct ble_gap_event *event, void *arg)
{
    (void)arg;
    return handle_gap(event);
}

static void host_task(void *param)
{
    (void)param;
    ESP_LOGI(TAG, "nimble host start");
    nimble_port_run();
    nimble_port_freertos_deinit();
}

static bool send_frame(const uint8_t *data, size_t len)
{
    uint16_t conn = s_conn;
    int64_t deadline = esp_timer_get_time() + TX_RETRY_TIMEOUT_US;
    while (conn != BLE_HS_CONN_HANDLE_NONE && conn == s_conn &&
           s_subscribed && !s_xfer_reset_req) {
        struct os_mbuf *om = ble_hs_mbuf_from_flat(data, (uint16_t)len);
        int rc = om ? ble_gatts_notify_custom(conn, s_data_handle, om) : BLE_HS_ENOMEM;
        if (rc == 0) {
            if ((++s_tx_burst & 3u) == 0u)
                vTaskDelay(1);
            else
                taskYIELD();
            return true;
        }
        if ((rc != BLE_HS_ENOMEM && rc != BLE_HS_EAGAIN && rc != BLE_HS_EBUSY) ||
            esp_timer_get_time() >= deadline) {
            ESP_LOGW(TAG, "notify failed: %d", rc);
            return false;
        }
        /* Controller buffers are full; back off briefly and retry this exact
         * frame so offsets and application ACKs stay strictly ordered. */
        s_tx_burst = 0;
        vTaskDelay(pdMS_TO_TICKS(TX_RETRY_PAUSE_MS));
    }
    return false;
}

static bool send_status(void)
{
    if (s_conn == BLE_HS_CONN_HANDLE_NONE || !s_subscribed) return false;
    uint8_t state = 0;
    if (g_app.phase == APP_PHASE_RECORDING) state |= REC_STATUS_RECORDING;
    if (g_app.storage_alert || g_app.storage_full)
        state |= REC_STATUS_STORAGE_ALERT;
    uint8_t batt = g_app.battery_pct == 255 ? 255 : (uint8_t)g_app.battery_pct;
    store_glue_lock();
    uint32_t pending = rec_store_pending_count(store_glue_get());
    store_glue_unlock();
    uint8_t frame[REC_STATUS_LEN];
    size_t n = rec_proto_status(frame, state, batt, pending);
    if (!send_frame(frame, n)) return false;
    s_last_status_us = esp_timer_get_time();
    s_status_state = state;
    s_status_pending = pending;
    s_status_due = false;
    g_app.pending = pending;
    return true;
}

static void restart_link(void)
{
    uint16_t conn = s_conn;
    if (conn == BLE_HS_CONN_HANDLE_NONE || !s_subscribed || s_xfer_reset_req) return;
    ESP_LOGW(TAG, "terminating link for a clean BEGIN");
    s_subscribed = false;
    g_app.ble_subscribed = false;
    ble_gap_terminate(conn, 0x13);
}

static void handle_control(const ctl_event_t *ev)
{
    rec_ctrl_t ctl;
    if (rec_proto_parse_control(ev->data, ev->len, &ctl) != 0) {
        ESP_LOGW(TAG, "bad control frame len=%u op=%02x", ev->len, ev->data[0]);
        return;
    }
    switch (ctl.kind) {
    case REC_CTRL_HELLO:
        if (ctl.version != REC_PROTO_VERSION) {
            ESP_LOGW(TAG, "unsupported protocol %u", ctl.version);
            return;
        }
        s_hello = true;
        s_status_due = true;
        ESP_LOGI(TAG, "HELLO v%u", ctl.version);
        if (s_conn != BLE_HS_CONN_HANDLE_NONE) {
            /* Request Apple-compliant fast interval (15-30 ms) after handshake to avoid LL collisions. */
            struct ble_gap_upd_params upd = {
                .itvl_min = 12,
                .itvl_max = 24,
                .latency = 0,
                .supervision_timeout = 400,
                .min_ce_len = 0,
                .max_ce_len = 0,
            };
            int urc = ble_gap_update_params(s_conn, &upd);
            if (urc != 0) ESP_LOGW(TAG, "conn param update req: %d", urc);
        }
        break;
    case REC_CTRL_TIME_SYNC:
        timebase_set_utc(ctl.value);
        s_time_sync = true;
        g_app.time_synced = true;
        ESP_LOGI(TAG, "TIME_SYNC utc=%llu", (unsigned long long)ctl.value);
        break;
    case REC_CTRL_ACK:
        (void)rec_transfer_on_ack(&s_xfer, ctl.value);
        app_refresh_storage_status();
        g_app.pending = store_glue_pending();
        s_status_due = true;
        ESP_LOGI(TAG, "ACK item=%llu pending=%u", (unsigned long long)ctl.value,
                 (unsigned)g_app.pending);
        break;
    case REC_CTRL_RETRANSMIT: {
        store_glue_lock();
        int rc = rec_transfer_on_retransmit(&s_xfer, ctl.value);
        store_glue_unlock();
        ESP_LOGI(TAG, "RETRANSMIT item=%llu rc=%d", (unsigned long long)ctl.value, rc);
        if (rc) s_status_due = true;
        break;
    }
    default:
        break;
    }
}

static void tx_task(void *arg)
{
    (void)arg;
    /* Up to 509-byte ATT notify payload (dynamically clamped by s_mtu - 3). */
    uint8_t frame[TX_ATT_PAYLOAD_MAX];
    ctl_event_t ev;
    rec_xfer_frame_t xf;
    for (;;) {
        bool progressed = false;
        while (xQueueReceive(s_ctl_q, &ev, 0) == pdTRUE) handle_control(&ev);

        if (s_mtu_req) {
            s_mtu_req = false;
            rec_transfer_set_mtu(&s_xfer, s_mtu);
        }
        if (s_xfer_reset_req) {
            s_xfer_reset_req = false;
            rec_transfer_disconnected(&s_xfer);
            s_last_tx_us = 0;
            s_tx_burst = 0;
        }

        if (g_app.pair_code && s_conn == BLE_HS_CONN_HANDLE_NONE) {
            g_app.pair_code = 0;
            ui_force_refresh();
        }
        if (g_app.pair_code && s_pair_started_ms) {
            uint32_t now_ms = (uint32_t)(esp_timer_get_time() / 1000);
            if (now_ms - s_pair_started_ms > 60000u) {
                g_app.pair_code = 0;
                s_pair_started_ms = 0;
                ui_force_refresh();
            }
        }

        bool secure = link_secured();
        g_app.ble_encrypted = secure;
        bool can_notify = s_conn != BLE_HS_CONN_HANDLE_NONE && secure &&
                          s_subscribed;
        bool ready = can_notify && s_hello && s_time_sync &&
                     s_mtu >= REC_MIN_MTU;
        if (g_app.ble_ready != ready) {
            g_app.ble_ready = ready;
            if (ready) s_status_due = true;
            ui_force_refresh();
        }
        if (!can_notify || !s_hello) {
            xSemaphoreTake(s_wake, pdMS_TO_TICKS(200));
            continue;
        }

        uint8_t snap_state = 0;
        if (g_app.phase == APP_PHASE_RECORDING) snap_state |= REC_STATUS_RECORDING;
        if (g_app.storage_alert || g_app.storage_full)
            snap_state |= REC_STATUS_STORAGE_ALERT;
        uint32_t snap_pending = store_glue_pending();
        if (snap_state != s_status_state || snap_pending != s_status_pending)
            s_status_due = true;

        int64_t now = esp_timer_get_time();
        bool status_sent = false;
        if ((s_status_due || now - s_last_status_us >= STATUS_PERIOD_US) &&
            rec_transfer_current_id(&s_xfer) == 0) {
            if (send_status()) {
                status_sent = true;
                progressed = true;
            } else {
                restart_link();
                continue;
            }
        }
        if (!ready) {
            if (!progressed) xSemaphoreTake(s_wake, pdMS_TO_TICKS(100));
            continue;
        }
        if (snap_pending == 0) {
            /* No pending item: avoid a full metadata scan every 100 ms. */
            if (!progressed) xSemaphoreTake(s_wake, pdMS_TO_TICKS(200));
            continue;
        }
        if (s_xfer_reset_req) {
            /* A subscribe/disconnect event arrived between the top of the loop
             * and this point. Let the next iteration reset first. */
            continue;
        }

        int rc = 0;
        uint16_t mtu_snap = s_mtu;
        size_t max_payload = mtu_snap > 3u ? (size_t)(mtu_snap - 3u) : 20u;
        if (max_payload > sizeof(frame)) max_payload = sizeof(frame);
        store_glue_lock();
        rc = rec_transfer_next(&s_xfer, frame, max_payload, &xf);
        store_glue_unlock();
        if (s_xfer_reset_req) {
            /* The prepared frame belongs to the discarded transfer state. */
            progressed = true;
            continue;
        }
        if (rc == 0 && !status_sent &&
            (s_status_due || now - s_last_status_us >= STATUS_PERIOD_US)) {
            /* Only END..ACK or an idle link reaches this path: never insert a
             * STATUS between DATA frames of an item. */
            if (send_status()) {
                progressed = true;
                status_sent = true;
            } else {
                restart_link();
                continue;
            }
        }
        if (rc < 0) {
            ESP_LOGE(TAG, "transfer state error %d", rc);
            restart_link();
            continue;
        }
        if (rc > 0) {
            if (xf.len > s_mtu - 3) {
                ESP_LOGE(TAG, "frame %u exceeds MTU %u", (unsigned)xf.len, s_mtu);
                restart_link();
                continue;
            } else {
                bool ok = send_frame(frame, xf.len);
                if (!ok) {
                    restart_link();
                } else {
                    s_last_tx_us = esp_timer_get_time();
                    progressed = true;
                }
                if (xf.kind == REC_XFER_END) {
                    g_app.pending = store_glue_pending();
                    ui_force_refresh();
                }
            }
        } else if (rc == 0) {
            uint64_t cur = rec_transfer_current_id(&s_xfer);
            if (cur != 0 && s_last_tx_us &&
                esp_timer_get_time() - s_last_tx_us > ACK_RESEND_US) {
                ESP_LOGW(TAG, "ACK timeout for item %llu; reconnecting for a clean BEGIN",
                         (unsigned long long)cur);
                restart_link();
                s_last_tx_us = esp_timer_get_time();
                progressed = true;
            }
        }

        if (!progressed)
            xSemaphoreTake(s_wake, pdMS_TO_TICKS(100));
    }
}

esp_err_t ble_service_init(void)
{
    s_ctl_q = xQueueCreate(CTL_QUEUE_LEN, sizeof(ctl_event_t));
    s_wake = xSemaphoreCreateBinary();
    if (!s_ctl_q || !s_wake) return ESP_ERR_NO_MEM;
    rec_transfer_init(&s_xfer, store_glue_get());
    s_xfer.ack_fn = store_glue_ack;
    rec_transfer_set_mtu(&s_xfer, 23);

    esp_err_t err = nvs_flash_init();
    if (err != ESP_OK) {
        /* Never erase the factory NVS partition. Without it, bonding cannot
         * persist, which the protocol requires; surface this as a hard error. */
        ESP_LOGE(TAG, "nvs_flash_init failed: %s (factory NVS preserved)",
                 esp_err_to_name(err));
        return err;
    }
    err = nimble_port_init();
    if (err != ESP_OK) return err;

    ble_hs_cfg.reset_cb = on_reset;
    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.store_status_cb = ble_store_util_status_rr;
    ble_hs_cfg.sm_io_cap = BLE_SM_IO_CAP_DISP_ONLY;
    ble_hs_cfg.sm_bonding = 1;
    ble_hs_cfg.sm_mitm = 1;
    ble_hs_cfg.sm_sc = 1;
    ble_hs_cfg.sm_our_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;
    ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID;

    ble_svc_gap_init();
    ble_svc_gatt_init();
    int rc = ble_svc_gap_device_name_set(BLE_DEVICE_NAME);
    if (rc != 0) {
        ESP_LOGE(TAG, "device name: %d", rc);
        return ESP_FAIL;
    }
    rc = ble_gatts_count_cfg(s_svcs);
    if (rc == 0) rc = ble_gatts_add_svcs(s_svcs);
    if (rc != 0) {
        ESP_LOGE(TAG, "gatt register: %d", rc);
        return ESP_FAIL;
    }
    ble_store_config_init();
    nimble_port_freertos_init(host_task);
    BaseType_t ok = xTaskCreate(tx_task, "ble_tx", TX_TASK_STACK, NULL,
                                TX_TASK_PRIO, NULL);
    return ok == pdPASS ? ESP_OK : ESP_ERR_NO_MEM;
}
