#include "rec_store.h"
#include "rec_crc32.h"
#include "rec_proto.h"
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define META_BYTES (256u * 1024u)
#define AUDIO_SLOTS 352u
#define AUDIO_BYTES (AUDIO_SLOTS * REC_AUDIO_SLOT_SIZE)

typedef struct {
    uint8_t *meta;
    uint8_t *audio;
    uint32_t meta_size, audio_size;
    long ops;
    long mutations;
    long fail_at;
    long fail_mut_at;
    int fail_mode;      /* 0 = before op, 1 = partial then fail */
    int failed;
    int nor_errors;
} hbd_t;

static uint8_t *region_mem(hbd_t *b, int region, uint32_t *size)
{
    if (region == REC_BD_META) { *size = b->meta_size; return b->meta; }
    if (region == REC_BD_AUDIO) { *size = b->audio_size; return b->audio; }
    return NULL;
}

static int op_should_fail(hbd_t *b, int *partial)
{
    int fail = 0;
    if (!b->failed && b->fail_at >= 0 && b->fail_at == b->ops - 1) fail = 1;
    if (!b->failed && b->fail_mut_at >= 0 &&
        b->fail_mut_at == b->mutations - 1) fail = 2;
    if (fail && b->fail_mode == 1) *partial = 1;
    if (fail) b->failed = 1;
    return fail;
}

static int hb_read(void *ctx, int region, uint32_t off, void *dst, uint32_t len)
{
    hbd_t *b = ctx;
    uint32_t size = 0;
    uint8_t *mem = region_mem(b, region, &size);
    if (!mem || off > size || len > size - off) return -1;
    b->ops++;
    int partial = 0;
    if (op_should_fail(b, &partial)) return -1;
    memcpy(dst, mem + off, len);
    return 0;
}

static int hb_write(void *ctx, int region, uint32_t off, const void *src, uint32_t len)
{
    hbd_t *b = ctx;
    uint32_t size = 0;
    uint8_t *mem = region_mem(b, region, &size);
    if (!mem || off > size || len > size - off) return -1;
    b->ops++;
    b->mutations++;
    int partial = 0;
    int fail = op_should_fail(b, &partial);
    uint32_t n = fail ? (partial ? (len > 1 ? len / 2 : 0) : 0) : len;
    for (uint32_t i = 0; i < n; i++) {
        uint8_t old = mem[off + i];
        uint8_t val = ((const uint8_t *)src)[i];
        if (~old & val) b->nor_errors++;
        mem[off + i] = old & val;
    }
    return fail ? -1 : 0;
}

static int hb_erase(void *ctx, int region, uint32_t off, uint32_t len)
{
    hbd_t *b = ctx;
    uint32_t size = 0;
    uint8_t *mem = region_mem(b, region, &size);
    if (!mem || len % REC_BLOCK_SIZE || off % REC_BLOCK_SIZE ||
        off > size || len > size - off) return -1;
    b->ops++;
    b->mutations++;
    int partial = 0;
    int fail = op_should_fail(b, &partial);
    uint32_t n = fail ? (partial ? len / 2 : 0) : len;
    memset(mem + off, 0xFF, n);
    return fail ? -1 : 0;
}

static hbd_t *hbd_create(void)
{
    hbd_t *b = calloc(1, sizeof(*b));
    b->meta_size = META_BYTES;
    b->audio_size = AUDIO_BYTES;
    b->meta = malloc(META_BYTES);
    b->audio = malloc(AUDIO_BYTES);
    memset(b->meta, 0xFF, META_BYTES);
    memset(b->audio, 0xFF, AUDIO_BYTES);
    b->fail_at = -1;
    b->fail_mut_at = -1;
    return b;
}

static void hbd_destroy(hbd_t *b)
{
    free(b->meta);
    free(b->audio);
    free(b);
}

static rec_blockdev_t hbd_bd(hbd_t *b)
{
    rec_blockdev_t bd = {
        .ctx = b,
        .meta_size = b->meta_size,
        .audio_size = b->audio_size,
        .read = hb_read,
        .write = hb_write,
        .erase = hb_erase,
    };
    return bd;
}

static rec_store_t *new_store(hbd_t *b, int format)
{
    rec_blockdev_t bd = hbd_bd(b);
    rec_store_t *s = rec_store_create();
    assert(s);
    int rc = format ? rec_store_format(s, &bd) : rec_store_init(s, &bd);
    if (rc != 0) fprintf(stderr, "new_store rc=%d format=%d ops=%ld mut=%ld failed=%d nor=%d\n", rc, format, b->ops, b->mutations, b->failed, b->nor_errors);
    assert(rc == 0);
    return s;
}

