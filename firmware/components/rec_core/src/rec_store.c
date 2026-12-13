#include "rec_store.h"
#include "rec_crc32.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>

#define BASE_MAGIC 0x4D544952u   /* "RITM" */
#define MARK_MAGIC 0x4B52414Du   /* "MARK" */
#define META_VERSION REC_STORE_FORMAT_VERSION
#define MARK_ACK 1u
#define MARK_VOID 2u

#define AUDIO_FREE_DIRTY 0u
#define AUDIO_FREE_ERASED 1u
#define AUDIO_LIVE 2u
#define AUDIO_WRITING 3u

#define SLOTS_PER_SECTOR (REC_BLOCK_SIZE / REC_META_SLOT_SIZE)
#define NO_AUDIO_SLOT 0xFFFFu

static void put16(uint8_t *p, uint16_t v) { rec_put_u16(p, v); }
static void put32(uint8_t *p, uint32_t v) { rec_put_u32(p, v); }

int rec_store_encode_base(const rec_item_t *item, uint16_t audio_slot,
                          uint8_t out[REC_META_BASE_SIZE])
{
    if (!item || !out) return -EINVAL;
    memset(out, 0, REC_META_BASE_SIZE);
    put32(out + 0, BASE_MAGIC);
    put16(out + 4, META_VERSION);
    out[6] = item->type;
    out[7] = 0;
    rec_put_u64(out + 8, item->item_id);
    rec_put_u64(out + 16, item->session_id);
    rec_put_u64(out + 24, item->start_utc_ms);
    rec_put_u64(out + 32, item->sample_offset);
    put32(out + 40, item->sample_count);
    put32(out + 44, item->content_length);
    put32(out + 48, item->content_crc32);
    put16(out + 52, audio_slot);
    put16(out + 54, (uint16_t)REC_AUDIO_SLOT_SIZE);
    put32(out + 56, rec_crc32(out, 56));
    put32(out + 60, 0);
    return 0;
}

int rec_store_decode_base(const uint8_t in[REC_META_BASE_SIZE],
                          rec_item_t *item, uint16_t *audio_slot)
{
    if (!in || !item || !audio_slot) return -EINVAL;
    if (rec_get_u32(in + 0) != BASE_MAGIC) return -EINVAL;
    if (rec_get_u16(in + 4) != META_VERSION) return -EINVAL;
    if (rec_get_u16(in + 54) != (uint16_t)REC_AUDIO_SLOT_SIZE) return -EINVAL;
    if (rec_get_u32(in + 56) != rec_crc32(in, 56)) return -EINVAL;
    memset(item, 0, sizeof(*item));
    item->type = in[6];
    item->item_id = rec_get_u64(in + 8);
    item->session_id = rec_get_u64(in + 16);
    item->start_utc_ms = rec_get_u64(in + 24);
    item->sample_offset = rec_get_u64(in + 32);
    item->sample_count = rec_get_u32(in + 40);
    item->content_length = rec_get_u32(in + 44);
    item->content_crc32 = rec_get_u32(in + 48);
    *audio_slot = rec_get_u16(in + 52);
    if (!rec_proto_item_valid(item)) return -EINVAL;
    return 0;
}

int rec_store_encode_marker(uint8_t kind, uint64_t item_id,
                            uint8_t out[REC_META_BASE_SIZE])
{
    if (!out || (kind != MARK_ACK && kind != MARK_VOID)) return -EINVAL;
    memset(out, 0, REC_META_BASE_SIZE);
    put32(out + 0, MARK_MAGIC);
    put16(out + 4, META_VERSION);
    out[6] = kind;
    out[7] = 0;
    rec_put_u64(out + 8, item_id);
    put32(out + 16, rec_crc32(out, 16));
    return 0;
}

int rec_store_decode_marker(const uint8_t in[REC_META_BASE_SIZE],
                            uint8_t *kind, uint64_t *item_id)
{
    if (!in || !kind || !item_id) return -EINVAL;
    if (rec_get_u32(in + 0) != MARK_MAGIC) return -EINVAL;
    if (rec_get_u16(in + 4) != META_VERSION) return -EINVAL;
    if (rec_get_u32(in + 16) != rec_crc32(in, 16)) return -EINVAL;
    uint8_t k = in[6];
    if (k != MARK_ACK && k != MARK_VOID) return -EINVAL;
    *kind = k;
    *item_id = rec_get_u64(in + 8);
    return 0;
}

