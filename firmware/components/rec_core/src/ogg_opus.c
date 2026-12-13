#include "ogg_opus.h"
#include "rec_crc32.h"
#include <errno.h>
#include <string.h>

#define OGG_HEADER_BYTES 27u
#define OGG_LACING_RESERVE 255u
#define OGG_AUDIO_PAGE_RESERVE (OGG_HEADER_BYTES + OGG_LACING_RESERVE)

static const char k_vendor[] = "FoloToy AI Passport";

static void put_u32le(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void put_u64le(uint8_t *p, uint64_t v)
{
    for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (8 * i));
}

/* Write a page whose packets are supplied contiguously and fit in a small
 * header page. Used only for OpusHead and OpusTags. */
static int write_simple_page(ogg_opus_writer_t *w, uint8_t flags,
                             uint32_t granule, const uint8_t *packet,
                             size_t packet_len)
{
    size_t segs = packet_len / 255 + 1;
    size_t total = OGG_HEADER_BYTES + segs + packet_len;
    if (segs > 255 || w->len + total > w->cap) return -ENOSPC;

    uint8_t *p = w->buf + w->len;
    memset(p, 0, OGG_HEADER_BYTES);
    memcpy(p, "OggS", 4);
    p[4] = 0;                         /* version */
    p[5] = flags;
    put_u64le(p + 6, granule);
    put_u32le(p + 14, w->serial);
    put_u32le(p + 18, w->page_seq++);
    /* p+22..25 CRC stays zero while calculating */
    p[26] = (uint8_t)segs;
    size_t left = packet_len;
    for (size_t i = 0; i < segs; i++) {
        p[OGG_HEADER_BYTES + i] = (uint8_t)(left > 255 ? 255 : left);
        left = left > 255 ? left - 255 : 0;
    }
    memcpy(p + OGG_HEADER_BYTES + segs, packet, packet_len);
    put_u32le(p + 22, rec_ogg_crc(p, total));
    w->len += total;
    return 0;
}

int ogg_opus_begin(ogg_opus_writer_t *w, uint8_t *buf, size_t cap,
                   uint32_t serial, uint16_t pre_skip, uint32_t input_rate)
{
    if (!w || !buf || cap < 512) return -EINVAL;
    memset(w, 0, sizeof(*w));
    w->buf = buf;
    w->cap = cap;
    w->serial = serial;
    w->pre_skip = pre_skip;
    w->page_start = 0;
    w->payload_start = 0;

    uint8_t head[19];
    memcpy(head, "OpusHead", 8);
    head[8] = 1;                       /* version */
    head[9] = 1;                       /* channels: mono */
    head[10] = (uint8_t)(pre_skip & 0xFF);
    head[11] = (uint8_t)(pre_skip >> 8);
    put_u32le(head + 12, input_rate);
    head[16] = 0; head[17] = 0;        /* output gain */
    head[18] = 0;                      /* mapping family 0 */
    int rc = write_simple_page(w, 0x02, 0, head, sizeof(head));
    if (rc) return rc;

    size_t vendor_len = sizeof(k_vendor) - 1;
    uint8_t tags[8 + 4 + sizeof(k_vendor) - 1 + 4];
    memcpy(tags, "OpusTags", 8);
    put_u32le(tags + 8, (uint32_t)vendor_len);
    memcpy(tags + 12, k_vendor, vendor_len);
    put_u32le(tags + 12 + vendor_len, 0);  /* no user comments */
    rc = write_simple_page(w, 0, 0, tags, 16 + vendor_len);
    if (rc) return rc;

    w->page_start = w->len;
    return 0;
}

static int flush_audio_page(ogg_opus_writer_t *w, uint8_t eos, uint32_t granule)
{
    if (!w->audio_page_open || w->lacing_count == 0) return -EINVAL;
    size_t payload_len = w->len - w->payload_start;
    size_t page_len = OGG_HEADER_BYTES + w->lacing_count + payload_len;
    uint8_t *p = w->buf + w->page_start;
    if (w->page_start + page_len > w->cap) return -ENOSPC;

    /* Compaction moves the payload left over the reserved lacing window.
     * payload_start is an absolute buffer offset, not relative to page_start. */
    memmove(w->buf + w->page_start + OGG_HEADER_BYTES + w->lacing_count,
            w->buf + w->payload_start, payload_len);
    memset(p, 0, OGG_HEADER_BYTES);
    memcpy(p, "OggS", 4);
    p[4] = 0;
    p[5] = eos ? 0x04 : 0x00;
    put_u64le(p + 6, granule);
    put_u32le(p + 14, w->serial);
    put_u32le(p + 18, w->page_seq++);
    p[26] = (uint8_t)w->lacing_count;
    memcpy(p + OGG_HEADER_BYTES, w->lacing, w->lacing_count);
    put_u32le(p + 22, rec_ogg_crc(p, page_len));

    w->len = w->page_start + page_len;
    w->audio_page_open = 0;
    w->page_start = w->len;
    w->payload_start = 0;
    w->lacing_count = 0;
    w->page_packets = 0;
    w->page_granule = 0;
    return 0;
}

static int open_audio_page(ogg_opus_writer_t *w, size_t packet_len)
{
    if (w->audio_page_open) return 0;
    if (w->len + OGG_AUDIO_PAGE_RESERVE + packet_len > w->cap)
        return -ENOSPC;
    w->page_start = w->len;
    w->payload_start = w->len + OGG_AUDIO_PAGE_RESERVE;
    w->len = w->payload_start;
    w->lacing_count = 0;
    w->page_packets = 0;
    w->page_granule = w->encoded_samples;
    w->audio_page_open = 1;
    return 0;
}

int ogg_opus_add_packet(ogg_opus_writer_t *w, const uint8_t *packet,
                        size_t packet_len, uint32_t samples48k)
{
    if (!w || w->finished || !packet || packet_len == 0 ||
        packet_len > OGG_OPUS_MAX_PACKET || samples48k == 0)
        return -EINVAL;

    size_t segs = packet_len / 255 + 1;
    if (w->audio_page_open &&
        (w->page_packets >= OGG_OPUS_PACKETS_PER_PAGE ||
         w->lacing_count + segs > 255 ||
         w->len + packet_len > w->cap)) {
        int rc = flush_audio_page(w, 0, w->page_granule);
        if (rc) return rc;
    }
    int rc = open_audio_page(w, packet_len);
    if (rc) return rc;

    if (w->len + packet_len > w->cap ||
        w->lacing_count + segs > 255)
        return -ENOSPC;

    memcpy(w->buf + w->len, packet, packet_len);
    w->len += packet_len;
    size_t left = packet_len;
    for (size_t i = 0; i < segs; i++) {
        w->lacing[w->lacing_count++] = (uint8_t)(left > 255 ? 255 : left);
        left = left > 255 ? left - 255 : 0;
    }
    w->page_packets++;
    w->encoded_samples += samples48k;
    w->page_granule = (uint32_t)w->encoded_samples;
    w->have_audio = 1;
    return 0;
}

int ogg_opus_finish(ogg_opus_writer_t *w, uint32_t final_granule)
{
    if (!w || w->finished || !w->have_audio) return -EINVAL;
    if (final_granule > w->encoded_samples) return -EINVAL;
    int rc = flush_audio_page(w, 0x04, final_granule);
    if (rc) return rc;
    w->finished = 1;
    return (int)w->len;
}
