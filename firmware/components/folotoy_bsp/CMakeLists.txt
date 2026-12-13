# Vendored FoloToy AI Passport BSP, subset needed by the recorder.
# Source files are byte-identical to upstream except src/bsp_audio.c, which carries
# a documented DMA-depth patch (see patches/0001-audio-dma-depth.patch).
idf_component_register(
    SRCS "src/bsp_i2c.c"
         "src/bsp_display.c"
         "src/bsp_button.c"
         "src/bsp_audio.c"
         "src/bsp_es8311_sleep_check.c"
         "src/bsp_battery.c"
    INCLUDE_DIRS "include"
    REQUIRES driver esp_driver_i2c esp_driver_i2s esp_driver_spi esp_lcd button esp_adc esp_codec_dev esp_timer
)