rec_store_t *rec_store_create(void)
{
    return (rec_store_t *)calloc(1, sizeof(rec_store_t));
}

void rec_store_destroy(rec_store_t *s)
{
    free(s);
}

static int slot_read(rec_store_t *s, uint16_t slot, uint8_t out[REC_META_SLOT_SIZE])
{
    uint32_t off = (uint32_t)slot * REC_META_SLOT_SIZE;
    return s->bd.read(s->bd.ctx, REC_BD_META, off, out, REC_META_SLOT_SIZE);
}

static int slot_base_write(rec_store_t *s, uint16_t slot,
                           const uint8_t base[REC_META_BASE_SIZE])
{
    uint32_t off = (uint32_t)slot * REC_META_SLOT_SIZE;
    return s->bd.write(s->bd.ctx, REC_BD_META, off, base, REC_META_BASE_SIZE);
}

static int slot_marker_write(rec_store_t *s, uint16_t slot,
                             const uint8_t mark[REC_META_BASE_SIZE])
{
    uint32_t off = (uint32_t)slot * REC_META_SLOT_SIZE + REC_META_BASE_SIZE;
    return s->bd.write(s->bd.ctx, REC_BD_META, off, mark, REC_META_BASE_SIZE);
}

static int all_ff(const uint8_t *p, size_t len)
{
    for (size_t i = 0; i < len; i++)
        if (p[i] != 0xFF) return 0;
    return 1;
}

static int counted_get(const rec_store_t *s, uint16_t slot)
{
    return (s->ack_counted[slot >> 3] >> (slot & 7)) & 1;
}

static void counted_set(rec_store_t *s, uint16_t slot, int value)
{
    if (value) s->ack_counted[slot >> 3] |= (uint8_t)(1u << (slot & 7));
    else s->ack_counted[slot >> 3] &= (uint8_t)~(1u << (slot & 7));
}

static uint16_t sector_of_slot(uint16_t slot)
{
    return (uint16_t)(slot / SLOTS_PER_SECTOR);
}

static uint16_t first_slot_of_sector(uint16_t sector)
{
    return (uint16_t)(sector * SLOTS_PER_SECTOR);
}

static void rescan_audio_free(rec_store_t *s)
{
    s->audio_free_erased = 0;
    s->audio_free_dirty = 0;
    for (uint16_t i = 0; i < s->audio_slots; i++) {
        if (s->audio_state[i] == AUDIO_FREE_ERASED) s->audio_free_erased++;
        else if (s->audio_state[i] == AUDIO_FREE_DIRTY) s->audio_free_dirty++;
    }
}

int rec_store_format(rec_store_t *s, const rec_blockdev_t *bd)
{
    if (!s || !bd || !bd->read || !bd->write || !bd->erase) return -EINVAL;
    if (bd->meta_size == 0 || bd->audio_size == 0) return -EINVAL;
    if (bd->meta_size % REC_META_SLOT_SIZE || bd->audio_size % REC_AUDIO_SLOT_SIZE)
        return -EINVAL;
    memset(s, 0, sizeof(*s));
    s->bd = *bd;
    s->meta_slots = (uint16_t)(bd->meta_size / REC_META_SLOT_SIZE);
    s->audio_slots = (uint16_t)(bd->audio_size / REC_AUDIO_SLOT_SIZE);
    s->meta_sectors = (uint16_t)(bd->meta_size / REC_BLOCK_SIZE);
    if (s->meta_slots > REC_MAX_META_SLOTS ||
        s->audio_slots > REC_MAX_AUDIO_SLOTS ||
        s->meta_sectors > REC_MAX_META_SECTORS)
        return -E2BIG;

    const uint32_t chunk = 65536;
    for (uint32_t off = 0; off < bd->meta_size; off += chunk) {
        uint32_t n = bd->meta_size - off < chunk ? bd->meta_size - off : chunk;
        int rc = bd->erase(bd->ctx, REC_BD_META, off, n);
        if (rc) return rc;
    }
    for (uint32_t off = 0; off < bd->audio_size; off += chunk) {
        uint32_t n = bd->audio_size - off < chunk ? bd->audio_size - off : chunk;
        int rc = bd->erase(bd->ctx, REC_BD_AUDIO, off, n);
        if (rc) return rc;
    }
    for (uint16_t i = 0; i < s->audio_slots; i++)
        s->audio_state[i] = AUDIO_FREE_ERASED;
    s->pending_count = 0;
    s->corrupt_count = 0;
    s->meta_alloc_sector = 0;
    s->scanning = 0;
    rescan_audio_free(s);
    return 0;
}

