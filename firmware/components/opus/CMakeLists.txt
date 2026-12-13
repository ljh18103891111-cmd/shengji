# libopus v1.5.2, fixed-point build for ESP32-C3 (no FPU assumption).
# Only the portable C sources are compiled; ARM/x86 intrinsics are not used.
include("${CMAKE_CURRENT_LIST_DIR}/opus_sources.cmake")
set(srcs "")
foreach(s ${OPUS_PORTABLE_SOURCES})
    list(APPEND srcs "${CMAKE_CURRENT_LIST_DIR}/opus/${s}")
endforeach()
idf_component_register(
    SRCS ${srcs}
    INCLUDE_DIRS "opus/include" "opus" "opus/celt" "opus/silk" "opus/silk/fixed" "opus/src"
)
target_compile_definitions(${COMPONENT_LIB} PRIVATE
    OPUS_BUILD=1
    FIXED_POINT=1
    VAR_ARRAYS=1
    DISABLE_FLOAT_API=1
)
target_compile_options(${COMPONENT_LIB} PRIVATE
    -O2 -Wno-unused-parameter -Wno-sign-compare -Wno-maybe-uninitialized -Wno-cpp
)
