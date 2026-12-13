#include "rec_segmenter.h"
#include "rec_store.h"
#include "rec_crc32.h"
#include "rec_proto.h"
#include <assert.h>
#include <math.h>
#include <opus.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void fill_tone(int16_t *pcm, int frames, double freq, double pulse_hz)
{
    for (int f = 0; f < frames; f++) {
        for (int i = 0; i < (int)REC_FRAME_SAMPLES; i++) {
            double t = (f * REC_FRAME_SAMPLES + i) / 16000.0;
            double env = 0.55 + 0.35 * sin(2 * M_PI * pulse_hz * t);
            pcm[f * REC_FRAME_SAMPLES + i] =
                (int16_t)(9000 * env * sin(2 * M_PI * freq * t));
        }
    }
}

typedef struct {
    int pages;
    int packets;
    int bos_pages;
    int eos_pages;
    uint64_t final_granule;
    uint16_t pre_skip;
    uint32_t first_audio_granule;
    size_t content_len;
    int last_eos;
} ogg_info_t;

static void verify_page_crc(const uint8_t *page, size_t len)
{
    uint8_t *copy = malloc(len);
    assert(copy);
    memcpy(copy, page, len);
    uint32_t stored = rec_get_u32(page + 22);
    memset(copy + 22, 0, 4);
    uint32_t calc = rec_ogg_crc(copy, len);
    assert(stored == calc);
    free(copy);
}

static ogg_info_t parse_ogg(const uint8_t *d, size_t len)
{
    ogg_info_t info;
    memset(&info, 0, sizeof(info));
    size_t i = 0;
    int page_index = 0;
    while (i < len) {
        assert(len - i >= 27);
        assert(memcmp(d + i, "OggS", 4) == 0);
        uint8_t flags = d[i + 5];
        uint64_t gran = rec_get_u64(d + i + 6);
        uint8_t nseg = d[i + 26];
        assert(nseg <= 255);
        size_t header = 27u + nseg;
        assert(i + header <= len);
        size_t payload = 0;
        for (unsigned s = 0; s < nseg; s++) payload += d[i + 27 + s];
        assert(i + header + payload <= len);
        verify_page_crc(d + i, header + payload);
        if (flags & 0x02) info.bos_pages++;
        if (flags & 0x04) {
            info.eos_pages++;
            info.final_granule = gran;
            info.last_eos = 1;
        } else {
            info.last_eos = 0;
        }
        if (page_index == 0) {
            assert(memcmp(d + i + header, "OpusHead", 8) == 0);
            const uint8_t *head = d + i + header;
            assert(head[8] == 1);
            assert(head[9] == 1);
            info.pre_skip = rec_get_u16(head + 10);
            assert(rec_get_u32(head + 12) == 16000);
            assert(head[18] == 0);
        } else if (page_index == 1) {
            assert(memcmp(d + i + header, "OpusTags", 8) == 0);
        } else {
            if (!info.first_audio_granule) info.first_audio_granule = (uint32_t)gran;
        }
        size_t p = i + header;
        size_t pkt_start = p;
        size_t packet_bytes = 0;
        for (unsigned s = 0; s < nseg; s++) {
            packet_bytes += d[i + 27 + s];
            p += d[i + 27 + s];
            if (d[i + 27 + s] < 255) {
                assert(pkt_start + packet_bytes <= i + header + payload);
                info.packets++;
                packet_bytes = 0;
                pkt_start = p;
            }
        }
        i += header + payload;
        page_index++;
        info.pages++;
    }
    assert(i == len);
    info.content_len = len;
    return info;
}

static void check_decodable(const uint8_t *d, size_t len, uint32_t expect_samples)
{
    ogg_info_t info = parse_ogg(d, len);
    assert(info.pre_skip == 312);
    assert(info.bos_pages == 1);
    assert(info.eos_pages == 1);
    assert(info.last_eos);
    int err = 0;
    OpusDecoder *dec = opus_decoder_create(16000, 1, &err);
    assert(dec && err == OPUS_OK);
    size_t i = 0;
    int page_index = 0;
    int16_t out[5760];
    uint32_t decoded16 = 0;
    uint64_t packet_count = 0;
    while (i < len) {
        uint8_t nseg = d[i + 26];
        size_t header = 27u + nseg;
        size_t payload = 0;
        for (unsigned s = 0; s < nseg; s++) payload += d[i + 27 + s];
        if (page_index >= 2) {
            /* Reconstruct packets using lacing values. */
            size_t off = i + header;
            size_t cur = 0;
            for (unsigned s = 0; s < nseg; s++) {
                size_t l = d[i + 27 + s];
                cur += l;
                if (l < 255) {
                    int n = opus_decode(dec, d + off, (opus_int32)cur, out,
                                        (int)(sizeof(out) / sizeof(out[0])), 0);
                    assert(n > 0);
                    decoded16 += (uint32_t)n;
                    packet_count++;
                    off += cur;
                    cur = 0;
                }
            }
        }
        i += header + payload;
        page_index++;
    }
    assert(packet_count * 320u == decoded16);
    /* Ogg Opus semantics: final decoded length = final_granule - pre_skip. */
    uint32_t expect48 = expect_samples * 3u;
    assert(info.final_granule == (uint64_t)info.pre_skip + expect48);
    assert(decoded16 >= expect_samples);
    assert(decoded16 - expect_samples <= 320);
    opus_decoder_destroy(dec);
}

