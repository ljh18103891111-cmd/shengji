#pragma once

#include <stdint.h>

#define FONT_CJK_SIZE 16

const uint16_t *font_cjk_lookup(uint16_t codepoint);
