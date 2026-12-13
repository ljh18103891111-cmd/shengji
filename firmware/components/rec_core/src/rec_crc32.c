#include "rec_crc32.h"

static uint32_t s_ieee_table[256];
static uint32_t s_ogg_table[256];
static int s_tables_ready;

static void build_tables(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) {
            c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        }
        s_ieee_table[i] = c;
    }
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i << 24;
        for (int k = 0; k < 8; k++) {
            c = (c & 0x80000000u) ? ((c << 1) ^ 0x04C11DB7u) : (c << 1);
        }
        s_ogg_table[i] = c;
    }
    s_tables_ready = 1;
}

uint32_t rec_crc32_update(uint32_t crc, const void *data, size_t len)
{
    if (!s_tables_ready) build_tables();
    const uint8_t *p = (const uint8_t *)data;
    crc = ~crc;
    while (len--) crc = s_ieee_table[(crc ^ *p++) & 0xFF] ^ (crc >> 8);
    return ~crc;
}

uint32_t rec_crc32(const void *data, size_t len)
{
    return rec_crc32_update(0, data, len);
}

uint32_t rec_ogg_crc(const void *data, size_t len)
{
    if (!s_tables_ready) build_tables();
    const uint8_t *p = (const uint8_t *)data;
    uint32_t crc = 0;
    while (len--) crc = (crc << 8) ^ s_ogg_table[((crc >> 24) ^ *p++) & 0xFF];
    return crc;
}
