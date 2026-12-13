#pragma once
#include <stddef.h>
#include <stdint.h>
#include "ogg_opus.h"

#ifdef __cplusplus
extern "C" {
#endif

#define REC_SAMPLE_RATE 16000u
#define REC_FRAME_SAMPLES 320u       /* 20 ms */
#define REC_FRAME_BYTES (REC_FRAME_SAMPLES * 2u)
#define REC_SEGMENT_FRAMES 200u      /* 4 s */
#define REC_TARGET_BITRATE 14000     /* 14 kbps constrained VBR voice */
#define REC_OPUS_MAX_PACKET 160u     /* 64 kbps peak bound per 20 ms mono frame */
#define REC_SEGMENT_CAPACITY OGG_OPUS_MAX_CONTENT

typedef struct rec_segmenter rec_segmenter_t;

typedef struct {
    const uint8_t *data;
    size_t len;
    uint32_t samples;        /* 16 kHz input samples actually covered */
    uint32_t crc32;          /* IEEE CRC32 over the Ogg bytes */
    uint64_t start_sample;   /* session sample offset of first sample */
    uint64_t start_utc_ms;   /* 0 if unknown */
} rec_segment_t;

rec_segmenter_t *rec_segmenter_create(uint8_t *ogg_buf, size_t cap, int complexity);
void rec_segmenter_destroy(rec_segmenter_t *s);

/* Reset for a new ~4 s segment. serial is only required to be non-zero. */
int rec_segmenter_start(rec_segmenter_t *s, uint64_t start_sample,
                        uint64_t start_utc_ms, uint32_t serial);

/* True while another 320-sample frame fits both the 4 s target and the slot. */
int rec_segmenter_can_add(const rec_segmenter_t *s);

/* Add exactly REC_FRAME_SAMPLES mono 16 kHz samples. */
int rec_segmenter_add(rec_segmenter_t *s, const int16_t *pcm);

/* Seal the segment: encode trailing silence for Opus lookahead/end trim, add
 * the EOS page, and return a view into the caller's Ogg buffer. */
int rec_segmenter_seal(rec_segmenter_t *s, rec_segment_t *out);

uint32_t rec_segmenter_frames(const rec_segmenter_t *s);

#ifdef __cplusplus
}
#endif