static void ev(rec_item_t *it, uint64_t id, uint64_t session, uint8_t type,
               uint64_t sample_offset, uint32_t sample_count)
{
    memset(it, 0, sizeof(*it));
    it->item_id = id;
    it->session_id = session;
    it->type = type;
    it->sample_offset = sample_offset;
    it->sample_count = sample_count;
}

static void make_audio(rec_item_t *it, uint64_t id, uint64_t session,
                       uint64_t sample_offset, const void *content, uint32_t len)
{
    memset(it, 0, sizeof(*it));
    it->item_id = id;
    it->session_id = session;
    it->type = REC_ITEM_AUDIO;
    it->sample_offset = sample_offset;
    it->sample_count = len / 2u;   /* arbitrary positive sample count for tests */
    if (it->sample_count == 0) it->sample_count = 1;
    it->content_length = len;
    it->content_crc32 = rec_proto_crc32(content, len);
}

static void fill(uint8_t *p, uint32_t n, uint8_t seed)
{
    for (uint32_t i = 0; i < n; i++) p[i] = (uint8_t)(seed + i * 31u);
}

static void assert_content(rec_store_t *s, const rec_stored_item_t *item,
                           const uint8_t *expect)
{
    uint8_t buf[20000];
    assert(item->content_len <= sizeof(buf));
    assert(rec_store_read_content(s, item, 0, buf, item->content_len) == 0);
    assert(memcmp(buf, expect, item->content_len) == 0);
}

static void test_basic_reconnect_ack(void)
{
    hbd_t *b = hbd_create();
    rec_store_t *s = new_store(b, 1);
    assert(rec_store_pending_count(s) == 0);
    assert(rec_store_audio_slot_count(s) == AUDIO_SLOTS);

    rec_item_t start, audio, mark, gap, stop;
    ev(&start, 10, 1, REC_ITEM_SESSION_START, 0, 0);
    uint8_t content[1000];
    fill(content, sizeof(content), 7);
    make_audio(&audio, 11, 1, 0, content, sizeof(content));
    ev(&mark, 12, 1, REC_ITEM_MARKER, 800, 0);
    ev(&gap, 13, 1, REC_ITEM_KNOWN_GAP, 1600, 320);
    ev(&stop, 14, 1, REC_ITEM_SESSION_STOP, 2000, 0);

    assert(rec_store_append(s, &start, NULL, 0) == 0);
    assert(rec_store_append(s, &audio, content, sizeof(content)) == 0);
    assert(rec_store_append(s, &mark, NULL, 0) == 0);
    assert(rec_store_append(s, &gap, NULL, 0) == 0);
    assert(rec_store_append(s, &stop, NULL, 0) == 0);
    assert(rec_store_pending_count(s) == 5);
    rec_store_destroy(s);

    s = new_store(b, 0);
    assert(rec_store_pending_count(s) == 5);

    rec_stored_item_t it;
    assert(rec_store_next_pending(s, &it) == 0 && it.item.item_id == 10);

    assert(rec_store_ack(s, 11) == 1);
    assert(rec_store_ack(s, 11) == 0);  /* duplicate ACK */
    assert(rec_store_pending_count(s) == 4);
    assert(rec_store_find(s, 11, &it) == -ENOENT);
    assert(rec_store_find(s, 10, &it) == 0);
    rec_store_destroy(s);

    /* Power cycle after ACK: ACK marker must persist, and item 11 stays gone. */
    s = new_store(b, 0);
    assert(rec_store_pending_count(s) == 4);
    assert(rec_store_find(s, 11, &it) == -ENOENT);
    assert(rec_store_next_pending(s, &it) == 0 && it.item.item_id == 10);
    assert(rec_store_ack(s, 10) == 1);
    assert(rec_store_ack(s, 13) == 1);
    assert(rec_store_ack(s, 12) == 1);
    assert(rec_store_ack(s, 14) == 1);
    assert(rec_store_pending_count(s) == 0);
    assert(rec_store_ack(s, 14) == 0);
    rec_store_destroy(s);

    s = new_store(b, 0);
    assert(rec_store_pending_count(s) == 0);
    assert(rec_store_next_pending(s, &it) == -ENOENT);
    rec_store_destroy(s);
    assert(b->nor_errors == 0);
    hbd_destroy(b);
    printf("  basic reconnect/duplicate ACK: OK\n");
}

