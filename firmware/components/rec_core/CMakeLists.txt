idf_component_register(
    SRCS "src/rec_crc32.c" "src/rec_proto.c" "src/rec_store.c"
         "src/rec_transfer.c" "src/ogg_opus.c" "src/rec_segmenter.c"
    INCLUDE_DIRS "include"
    REQUIRES opus
)
