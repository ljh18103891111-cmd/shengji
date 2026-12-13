#include "rec_transfer.h"
#include "rec_store.h"
#include "rec_proto.h"
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define META_BYTES (256u * 1024u)
#define AUDIO_BYTES (352u * REC_AUDIO_SLOT_SIZE)

typedef struct {
    uint8_t meta[META_BYTES];
    uint8_t audio[AUDIO_BYTES];
} mem_t;

static mem_t *g_mem;

static int m_read(void *ctx, int region, uint32_t off, void *dst, uint32_t len)
{
    (void)ctx;
    uint8_t *p = region == REC_BD_META ? g_mem->meta : g_mem->audio;
    uint32_t size = region == REC_BD_META ? META_BYTES : AUDIO_BYTES;
    if (off > size || len > size - off) return -1;
    memcpy(dst, p + off, len);
    return 0;
}
static int m_write(void *ctx, int region, uint32_t off, const void *src, uint32_t len)
{
    (void)ctx;
    uint8_t *p = region == REC_BD_META ? g_mem->meta : g_mem->audio;
    uint32_t size = region == REC_BD_META ? META_BYTES : AUDIO_BYTES;
    if (off > size || len > size - off) return -1;
    for (uint32_t i = 0; i < len; i++)
        p[off + i] &= ((const uint8_t *)src)[i];
    return 0;
}
static int m_erase(void *ctx, int region, uint32_t off, uint32_t len)
{
    (void)ctx;
    uint8_t *p = region == REC_BD_META ? g_mem->meta : g_mem->audio;
    uint32_t size = region == REC_BD_META ? META_BYTES : AUDIO_BYTES;
    if (off > size || len > size - off || off % 4096 || len % 4096) return -1;
    memset(p + off, 0xFF, len);
    return 0;
}

static rec_blockdev_t bd(void)
{
    rec_blockdev_t b = {
        .ctx = g_mem,
        .meta_size = META_BYTES,
        .audio_size = AUDIO_BYTES,
        .read = m_read, .write = m_write, .erase = m_erase,
    };
    return b;
}

static void ev(rec_item_t *it, uint64_t id, uint64_t session, uint8_t type,
               uint64_t offset, uint32_t count)
{
    memset(it, 0, sizeof(*it));
    it->item_id = id;
    it->session_id = session;
    it->type = type;
    it->sample_offset = offset;
    it->sample_count = count;
}

static void make_audio(rec_item_t *it, uint64_t id, uint64_t session,
                       uint64_t offset, const uint8_t *content, uint32_t len)
{
    memset(it, 0, sizeof(*it));
    it->item_id = id;
    it->session_id = session;
    it->type = REC_ITEM_AUDIO;
    it->sample_offset = offset;
    it->sample_count = len / 2;
    if (!it->sample_count) it->sample_count = 1;
    it->content_length = len;
    it->content_crc32 = rec_proto_crc32(content, len);
}

typedef struct {
    const uint8_t *expect;
    uint32_t expect_len;
    uint32_t got;
    rec_item_t item;
    int have_begin;
    int saw_end;
    uint32_t last_offset;
    int crc_ok;
    uint8_t content[16384];
} phone_t;

static void phone_reset(phone_t *p)
{
    memset(p, 0, sizeof(*p));
}

static void phone_frame(phone_t *p, const rec_xfer_frame_t *f, const uint8_t *wire)
{
    if (f->kind == REC_XFER_BEGIN) {
        assert(wire[0] == 0x10);
        assert(!p->have_begin);
        p->have_begin = 1;
        p->saw_end = 0;
        p->got = 0;
        p->item = f->item;
        p->expect = p->item.type == REC_ITEM_AUDIO ? p->content : NULL;
        p->expect_len = p->item.content_length;
        p->crc_ok = 0;
    } else if (f->kind == REC_XFER_DATA) {
        assert(p->have_begin && !p->saw_end);
        assert(wire[0] == 0x11);
        assert(rec_get_u64(wire + 1) == f->item_id);
        uint32_t off = rec_get_u32(wire + 9);
        assert(off == p->got);
        uint32_t n = (uint32_t)f->len - 13;
        assert(n > 0);
        assert(p->got + n <= sizeof(p->content));
        memcpy(p->content + p->got, wire + 13, n);
        p->got += n;
    } else if (f->kind == REC_XFER_END) {
        assert(p->have_begin && !p->saw_end);
        assert(wire[0] == 0x12);
        assert(rec_get_u64(wire + 1) == f->item_id);
        assert(p->got == p->expect_len);
        uint32_t crc = rec_proto_crc32(p->content, p->got);
        assert(crc == p->item.content_crc32);
        p->crc_ok = 1;
        p->saw_end = 1;
    }
}

