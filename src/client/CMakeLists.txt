cmake_minimum_required(VERSION 3.25)
set(CMAKE_OSX_DEPLOYMENT_TARGET 14.0 CACHE STRING "Minimum macOS")
project(MacRemoteClientCore VERSION 0.9.5 LANGUAGES C OBJC)

if(NOT APPLE)
  message(FATAL_ERROR "MacRemoteClientCore requires macOS")
endif()
if(NOT CMAKE_SYSTEM_PROCESSOR MATCHES "^(arm64|aarch64|x86_64)$")
  message(FATAL_ERROR "Unsupported macOS CPU architecture: ${CMAKE_SYSTEM_PROCESSOR}")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

set(FREERDP_CLIENT_SOURCE_ROOT "" CACHE PATH "Clean upstream FreeRDP 3.35.0 checkout")
set(FREERDP_CLIENT_BUILD_ROOT "" CACHE PATH "Clean upstream FreeRDP 3.35.0 client build")
if(NOT IS_DIRECTORY "${FREERDP_CLIENT_SOURCE_ROOT}" OR
   NOT IS_DIRECTORY "${FREERDP_CLIENT_BUILD_ROOT}")
  message(FATAL_ERROR "Set FREERDP_CLIENT_SOURCE_ROOT and FREERDP_CLIENT_BUILD_ROOT")
endif()

set(src "${FREERDP_CLIENT_SOURCE_ROOT}")
set(build "${FREERDP_CLIENT_BUILD_ROOT}")

add_library(freerdp-client-sdk INTERFACE)
target_include_directories(freerdp-client-sdk INTERFACE
  "${src}/include"
  "${build}/include"
  "${src}/winpr/include"
  "${build}/winpr/include")
target_link_libraries(freerdp-client-sdk INTERFACE
  "${build}/client/common/libfreerdp-client3.dylib"
  "${build}/libfreerdp/libfreerdp3.dylib"
  "${build}/winpr/libwinpr/libwinpr3.dylib")

add_compile_options(-Wall -Wextra -Werror "$<$<COMPILE_LANGUAGE:OBJC>:-fobjc-arc>")

add_library(macremote-client-core STATIC
  rdp_client_gfx.c
  rdp_client_input.c
  rdp_client_audio.c
  rdp_client_clipboard.m
  rdp_client_session.c
  ../input/clipboard_formats.m
  ../input/clipboard_files.m)

target_include_directories(macremote-client-core PUBLIC
  "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(macremote-client-core PUBLIC
  freerdp-client-sdk
  "-framework AppKit"
  "-framework Foundation"
  "-framework CoreGraphics")

enable_testing()

add_executable(test-client-clipboard
  ../../tests/test_client_clipboard.m
  ../input/clipboard_formats.m
  ../input/clipboard_files.m)
target_link_libraries(test-client-clipboard PRIVATE freerdp-client-sdk
  "-framework AppKit" "-framework Foundation" "-framework CoreGraphics")
add_test(NAME client-clipboard COMMAND test-client-clipboard)
set_tests_properties(client-clipboard PROPERTIES TIMEOUT 15)

add_executable(test-client-gfx-input
  ../../tests/test_client_gfx_input.c
  rdp_client_gfx.c
  rdp_client_input.c)
target_include_directories(test-client-gfx-input PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
add_test(NAME client-gfx-input COMMAND test-client-gfx-input)

add_executable(test-client-profile-spec
  ../../tests/test_client_profile_spec.c)
target_link_libraries(test-client-profile-spec PRIVATE macremote-client-core)
add_test(NAME client-profile-spec COMMAND test-client-profile-spec)
set_tests_properties(client-profile-spec PROPERTIES TIMEOUT 15)

add_executable(test-three-layer-flow
  ../../tests/test_three_layer_flow.c
  ../stream/stream_profile.c
  rdp_client_gfx.c)
target_include_directories(test-three-layer-flow PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
add_test(NAME three-layer-flow COMMAND test-three-layer-flow)