static int audio_content_ok(rec_store_t *s, const rec_item_t *item,
                            uint16_t audio_slot)
{
    if (item->type != REC_ITEM_AUDIO) return 1;
    if (audio_slot >= s->audio_slots) return 0;
    if (item->content_length == 0 ||
        item->content_length > REC_AUDIO_SLOT_SIZE)
        return 0;
    uint32_t crc = 0;
    uint8_t buf[1024];
    uint32_t left = item->content_length;
    uint32_t off = 0;
    while (left) {
        uint32_t n = left < sizeof(buf) ? left : sizeof(buf);
        int rc = s->bd.read(s->bd.ctx, REC_BD_AUDIO,
                            (uint32_t)audio_slot * REC_AUDIO_SLOT_SIZE + off,
                            buf, n);
        if (rc) return 0;
        crc = rec_crc32_update(crc, buf, n);
        off += n;
        left -= n;
    }
    return crc == item->content_crc32;
}

static void sector_add_used(rec_store_t *s, uint16_t slot)
{
    uint16_t sec = sector_of_slot(slot);
    if (s->sector_used_mem[sec] < 255) s->sector_used_mem[sec]++;
}

static int write_void_marker(rec_store_t *s, uint16_t slot, uint64_t item_id)
{
    uint8_t mark[REC_META_BASE_SIZE];
    if (rec_store_encode_marker(MARK_VOID, item_id, mark)) return -EINVAL;
    return slot_marker_write(s, slot, mark);
}

