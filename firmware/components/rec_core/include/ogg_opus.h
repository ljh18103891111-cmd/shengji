#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Minimal Ogg Opus muxer for one independent, playable 16 kHz mono segment.
 * Produces: BOS OpusHead page, OpusTags page, audio pages, EOS page.
 * All packet payloads are complete on one page (no continued packets).
 * The output buffer is compacted after each page; no heap allocation. */

#define OGG_OPUS_MAX_CONTENT 8192u
#define OGG_OPUS_MAX_PACKET 1275u
#define OGG_OPUS_PACKETS_PER_PAGE 50u

typedef struct {
    uint8_t *buf;
    size_t cap;
    size_t len;
    uint32_t serial;
    uint32_t page_seq;
    size_t page_start;      /* reserved page header begins here */
    size_t payload_start;   /* page_start + 282 */
    uint8_t lacing[255];
    uint16_t lacing_count;
    uint16_t page_packets;
    uint32_t page_granule;
    uint64_t encoded_samples;  /* 48 kHz samples in all packets added */
    uint16_t pre_skip;
    uint8_t finished;
    uint8_t have_audio;
    uint8_t audio_page_open;
} ogg_opus_writer_t;

/* Start a new segment. pre_skip is the Opus encoder lookahead in 48 kHz samples
 * (OPUS_GET_LOOKAHEAD), input_rate is 16000. Returns 0 or negative errno. */
int ogg_opus_begin(ogg_opus_writer_t *w, uint8_t *buf, size_t cap,
                   uint32_t serial, uint16_t pre_skip, uint32_t input_rate);

/* Append one complete Opus packet. samples48k is the packet duration at 48 kHz
 * (320 input samples at 16 kHz = 960). Returns 0, -ENOSPC, or -EINVAL. */
int ogg_opus_add_packet(ogg_opus_writer_t *w, const uint8_t *packet,
                        size_t packet_len, uint32_t samples48k);

/* Finish the file. final_granule is in 48 kHz samples and includes pre-skip;
 * it may trim the final packet's padding (RFC 7845). Returns total bytes. */
int ogg_opus_finish(ogg_opus_writer_t *w, uint32_t final_granule);

static inline size_t ogg_opus_size(const ogg_opus_writer_t *w)
{
    return w->finished ? w->len : 0;
}

#ifdef __cplusplus
}
#endif
