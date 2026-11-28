# Builds Golden Gate's C core (with Mbed TLS and lwIP) as one static library for iOS,
# from the third_party/golden-gate submodule, with upstream's iOS profile.
cmake_minimum_required(VERSION 3.19)
project(airbuzz_goldengate_ios C)

if(NOT GG_ROOT)
  get_filename_component(GG_ROOT ${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/golden-gate ABSOLUTE)
endif()
include(${GG_ROOT}/xp/config/profiles/iOS.cmake)
set(CMAKE_XCODE_ATTRIBUTE_IPHONEOS_DEPLOYMENT_TARGET "27.0" CACHE STRING "" FORCE)
set(LWIP_DEBUG FALSE CACHE BOOL "" FORCE)
add_subdirectory(${GG_ROOT}/xp ${CMAKE_BINARY_DIR}/gg)