int rec_store_init(rec_store_t *s, const rec_blockdev_t *bd)
{
    if (!s || !bd || !bd->read || !bd->write || !bd->erase) return -EINVAL;
    if (bd->meta_size % REC_META_SLOT_SIZE || bd->audio_size % REC_AUDIO_SLOT_SIZE)
        return -EINVAL;
    memset(s, 0, sizeof(*s));
    s->bd = *bd;
    s->meta_slots = (uint16_t)(bd->meta_size / REC_META_SLOT_SIZE);
    s->audio_slots = (uint16_t)(bd->audio_size / REC_AUDIO_SLOT_SIZE);
    s->meta_sectors = (uint16_t)(bd->meta_size / REC_BLOCK_SIZE);
    if (s->meta_slots > REC_MAX_META_SLOTS ||
        s->audio_slots > REC_MAX_AUDIO_SLOTS ||
        s->meta_sectors > REC_MAX_META_SECTORS)
        return -E2BIG;
    for (uint16_t i = 0; i < s->audio_slots; i++)
        s->audio_state[i] = AUDIO_FREE_DIRTY;

    uint8_t slotbuf[REC_META_SLOT_SIZE];
    for (uint16_t slot = 0; slot < s->meta_slots; slot++) {
        int rc = slot_read(s, slot, slotbuf);
        if (rc) return rc;
        int erased = all_ff(slotbuf, REC_META_SLOT_SIZE);
        if (!erased) sector_add_used(s, slot);

        rec_item_t item;
        uint16_t audio_slot = NO_AUDIO_SLOT;
        if (rec_store_decode_base(slotbuf, &item, &audio_slot) != 0) {
            /* Detect valid-CRC records written by an older store layout (e.g.
             * v1 16 KiB audio slots) so callers can cleanly reformat rec_meta/
             * rec_audio on firmware upgrade without misreading stale slots. */
            if (!erased && rec_get_u32(slotbuf + 0) == BASE_MAGIC &&
                rec_get_u32(slotbuf + 56) == rec_crc32(slotbuf, 56) &&
                (rec_get_u16(slotbuf + 4) != META_VERSION ||
                 rec_get_u16(slotbuf + 54) != (uint16_t)REC_AUDIO_SLOT_SIZE)) {
                s->legacy_count++;
            }
            continue;
        }

        uint8_t kind = 0;
        uint64_t marked_id = 0;
        int dead = rec_store_decode_marker(slotbuf + REC_META_BASE_SIZE,
                                           &kind, &marked_id) == 0 &&
                   marked_id == item.item_id;

        if (dead) {
            counted_set(s, slot, 1);
            if (item.type == REC_ITEM_AUDIO && audio_slot < s->audio_slots &&
                s->audio_state[audio_slot] != AUDIO_LIVE)
                s->audio_state[audio_slot] = AUDIO_FREE_DIRTY;
            continue;
        }

        if (item.type == REC_ITEM_AUDIO &&
            !audio_content_ok(s, &item, audio_slot)) {
            /* Published bytes are unusable. Never send them; mark void so the
             * slot is reclaimable and the loss is counted, not silent. */
            (void)write_void_marker(s, slot, item.item_id);
            counted_set(s, slot, 1);
            s->corrupt_count++;
            if (audio_slot < s->audio_slots &&
                s->audio_state[audio_slot] != AUDIO_LIVE)
                s->audio_state[audio_slot] = AUDIO_FREE_DIRTY;
            continue;
        }
        if (item.type == REC_ITEM_AUDIO) {
            if (audio_slot >= s->audio_slots ||
                s->audio_state[audio_slot] == AUDIO_LIVE) {
                (void)write_void_marker(s, slot, item.item_id);
                counted_set(s, slot, 1);
                s->corrupt_count++;
                continue;
            }
            s->audio_state[audio_slot] = AUDIO_LIVE;
        }
        uint16_t sec = sector_of_slot(slot);
        if (s->sector_pending_mem[sec] < 255) s->sector_pending_mem[sec]++;
        s->pending_count++;
        s->total_items_seen++;
    }

    /* Slots without a valid base record may still contain stale bytes from a
     * crash or a reclaimed item. They must be erased before every reuse; only
     * rec_store_format() may declare slots erased. */
    for (uint16_t i = 0; i < s->audio_slots; i++) {
        if (s->audio_state[i] != AUDIO_LIVE)
            s->audio_state[i] = AUDIO_FREE_DIRTY;
    }
    rescan_audio_free(s);
    return 0;
}

static int find_free_meta_slot(rec_store_t *s, uint16_t *out_slot)
{
    uint8_t buf[REC_META_SLOT_SIZE];
    for (uint16_t sec = 0; sec < s->meta_sectors; sec++) {
        for (uint16_t i = 0; i < SLOTS_PER_SECTOR; i++) {
            uint16_t slot = (uint16_t)(sec * SLOTS_PER_SECTOR + i);
            if (slot >= s->meta_slots) break;
            if (slot_read(s, slot, buf)) return -EIO;
            if (all_ff(buf, sizeof(buf))) {
                *out_slot = slot;
                s->meta_alloc_sector = sec;
                return 0;
            }
        }
    }
    /* No erased slot: erase one wholly-dead sector. */
    for (uint16_t sec = 0; sec < s->meta_sectors; sec++) {
        if (s->sector_pending_mem[sec] != 0) continue;
        if (s->sector_used_mem[sec] == 0) continue;
        int rc = s->bd.erase(s->bd.ctx, REC_BD_META,
                             (uint32_t)sec * REC_BLOCK_SIZE, REC_BLOCK_SIZE);
        if (rc) return rc;
        s->sector_used_mem[sec] = 0;
        s->sector_pending_mem[sec] = 0;
        for (uint16_t i = 0; i < SLOTS_PER_SECTOR; i++) {
            uint16_t sl = (uint16_t)(sec * SLOTS_PER_SECTOR + i);
            if (sl < s->meta_slots) counted_set(s, sl, 0);
        }
        *out_slot = first_slot_of_sector(sec);
        s->meta_alloc_sector = sec;
        return 0;
    }
    return -ENOSPC;
}

