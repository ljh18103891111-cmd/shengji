idf_component_register(
    SRCS "app_main.c" "app_state.c" "timebase.c" "app_nvs.c"
         "store_glue.c" "pcm_ring.c" "capture.c" "recorder.c"
         "ui.c" "font5x7.c" "font_cjk.c" "ble_service.c"
    INCLUDE_DIRS "."
    REQUIRES rec_core folotoy_bsp bt nvs_flash esp_partition esp_timer driver esp_app_format
)