static int pump_one(rec_transfer_t *x, uint16_t mtu, phone_t *p, int ack_after_end,
                    int stop_after_data)
{
    uint8_t wire[REC_MAX_FRAME];
    rec_xfer_frame_t f;
    int data_frames = 0;
    for (int guard = 0; guard < 10000; guard++) {
        int rc = rec_transfer_next(x, wire, sizeof(wire), &f);
        assert(rc >= 0);
        if (rc == 0) return 0;
        assert(f.len <= mtu - 3);
        assert(f.len <= sizeof(wire));
        phone_frame(p, &f, wire);
        if (f.kind == REC_XFER_DATA) {
            data_frames++;
            if (stop_after_data > 0 && data_frames >= stop_after_data)
                return (int)f.item_id;
        }
        if (f.kind == REC_XFER_END) {
            uint64_t id = f.item_id;
            if (ack_after_end) assert(rec_transfer_on_ack(x, id) == 1);
            return (int)id;
        }
    }
    assert(0);
    return -1;
}

static void setup_items(rec_store_t *s, uint8_t *c1, uint32_t n1,
                        uint8_t *c2, uint32_t n2)
{
    rec_item_t it;
    ev(&it, 1, 100, REC_ITEM_SESSION_START, 0, 0);
    assert(rec_store_append(s, &it, NULL, 0) == 0);
    make_audio(&it, 2, 100, 0, c1, n1);
    assert(rec_store_append(s, &it, c1, n1) == 0);
    ev(&it, 3, 100, REC_ITEM_MARKER, 3200, 0);
    assert(rec_store_append(s, &it, NULL, 0) == 0);
    ev(&it, 4, 100, REC_ITEM_KNOWN_GAP, 4000, 320);
    assert(rec_store_append(s, &it, NULL, 0) == 0);
    make_audio(&it, 5, 100, 4320, c2, n2);
    assert(rec_store_append(s, &it, c2, n2) == 0);
    ev(&it, 6, 100, REC_ITEM_SESSION_STOP, 4320 + n2 / 2u, 0);
    assert(rec_store_append(s, &it, NULL, 0) == 0);
}