static void test_power_cut_append(void)
{
    hbd_t *b0 = hbd_create();
    rec_store_t *s = new_store(b0, 1);
    rec_item_t start;
    ev(&start, 100, 7, REC_ITEM_SESSION_START, 0, 0);
    assert(rec_store_append(s, &start, NULL, 0) == 0);
    rec_store_destroy(s);

    /* Snapshot after the SESSION_START item. */
    uint8_t *meta_snap = malloc(META_BYTES);
    uint8_t *audio_snap = malloc(AUDIO_BYTES);
    memcpy(meta_snap, b0->meta, META_BYTES);
    memcpy(audio_snap, b0->audio, AUDIO_BYTES);
    long base_ops = b0->ops, base_mut = b0->mutations;

    uint8_t content[1200];
    fill(content, sizeof(content), 33);
    rec_item_t audio;
    make_audio(&audio, 101, 7, 0, content, sizeof(content));

    for (int mode = 0; mode < 2; mode++) {
        for (long k = 0; k < 40; k++) {
            memcpy(b0->meta, meta_snap, META_BYTES);
            memcpy(b0->audio, audio_snap, AUDIO_BYTES);
            b0->failed = 0;
            b0->nor_errors = 0;
            b0->fail_mode = mode;
            b0->fail_at = -1;
            b0->fail_mut_at = -1;
            s = new_store(b0, 0);
            b0->ops = 0;
            b0->mutations = 0;
            if (mode == 0) b0->fail_at = k;
            else b0->fail_mut_at = k;

            int rc = rec_store_append(s, &audio, content, sizeof(content));
            b0->fail_at = -1;
            b0->fail_mut_at = -1;
            b0->failed = 0;
            rec_store_destroy(s);

            s = new_store(b0, 0);
            uint32_t pending = rec_store_pending_count(s);
            assert(pending == 1 || pending == 2);
            rec_stored_item_t it;
            if (rec_store_find(s, 101, &it) == 0) {
                assert(pending == 2);
                assert(it.content_len == sizeof(content));
                assert_content(s, &it, content);
                assert(rc == 0);
            } else {
                assert(pending == 1);
            }
            rec_store_destroy(s);
        }
    }
    (void)base_ops; (void)base_mut;
    assert(b0->nor_errors == 0);
    free(meta_snap);
    free(audio_snap);
    hbd_destroy(b0);
    printf("  power-cut append (all offsets, full + partial writes): OK\n");
}

static void test_power_cut_ack(void)
{
    hbd_t *b = hbd_create();
    rec_store_t *s = new_store(b, 1);
    rec_item_t start, audio;
    ev(&start, 200, 8, REC_ITEM_SESSION_START, 0, 0);
    uint8_t content[777];
    fill(content, sizeof(content), 9);
    make_audio(&audio, 201, 8, 0, content, sizeof(content));
    assert(rec_store_append(s, &start, NULL, 0) == 0);
    assert(rec_store_append(s, &audio, content, sizeof(content)) == 0);
    rec_store_destroy(s);

    uint8_t *meta_snap = malloc(META_BYTES);
    uint8_t *audio_snap = malloc(AUDIO_BYTES);
    memcpy(meta_snap, b->meta, META_BYTES);
    memcpy(audio_snap, b->audio, AUDIO_BYTES);

    for (int mode = 0; mode < 2; mode++) {
        for (long k = 0; k < 3; k++) {
            memcpy(b->meta, meta_snap, META_BYTES);
            memcpy(b->audio, audio_snap, AUDIO_BYTES);
            b->failed = 0;
            b->nor_errors = 0;
            b->fail_mode = mode;
            b->fail_at = -1;
            b->fail_mut_at = -1;
            s = new_store(b, 0);
            b->ops = 0;
            b->mutations = 0;
            if (mode == 0) b->fail_at = k;
            else b->fail_mut_at = k;
            int rc = rec_store_ack(s, 201);
            b->fail_at = -1;
            b->fail_mut_at = -1;
            b->failed = 0;
            rec_store_destroy(s);

            s = new_store(b, 0);
            rec_stored_item_t it;
            int still = rec_store_find(s, 201, &it) == 0;
            if (rc < 0) {
                /* A cut during the marker write leaves either a pending item
                 * (recoverable) or a valid ACK marker; never a lost unacked
                 * item. The in-RAM count must match the marker state. */
                assert(still || rec_store_pending_count(s) == 1);
            }
            b->fail_at = -1;
            b->fail_mut_at = -1;
            b->failed = 0;
            int rc2 = rec_store_ack(s, 201);
            assert(rc2 >= 0);
            assert(rec_store_find(s, 201, &it) == -ENOENT);
            assert(rec_store_ack(s, 201) == 0);
            rec_store_destroy(s);
        }
    }
    assert(b->nor_errors == 0);
    free(meta_snap);
    free(audio_snap);
    hbd_destroy(b);
    printf("  power-cut ACK (idempotent recovery): OK\n");
}

