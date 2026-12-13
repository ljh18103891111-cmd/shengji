#pragma once
#include "rec_segmenter.h"
#include <stdbool.h>
#include <stdint.h>

#define PCM_RING_FRAMES 48u   /* 0.96 s of 20 ms frames */

typedef struct {
    uint32_t seq;
    int16_t samples[REC_FRAME_SAMPLES];
} pcm_frame_t;

void pcm_ring_init(void);
void pcm_ring_reset(void);
/* Called only by the capture task. Returns false when the ring was full; the
 * frame is still counted in the session timeline by the caller's sequence. */
bool pcm_ring_push(uint32_t seq, const int16_t *samples);
/* Called only by the recorder task. */
bool pcm_ring_pop(pcm_frame_t *out, uint32_t timeout_ms);
uint32_t pcm_ring_depth(void);
