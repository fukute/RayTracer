# RayTracer 共通コア (C++17・外部ライブラリ不要) / portable core library
cmake_minimum_required(VERSION 3.16)
project(rtcore LANGUAGES CXX)
add_library(rtcore STATIC
    src/rt_core.h src/rt_internal.h src/rt_math.h src/rt_json.h
    src/rt_json.cpp src/rt_geometry.cpp src/rt_shading.cpp src/rt_scene.cpp src/rt_render.cpp src/rt_gltf.cpp src/rt_gpu.cpp src/rt_video.cpp src/rt_motion.cpp)
target_include_directories(rtcore PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_compile_features(rtcore PUBLIC cxx_std_17)
if(MSVC)
    target_compile_options(rtcore PRIVATE /utf-8 /W3)
endif()
find_package(Threads REQUIRED)
target_link_libraries(rtcore PUBLIC Threads::Threads)
