#include "rec_proto.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static void expect_bytes(const uint8_t *a, const uint8_t *b, size_t n)
{
    if (memcmp(a, b, n) != 0) {
        for (size_t i = 0; i < n; i++) fprintf(stderr, "%02x ", a[i]);
        fprintf(stderr, "\n");
        assert(0);
    }
}


static void hex(const char *s, uint8_t *out, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        assert(sscanf(s + 2 * i, "%2x", &v) == 1);
        out[i] = (uint8_t)v;
    }
}

static void test_shared_v1_vectors(void)
{
    /* Exact bytes frozen in shared/tests/vectors.json (2026-11-24). */
    const uint64_t session = 0x1122334455667788ull;
    const uint64_t utc = 1795510800000ull;
    rec_item_t it;
    uint8_t b[REC_BEGIN_LEN], expect[REC_BEGIN_LEN];

    memset(&it, 0, sizeof(it));
    it.item_id = 100; it.session_id = session; it.type = REC_ITEM_SESSION_START;
    it.start_utc_ms = utc;
    rec_proto_begin(b, &it);
    hex("106400000000000000887766554433221103808ec80ca20100000000000000000000000000000000000000000000",
        expect, sizeof(expect));
    assert(memcmp(b, expect, sizeof(b)) == 0);

    it.item_id = 101; it.type = REC_ITEM_AUDIO; it.start_utc_ms = utc;
    it.sample_offset = 0; it.sample_count = 64000; it.content_length = 11684;
    it.content_crc32 = 0xFE7A4C9Du;
    rec_proto_begin(b, &it);
    hex("106500000000000000887766554433221101808ec80ca2010000000000000000000000fa0000a42d00009d4c7afe",
        expect, sizeof(expect));
    assert(memcmp(b, expect, sizeof(b)) == 0);

    /* DATA header from the shared MTU-247 first chunk. */
    uint8_t data[13], dexp[13];
    assert(rec_proto_data_header(data, &it, 0, 231) == 244);
    hex("11650000000000000000000000", dexp, sizeof(dexp));
    assert(memcmp(data, dexp, sizeof(data)) == 0);

    it.item_id = 105; it.type = REC_ITEM_KNOWN_GAP;
    it.start_utc_ms = utc + 11040; it.sample_offset = 176644; it.sample_count = 8000;
    it.content_length = 0; it.content_crc32 = 0;
    rec_proto_begin(b, &it);
    hex("106900000000000000887766554433221105a0b9c80ca201000004b2020000000000401f00000000000000000000",
        expect, sizeof(expect));
    assert(memcmp(b, expect, sizeof(b)) == 0);

    it.item_id = 106; it.type = REC_ITEM_SESSION_STOP;
    it.start_utc_ms = utc + 11540; it.sample_offset = 184644; it.sample_count = 0;
    rec_proto_begin(b, &it);
    uint8_t stop_expected[REC_BEGIN_LEN];
    hex("106a0000000000000088776655443322110494bbc80ca201000044d1020000000000000000000000000000000000",
        stop_expected, sizeof(stop_expected));
    assert(memcmp(b, stop_expected, sizeof(b)) == 0);

    uint8_t s[7], se[7];
    rec_proto_status(s, 1, 87, 7);
    hex("13015707000000", se, sizeof(se));
    assert(memcmp(s, se, sizeof(s)) == 0);

    uint8_t h[2], he[2];
    rec_proto_hello(h, 1);
    hex("0001", he, sizeof(he));
    assert(memcmp(h, he, sizeof(h)) == 0);

    uint8_t ts[9], tse[9];
    rec_proto_time_sync(ts, utc);
    hex("01808ec80ca2010000", tse, sizeof(tse));
    assert(memcmp(ts, tse, sizeof(ts)) == 0);

    uint8_t ack[9], acke[9], rx[9], rxe[9];
    rec_proto_ack(ack, 101);
    hex("026500000000000000", acke, sizeof(acke));
    assert(memcmp(ack, acke, sizeof(ack)) == 0);
    rec_proto_retransmit(rx, 102);
    hex("036600000000000000", rxe, sizeof(rxe));
    assert(memcmp(rx, rxe, sizeof(rx)) == 0);
    printf("  shared v1 vectors: exact BEGIN/DATA/END/STATUS match\n");
}