static int alloc_audio_slot(rec_store_t *s, uint16_t *out)
{
    for (uint16_t i = 0; i < s->audio_slots; i++) {
        if (s->audio_state[i] == AUDIO_FREE_ERASED) {
            s->audio_state[i] = AUDIO_WRITING;
            *out = i;
            return 0;
        }
    }
    for (uint16_t i = 0; i < s->audio_slots; i++) {
        if (s->audio_state[i] == AUDIO_FREE_DIRTY) {
            int rc = s->bd.erase(s->bd.ctx, REC_BD_AUDIO,
                                 (uint32_t)i * REC_AUDIO_SLOT_SIZE,
                                 REC_AUDIO_SLOT_SIZE);
            if (rc) return rc;
            s->audio_state[i] = AUDIO_WRITING;
            *out = i;
            return 0;
        }
    }
    return -ENOSPC;
}

int rec_store_append(rec_store_t *s, const rec_item_t *item,
                     const void *content, uint32_t content_len)
{
    if (!s || !item) return -EINVAL;
    if (!rec_proto_item_valid(item)) return -EINVAL;
    if (item->content_length != content_len) return -EINVAL;
    if (item->type == REC_ITEM_AUDIO) {
        if (!content || content_len == 0 || content_len > REC_AUDIO_SLOT_SIZE)
            return -EINVAL;
    } else {
        if (content_len != 0) return -EINVAL;
        content = NULL;
    }

    uint16_t slot = 0;
    int rc = find_free_meta_slot(s, &slot);
    if (rc) return rc;

    uint16_t audio_slot = NO_AUDIO_SLOT;
    if (item->type == REC_ITEM_AUDIO) {
        rc = alloc_audio_slot(s, &audio_slot);
        if (rc) return rc;
        if (content_len) {
            rc = s->bd.write(s->bd.ctx, REC_BD_AUDIO,
                             (uint32_t)audio_slot * REC_AUDIO_SLOT_SIZE,
                             content, content_len);
        }
        if (rc) {
            s->audio_state[audio_slot] = AUDIO_FREE_DIRTY;
            return rc;
        }
    }

    uint8_t base[REC_META_BASE_SIZE];
    rec_store_encode_base(item, audio_slot, base);
    rc = slot_base_write(s, slot, base);
    if (rc) {
        if (audio_slot != NO_AUDIO_SLOT)
            s->audio_state[audio_slot] = AUDIO_FREE_DIRTY;
        sector_add_used(s, slot);
        return rc;
    }

    counted_set(s, slot, 0);
    sector_add_used(s, slot);
    uint16_t sec = sector_of_slot(slot);
    if (s->sector_pending_mem[sec] < 255) s->sector_pending_mem[sec]++;
    s->pending_count++;
    s->total_items_seen++;
    if (audio_slot != NO_AUDIO_SLOT) s->audio_state[audio_slot] = AUDIO_LIVE;
    rescan_audio_free(s);
    return 0;
}

static int find_base_slot(rec_store_t *s, uint64_t item_id, uint16_t *out_slot,
                          rec_item_t *out_item, uint16_t *out_audio_slot,
                          int *already_dead)
{
    uint8_t slotbuf[REC_META_SLOT_SIZE];
    *already_dead = 0;
    for (uint16_t slot = 0; slot < s->meta_slots; slot++) {
        if (slot_read(s, slot, slotbuf)) return -EIO;
        rec_item_t item;
        uint16_t audio_slot = NO_AUDIO_SLOT;
        if (rec_store_decode_base(slotbuf, &item, &audio_slot) != 0)
            continue;
        uint8_t kind = 0;
        uint64_t marked_id = 0;
        int dead = rec_store_decode_marker(slotbuf + REC_META_BASE_SIZE,
                                           &kind, &marked_id) == 0 &&
                   marked_id == item.item_id;
        if (item.item_id != item_id) continue;
        *out_slot = slot;
        *out_item = item;
        *out_audio_slot = audio_slot;
        *already_dead = dead;
        return 0;
    }
    return -ENOENT;
}

static void account_ack(rec_store_t *s, uint16_t slot, const rec_item_t *item,
                        uint16_t audio_slot)
{
    if (!counted_get(s, slot)) {
        uint16_t sec = sector_of_slot(slot);
        if (s->sector_pending_mem[sec]) s->sector_pending_mem[sec]--;
        if (s->pending_count) s->pending_count--;
        if (item->type == REC_ITEM_AUDIO && audio_slot < s->audio_slots &&
            s->audio_state[audio_slot] == AUDIO_LIVE)
            s->audio_state[audio_slot] = AUDIO_FREE_DIRTY;
        counted_set(s, slot, 1);
        rescan_audio_free(s);
    }
}

