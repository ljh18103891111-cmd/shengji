/* Generates deliverable, independently decodable Ogg Opus samples with the same
 * fixed-point encoder and muxer used by the firmware. */
#include "rec_segmenter.h"
#include "rec_proto.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void voice_like(int16_t *pcm, int frames)
{
    for (int f = 0; f < frames; f++) {
        for (int i = 0; i < (int)REC_FRAME_SAMPLES; i++) {
            double t = (f * REC_FRAME_SAMPLES + i) / 16000.0;
            /* Syllable-like envelope with short gaps, 120 Hz pitch and three
             * formant-weighted harmonics. Deterministic, no external asset. */
            double syllable = fmod(t, 1.25) / 1.25;
            double env = syllable < 0.08 || syllable > 0.82 ? 0.0
                        : sin(M_PI * (syllable - 0.08) / 0.74);
            double f0 = 120.0 + 8.0 * sin(2 * M_PI * 1.7 * t);
            double v = 0.0;
            v += 0.52 * sin(2 * M_PI * f0 * t);
            v += 0.24 * sin(2 * M_PI * f0 * 2.0 * t) * 0.85;
            v += 0.12 * sin(2 * M_PI * f0 * 3.0 * t) * 0.70;
            v += 0.07 * sin(2 * M_PI * f0 * 5.0 * t) * 0.45;
            double breath = 0.015 * sin(2 * M_PI * 3100.0 * t);
            pcm[f * REC_FRAME_SAMPLES + i] =
                (int16_t)(7000.0 * env * (v + breath));
        }
    }
}

static void write_seg(const char *dir, const char *name, uint64_t start_sample,
                      uint64_t start_utc, const int16_t *pcm, int frames)
{
    uint8_t *buf = malloc(REC_SEGMENT_CAPACITY);
    assert(buf);
    rec_segmenter_t *s = rec_segmenter_create(buf, OGG_OPUS_MAX_CONTENT, 5);
    assert(s);
    assert(rec_segmenter_start(s, start_sample, start_utc, 0x464F4C54u) == 0);
    for (int f = 0; f < frames; f++) {
        assert(rec_segmenter_can_add(s));
        assert(rec_segmenter_add(s, pcm + f * REC_FRAME_SAMPLES) == 0);
    }
    rec_segment_t seg;
    assert(rec_segmenter_seal(s, &seg) == 0);
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    FILE *fp = fopen(path, "wb");
    assert(fp);
    assert(fwrite(seg.data, 1, seg.len, fp) == seg.len);
    fclose(fp);
    printf("%s,%u,%zu,%08x,%llu,%llu\n", name, seg.samples, seg.len, seg.crc32,
           (unsigned long long)seg.start_sample,
           (unsigned long long)seg.start_utc_ms);
    rec_segmenter_destroy(s);
    free(buf);
}

int main(int argc, char **argv)
{
    const char *dir = argc > 1 ? argv[1] : ".";
    int frames = 200;
    int16_t *pcm = malloc((size_t)frames * REC_FRAME_SAMPLES * sizeof(int16_t));
    assert(pcm);
    voice_like(pcm, frames);
    printf("name,samples,bytes,crc32,start_sample,start_utc_ms\n");
    write_seg(dir, "sample_4s_voice.ogg", 0, 1730000000000ull, pcm, frames);
    write_seg(dir, "sample_1s_voice.ogg", 64000, 1730000004000ull, pcm, 50);
    free(pcm);
    return 0;
}
