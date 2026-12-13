#include "rec_segmenter.h"
#include "rec_crc32.h"
#include <errno.h>
#include <opus.h>
#include <stdlib.h>
#include <string.h>

struct rec_segmenter {
    OpusEncoder *enc;
    uint8_t *buf;
    size_t cap;
    ogg_opus_writer_t ogg;
    uint32_t frames;
    uint64_t start_sample;
    uint64_t start_utc_ms;
    int lookahead48;
    int active;
    uint8_t packet[OGG_OPUS_MAX_PACKET];
};

rec_segmenter_t *rec_segmenter_create(uint8_t *ogg_buf, size_t cap, int complexity)
{
    if (!ogg_buf || cap > OGG_OPUS_MAX_CONTENT) return NULL;
    rec_segmenter_t *s = (rec_segmenter_t *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    int err = 0;
    s->enc = opus_encoder_create((opus_int32)REC_SAMPLE_RATE, 1,
                                 OPUS_APPLICATION_VOIP, &err);
    if (!s->enc || err != OPUS_OK) {
        free(s);
        return NULL;
    }
    opus_encoder_ctl(s->enc, OPUS_SET_BITRATE(REC_TARGET_BITRATE));
    opus_encoder_ctl(s->enc, OPUS_SET_VBR(1));
    opus_encoder_ctl(s->enc, OPUS_SET_VBR_CONSTRAINT(1));
    opus_encoder_ctl(s->enc, OPUS_SET_COMPLEXITY(complexity));
    opus_encoder_ctl(s->enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    opus_encoder_ctl(s->enc, OPUS_SET_INBAND_FEC(0));
    opus_encoder_ctl(s->enc, OPUS_SET_DTX(0));
    opus_encoder_ctl(s->enc, OPUS_SET_PACKET_LOSS_PERC(0));
    opus_encoder_ctl(s->enc, OPUS_SET_LSB_DEPTH(16));
    opus_int32 look = 0;
    if (opus_encoder_ctl(s->enc, OPUS_GET_LOOKAHEAD(&look)) != OPUS_OK) look = 104;
    /* OPUS_GET_LOOKAHEAD is in the encoder's sample rate (16 kHz here), while
     * Ogg Opus pre-skip and granule positions are always at 48 kHz. */
    s->lookahead48 = (int)(look * (48000 / REC_SAMPLE_RATE));
    s->buf = ogg_buf;
    s->cap = cap;
    return s;
}

void rec_segmenter_destroy(rec_segmenter_t *s)
{
    if (!s) return;
    if (s->enc) opus_encoder_destroy(s->enc);
    free(s);
}

int rec_segmenter_start(rec_segmenter_t *s, uint64_t start_sample,
                        uint64_t start_utc_ms, uint32_t serial)
{
    if (!s || serial == 0) return -EINVAL;
    s->frames = 0;
    s->start_sample = start_sample;
    s->start_utc_ms = start_utc_ms;
    s->active = 0;
    int rc = ogg_opus_begin(&s->ogg, s->buf, s->cap, serial,
                            (uint16_t)s->lookahead48, REC_SAMPLE_RATE);
    if (rc) return rc;
    s->active = 1;
    return 0;
}

uint32_t rec_segmenter_frames(const rec_segmenter_t *s)
{
    return s ? s->frames : 0;
}

int rec_segmenter_can_add(const rec_segmenter_t *s)
{
    if (!s || !s->active) return 0;
    if (s->frames >= REC_SEGMENT_FRAMES) return 0;
    /* Compute compacted Ogg size so far and guarantee room for one more audio
     * packet + trailing lookahead silence packet + open Ogg page reservation
     * (282 B) + one compacted page header (32 B). */
    size_t committed = s->ogg.len;
    if (s->ogg.audio_page_open && s->ogg.lacing_count <= 255u) {
        committed -= (size_t)(255u - s->ogg.lacing_count);
    }
    const size_t reserve = (REC_OPUS_MAX_PACKET * 2u) + 282u + 32u;
    if (committed + reserve > s->cap) return 0;
    return 1;
}

int rec_segmenter_add(rec_segmenter_t *s, const int16_t *pcm)
{
    if (!s || !s->active || !pcm) return -EINVAL;
    if (s->frames >= REC_SEGMENT_FRAMES) return -ENOSPC;
    opus_int32 max_bytes = (opus_int32)(REC_OPUS_MAX_PACKET < sizeof(s->packet)
                                        ? REC_OPUS_MAX_PACKET : sizeof(s->packet));
    int n = opus_encode(s->enc, pcm, (int)REC_FRAME_SAMPLES, s->packet, max_bytes);
    if (n < 0) return n;
    int rc = ogg_opus_add_packet(&s->ogg, s->packet, (size_t)n, 960);
    if (rc) return rc;
    s->frames++;
    return 0;
}

int rec_segmenter_seal(rec_segmenter_t *s, rec_segment_t *out)
{
    if (!s || !out || !s->active || s->frames == 0) return -EINVAL;
    static const int16_t silence[REC_FRAME_SAMPLES] = {0};
    uint32_t input48 = s->frames * 960u;
    uint32_t target_granule = (uint32_t)s->lookahead48 + input48;
    opus_int32 max_bytes = (opus_int32)(REC_OPUS_MAX_PACKET < sizeof(s->packet)
                                        ? REC_OPUS_MAX_PACKET : sizeof(s->packet));
    while (s->ogg.encoded_samples < target_granule) {
        int n = opus_encode(s->enc, silence, (int)REC_FRAME_SAMPLES,
                            s->packet, max_bytes);
        if (n < 0) return n;
        int rc = ogg_opus_add_packet(&s->ogg, s->packet, (size_t)n, 960);
        if (rc) return rc;
    }
    int total = ogg_opus_finish(&s->ogg, target_granule);
    if (total < 0) return total;
    out->data = s->buf;
    out->len = (size_t)total;
    out->samples = s->frames * REC_FRAME_SAMPLES;
    out->crc32 = rec_crc32(s->buf, out->len);
    out->start_sample = s->start_sample;
    out->start_utc_ms = s->start_utc_ms;
    s->active = 0;
    return 0;
}
