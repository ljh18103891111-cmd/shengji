#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* IEEE 802.3 / zlib CRC32: reflected polynomial 0xEDB88320, init and final
 * xor 0xFFFFFFFF. Used for protocol content_crc32. */
uint32_t rec_crc32(const void *data, size_t len);
uint32_t rec_crc32_update(uint32_t crc, const void *data, size_t len);

/* Ogg's CRC: polynomial 0x04C11DB7, MSB-first, init 0, no final xor. */
uint32_t rec_ogg_crc(const void *data, size_t len);

#ifdef __cplusplus
}
#endif
