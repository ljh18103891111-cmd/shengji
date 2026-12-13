#include "rec_proto.h"
#include "rec_crc32.h"
#include <string.h>

uint32_t rec_proto_crc32(const void *data, size_t len)
{
    return rec_crc32(data, len);
}

void rec_put_u16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)(v >> 8);
}

void rec_put_u32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

void rec_put_u64(uint8_t *p, uint64_t v)
{
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)((v >> (8 * i)) & 0xFF);
}

uint16_t rec_get_u16(const uint8_t *p)
{
    return (uint16_t)(p[0] | ((uint16_t)p[1] << 8));
}

uint32_t rec_get_u32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

uint64_t rec_get_u64(const uint8_t *p)
{
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | p[i];
    return v;
}

size_t rec_proto_hello(uint8_t out[2], uint8_t version)
{
    out[0] = REC_OP_HELLO;
    out[1] = version;
    return 2;
}

size_t rec_proto_time_sync(uint8_t out[9], uint64_t utc_ms)
{
    out[0] = REC_OP_TIME_SYNC;
    rec_put_u64(out + 1, utc_ms);
    return 9;
}

size_t rec_proto_ack(uint8_t out[9], uint64_t item_id)
{
    out[0] = REC_OP_ACK;
    rec_put_u64(out + 1, item_id);
    return 9;
}

size_t rec_proto_retransmit(uint8_t out[9], uint64_t item_id)
{
    out[0] = REC_OP_RETRANSMIT;
    rec_put_u64(out + 1, item_id);
    return 9;
}

int rec_proto_item_valid(const rec_item_t *item)
{
    if (!item || item->item_id == 0 || item->session_id == 0) return 0;
    switch (item->type) {
    case REC_ITEM_AUDIO:
        return item->sample_count > 0 && item->content_length > 0 &&
               item->content_crc32 != 0;
    case REC_ITEM_MARKER:
    case REC_ITEM_SESSION_START:
    case REC_ITEM_SESSION_STOP:
        return item->sample_count == 0 && item->content_length == 0 &&
               item->content_crc32 == 0;
    case REC_ITEM_KNOWN_GAP:
        return item->sample_count > 0 && item->content_length == 0 &&
               item->content_crc32 == 0;
    default:
        return 0;
    }
}

size_t rec_proto_begin(uint8_t out[REC_BEGIN_LEN], const rec_item_t *item)
{
    out[0] = REC_OP_BEGIN;
    rec_put_u64(out + 1, item->item_id);
    rec_put_u64(out + 9, item->session_id);
    out[17] = item->type;
    rec_put_u64(out + 18, item->start_utc_ms);
    rec_put_u64(out + 26, item->sample_offset);
    rec_put_u32(out + 34, item->sample_count);
    rec_put_u32(out + 38, item->content_length);
    rec_put_u32(out + 42, item->content_crc32);
    return REC_BEGIN_LEN;
}

size_t rec_proto_data_header(uint8_t *out, const rec_item_t *item,
                             uint32_t byte_offset, size_t content_len)
{
    out[0] = REC_OP_DATA;
    rec_put_u64(out + 1, item->item_id);
    rec_put_u32(out + 9, byte_offset);
    return REC_DATA_HDR_LEN + content_len;
}

size_t rec_proto_data(uint8_t *out, const rec_item_t *item, uint32_t byte_offset,
                      const void *content, size_t content_len)
{
    size_t total = rec_proto_data_header(out, item, byte_offset, content_len);
    if (content_len) memcpy(out + REC_DATA_HDR_LEN, content, content_len);
    return total;
}

size_t rec_proto_end(uint8_t out[REC_END_LEN], uint64_t item_id)
{
    out[0] = REC_OP_END;
    rec_put_u64(out + 1, item_id);
    return REC_END_LEN;
}

size_t rec_proto_status(uint8_t out[REC_STATUS_LEN], uint8_t state,
                        uint8_t battery_percent, uint32_t pending_count)
{
    out[0] = REC_OP_STATUS;
    out[1] = state & 0x03;
    out[2] = battery_percent;
    rec_put_u32(out + 3, pending_count);
    return REC_STATUS_LEN;
}

int rec_proto_parse_control(const uint8_t *buf, size_t len, rec_ctrl_t *out)
{
    if (!buf || !out || len == 0) return -1;
    memset(out, 0, sizeof(*out));
    switch (buf[0]) {
    case REC_OP_HELLO:
        if (len != 2) return -1;
        out->kind = REC_CTRL_HELLO;
        out->version = buf[1];
        return 0;
    case REC_OP_TIME_SYNC:
        if (len != 9) return -1;
        out->kind = REC_CTRL_TIME_SYNC;
        out->value = rec_get_u64(buf + 1);
        return 0;
    case REC_OP_ACK:
        if (len != 9) return -1;
        out->kind = REC_CTRL_ACK;
        out->value = rec_get_u64(buf + 1);
        return 0;
    case REC_OP_RETRANSMIT:
        if (len != 9) return -1;
        out->kind = REC_CTRL_RETRANSMIT;
        out->value = rec_get_u64(buf + 1);
        return 0;
    default:
        out->kind = REC_CTRL_INVALID;
        return -1;
    }
}

size_t rec_proto_max_data_content(uint16_t mtu)
{
    if (mtu < REC_DATA_HDR_LEN + 3) return 0;
    return (size_t)mtu - 3 - REC_DATA_HDR_LEN;
}

const char *rec_proto_op_name(uint8_t op)
{
    switch (op) {
    case REC_OP_HELLO: return "HELLO";
    case REC_OP_TIME_SYNC: return "TIME_SYNC";
    case REC_OP_ACK: return "ACK";
    case REC_OP_RETRANSMIT: return "RETRANSMIT";
    case REC_OP_BEGIN: return "BEGIN";
    case REC_OP_DATA: return "DATA";
    case REC_OP_END: return "END";
    case REC_OP_STATUS: return "STATUS";
    default: return "UNKNOWN";
    }
}
