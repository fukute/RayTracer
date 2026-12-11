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

### What it can do
- Open JSON scenes (`example_scenes/*.json`) or the built-in samples
- Render at preview / medium / full quality (multithreaded), cancel, show progress
- Pick the animation time, export the animation as a PNG sequence, save the image as PNG
- Japanese / English UI, switched instantly from the 🌐 menu
- Shapes: sphere, box, plane, cylinder, cone, torus, sierpinski, cubeframe, holedcube, gear, sdf, voxel, OBJ / STL meshes
- **glTF 2.0 / GLB**: PBR materials and textures, normal maps, alpha, transmission, clearcoat, lights, cameras, animations. Opening a model (.gltf / .glb / .obj / .stl) places it in a test scene with floor, sun, sky and an orbiting camera
- **Denoising** (edge-preserving À-Trous) and **adaptive sampling**
- **GPU path tracing** with OpenGL 4.3 compute shaders (OpenGL ES 3.1 on mobile). Works on older GPUs such as the GeForce GT 650M; laptops are asked to use the discrete GPU. Falls back to the CPU when the GPU is not available

- **MP4 (H.264) export**: Media Foundation on Windows (built in), the `ffmpeg` command on Linux / macOS
- **Camera work** (9 kinds, same as the macOS edition), **motion files** (`.anim.json`, same format), saving the scene, **playback** at preview quality
- **Space battle scene** (same design as the macOS edition)

### Not yet
The scene editor and the glTF editor, Metal on iPhone / iPad, MP4 on Android / iOS (see [ROADMAP.en.md](../ROADMAP.en.md)).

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
2. Install **Qt 6 for MSVC 2022 64-bit** (6.5 or later, 6.8 LTS recommended) with the Qt Online Installer. **Qt VS Tools are not needed.**
3. Open `ports\windows\RayTracer.sln`, choose **Release | x64**, set **RayTracerQt** as the startup project and press F5

The project finds Qt automatically under `C:\Qt\6.x.y\msvc2022_64` (newest first). If Qt is elsewhere, set the environment variable `QTDIR` to the Qt folder or its `bin` folder (e.g. `D:\Qt\6.8.3\msvc2022_64`, then restart Visual Studio) or write the path in the marked line of `RayTracerQt.vcxproj`. The build log shows the Qt folder it used (`Qt: ...`).

Output goes to `ports\windows\build\x64\Release\`. The project runs `windeployqt` after building, so the folder can be zipped and copied to other PCs (the Visual C++ runtime is needed there).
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

### できること
- JSON シーン（`example_scenes/*.json`）や内蔵サンプルを開く
- プレビュー / 中 / 最高 の画質でレンダリング（マルチスレッド・中止・進捗表示）
- アニメーションの時刻を選ぶ、PNG 連番で書き出す、画像を PNG で保存
- 日本語 / English（🌐 メニューですぐ切り替え）
- 形状：球・箱・平面・円柱・円錐・トーラス・シェルピンスキー・枠立方体・穴あき立方体・歯車・SDF・ボクセル・OBJ / STL
- **glTF 2.0 / GLB**：PBR 材質とテクスチャ・法線マップ・切り抜き/半透明・透過・クリアコート・光源・カメラ・アニメーション。モデル（.gltf / .glb / .obj / .stl）を開くと、床・太陽・空・カメラの一周付きのシーンに置きます
- **ノイズ除去**（輪郭を保つ À-Trous）と**適応サンプリング**
- **GPU パストレーシング**（OpenGL 4.3 のコンピュートシェーダ。モバイルは OpenGL ES 3.1）。GeForce GT 650M のような古い GPU でも動きます。ノート PC では性能の高い GPU を使うよう指定。GPU が使えないときは CPU で描きます

- **MP4（H.264）の書き出し**：Windows は Media Foundation（標準で入っている）、Linux / macOS は `ffmpeg` コマンド
- **カメラワークの自動生成**（macOS 版と同じ 9 種類）、**動きのファイル**（`.anim.json`、同じ形式）、シーンの保存、プレビュー画質での**再生**
- **宇宙戦闘シーンの生成**（macOS 版と同じ設計）

まだ：シーンエディタ、glTF エディタ、iPhone / iPad の Metal、Android / iOS の MP4（[ROADMAP.md](../ROADMAP.md)）。

### 必要なもの
- **Qt 6.4 以上**（Qt Quick・Qt Quick Controls を含む。6.8 LTS を推奨）、CMake 3.21 以上、C++17 のコンパイラ

### Windows（Visual Studio 2022 / 2026）
プロジェクトは、開いた Visual Studio の標準のツールセット（2022 は v143、2026 は v145）でビルドします。

1. **Visual Studio 2022 または 2026** を「C++ によるデスクトップ開発」付きでインストール
2. Qt Online Installer で **Qt 6（6.5 以上、6.8 LTS を推奨）の MSVC 2022 64-bit** をインストール。**Qt VS Tools は不要です**
3. `ports\windows\RayTracer.sln` を開き、**Release | x64** を選び、**RayTracerQt** をスタートアッププロジェクトにして F5

Qt は `C:\Qt\6.x.y\msvc2022_64` から自動で探します（新しい版を優先）。別の場所に入れたときは、環境変数 `QTDIR` に Qt のフォルダか、その `bin` フォルダ（例：`D:\Qt\6.8.3\msvc2022_64`。設定後に Visual Studio を再起動）を設定するか、`RayTracerQt.vcxproj` の「ここに Qt のパスを書く」の行に書いてください。使った Qt のフォルダはビルドの出力に `Qt: ...` と表示されます。

できたものは `ports\windows\build\x64\Release\` に出ます。ビルド後に `windeployqt` が動くので、このフォルダをまとめて別の PC にコピーして使えます（Visual C++ ランタイムが必要）。
CMake でのビルド方法は上の英語の欄を参照してください。

### Linux
上の英語の欄のコマンド（apt でパッケージを入れて cmake）でビルドします。`sudo cmake --install build-linux` で、本体と `.desktop` ファイルが入ります。

### iPhone / iPad
Xcode と **Qt 6 for iOS** を入れた Mac で `qt-cmake -G Xcode` を実行し、できた Xcode プロジェクトで署名のチーム（Team）を選んで実行します。iPhone と iPad の両方に対応し、横に広い画面では 2 列になります。

### Android
**Android Studio**（SDK・NDK r26 以上・JDK 17）と **Qt 6 for Android（arm64-v8a）** を入れ、上の英語の欄のコマンドで APK を作ります。Qt Creator で `ports/qt/CMakeLists.txt` を開いてキットを選ぶ方法でも、すべてのプラットフォーム向けにビルドできます。