int main(void)
{
    g_mem = calloc(1, sizeof(mem_t));
    assert(g_mem);
    memset(g_mem, 0xFF, sizeof(*g_mem));
    rec_blockdev_t b = bd();
    rec_store_t *s = rec_store_create();
    assert(rec_store_format(s, &b) == 0);

    uint8_t c1[1000], c2[5000];
    for (unsigned i = 0; i < sizeof(c1); i++) c1[i] = (uint8_t)(i * 3 + 1);
    for (unsigned i = 0; i < sizeof(c2); i++) c2[i] = (uint8_t)(i * 7 + 9);
    setup_items(s, c1, sizeof(c1), c2, sizeof(c2));
    assert(rec_store_pending_count(s) == 6);

    /* ACK the SESSION_START, then disconnect after two DATA frames of item 2;
     * reconnect must restart item 2 at BEGIN/offset 0. */
    rec_transfer_t x;
    rec_transfer_init(&x, s);
    rec_transfer_set_mtu(&x, 64);
    phone_t phone;
    phone_reset(&phone);
    int id = pump_one(&x, 64, &phone, 1, 0);
    assert(id == 1);
    phone_reset(&phone);
    id = pump_one(&x, 64, &phone, 0, 2);
    assert(id == 2);
    assert(phone.got > 0 && phone.got < sizeof(c1));
    uint64_t cur = rec_transfer_current_id(&x);
    assert(cur == 2);
    rec_transfer_disconnected(&x);
    assert(rec_transfer_current_id(&x) == 0);
    assert(rec_store_find(s, 2, (rec_stored_item_t *)&(rec_stored_item_t){0}) == 0);

    /* Reconnect: same item must start again at offset 0. */
    phone_reset(&phone);
    uint8_t wire[REC_MAX_FRAME];
    rec_xfer_frame_t f;
    int rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 1 && f.kind == REC_XFER_BEGIN && f.item_id == 2);
    phone_frame(&phone, &f, wire);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 1 && f.kind == REC_XFER_DATA && f.byte_offset == 0);
    phone_frame(&phone, &f, wire);
    assert(phone.got == f.len - 13);

    /* Complete item 2 and ACK it; duplicate ACK must be a no-op. */
    while (1) {
        rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
        assert(rc >= 0);
        if (!rc) break;
        phone_frame(&phone, &f, wire);
        if (f.kind == REC_XFER_END) break;
    }
    assert(phone.saw_end && phone.crc_ok);
    assert(rec_transfer_on_ack(&x, 2) == 1);
    assert(rec_transfer_on_ack(&x, 2) == 0);
    assert(rec_store_find(s, 2, (rec_stored_item_t *)&(rec_stored_item_t){0}) == -ENOENT);

    /* ACK before END (phone already has the item). */
    phone_reset(&phone);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 1 && f.kind == REC_XFER_BEGIN && f.item_id == 3);
    phone_frame(&phone, &f, wire);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 1 && f.kind == REC_XFER_END);
    phone_frame(&phone, &f, wire);
    assert(rec_transfer_on_ack(&x, 3) == 1);
    assert(rec_transfer_on_ack(&x, 999999) == 0);

    /* RETRANSMIT restarts the current item at BEGIN. */
    phone_reset(&phone);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 1 && f.kind == REC_XFER_BEGIN && f.item_id == 4);
    phone_frame(&phone, &f, wire);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 1 && f.kind == REC_XFER_END);
    phone_frame(&phone, &f, wire);
    assert(rec_transfer_on_retransmit(&x, 4) == 0);
    phone_reset(&phone);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 1 && f.kind == REC_XFER_BEGIN && f.item_id == 4);
    phone_frame(&phone, &f, wire);
    assert(rec_transfer_on_retransmit(&x, 999999) == -ENOENT);

    /* Finish remaining items at MTU 517. */
    rec_transfer_set_mtu(&x, 517);
    pump_one(&x, 517, &phone, 0, 0);
    assert(phone.saw_end);
    assert(rec_transfer_on_ack(&x, 4) == 1);

    /* The device may send smaller notifications than the negotiated MTU. */
    phone_reset(&phone);
    do {
        rc = rec_transfer_next(&x, wire, 247 - 3, &f);
        assert(rc == 1 && f.len <= 247 - 3);
        phone_frame(&phone, &f, wire);
    } while (f.kind != REC_XFER_END);
    assert(phone.item.item_id == 5 && phone.saw_end && phone.crc_ok);
    assert(memcmp(phone.content, c2, sizeof(c2)) == 0);
    assert(rec_transfer_on_ack(&x, 5) == 1);

    phone_reset(&phone);
    pump_one(&x, 517, &phone, 0, 0);
    assert(phone.item.item_id == 6 && phone.saw_end);
    assert(rec_transfer_on_ack(&x, 6) == 1);

    assert(rec_store_pending_count(s) == 0);
    phone_reset(&phone);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 0);

    /* Reboot and reconnect: ACK markers are durable. */
    rec_store_destroy(s);
    s = rec_store_create();
    assert(rec_store_init(s, &b) == 0);
    assert(rec_store_pending_count(s) == 0);
    rec_transfer_init(&x, s);
    rec_transfer_set_mtu(&x, 247);
    rc = rec_transfer_next(&x, wire, sizeof(wire), &f);
    assert(rc == 0);

    rec_store_destroy(s);
    free(g_mem);
    printf("test_transfer: OK (fragmentation, disconnect restart, ACK before END, "
           "RETRANSMIT, duplicate ACK, reconnect)\n");
    return 0;
}
