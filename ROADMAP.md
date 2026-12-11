# ロードマップ

**日本語** | [English](ROADMAP.en.md)

> このプロジェクトは AI（Anthropic の Claude）が生成したコードを元にした、開発途中のソフトウェアです。
> この計画も途中で変わることがあります。

## 目標

今の macOS 版（SwiftUI + Metal）を、次のプラットフォームで動かします。

- **macOS（Intel）**
- **Windows**
- **Linux**
- **iPad / iPhone**
- **Android**

Mac 以外の画面は **Qt 6** で作ります。デスクトップは Qt Widgets か Qt Quick、タブレットとスマートフォンはタッチ操作向けの Qt Quick（QML）を使う予定です。
macOS は当面、今の SwiftUI 版を続けます（Qt 版も macOS でビルドできるようにする予定です）。

## 段階

### 段階 1 — Intel Mac 対応（実施中）

- [x] Universal ビルド（`ARCHS = $(ARCHS_STANDARD)` → Release で arm64 + x86_64）
- [x] Metal：Intel Mac の GPU（AMD / Intel）では、テクスチャを `.shared` ではなく `.managed` で作る
- [x] Metal：端数のあるスレッドグループ分けができない古い GPU では、8×8 単位に切り上げて起動
- [ ] Intel Mac の実機で、CPU・Metal・SceneKit の 3 方式を確認
- [ ] 2 つの GPU を持つ MacBook Pro で、どちらの GPU を使うか選べるようにする
- [ ] 遅い GPU で 1 回の処理が長くなりすぎないよう、描画を細かく分ける

### 段階 2 — 共通コアの切り出し（第 1 版：実施済み）

- [x] `ports/core`：依存ライブラリなしの C++17。JSON 読み込み・形状（SDF・ボクセル・OBJ/STL を含む）・材質・光源・空・カメラ（被写界深度）・キーフレーム・BVH・パストレーサ（直接光サンプリング）・トーンマップ・PNG 書き出し
- [x] `ports/cli`：コマンドライン版 `rt_cli`（静止画・PNG 連番）
- [x] glTF / GLB、ノイズ除去、適応サンプリング
- [x] GPU：OpenGL 4.3 / ES 3.1 のコンピュートシェーダ（Windows・Linux・Android。GeForce GT 650M などの古い GPU も対象）
- [x] MP4（Windows: Media Foundation / その他: ffmpeg）、カメラワークの自動生成、`.anim.json`、宇宙戦闘シーン、再生
- [ ] シーンエディタ、glTF エディタ
- [ ] iPhone / iPad の GPU（Metal）

Qt で各プラットフォームに移植するため、画面以外の処理を **C++17（または C++20）** の共通ライブラリにまとめます。

| 部分 | 今（Swift） | 共通コア（予定） |
|---|---|---|
| シーン | `SceneModel` / `SceneLoader`（JSON） | 同じ JSON 形式をそのまま読む（互換を保つ） |
| 形状・BVH | `Shapes` / `SDF` / `Voxel` / `TriangleMesh` | C++ に移植（SAH BVH・SDF・ボクセル・メッシュ） |
| glTF | 自前のローダー / エディタ用ドキュメント | 自前のまま移植するか、cgltf などを利用 |
| パストレーサ | `PathTracer`（CPU） | C++ に移植。スレッドは `std::thread` か TBB |
| GPU | Metal | **Vulkan コンピュート**（Windows / Linux / Android）と Metal（macOS / iOS）。必要なら Direct3D 12 |
| ノイズ除去 | À-Trous＋適応サンプリング | C++ に移植。将来は Intel Open Image Denoise も検討 |
| プレビュー | SceneKit | Qt Quick 3D か、Vulkan / Metal のラスタライズ |
| 動画 | AVFoundation | FFmpeg（各プラットフォーム共通） |
| アニメーション | `AnimClip`（JSON 式 ⇔ glTF 式） | 同じ形式で移植 |

macOS の SwiftUI 版からも、この共通コアを呼べるようにすることを目指します（C++ と Swift の相互呼び出し）。

### 段階 3 — Windows（Qt 6）

- [x] Visual Studio 2022 のソリューション `ports/windows/RayTracer.sln`（Qt VS Tools 不要・Qt を自動検出、rtcore / rt_cli / RayTracerQt の 3 プロジェクト。VS 2022 / 2026）
- [x] Qt Quick のメイン画面（シーンを開く・サンプル・プレビュー/中/最高・保存・時刻・PNG 連番・ログ・日本語/English）
- [ ] Windows 実機でのビルドと確認

- Qt 6 でビルド（Visual Studio 2022 / MSVC。CMake でも可）
- メイン画面（シーンを開く・レンダラの選択・プレビュー・書き出し）→ シーンエディタ → glTF エディタ の順に移植
- GPU は Vulkan コンピュート

### 段階 4 — Linux（Qt 6）

- [x] CMake でビルドし、Ubuntu 24.04（Qt 6.4）で動作確認（デスクトップ・スマートフォン幅の両方の画面）
- [x] `.desktop` ファイル

- Windows 版と同じ Qt と CMake の構成（GCC / Clang）
- GPU は Vulkan コンピュート。配布は AppImage などを検討

### 段階 5 — iPad / iPhone（Qt 6）

- [x] 画面幅に合わせて 1 列 / 2 列を切り替える Qt Quick の画面、Info.plist、iPhone と iPad の両対応（`TARGETED_DEVICE_FAMILY 1,2`）
- [ ] 実機での確認、署名、App Store 向けの設定

- タッチ操作向けの Qt Quick の画面（エディタはタブレットを優先）
- GPU は Metal（共通コアから呼ぶ）
- 端末の性能に合わせて、解像度とサンプル数の初期値を下げる

### 段階 6 — Android（Qt 6）

- [x] `AndroidManifest.xml`、content:// のファイルを Qt 経由で読む仕組み
- [ ] 実機での確認、APK / AAB の署名

- iPad / iPhone と同じ Qt Quick の画面
- GPU は Vulkan コンピュート（対応端末のみ。ほかは CPU）

## 共通の方針

- **シーンファイル（JSON）・動きのファイル（`.anim.json`）・glTF の互換を保つ**：どのプラットフォームで作ったシーンも同じように開けるようにします
- サンプルシーンとサンプルモデル（`example_scenes/`）を、全プラットフォームの動作確認に使います
- 画面の言語は日本語と英語に対応済みです（`Core/LocalizationEnglish.swift`）。Qt 版でも同じ訳を使えるよう、Qt 版は `ports/qt/i18n/en.json`（日本語の文 → 英語）を読む翻訳クラスで切り替えます（再起動不要）
