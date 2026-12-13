#pragma once
#include <stddef.h>
#include <stdint.h>
#include "rec_proto.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Bounded, power-fail-safe staging for unacknowledged protocol items.
 *
 * Two raw Flash partitions share one block device:
 *   meta:  fixed 128-byte slots.  64-byte immutable base record + optional
 *          64-byte ACK/void marker. A valid base with no valid ack is pending.
 *   audio: fixed 8 KiB slots holding the exact Ogg Opus bytes.
 *
 * Ordering invariant: audio bytes are written before the base record that
 * publishes them. A power cut can therefore only leave an unreferenced audio
 * slot (reclaimed at boot), never a published item with missing content.
 * ACK markers are written after the phone has persisted and CRC-checked the
 * content. Duplicate ACKs rewrite an identical marker and are idempotent.
 * Slot reuse requires erasing the whole sector; sectors with pending records
 * are never erased. */

#define REC_STORE_FORMAT_VERSION 2u
#define REC_META_SLOT_SIZE 128u
#define REC_META_BASE_SIZE 64u
#define REC_BLOCK_SIZE 4096u
#define REC_AUDIO_SLOT_SIZE 8192u
#define REC_MAX_META_SLOTS 2048u
#define REC_MAX_AUDIO_SLOTS 512u
#define REC_MAX_META_SECTORS (REC_MAX_META_SLOTS / (REC_BLOCK_SIZE / REC_META_SLOT_SIZE))

#define REC_BD_META  0
#define REC_BD_AUDIO 1

typedef struct rec_blockdev {
    void *ctx;
    uint32_t meta_size;
    uint32_t audio_size;
    /* region is REC_BD_META or REC_BD_AUDIO; off is relative to that region.
     * Return 0 on success, negative on failure. Sizes are byte counts. */
    int (*read)(void *ctx, int region, uint32_t off, void *dst, uint32_t len);
    int (*write)(void *ctx, int region, uint32_t off, const void *src, uint32_t len);
    int (*erase)(void *ctx, int region, uint32_t off, uint32_t len);
} rec_blockdev_t;

typedef struct {
    rec_item_t item;
    uint16_t meta_slot;
    uint16_t audio_slot;   /* UINT16_MAX for events */
    uint32_t content_len;
    uint32_t content_crc32;
} rec_stored_item_t;

typedef struct {
    rec_blockdev_t bd;
    uint16_t meta_slots;
    uint16_t audio_slots;
    uint16_t meta_sectors;
    uint8_t audio_state[REC_MAX_AUDIO_SLOTS];
    uint16_t meta_alloc_sector;
    int scanning;
    uint32_t pending_count;
    uint32_t corrupt_count;
    uint32_t legacy_count;
    uint32_t total_items_seen;
    uint32_t audio_free_erased;
    uint32_t audio_free_dirty;
    uint8_t sector_pending_mem[REC_MAX_META_SECTORS];
    uint8_t sector_used_mem[REC_MAX_META_SECTORS];
    uint8_t ack_counted[(REC_MAX_META_SLOTS + 7) / 8];
} rec_store_t;

/* Allocate an empty store object. */
rec_store_t *rec_store_create(void);
void rec_store_destroy(rec_store_t *s);

/* Erase both staging partitions and initialize an empty store. First boot only. */
int rec_store_format(rec_store_t *s, const rec_blockdev_t *bd);

/* Scan both partitions, validate every published item, replay ACK markers,
 * and rebuild the pending queue. Never erases the partitions. */
int rec_store_init(rec_store_t *s, const rec_blockdev_t *bd);

/* Publish one item. content must be exactly content_len bytes for AUDIO and
 * NULL/0 for events. Returns 0 on success. */
int rec_store_append(rec_store_t *s, const rec_item_t *item,
                     const void *content, uint32_t content_len);

/* Idempotent whole-item ACK. Returns 0 if the item is now known-acked or was
 * already absent/acked. A positive return of 1 means the item was pending and
 * this call transitioned it to acked. */
int rec_store_ack(rec_store_t *s, uint64_t item_id);

/* Find the pending item with the smallest item_id (across audio and events). */
int rec_store_next_pending(rec_store_t *s, rec_stored_item_t *out);
int rec_store_find(rec_store_t *s, uint64_t item_id, rec_stored_item_t *out);

/* Highest pending sample end (sample_offset + sample_count) for a session.
 * Used during boot recovery so a stale NVS watermark can never put STOP before
 * audio that is still pending. */
int rec_store_session_end(rec_store_t *s, uint64_t session_id, uint64_t *end);

/* Highest item/session ids present in any valid base record, including ACKed
 * records that have not yet been erased. Used to keep NVS counters ahead even
 * if NVS lost its state. */
int rec_store_max_ids(rec_store_t *s, uint64_t *max_item, uint64_t *max_session);

/* Read a byte range of an item's content. */
int rec_store_read_content(rec_store_t *s, const rec_stored_item_t *stored,
                           uint32_t offset, void *dst, uint32_t len);

/* Diagnostics. */
uint32_t rec_store_pending_count(const rec_store_t *s);
uint32_t rec_store_free_audio_slots(rec_store_t *s);
uint32_t rec_store_free_meta_slots(rec_store_t *s);
uint32_t rec_store_audio_slot_count(const rec_store_t *s);
uint32_t rec_store_corrupt_count(const rec_store_t *s);
uint32_t rec_store_legacy_count(const rec_store_t *s);

/* Exposed for host tests: encode/decode the on-flash records. */
int rec_store_encode_base(const rec_item_t *item, uint16_t audio_slot,
                          uint8_t out[REC_META_BASE_SIZE]);
int rec_store_decode_base(const uint8_t in[REC_META_BASE_SIZE],
                          rec_item_t *item, uint16_t *audio_slot);
int rec_store_encode_marker(uint8_t kind, uint64_t item_id,
                            uint8_t out[REC_META_BASE_SIZE]);
int rec_store_decode_marker(const uint8_t in[REC_META_BASE_SIZE],
                            uint8_t *kind, uint64_t *item_id);

#ifdef __cplusplus
}
#endif