int rec_store_ack(rec_store_t *s, uint64_t item_id)
{
    if (!s || item_id == 0) return -EINVAL;
    uint16_t slot = 0, audio_slot = NO_AUDIO_SLOT;
    rec_item_t item;
    int dead = 0;
    int rc = find_base_slot(s, item_id, &slot, &item, &audio_slot, &dead);
    if (rc == -ENOENT) return 0;   /* already reclaimed: duplicate ACK is a no-op */
    if (rc) return rc;
    if (dead) {
        /* A previous attempt may have programmed a valid marker just as the
         * bus/power failed. Reconcile the in-RAM accounting exactly once. */
        account_ack(s, slot, &item, audio_slot);
        return 0;
    }

    uint8_t mark[REC_META_BASE_SIZE];
    rec_store_encode_marker(MARK_ACK, item_id, mark);
    rc = slot_marker_write(s, slot, mark);
    if (rc) {
        /* The write may have fully landed despite an error return. Read back:
         * if the marker is valid, the phone's ACK is durable. */
        uint8_t slotbuf[REC_META_SLOT_SIZE];
        uint8_t kind = 0;
        uint64_t marked_id = 0;
        if (slot_read(s, slot, slotbuf) != 0 ||
            rec_store_decode_marker(slotbuf + REC_META_BASE_SIZE,
                                    &kind, &marked_id) != 0 ||
            marked_id != item_id) {
            return rc;
        }
    }

    account_ack(s, slot, &item, audio_slot);
    return 1;
}

int rec_store_next_pending(rec_store_t *s, rec_stored_item_t *out)
{
    if (!s || !out) return -EINVAL;
    uint8_t slotbuf[REC_META_SLOT_SIZE];
    int found = 0;
    uint64_t best = 0;
    uint16_t best_slot = 0;
    rec_item_t best_item;
    uint16_t best_audio = NO_AUDIO_SLOT;
    for (uint16_t slot = 0; slot < s->meta_slots; slot++) {
        if (slot_read(s, slot, slotbuf)) return -EIO;
        rec_item_t item;
        uint16_t audio_slot = NO_AUDIO_SLOT;
        if (rec_store_decode_base(slotbuf, &item, &audio_slot) != 0)
            continue;
        uint8_t kind = 0;
        uint64_t marked_id = 0;
        if (rec_store_decode_marker(slotbuf + REC_META_BASE_SIZE,
                                    &kind, &marked_id) == 0 &&
            marked_id == item.item_id)
            continue;
        if (!found || item.item_id < best) {
            found = 1;
            best = item.item_id;
            best_slot = slot;
            best_item = item;
            best_audio = audio_slot;
        }
    }
    if (!found) return -ENOENT;
    memset(out, 0, sizeof(*out));
    out->item = best_item;
    out->meta_slot = best_slot;
    out->audio_slot = best_audio;
    out->content_len = best_item.content_length;
    out->content_crc32 = best_item.content_crc32;
    return 0;
}

int rec_store_find(rec_store_t *s, uint64_t item_id, rec_stored_item_t *out)
{
    if (!s || !out || item_id == 0) return -EINVAL;
    uint16_t slot = 0, audio_slot = NO_AUDIO_SLOT;
    rec_item_t item;
    int dead = 0;
    int rc = find_base_slot(s, item_id, &slot, &item, &audio_slot, &dead);
    if (rc) return rc;
    if (dead) return -ENOENT;
    memset(out, 0, sizeof(*out));
    out->item = item;
    out->meta_slot = slot;
    out->audio_slot = audio_slot;
    out->content_len = item.content_length;
    out->content_crc32 = item.content_crc32;
    return 0;
}



