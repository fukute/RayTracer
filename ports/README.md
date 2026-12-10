# RayTracer — Qt 6 edition (Windows / Linux / iPhone / iPad / Android)

**English** | [日本語](#日本語)

> [!WARNING]
> Version 0.1, AI-generated and work in progress. It has been built and run on **Linux** only.
> The Windows, iOS / iPadOS and Android builds are prepared but **not yet tested on those platforms**.

## Layout

| Folder | Content |
|---|---|
| `core/` | Portable renderer core, C++17, no dependencies (`rtcore` static library). Reads the same JSON scenes as the macOS edition |
| `cli/` | Command-line renderer `rt_cli` |
| `qt/` | Qt 6 Quick app (one QML UI for desktop and touch; Japanese / English) |
| `windows/` | Visual Studio 2022 solution `RayTracer.sln` |
| `linux/` | `.desktop` file |

### What v0.1 can do
- Open JSON scenes (`example_scenes/*.json`) or the built-in samples
- Render at preview / medium / full quality (multithreaded), cancel, show progress
- Pick the animation time, export the animation as a PNG sequence, save the image as PNG
- Japanese / English UI, switched instantly from the 🌐 menu
- Shapes: sphere, box, plane, cylinder, cone, torus, sierpinski, cubeframe, holedcube, gear, sdf, voxel, OBJ / STL meshes

### Not yet
glTF / GLB, GPU rendering, denoising, adaptive sampling, MP4, the scene editor and the glTF editor (see [ROADMAP.en.md](../ROADMAP.en.md)).

## Requirements
- **Qt 6.4 or later** with Qt Quick and Qt Quick Controls (6.8 LTS recommended)
- CMake 3.21 or later and a C++17 compiler

## Command-line renderer (any platform)

```bash
cmake -S ports/cli -B build-cli -DCMAKE_BUILD_TYPE=Release
cmake --build build-cli --config Release
./build-cli/rt_cli example_scenes/full_scene.json out.png --quality medium
./build-cli/rt_cli example_scenes/showcase_scene.json frames/ --animation --quality preview
```

Options: `--time T`, `--quality preview|medium|full`, `--spp N`, `--size WxH`, `--threads N`.

## Windows (Visual Studio 2022 / 2026)

The projects use the default toolset of the Visual Studio that opens them (v143 for 2022, v145 for 2026).

1. Install **Visual Studio 2022 or 2026** with "Desktop development with C++"
2. Install **Qt 6.8 for MSVC 2022 64-bit** with the Qt Online Installer
3. In Visual Studio: Extensions → Manage Extensions → install **Qt Visual Studio Tools**; then Extensions → Qt VS Tools → Qt Versions → add the Qt folder (e.g. `C:\Qt\6.8.3\msvc2022_64`) and name it **`6.8_msvc2022_64`** (the name used by the project; or change *Qt Installation* in the RayTracerQt project properties)
4. Open `ports\windows\RayTracer.sln`, choose **Release | x64**, set **RayTracerQt** as the startup project and press F5

Output goes to `ports\windows\build\x64\Release\`. The project runs `windeployqt` after building (Qt Deploy), so the folder can be zipped and copied to other PCs (the Visual C++ runtime is needed there).
`rt_cli` (console renderer) and `rtcore` (static library) are in the same solution.

Using CMake instead (Developer PowerShell):

```powershell
cmake -S ports\qt -B build-win -G "Visual Studio 17 2022" -A x64 -DCMAKE_PREFIX_PATH=C:\Qt\6.8.3\msvc2022_64
cmake --build build-win --config Release
C:\Qt\6.8.3\msvc2022_64\bin\windeployqt.exe --qmldir ports\qt\qml build-win\Release\RayTracer.exe
```

## Linux

```bash
# Ubuntu / Debian
sudo apt install build-essential cmake qt6-base-dev qt6-declarative-dev \
     qml6-module-qtquick qml6-module-qtquick-controls qml6-module-qtquick-layouts \
     qml6-module-qtquick-dialogs qml6-module-qtquick-window qml6-module-qtqml-workerscript
cmake -S ports/qt -B build-linux -DCMAKE_BUILD_TYPE=Release
cmake --build build-linux -j
./build-linux/RayTracer                       # or: ./build-linux/RayTracer example_scenes/full_scene.json
sudo cmake --install build-linux              # installs the binary and the .desktop file
```

Fedora: `sudo dnf install cmake gcc-c++ qt6-qtbase-devel qt6-qtdeclarative-devel`.

## iPhone / iPad

On a Mac with Xcode and **Qt 6 for iOS** installed:

```bash
~/Qt/6.8.3/ios/bin/qt-cmake -S ports/qt -B build-ios -G Xcode
open build-ios/RayTracerQt.xcodeproj
```

In Xcode, select the RayTracerQt target → Signing & Capabilities → choose your Team, then run on a device or simulator. The app targets both iPhone and iPad (`TARGETED_DEVICE_FAMILY 1,2`); the layout switches to two columns on wide screens. Images are saved in the app's Pictures folder (visible in the Files app).

## Android

Install **Android Studio** (SDK, NDK r26 or later, JDK 17) and **Qt 6 for Android (arm64-v8a)**:

```bash
~/Qt/6.8.3/android_arm64_v8a/bin/qt-cmake -S ports/qt -B build-android \
    -DANDROID_SDK_ROOT=$HOME/Android/Sdk -DANDROID_NDK_ROOT=$HOME/Android/Sdk/ndk/26.1.10909125 \
    -DCMAKE_BUILD_TYPE=Release
cmake --build build-android --target apk
adb install build-android/android-build/build/outputs/apk/debug/android-build-debug.apk
```

Qt Creator can also open `ports/qt/CMakeLists.txt` directly for all platforms (choose the kit for the target).

## Testing switches

`RayTracer --sample full_scene --lang en --window 390x844 --screenshot shot.png` opens a sample, sets the language and window size, and saves a screenshot after the first preview (used for automated checks; works with `-platform offscreen` on Linux).

---

## 日本語

> [!WARNING]
> 第 1 版（0.1）で、AI が生成した開発途中のものです。ビルドと動作を確かめたのは **Linux だけ**です。
> Windows・iOS / iPadOS・Android 向けの設定は用意してありますが、**それぞれの実機ではまだ試していません**。

### フォルダ
| フォルダ | 内容 |
|---|---|
| `core/` | 共通のレンダラ（C++17・依存なしの静的ライブラリ `rtcore`）。macOS 版と同じ JSON シーンを読みます |
| `cli/` | コマンドライン版 `rt_cli` |
| `qt/` | Qt 6 Quick のアプリ（デスクトップとタッチで同じ QML 画面。日本語 / English） |
| `windows/` | Visual Studio 2022 のソリューション `RayTracer.sln` |
| `linux/` | `.desktop` ファイル |

### 第 1 版でできること
- JSON シーン（`example_scenes/*.json`）や内蔵サンプルを開く
- プレビュー / 中 / 最高 の画質でレンダリング（マルチスレッド・中止・進捗表示）
- アニメーションの時刻を選ぶ、PNG 連番で書き出す、画像を PNG で保存
- 日本語 / English（🌐 メニューですぐ切り替え）
- 形状：球・箱・平面・円柱・円錐・トーラス・シェルピンスキー・枠立方体・穴あき立方体・歯車・SDF・ボクセル・OBJ / STL

まだ：glTF / GLB、GPU、ノイズ除去、適応サンプリング、MP4、シーンエディタ、glTF エディタ（[ROADMAP.md](../ROADMAP.md)）。

### 必要なもの
- **Qt 6.4 以上**（Qt Quick・Qt Quick Controls を含む。6.8 LTS を推奨）、CMake 3.21 以上、C++17 のコンパイラ

### Windows（Visual Studio 2022 / 2026）
プロジェクトは、開いた Visual Studio の標準のツールセット（2022 は v143、2026 は v145）でビルドします。

1. **Visual Studio 2022 または 2026** を「C++ によるデスクトップ開発」付きでインストール
2. Qt Online Installer で **Qt 6.8 の MSVC 2022 64-bit** をインストール
3. Visual Studio の「拡張機能 → 拡張機能の管理」で **Qt Visual Studio Tools** を入れ、「拡張機能 → Qt VS Tools → Qt Versions」で Qt のフォルダ（例：`C:\Qt\6.8.3\msvc2022_64`）を **`6.8_msvc2022_64`** という名前で登録（別の名前にしたときは RayTracerQt のプロジェクトのプロパティで *Qt Installation* を変更）
4. `ports\windows\RayTracer.sln` を開き、**Release | x64** を選び、**RayTracerQt** をスタートアッププロジェクトにして F5

できたものは `ports\windows\build\x64\Release\` に出ます。ビルド後に `windeployqt` が動くので（Qt Deploy）、このフォルダをまとめて別の PC にコピーして使えます（Visual C++ ランタイムが必要）。
CMake でのビルド方法は上の英語の欄を参照してください。

### Linux
上の英語の欄のコマンド（apt でパッケージを入れて cmake）でビルドします。`sudo cmake --install build-linux` で、本体と `.desktop` ファイルが入ります。

### iPhone / iPad
Xcode と **Qt 6 for iOS** を入れた Mac で `qt-cmake -G Xcode` を実行し、できた Xcode プロジェクトで署名のチーム（Team）を選んで実行します。iPhone と iPad の両方に対応し、横に広い画面では 2 列になります。

### Android
**Android Studio**（SDK・NDK r26 以上・JDK 17）と **Qt 6 for Android（arm64-v8a）** を入れ、上の英語の欄のコマンドで APK を作ります。Qt Creator で `ports/qt/CMakeLists.txt` を開いてキットを選ぶ方法でも、すべてのプラットフォーム向けにビルドできます。
