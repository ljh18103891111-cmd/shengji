# FoloToy AI Passport BSP (vendored subset)

Origin: `https://github.com/FoloToy/ai-passport`, commit
`8e9bfaf3c575e5c8f3107ac8cd04b4b1eb294fd1` (see `UPSTREAM_COMMIT`), MIT license
in `license/LICENSE.folotoy`.

The recorder reuses the official board definitions and drivers for:

- `bsp_pins.h` - LCD, backlight, ADC key ladder, ES8311 I2S/I2C, CW2017.
- `bsp_display.c` - ST7789P3 vendor init sequence, SPI2, LEDC backlight.
- `bsp_audio.c` - ES8311 codec and I2S0 full-duplex setup (16 kHz, mono input).
- `bsp_button.c` - three-key ADC ladder decoding through `espressif/button`.
- `bsp_battery.c` - CW2017 fuel gauge with the official Wanli 500 mAh profile.
- `bsp_i2c.c` - shared I2C bus.

Not vendored: optional LVGL/capture/rounding display layers and deep-sleep-only
helpers. The recorder draws status text through the official `bsp_display_panel()`
handle, so LVGL is not required and its RAM is not spent.

Local change: `src/bsp_audio.c` increases I2S DMA depth from 6x240 to 12x480
frames (~360 ms at 16 kHz). Official 6x240 is only 90 ms, shorter than a flash
sector erase can stall the consumer task. The patch is kept in
`patches/0001-audio-dma-depth.patch` and is the only functional source change.