int main(void)
{
    /* zlib/IEEE CRC32 "123456789" */
    assert(rec_proto_crc32("123456789", 9) == 0xCBF43926u);
    assert(rec_proto_crc32("", 0) == 0);

    uint8_t b[64];
    assert(rec_proto_hello(b, REC_PROTO_VERSION) == 2);
    expect_bytes(b, (const uint8_t[]){0x00, 0x01}, 2);

    const uint64_t utc = 0x0000018BCFE5A3F0ull;
    uint8_t ts[9];
    assert(rec_proto_time_sync(ts, utc) == 9);
    expect_bytes(ts, (const uint8_t[]){0x01, 0xF0, 0xA3, 0xE5, 0xCF, 0x8B, 0x01, 0x00, 0x00}, 9);
    rec_ctrl_t ctl;
    assert(rec_proto_parse_control(ts, 9, &ctl) == 0);
    assert(ctl.kind == REC_CTRL_TIME_SYNC && ctl.value == utc);

    uint8_t ack[9], retx[9];
    rec_proto_ack(ack, 0x42);
    rec_proto_retransmit(retx, 0x42);
    expect_bytes(ack, (const uint8_t[]){0x02, 0x42, 0, 0, 0, 0, 0, 0, 0}, 9);
    expect_bytes(retx, (const uint8_t[]){0x03, 0x42, 0, 0, 0, 0, 0, 0, 0}, 9);

    rec_item_t item = {
        .item_id = 0x1122334455667788ull,
        .session_id = 0x99AABBCCDDEEFF00ull,
        .type = REC_ITEM_AUDIO,
        .start_utc_ms = 0x0102030405060708ull,
        .sample_offset = 0x0A0B0C0D0E0F1011ull,
        .sample_count = 64000,
        .content_length = 12345,
        .content_crc32 = 0xDEADBEEFu,
    };
    assert(rec_proto_item_valid(&item));
    uint8_t begin[REC_BEGIN_LEN];
    assert(rec_proto_begin(begin, &item) == REC_BEGIN_LEN);
    assert(begin[0] == 0x10);
    assert(rec_get_u64(begin + 1) == item.item_id);
    assert(rec_get_u64(begin + 9) == item.session_id);
    assert(begin[17] == REC_ITEM_AUDIO);
    assert(rec_get_u64(begin + 18) == item.start_utc_ms);
    assert(rec_get_u64(begin + 26) == item.sample_offset);
    assert(rec_get_u32(begin + 34) == 64000);
    assert(rec_get_u32(begin + 38) == 12345);
    assert(rec_get_u32(begin + 42) == 0xDEADBEEFu);

    assert(rec_proto_max_data_content(64) == 48);
    assert(rec_proto_max_data_content(247) == 231);
    assert(rec_proto_max_data_content(517) == 501);
    assert(rec_proto_max_data_content(15) == 0);

    uint8_t data[64];
    uint8_t payload[48];
    for (int i = 0; i < 48; i++) payload[i] = (uint8_t)i;
    size_t dn = rec_proto_data(data, &item, 0x01020304u, payload, 48);
    assert(dn == 61);
    assert(data[0] == 0x11);
    assert(rec_get_u64(data + 1) == item.item_id);
    assert(rec_get_u32(data + 9) == 0x01020304u);
    assert(memcmp(data + 13, payload, 48) == 0);
    assert(rec_proto_data_header(data, &item, 0x01020304u, 48) == 61);

    uint8_t end[REC_END_LEN];
    assert(rec_proto_end(end, item.item_id) == 9);
    assert(end[0] == 0x12 && rec_get_u64(end + 1) == item.item_id);

    uint8_t status[REC_STATUS_LEN];
    assert(rec_proto_status(status, REC_STATUS_RECORDING | REC_STATUS_STORAGE_ALERT,
                            88, 0x01020304u) == 7);
    assert(status[0] == 0x13 && status[1] == 0x03 && status[2] == 88);
    assert(rec_get_u32(status + 3) == 0x01020304u);

    /* Event validation: events have no content and zero count/CRC. */
    rec_item_t ev = {.item_id = 1, .session_id = 1, .type = REC_ITEM_SESSION_START};
    assert(rec_proto_item_valid(&ev));
    ev.content_crc32 = 1;
    assert(!rec_proto_item_valid(&ev));
    rec_item_t gap = {.item_id = 2, .session_id = 1, .type = REC_ITEM_KNOWN_GAP,
                      .sample_count = 320};
    assert(rec_proto_item_valid(&gap));
    gap.content_length = 1;
    assert(!rec_proto_item_valid(&gap));

    rec_ctrl_t bad;
    const uint8_t bad_hello[] = {0x00};
    assert(rec_proto_parse_control(bad_hello, 1, &bad) != 0);
    const uint8_t unknown[] = {0x77, 0, 0};
    assert(rec_proto_parse_control(unknown, 3, &bad) != 0);

    test_shared_v1_vectors();
    printf("test_proto: OK\n");
    return 0;
}
