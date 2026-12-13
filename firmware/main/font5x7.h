#pragma once
#include <stdint.h>
#define FONT5X7_CHARS 64
#define FONT5X7_W 5
#define FONT5X7_H 7
extern const uint8_t font5x7[FONT5X7_CHARS][5];
int font5x7_char_index(char c);
