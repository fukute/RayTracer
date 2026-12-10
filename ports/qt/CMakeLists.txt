# =====================================================================
# RayTracer Qt 版 (Windows / Linux / macOS / iOS / Android) — CMake
#   必要: Qt 6.4 以上 (Core, Gui, Qml, Quick, QuickControls2), CMake 3.21 以上, C++17
#
#   デスクトップ:  cmake -S ports/qt -B build -DCMAKE_PREFIX_PATH=<Qt のパス>
#                  cmake --build build --config Release
#   Android:       <Qt>/android_arm64_v8a/bin/qt-cmake -S ports/qt -B build-android ...
#   iOS:           <Qt>/ios/bin/qt-cmake -S ports/qt -B build-ios -G Xcode
#   (詳しくは ports/README.md)
# =====================================================================
cmake_minimum_required(VERSION 3.21)
project(RayTracerQt VERSION 0.1.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
if(MSVC)
    add_compile_options(/utf-8)        # 日本語の文字列・コメントを UTF-8 として読む
endif()

find_package(Qt6 6.4 REQUIRED COMPONENTS Core Gui Qml Quick QuickControls2)
qt_standard_project_setup()

# 共通コア (C++17・依存なし)
add_subdirectory(../core ${CMAKE_CURRENT_BINARY_DIR}/rtcore)

qt_add_executable(RayTracerQt
    src/main.cpp
    src/RenderController.h src/RenderController.cpp
    src/Localization.h src/Localization.cpp
    src/GpuTracer.h src/GpuTracer.cpp
    resources.qrc
)

target_link_libraries(RayTracerQt PRIVATE rtcore Qt6::Core Qt6::Gui Qt6::Qml Qt6::Quick Qt6::QuickControls2)

set_target_properties(RayTracerQt PROPERTIES
    OUTPUT_NAME "RayTracer"
    WIN32_EXECUTABLE ON
    MACOSX_BUNDLE ON
    MACOSX_BUNDLE_GUI_IDENTIFIER "io.github.fukute.raytracer"
    MACOSX_BUNDLE_BUNDLE_NAME "RayTracer"
    MACOSX_BUNDLE_SHORT_VERSION_STRING "${PROJECT_VERSION}"
    MACOSX_BUNDLE_BUNDLE_VERSION "${PROJECT_VERSION}"
)

if(ANDROID)
    set_property(TARGET RayTracerQt PROPERTY QT_ANDROID_PACKAGE_SOURCE_DIR ${CMAKE_CURRENT_SOURCE_DIR}/android)
endif()

if(IOS)
    set_target_properties(RayTracerQt PROPERTIES
        MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/ios/Info.plist.in
        XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"          # iPhone と iPad
    )
endif()

include(GNUInstallDirs)
install(TARGETS RayTracerQt
    BUNDLE DESTINATION .
    RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})

# Linux: メニューに出すための .desktop ファイル
if(UNIX AND NOT APPLE AND NOT ANDROID)
    install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../linux/io.github.fukute.raytracer.desktop
            DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
endif()
