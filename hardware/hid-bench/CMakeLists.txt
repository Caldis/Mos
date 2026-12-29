cmake_minimum_required(VERSION 3.16)

if(DEFINED ENV{ESP_HARNESS_DEV_ROOT} AND NOT "$ENV{ESP_HARNESS_DEV_ROOT}" STREQUAL "")
    set(_ESP_HARNESS_ROOT "$ENV{ESP_HARNESS_DEV_ROOT}")
elseif(DEFINED ENV{ESP_HARNESS_ROOT} AND NOT "$ENV{ESP_HARNESS_ROOT}" STREQUAL "")
    set(_ESP_HARNESS_ROOT "$ENV{ESP_HARNESS_ROOT}")
else()
    # Default sibling layout: <workspace>/Mos/hardware/hid-bench -> <workspace>/esp-harness
    get_filename_component(_ESP_HARNESS_ROOT "${CMAKE_CURRENT_LIST_DIR}/../../../esp-harness" ABSOLUTE)
endif()

list(APPEND EXTRA_COMPONENT_DIRS
    "${_ESP_HARNESS_ROOT}/components/esp-harness-console"
    "${_ESP_HARNESS_ROOT}/components/esp-harness-hid"
    "${_ESP_HARNESS_ROOT}/components/esp-harness-fb"
    "${_ESP_HARNESS_ROOT}/components/esp-harness-probe"
    "${_ESP_HARNESS_ROOT}/components/esp-harness-nvs"
    "${_ESP_HARNESS_ROOT}/components/esp-harness-util"
    "${CMAKE_CURRENT_LIST_DIR}/components"
)

include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(mos_hid_bench)
