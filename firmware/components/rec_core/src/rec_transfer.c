#include "rec_transfer.h"
#include "rec_proto.h"
#include <errno.h>
#include <string.h>

enum { XFER_IDLE = 0, XFER_SENDING = 1, XFER_WAIT_ACK = 2 };

void rec_transfer_init(rec_transfer_t *x, rec_store_t *store)
{
    if (!x) return;
    memset(x, 0, sizeof(*x));
    x->store = store;
    x->mtu = 0;
}

void rec_transfer_set_mtu(rec_transfer_t *x, uint16_t mtu)
{
    if (x) x->mtu = mtu;
}

void rec_transfer_disconnected(rec_transfer_t *x)
{
    if (!x) return;
    x->state = XFER_IDLE;
    x->have_current = 0;
    x->offset = 0;
    x->begin_sent = 0;
}

uint64_t rec_transfer_current_id(const rec_transfer_t *x)
{
    return x && x->have_current ? x->cur.item.item_id : 0;
}

int rec_transfer_next(rec_transfer_t *x, uint8_t *out, size_t cap,
                      rec_xfer_frame_t *frame)
{
    if (!x || !x->store || !out || !frame) return -EINVAL;
    memset(frame, 0, sizeof(*frame));

    if (x->state == XFER_WAIT_ACK) return 0;

    if (x->state == XFER_IDLE) {
        int rc = rec_store_next_pending(x->store, &x->cur);
        if (rc) return 0;  /* nothing pending */
        x->offset = 0;
        x->have_current = 1;
        x->begin_sent = 0;
        x->state = XFER_SENDING;
    }

    if (!x->begin_sent) {
        size_t n = rec_proto_begin(out, &x->cur.item);
        if (n > cap) return -ENOSPC;
        frame->kind = REC_XFER_BEGIN;
        frame->item_id = x->cur.item.item_id;
        frame->len = n;
        frame->item = x->cur.item;
        x->begin_sent = 1;
        return 1;
    }

    if (x->offset < x->cur.content_len) {
        size_t max_content = rec_proto_max_data_content(x->mtu);
        if (max_content == 0) return -EINVAL;
        size_t room = cap > REC_DATA_HDR_LEN ? cap - REC_DATA_HDR_LEN : 0;
        size_t n = x->cur.content_len - x->offset;
        if (n > max_content) n = max_content;
        if (n > room) n = room;
        if (n == 0) return -ENOSPC;
        int rc = rec_store_read_content(x->store, &x->cur, x->offset,
                                        out + REC_DATA_HDR_LEN, (uint32_t)n);
        if (rc) return rc;
        size_t total = rec_proto_data_header(out, &x->cur.item, x->offset, n);
        frame->kind = REC_XFER_DATA;
        frame->item_id = x->cur.item.item_id;
        frame->byte_offset = x->offset;
        frame->len = total;
        frame->item = x->cur.item;
        x->offset += (uint32_t)n;
        return 1;
    }

    size_t n = rec_proto_end(out, x->cur.item.item_id);
    if (n > cap) return -ENOSPC;
    frame->kind = REC_XFER_END;
    frame->item_id = x->cur.item.item_id;
    frame->len = n;
    frame->item = x->cur.item;
    x->state = XFER_WAIT_ACK;
    return 1;
}

int rec_transfer_on_ack(rec_transfer_t *x, uint64_t item_id)
{
    if (!x || !x->store || item_id == 0) return -EINVAL;
    int rc = x->ack_fn ? x->ack_fn(x->store, item_id)
                       : rec_store_ack(x->store, item_id);
    if (rc < 0) return rc;
    if (x->have_current && x->cur.item.item_id == item_id) {
        x->state = XFER_IDLE;
        x->have_current = 0;
        x->offset = 0;
        x->begin_sent = 0;
        return 1;
    }
    return 0;
}

int rec_transfer_on_retransmit(rec_transfer_t *x, uint64_t item_id)
{
    if (!x || !x->store || item_id == 0) return -EINVAL;
    rec_stored_item_t item;
    int rc = rec_store_find(x->store, item_id, &item);
    if (rc) return rc;
    x->cur = item;
    x->offset = 0;
    x->have_current = 1;
    x->begin_sent = 0;
    x->state = XFER_SENDING;
    return 0;
}
