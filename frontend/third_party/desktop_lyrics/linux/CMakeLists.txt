cmake_minimum_required(VERSION 3.13)

set(PROJECT_NAME "desktop_lyrics")
project(${PROJECT_NAME} LANGUAGES CXX)

set(PLUGIN_NAME "desktop_lyrics_plugin")

add_library(${PLUGIN_NAME} SHARED
  "desktop_lyrics_plugin.cc"
  "desktop_lyrics_overlay.cc"
  "desktop_lyrics_overlay_render.cc"
  # SelfMusic 补丁：悬浮层工具栏（悬停/单击、命中测试、几何图标绘制）。
  "desktop_lyrics_overlay_toolbar.cc"
)

apply_standard_settings(${PLUGIN_NAME})

set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden
)

target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL)

target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

target_link_libraries(${PLUGIN_NAME} PRIVATE flutter)

# SelfMusic 补丁：自定义字体要注册进 Fontconfig，pango 才能按真实家族名命中
# （Flutter 的 FontLoader 家族名是引擎内虚拟名，pango 看不到）。
find_package(PkgConfig REQUIRED)
pkg_check_modules(FONTCONFIG REQUIRED fontconfig)
target_include_directories(${PLUGIN_NAME} PRIVATE ${FONTCONFIG_INCLUDE_DIRS})
target_link_libraries(${PLUGIN_NAME} PRIVATE ${FONTCONFIG_LIBRARIES})

set(desktop_lyrics_bundled_libraries "" PARENT_SCOPE)
