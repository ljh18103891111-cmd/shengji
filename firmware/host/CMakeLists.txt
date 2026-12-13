cmake_minimum_required(VERSION 3.16)
project(folotoy_recorder_host_tests C)
set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
enable_testing()

include(${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus_sources.cmake)
set(OPUS_SRC "")
foreach(s ${OPUS_PORTABLE_SOURCES})
  list(APPEND OPUS_SRC "${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus/${s}")
endforeach()
add_library(opus_fixed STATIC ${OPUS_SRC})
target_include_directories(opus_fixed PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus
  ${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus/celt
  ${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus/silk
  ${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus/silk/fixed
  ${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus/src)
target_compile_definitions(opus_fixed PRIVATE
  OPUS_BUILD=1 FIXED_POINT=1 VAR_ARRAYS=1 DISABLE_FLOAT_API=1)
target_compile_options(opus_fixed PRIVATE -Wno-unused-parameter -Wno-sign-compare -O2)

add_library(rec_core_host STATIC
  ../components/rec_core/src/rec_crc32.c
  ../components/rec_core/src/rec_proto.c
  ../components/rec_core/src/rec_store.c
  ../components/rec_core/src/rec_transfer.c
  ../components/rec_core/src/ogg_opus.c
  ../components/rec_core/src/rec_segmenter.c)
target_include_directories(rec_core_host PUBLIC
  ../components/rec_core/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../components/opus/opus/include)
target_link_libraries(rec_core_host PUBLIC opus_fixed m)
target_compile_options(rec_core_host PRIVATE -Wall -Wextra -Werror)

foreach(t test_proto test_store test_transfer test_ogg)
  add_executable(${t} ${t}.c)
  target_link_libraries(${t} PRIVATE rec_core_host)
  target_compile_options(${t} PRIVATE -Wall -Wextra -Werror -UNDEBUG)
  add_test(NAME ${t} COMMAND ${t})
endforeach()

add_executable(gen_samples gen_samples.c)
target_link_libraries(gen_samples PRIVATE rec_core_host)
target_compile_options(gen_samples PRIVATE -Wall -Wextra -Werror -UNDEBUG)