static void test_cache_full_and_reclaim(void)
{
    hbd_t *b = hbd_create();
    rec_store_t *s = new_store(b, 1);
    uint8_t content[64];
    fill(content, sizeof(content), 2);
    uint64_t id = 1000;
    rec_item_t it;
    make_audio(&it, id, 9, 0, content, sizeof(content));
    while (rec_store_append(s, &it, content, sizeof(content)) == 0) {
        id++;
        make_audio(&it, id, 9, (id - 1000) * 64000, content, sizeof(content));
    }
    assert(rec_store_pending_count(s) == AUDIO_SLOTS);
    assert(rec_store_free_audio_slots(s) == 0);

    /* Free five slots and append again. */
    for (uint64_t a = 1000; a < 1005; a++) assert(rec_store_ack(s, a) == 1);
    assert(rec_store_free_audio_slots(s) == 5);
    for (int i = 0; i < 5; i++) {
        make_audio(&it, id, 9, 0, content, sizeof(content));
        assert(rec_store_append(s, &it, content, sizeof(content)) == 0);
        id++;
    }
    assert(rec_store_free_audio_slots(s) == 0);
    assert(rec_store_append(s, &it, content, sizeof(content)) == -ENOSPC);
    rec_store_destroy(s);

    /* Reboot with the cache nearly full; counts must match. */
    s = new_store(b, 0);
    assert(rec_store_pending_count(s) == AUDIO_SLOTS);
    rec_stored_item_t st;
    assert(rec_store_next_pending(s, &st) == 0 && st.item.item_id == 1005);
    rec_store_destroy(s);
    assert(b->nor_errors == 0);
    hbd_destroy(b);
    printf("  cache full + ACK reclaim: OK\n");
}

static void test_meta_full_events(void)
{
    hbd_t *b = hbd_create();
    rec_store_t *s = new_store(b, 1);
    rec_item_t it;
    uint64_t id = 1;
    ev(&it, id, 12, REC_ITEM_MARKER, 0, 0);
    while (rec_store_append(s, &it, NULL, 0) == 0) {
        id++;
        ev(&it, id, 12, REC_ITEM_MARKER, id * 320, 0);
    }
    assert(rec_store_pending_count(s) == 2048);
    assert(rec_store_free_meta_slots(s) == 0);

    for (uint64_t a = 1; a <= 32; a++) assert(rec_store_ack(s, a) == 1);
    assert(rec_store_free_meta_slots(s) >= 32);
    ev(&it, id, 12, REC_ITEM_MARKER, 0, 0);
    assert(rec_store_append(s, &it, NULL, 0) == 0);
    rec_store_destroy(s);

    s = new_store(b, 0);
    assert(rec_store_pending_count(s) == 2017);
    rec_store_destroy(s);
    assert(b->nor_errors == 0);
    hbd_destroy(b);
    printf("  meta full + sector reclaim: OK\n");
}

static void test_reboot_erases_dirty_slot(void)
{
    hbd_t *b = hbd_create();
    rec_store_t *s = new_store(b, 1);
    uint8_t content[1024];
    memset(content, 0xFF, sizeof(content));   /* would fool a first-byte erase check */
    rec_item_t a;
    make_audio(&a, 700, 21, 0, content, sizeof(content));
    assert(rec_store_append(s, &a, content, sizeof(content)) == 0);
    assert(rec_store_ack(s, 700) == 1);
    rec_store_destroy(s);

    s = new_store(b, 0);
    uint8_t next[2048];
    fill(next, sizeof(next), 77);
    rec_item_t c;
    make_audio(&c, 701, 21, 64000, next, sizeof(next));
    b->nor_errors = 0;
    assert(rec_store_append(s, &c, next, sizeof(next)) == 0);
    assert(b->nor_errors == 0);
    rec_stored_item_t it;
    assert(rec_store_find(s, 701, &it) == 0);
    assert_content(s, &it, next);
    rec_store_destroy(s);
    hbd_destroy(b);
    printf("  dirty audio slot erased before reuse: OK\n");
}

