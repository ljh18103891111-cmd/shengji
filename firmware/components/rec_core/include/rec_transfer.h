#pragma once
#include "rec_store.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Pure sender state machine for one BLE connection. NimBLE owns the radio and
 * flow control; this module owns BEGIN -> DATA* -> END -> wait ACK ordering,
 * MTU-sized fragmentation, retransmit restarts and disconnect cleanup. */

typedef enum {
    REC_XFER_NONE = 0,
    REC_XFER_BEGIN,
    REC_XFER_DATA,
    REC_XFER_END,
} rec_xfer_kind_t;

typedef struct {
    rec_xfer_kind_t kind;
    uint64_t item_id;
    uint32_t byte_offset;
    size_t len;
    rec_item_t item;
} rec_xfer_frame_t;

typedef int (*rec_transfer_ack_fn)(rec_store_t *store, uint64_t item_id);

typedef struct {
    rec_store_t *store;
    rec_transfer_ack_fn ack_fn;   /* optional serialized Flash writer */
    uint16_t mtu;
    int state;              /* 0 idle, 1 sending, 2 wait-ack */
    rec_stored_item_t cur;
    uint32_t offset;
    int have_current;
    uint8_t begin_sent;
} rec_transfer_t;

void rec_transfer_init(rec_transfer_t *x, rec_store_t *store);
void rec_transfer_set_mtu(rec_transfer_t *x, uint16_t mtu);
void rec_transfer_disconnected(rec_transfer_t *x);

/* Produce the next notification frame into out (capacity REC_MAX_FRAME).
 * Returns 1 if a frame was produced, 0 if there is nothing to send right now,
 * negative on error. The caller must have a live, encrypted, subscribed link. */
int rec_transfer_next(rec_transfer_t *x, uint8_t *out, size_t cap,
                      rec_xfer_frame_t *frame);

/* Feed a control ACK. Idempotent. Returns 1 if this ACK completed the item
 * currently being sent, 0 otherwise, negative on error. */
int rec_transfer_on_ack(rec_transfer_t *x, uint64_t item_id);

/* Restart a specific pending item from BEGIN. Returns 0, -ENOENT if the item
 * is not pending (caller should send STATUS), or another negative error. */
int rec_transfer_on_retransmit(rec_transfer_t *x, uint64_t item_id);

uint64_t rec_transfer_current_id(const rec_transfer_t *x);

#ifdef __cplusplus
}
#endif