static void write_file(const char *dir, const char *name, const uint8_t *d, size_t len)
{
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir ? dir : ".", name);
    FILE *f = fopen(path, "wb");
    assert(f);
    assert(fwrite(d, 1, len, f) == len);
    fclose(f);
}

static void make_segment(const char *dir, const char *name, int frames,
                         double freq, double pulse, uint32_t expect_len_max)
{
    uint8_t *buf = malloc(REC_SEGMENT_CAPACITY);
    assert(buf);
    rec_segmenter_t *s = rec_segmenter_create(buf, OGG_OPUS_MAX_CONTENT, 5);
    assert(s);
    assert(rec_segmenter_start(s, 123456, 1700000000000ull, 0xA5A50001u) == 0);
    int16_t *pcm = malloc((size_t)frames * REC_FRAME_SAMPLES * sizeof(int16_t));
    assert(pcm);
    fill_tone(pcm, frames, freq, pulse);
    for (int f = 0; f < frames; f++) {
        assert(rec_segmenter_can_add(s));
        assert(rec_segmenter_add(s, pcm + f * REC_FRAME_SAMPLES) == 0);
    }
    rec_segment_t seg;
    assert(rec_segmenter_seal(s, &seg) == 0);
    assert(seg.samples == (uint32_t)frames * 320u);
    assert(seg.len <= REC_AUDIO_SLOT_SIZE);
    assert(seg.len <= expect_len_max);
    assert(seg.crc32 == rec_proto_crc32(seg.data, seg.len));
    check_decodable(seg.data, seg.len, seg.samples);
    write_file(dir, name, seg.data, seg.len);
    printf("  %s: frames=%d samples=%u bytes=%zu crc=%08x\n", name, frames,
           seg.samples, seg.len, seg.crc32);
    rec_segmenter_destroy(s);
    free(pcm);
    free(buf);
}

int main(int argc, char **argv)
{
    const char *dir = argc > 1 ? argv[1] : ".";
    printf("test_ogg:\n");

    /* A full 4 s segment: 200 frames, exactly 64000 samples. */
    make_segment(dir, "audio_4s.ogg", 200, 440.0, 3.0, REC_AUDIO_SLOT_SIZE);

    /* Partial final segment: independent file, exact sample trim. */
    make_segment(dir, "audio_partial.ogg", 77, 523.25, 2.0, REC_AUDIO_SLOT_SIZE);

    /* One-frame segment is still independently decodable and visible. */
    make_segment(dir, "audio_1frame.ogg", 1, 300.0, 2.0, REC_AUDIO_SLOT_SIZE);

    /* Fill up to the 4 s target and confirm the 8 KiB slot bound holds. */
    uint8_t *buf = malloc(REC_SEGMENT_CAPACITY);
    rec_segmenter_t *s = rec_segmenter_create(buf, OGG_OPUS_MAX_CONTENT, 5);
    assert(s);
    assert(rec_segmenter_start(s, 0, 0, 0x1000) == 0);
    int frames = 0;
    int16_t frame[REC_FRAME_SAMPLES] = {0};
    while (rec_segmenter_can_add(s)) {
        assert(rec_segmenter_add(s, frame) == 0);
        frames++;
        assert(frames <= 200);
    }
    rec_segment_t seg;
    assert(rec_segmenter_seal(s, &seg) == 0);
    assert(frames == 200);
    assert(seg.samples == 64000);
    assert(seg.len < REC_AUDIO_SLOT_SIZE);
    check_decodable(seg.data, seg.len, seg.samples);
    printf("  full target (silence): frames=%d bytes=%zu (slot %u)\n", frames, seg.len,
           REC_AUDIO_SLOT_SIZE);
    rec_segmenter_destroy(s);

    /* Worst-case broadband noise at firmware complexity 0: must seal cleanly <= 8 KiB. */
    s = rec_segmenter_create(buf, OGG_OPUS_MAX_CONTENT, 0);
    assert(s);
    assert(rec_segmenter_start(s, 64000, 0, 0x2000) == 0);
    uint32_t rng = 0x12345678u;
    frames = 0;
    while (rec_segmenter_can_add(s)) {
        for (int i = 0; i < (int)REC_FRAME_SAMPLES; i++) {
            rng = rng * 1664525u + 1013904223u;
            frame[i] = (int16_t)(rng >> 16);
        }
        assert(rec_segmenter_add(s, frame) == 0);
        frames++;
        assert(frames <= 200);
    }
    assert(frames >= 100);
    assert(rec_segmenter_seal(s, &seg) == 0);
    assert(seg.samples == (uint32_t)frames * 320u);
    assert(seg.len <= REC_AUDIO_SLOT_SIZE);
    check_decodable(seg.data, seg.len, seg.samples);
    printf("  noise stress (c=0): frames=%d bytes=%zu (slot %u)\n", frames, seg.len,
           REC_AUDIO_SLOT_SIZE);
    rec_segmenter_destroy(s);
    free(buf);

    printf("test_ogg: OK (pages, CRCs, pre-skip 312, exact sample trim, EOS)\n");
    return 0;
}
