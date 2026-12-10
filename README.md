# RayTracer

**日本語** | [English](README.en.md)

macOS 向けのパストレーシング・レイトレーサーです。JSON シーンや glTF / GLB モデルを読み込んで、静止画やアニメーション（MP4 など）をレンダリングします。シーンエディタと glTF エディタも付いています。

> [!IMPORTANT]
> **このプロジェクトのコードは AI（Anthropic の Claude）が生成したものです。**
> 作者（[@fukute](https://github.com/fukute)）が要件を伝え、動作を確かめながら、対話で少しずつ作ってきました。
> AI が書いたコードなので、思わぬ不具合や非効率な部分が残っている可能性があります。

> [!WARNING]
> **開発途中です。** 機能・画面・シーンファイルの形式は、予告なく変わることがあります。
> 不具合の報告や提案は Issues へどうぞ。

<p align="center"><img src="docs/images/space_battle_preview.png" width="640" alt="宇宙戦闘シーンの構図確認用プレビュー (簡易描画)"></p>

## できること

| 分類 | 内容 |
|---|---|
| レンダリング | パストレーシング（直接光サンプリング・ロシアンルーレット）、BVH（SAH）、CPU マルチコア並列 |
| GPU | **Metal GPU パストレーサ**、ノイズ除去（À-Trous）＋適応サンプリング、**SceneKit 高速プレビュー**（3 方式から選択） |
| 形状 | 球・箱・平面・円柱・円錐・トーラス、SDF（合成演算・ねじれ）、ボクセル、OBJ / STL、**glTF 2.0 / GLB**（PBR 材質・テクスチャ・ライト・カメラ・アニメーション） |
| 材質 | 拡散・Phong・金属・ガラス・発光・PBR・glTF PBR（クリアコート・透過など） |
| アニメーション | 物体・カメラ・光源のキーフレーム（なめらか／一定速度／曲線）、**JSON 式と glTF 式の両方**、動きだけを別ファイル（`.anim.json` / `.glb`）で保存・読み込み |
| カメラワーク | 一周・回転・ダイナミック・らせん・フライバイ・おまかせ・全方向 360°（宙返り）を自動生成 |
| 書き出し | MP4 / PNG 連番 / **動き付き glTF（GLB）** |
| エディタ | シーンエディタ（3 面図＋透視図、タイムライン、数値入力）、glTF エディタ（ノード・材質・光源・カメラ・自由変形・タイムライン） |
| サンプル | 宇宙戦闘シーンの生成（要塞星・母艦・戦闘機、カット割り付き 12 秒アニメ）など |
| 言語 | **日本語 / English**（ツールバーの 🌐 メニューか「設定」（⌘,）で切り替え。再起動で反映） |

詳しい説明や学習用のメモは [docs/DEVELOPMENT_NOTES.md](docs/DEVELOPMENT_NOTES.md)（英語版：[DEVELOPMENT_NOTES.en.md](docs/DEVELOPMENT_NOTES.en.md)）にあります。

## 動作環境

- macOS 14 (Sonoma) 以上
- **Apple シリコン Mac と Intel Mac の両方に対応**（Universal ビルド：arm64 + x86_64）
  - Intel Mac では、GPU（AMD / Intel）に合わせてテクスチャの扱いと GPU への処理の割り振りを切り替えます
  - Intel Mac の実機ではまだ十分に試していません。不具合があれば Issues で教えてください
- Xcode 15.4 以上（Swift 5.10 以上）

## ビルドと実行

```bash
git clone https://github.com/fukute/RayTracer.git
cd RayTracer
open RayTracer.xcodeproj
```

Xcode で **Product → Run（⌘R）** を選ぶと起動します。Intel Mac 用も含む配布版を作るときは **Product → Archive** を選びます（Release 構成では arm64 と x86_64 の両方を含むバイナリになります）。

### 使い方の入り口

1. メイン画面の「JSON シーンを開く」で `example_scenes/` のシーンを開く（glTF / GLB を直接開くこともできます）
2. 「レンダラ」で CPU / Metal GPU / SceneKit を選び、プレビューまたはレンダリング
3. アニメーションは MP4・PNG 連番・動き付き glTF に書き出し
4. 編集はシーンエディタ（⇧⌘E）または glTF エディタ（⇧⌘G）で

### サンプル

| ファイル | 内容 |
|---|---|
| `example_scenes/full_scene.json` | 基本機能をひととおり使ったシーン |
| `example_scenes/showcase_scene.json` | 物体の回転とカメラ移動のショーケース（`showcase_motion.anim.json` は動きだけを取り出したもの） |
| `example_scenes/advanced_scene.json` | CSG・ねじれ（SDF）・ボクセル・ポリゴン |
| `example_scenes/gltf_showroom.json` | glTF モデルの展示用（`models/` にモデルを置いて使います） |
| `example_scenes/space_battle/` | 宇宙戦闘シーン（`python3 make_space_battle.py` で作り直せます） |

## ロードマップ

**Windows・Linux・iPhone・iPad・Android** への移植を予定しています。
Mac 以外の画面は **Qt 6** で作ります。詳しくは [ROADMAP.md](ROADMAP.md) をご覧ください。

| 段階 | 対象 | 状況 |
|---|---|---|
| 0 | macOS（Apple シリコン） | ✅ 動作中（開発途中） |
| 1 | **macOS（Intel）** | 🔧 Universal ビルドと Metal の対応を実施済み。実機での確認中 |
| 2 | 共通コアの切り出し（C++17） | 🔧 第 1 版：JSON シーン・形状・材質・光源・パストレーサ（CPU）を移植（`ports/core`） |
| 3 | **Windows（Qt 6 / Visual Studio）** | 🔧 第 1 版：Visual Studio 2022 のソリューション（`ports/windows/RayTracer.sln`）。実機未確認 |
| 4 | **Linux（Qt 6）** | 🔧 第 1 版：CMake でビルド・動作確認済み（Ubuntu 24.04 / Qt 6.4） |
| 5 | **iPad / iPhone（Qt 6）** | 🔧 第 1 版：タッチ向け画面と Xcode プロジェクト生成の設定。実機未確認 |
| 6 | **Android（Qt 6）** | 🔧 第 1 版：CMake + Qt for Android の設定。実機未確認 |

Qt 版は JSON シーンと glTF / GLB を開いて、CPU または GPU（OpenGL）でレンダリングできます（ノイズ除去・適応サンプリング・PNG 保存・PNG 連番）。MP4・カメラワーク・エディタはこれから移植します。
ビルド方法は [ports/README.md](ports/README.md) をご覧ください。

## 画面の言語

日本語と英語に対応しています。ツールバーの 🌐「言語 / Language」メニュー、アプリのメニュー、または「設定」（⌘,）で選び、アプリを再起動すると切り替わります（初期値は macOS の言語設定に合わせます）。

英訳は `RayTracer/Core/LocalizationEnglish.swift` の表にまとめてあります（日本語の文 → 英語）。訳の改善の提案も歓迎します。

## ライセンス

[MIT License](LICENSE)

---

English documentation: [README.en.md](README.en.md) / [ROADMAP.en.md](ROADMAP.en.md) / [docs/DEVELOPMENT_NOTES.en.md](docs/DEVELOPMENT_NOTES.en.md) / [ports/README.md](ports/README.md)