int rec_store_max_ids(rec_store_t *s, uint64_t *max_item, uint64_t *max_session)
{
    if (!s || !max_item || !max_session) return -EINVAL;
    uint64_t mi = 0, ms = 0;
    uint8_t slotbuf[REC_META_SLOT_SIZE];
    for (uint16_t slot = 0; slot < s->meta_slots; slot++) {
        if (slot_read(s, slot, slotbuf)) return -EIO;
        rec_item_t item;
        uint16_t audio_slot = NO_AUDIO_SLOT;
        if (rec_store_decode_base(slotbuf, &item, &audio_slot) != 0)
            continue;
        if (item.item_id > mi) mi = item.item_id;
        if (item.session_id > ms) ms = item.session_id;
    }
    *max_item = mi;
    *max_session = ms;
    return 0;
}

int rec_store_session_end(rec_store_t *s, uint64_t session_id, uint64_t *end)
{
    if (!s || !end || session_id == 0) return -EINVAL;
    uint64_t best = 0;
    uint8_t slotbuf[REC_META_SLOT_SIZE];
    for (uint16_t slot = 0; slot < s->meta_slots; slot++) {
        if (slot_read(s, slot, slotbuf)) return -EIO;
        rec_item_t item;
        uint16_t audio_slot = NO_AUDIO_SLOT;
        if (rec_store_decode_base(slotbuf, &item, &audio_slot) != 0)
            continue;
        uint8_t kind = 0;
        uint64_t marked_id = 0;
        if (rec_store_decode_marker(slotbuf + REC_META_BASE_SIZE,
                                    &kind, &marked_id) == 0 &&
            marked_id == item.item_id)
            continue;
        if (item.session_id != session_id) continue;
        uint64_t item_end = 0;
        if (item.type == REC_ITEM_AUDIO || item.type == REC_ITEM_KNOWN_GAP)
            item_end = item.sample_offset + item.sample_count;
        else if (item.type == REC_ITEM_SESSION_STOP)
            item_end = item.sample_offset;
        else
            continue;
        if (item_end > best) best = item_end;
    }
    *end = best;
    return 0;
}

int rec_store_read_content(rec_store_t *s, const rec_stored_item_t *stored,
                           uint32_t offset, void *dst, uint32_t len)
{
    if (!s || !stored || (!dst && len)) return -EINVAL;
    if (offset > stored->content_len || len > stored->content_len - offset)
        return -EINVAL;
    if (stored->item.type != REC_ITEM_AUDIO) return len ? -EINVAL : 0;
    if (stored->audio_slot >= s->audio_slots) return -EINVAL;
    return s->bd.read(s->bd.ctx, REC_BD_AUDIO,
                      (uint32_t)stored->audio_slot * REC_AUDIO_SLOT_SIZE + offset,
                      dst, len);
}

uint32_t rec_store_pending_count(const rec_store_t *s)
{
    return s ? s->pending_count : 0;
}

uint32_t rec_store_audio_slot_count(const rec_store_t *s)
{
    return s ? s->audio_slots : 0;
}

uint32_t rec_store_free_audio_slots(rec_store_t *s)
{
    if (!s) return 0;
    rescan_audio_free(s);
    return s->audio_free_erased + s->audio_free_dirty;
}

uint32_t rec_store_corrupt_count(const rec_store_t *s)
{
    return s ? s->corrupt_count : 0;
}

uint32_t rec_store_legacy_count(const rec_store_t *s)
{
    return s ? s->legacy_count : 0;
}

uint32_t rec_store_free_meta_slots(rec_store_t *s)
{
    if (!s) return 0;
    uint8_t buf[REC_META_SLOT_SIZE];
    uint32_t free_slots = 0;
    for (uint16_t sec = 0; sec < s->meta_sectors; sec++) {
        if (s->sector_pending_mem[sec] == 0) {
            uint32_t n = SLOTS_PER_SECTOR;
            if (sec * SLOTS_PER_SECTOR + n > s->meta_slots)
                n = s->meta_slots - sec * SLOTS_PER_SECTOR;
            free_slots += n;
            continue;
        }
        for (uint16_t i = 0; i < SLOTS_PER_SECTOR; i++) {
            uint16_t slot = (uint16_t)(sec * SLOTS_PER_SECTOR + i);
            if (slot >= s->meta_slots) break;
            if (slot_read(s, slot, buf)) return 0;
            if (all_ff(buf, sizeof(buf))) free_slots++;
        }
    }
    return free_slots;
}
