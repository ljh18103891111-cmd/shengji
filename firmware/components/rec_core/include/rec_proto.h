#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* FoloToy AI Passport BLE contract v1 (shared/ble-protocol.md). All integers
 * are little-endian. This file is the single firmware-side wire encoder. */

#define REC_PROTO_VERSION 1u

#define REC_ITEM_AUDIO         0x01u
#define REC_ITEM_MARKER        0x02u
#define REC_ITEM_SESSION_START 0x03u
#define REC_ITEM_SESSION_STOP  0x04u
#define REC_ITEM_KNOWN_GAP     0x05u

#define REC_STATUS_RECORDING      0x01u
#define REC_STATUS_STORAGE_ALERT  0x02u

#define REC_BEGIN_LEN 46u
#define REC_DATA_HDR_LEN 13u
#define REC_END_LEN 9u
#define REC_STATUS_LEN 7u
#define REC_MAX_FRAME 512u
#define REC_MIN_MTU 64u
#define REC_PREFERRED_MTU 517u

typedef enum {
    REC_OP_HELLO = 0x00,
    REC_OP_TIME_SYNC = 0x01,
    REC_OP_ACK = 0x02,
    REC_OP_RETRANSMIT = 0x03,
    REC_OP_BEGIN = 0x10,
    REC_OP_DATA = 0x11,
    REC_OP_END = 0x12,
    REC_OP_STATUS = 0x13,
} rec_op_t;

typedef struct {
    uint64_t item_id;
    uint64_t session_id;
    uint8_t  type;
    uint64_t start_utc_ms;
    uint64_t sample_offset;
    uint32_t sample_count;
    uint32_t content_length;
    uint32_t content_crc32;
} rec_item_t;

typedef enum {
    REC_CTRL_HELLO = 0,
    REC_CTRL_TIME_SYNC,
    REC_CTRL_ACK,
    REC_CTRL_RETRANSMIT,
    REC_CTRL_INVALID,
} rec_ctrl_kind_t;

typedef struct {
    rec_ctrl_kind_t kind;
    uint8_t  version;      /* HELLO */
    uint64_t value;        /* TIME_SYNC utc_ms, ACK/RETRANSMIT item_id */
} rec_ctrl_t;

/* CRC used by the wire contract (zlib-compatible). */
uint32_t rec_proto_crc32(const void *data, size_t len);

size_t rec_proto_hello(uint8_t out[2], uint8_t version);
size_t rec_proto_time_sync(uint8_t out[9], uint64_t utc_ms);
size_t rec_proto_ack(uint8_t out[9], uint64_t item_id);
size_t rec_proto_retransmit(uint8_t out[9], uint64_t item_id);
size_t rec_proto_begin(uint8_t out[REC_BEGIN_LEN], const rec_item_t *item);
size_t rec_proto_data(uint8_t *out, const rec_item_t *item, uint32_t byte_offset,
                      const void *content, size_t content_len);
size_t rec_proto_data_header(uint8_t *out, const rec_item_t *item,
                             uint32_t byte_offset, size_t content_len);
size_t rec_proto_end(uint8_t out[REC_END_LEN], uint64_t item_id);
size_t rec_proto_status(uint8_t out[REC_STATUS_LEN], uint8_t state,
                        uint8_t battery_percent, uint32_t pending_count);

/* Parse one complete control-characteristic value. Returns 0 on success. */
int rec_proto_parse_control(const uint8_t *buf, size_t len, rec_ctrl_t *out);

/* Largest DATA content payload for a negotiated ATT MTU. */
size_t rec_proto_max_data_content(uint16_t mtu);

/* Validation helpers used by tests and the transfer scheduler. */
int rec_proto_item_valid(const rec_item_t *item);
const char *rec_proto_op_name(uint8_t op);

/* Little-endian helpers shared by store and protocol code. */
void rec_put_u16(uint8_t *p, uint16_t v);
void rec_put_u32(uint8_t *p, uint32_t v);
void rec_put_u64(uint8_t *p, uint64_t v);
uint16_t rec_get_u16(const uint8_t *p);
uint32_t rec_get_u32(const uint8_t *p);
uint64_t rec_get_u64(const uint8_t *p);

#ifdef __cplusplus
}
#endif