static void test_session_end_scan(void)
{
    hbd_t *b = hbd_create();
    rec_store_t *s = new_store(b, 1);
    rec_item_t start, audio, gap, marker;
    ev(&start, 1, 55, REC_ITEM_SESSION_START, 0, 0);
    uint8_t c[320];
    fill(c, sizeof(c), 3);
    make_audio(&audio, 2, 55, 0, c, sizeof(c));  /* sample_count=160 */
    ev(&gap, 3, 55, REC_ITEM_KNOWN_GAP, 160, 320);
    ev(&marker, 4, 55, REC_ITEM_MARKER, 999, 0);
    assert(rec_store_append(s, &start, NULL, 0) == 0);
    assert(rec_store_append(s, &audio, c, sizeof(c)) == 0);
    assert(rec_store_append(s, &gap, NULL, 0) == 0);
    assert(rec_store_append(s, &marker, NULL, 0) == 0);
    uint64_t end = 0;
    assert(rec_store_session_end(s, 55, &end) == 0);
    assert(end == 480);
    assert(rec_store_session_end(s, 56, &end) == 0 && end == 0);
    uint64_t mi = 0, ms = 0;
    assert(rec_store_max_ids(s, &mi, &ms) == 0);
    assert(mi == 4 && ms == 55);
    rec_store_destroy(s);
    hbd_destroy(b);
    printf("  session end scan: OK\n");
}

static void test_corrupt_content(void)
{
    hbd_t *b = hbd_create();
    rec_store_t *s = new_store(b, 1);
    rec_item_t audio;
    uint8_t content[512];
    fill(content, sizeof(content), 5);
    make_audio(&audio, 300, 13, 0, content, sizeof(content));
    assert(rec_store_append(s, &audio, content, sizeof(content)) == 0);
    rec_stored_item_t it;
    assert(rec_store_find(s, 300, &it) == 0);
    b->audio[(uint32_t)it.audio_slot * REC_AUDIO_SLOT_SIZE + 3] ^= 0xFF;
    rec_store_destroy(s);

    s = new_store(b, 0);
    assert(rec_store_pending_count(s) == 0);
    assert(rec_store_corrupt_count(s) == 1);
    assert(rec_store_find(s, 300, &it) == -ENOENT);
    assert(rec_store_audio_slot_count(s) == AUDIO_SLOTS);
    rec_store_destroy(s);
    printf("  corrupted published content is voided and counted: OK\n");
    hbd_destroy(b);
}

static void test_legacy_v1_rejected(void)
{
    hbd_t *b = hbd_create();
    /* Craft a valid v1 (16 KiB) metadata base record in slot 0. */
    uint8_t v1[REC_META_BASE_SIZE];
    memset(v1, 0, sizeof(v1));
    rec_put_u32(v1 + 0, 0x4D544952u); /* "RITM" */
    rec_put_u16(v1 + 4, 1u);          /* v1 */
    v1[6] = REC_ITEM_SESSION_START;
    rec_put_u64(v1 + 8, 42);
    rec_put_u64(v1 + 16, 7);
    rec_put_u16(v1 + 52, 0xFFFFu);
    rec_put_u16(v1 + 54, 0u);         /* v1 reserved=0 */
    rec_put_u32(v1 + 56, rec_crc32(v1, 56));
    memcpy(b->meta, v1, sizeof(v1));

    rec_store_t *s = new_store(b, 0);
    assert(rec_store_pending_count(s) == 0);
    assert(rec_store_legacy_count(s) == 1);
    rec_stored_item_t it;
    assert(rec_store_find(s, 42, &it) == -ENOENT);
    rec_store_destroy(s);

    /* Formatting clears legacy records cleanly. */
    s = new_store(b, 1);
    assert(rec_store_legacy_count(s) == 0);
    assert(rec_store_pending_count(s) == 0);
    assert(rec_store_audio_slot_count(s) == AUDIO_SLOTS);
    rec_store_destroy(s);
    hbd_destroy(b);
    printf("  legacy v1 metadata rejected and flagged for upgrade format: OK\n");
}

int main(void)
{
    printf("test_store:\n");
    test_basic_reconnect_ack();
    test_power_cut_append();
    test_power_cut_ack();
    test_cache_full_and_reclaim();
    test_meta_full_events();
    test_corrupt_content();
    test_reboot_erases_dirty_slot();
    test_session_end_scan();
    test_legacy_v1_rejected();
    printf("test_store: OK\n");
    return 0;
}
