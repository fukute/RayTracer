# ロードマップ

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

### 段階 2 — 共通コアの切り出し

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

- Qt 6 と CMake でビルド（Visual Studio 2022 / MSVC）
- メイン画面（シーンを開く・レンダラの選択・プレビュー・書き出し）→ シーンエディタ → glTF エディタ の順に移植
- GPU は Vulkan コンピュート

### 段階 4 — Linux（Qt 6）

- Windows 版と同じ Qt と CMake の構成（GCC / Clang）
- GPU は Vulkan コンピュート。配布は AppImage などを検討

### 段階 5 — iPad / iPhone（Qt 6）

- タッチ操作向けの Qt Quick の画面（エディタはタブレットを優先）
- GPU は Metal（共通コアから呼ぶ）
- 端末の性能に合わせて、解像度とサンプル数の初期値を下げる

### 段階 6 — Android（Qt 6）

- iPad / iPhone と同じ Qt Quick の画面
- GPU は Vulkan コンピュート（対応端末のみ。ほかは CPU）

## 共通の方針

- **シーンファイル（JSON）・動きのファイル（`.anim.json`）・glTF の互換を保つ**：どのプラットフォームで作ったシーンも同じように開けるようにします
- サンプルシーンとサンプルモデル（`example_scenes/`）を、全プラットフォームの動作確認に使います
- 画面の言語は日本語と英語に対応済みです（`Core/LocalizationEnglish.swift`）。Qt 版でも同じ訳を使えるよう、表を Qt の翻訳ファイル（`.ts`）に変換する予定です
