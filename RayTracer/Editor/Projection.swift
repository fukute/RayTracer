import Foundation
import CoreGraphics
import simd

// =====================================================================
// Projection.swift
// ---------------------------------------------------------------------
// 3D の座標を 2D の画面座標に変換する「ビューカメラ」です。
// 3面図(上面/正面/側面)は「平行投影」、立体図は「透視投影」を使います。
//
// 【学習ポイント】
//   ・平行投影 : 奥行きに関係なく同じ大きさで描く (製図向き)
//   ・透視投影 : 遠いものほど小さく描く (人間の目や写真に近い)
//   どちらも「カメラの右(r)・上(u)・前(f)ベクトルへの内積」で
//   座標を取り出す、という共通の考え方でできています。
//
// 座標系: 右手系, Y が上。(レンダラ本体と同じ)
// 注意  : このカメラはエディタ画面専用で、レンダリング用カメラ
//         (scene.camera) とは別物です。
// =====================================================================

/// 4つのビューの種類
enum ViewKind: String, CaseIterable, Identifiable {
    case top         = "上面 (Top)"
    case front       = "正面 (Front)"
    case right       = "側面 (Right)"
    case perspective = "立体 (Perspective)"
    var id: String { rawValue }

    var isOrthographic: Bool { self != .perspective }
}

struct ViewCamera {
    var kind: ViewKind
    /// 平行投影: 画面中央に来るワールド座標 / 透視投影: 注視点
    var center: Vec3 = .zero
    /// 平行投影の倍率 (1ワールド単位あたりのピクセル数)
    var zoom: Double = 50
    /// 透視投影の水平回転 (ラジアン)
    var yaw: Double = 0.7
    /// 透視投影の仰角 (ラジアン)
    var pitch: Double = 0.5
    /// 透視投影で注視点からカメラまでの距離
    var distance: Double = 14
    var fovDegrees: Double = 45

    init(kind: ViewKind) { self.kind = kind }

    // -----------------------------------------------------------------
    // MARK: カメラの基底ベクトル
    // r = 画面の右方向, u = 画面の上方向, f = 見ている方向
    // -----------------------------------------------------------------
    var axes: (r: Vec3, u: Vec3, f: Vec3) {
        switch kind {
        case .top:   // 真上から見下ろす。画面の上 = -Z
            return (Vec3(1, 0, 0), Vec3(0, 0, -1), Vec3(0, -1, 0))
        case .front: // +Z 側から見る。画面の右 = +X
            return (Vec3(1, 0, 0), Vec3(0, 1, 0), Vec3(0, 0, -1))
        case .right: // +X 側から見る。画面の右 = -Z
            return (Vec3(0, 0, -1), Vec3(0, 1, 0), Vec3(-1, 0, 0))
        case .perspective:
            let f = (center - eye).normalized
            let r = f.cross(Vec3(0, 1, 0)).normalized
            let u = r.cross(f)
            return (r, u, f)
        }
    }

    /// 透視投影でのカメラ位置 (注視点の周りを球面上で回る = オービット)
    var eye: Vec3 {
        let cp = cos(pitch)
        return center + distance * Vec3(cp * sin(yaw), sin(pitch), cp * cos(yaw))
    }

    /// 透視投影の焦点距離(ピクセル単位)
    private func focal(_ size: CGSize) -> Double {
        (Double(size.height) / 2) / tan(fovDegrees * .pi / 360)
    }

    // -----------------------------------------------------------------
    // MARK: 3D -> 2D
    // -----------------------------------------------------------------
    /// ワールド座標を画面座標へ。カメラの後ろにある点は nil を返す。
    func project(_ p: Vec3, in size: CGSize) -> CGPoint? {
        let (r, u, f) = axes
        let w = Double(size.width), h = Double(size.height)
        if kind.isOrthographic {
            let d = p - center
            return CGPoint(x: w / 2 + d.dot(r) * zoom,
                           y: h / 2 - d.dot(u) * zoom)   // 画面のYは下向きなので符号反転
        } else {
            let d = p - eye
            let z = d.dot(f)                              // カメラからの奥行き
            guard z > 0.05 else { return nil }
            let k = focal(size) / z                        // 遠いほど小さい
            return CGPoint(x: w / 2 + d.dot(r) * k,
                           y: h / 2 - d.dot(u) * k)
        }
    }

    // -----------------------------------------------------------------
    // MARK: 2D -> 3D (マウス操作用)
    // -----------------------------------------------------------------
    /// 画面上の点を通る視線(レイ)を返す。
    func ray(at s: CGPoint, in size: CGSize) -> Ray {
        let (r, u, f) = axes
        let dx = Double(s.x - size.width / 2), dy = Double(s.y - size.height / 2)
        if kind.isOrthographic {
            let o = center + r * (dx / zoom) - u * (dy / zoom)
            return Ray(origin: o - f * 1000, direction: f)
        } else {
            let k = focal(size)
            let dir = (f * k + r * dx - u * dy).normalized
            return Ray(origin: eye, direction: dir)
        }
    }

    /// 画面のドラッグ量(ピクセル)を、点 p の位置でのワールド移動量に変換する。
    /// 平行投影: 画面の面内で動く / 透視投影: p と同じ奥行きの面内で動く。
    func worldDelta(dx: Double, dy: Double, at p: Vec3, in size: CGSize) -> Vec3 {
        let (r, u, f) = axes
        let scale: Double
        if kind.isOrthographic {
            scale = 1 / zoom
        } else {
            scale = max(0.05, (p - eye).dot(f)) / focal(size)
        }
        return (r * dx - u * dy) * scale
    }

    /// レイと「高さ y の水平面」の交点。透視図で地面に沿って動かすために使う。
    func groundPoint(at s: CGPoint, in size: CGSize, planeY: Double) -> Vec3? {
        let ray = ray(at: s, in: size)
        guard abs(ray.direction.y) > 1e-6 else { return nil }   // 水平なら交わらない
        let t = (planeY - ray.origin.y) / ray.direction.y
        guard t > 0 else { return nil }
        return ray.at(t)
    }

    // -----------------------------------------------------------------
    // MARK: ビュー操作 (パン・ズーム・オービット)
    // -----------------------------------------------------------------
    /// 視点を平行移動 (Blender の Shift+中ボタンドラッグ)
    mutating func pan(dx: Double, dy: Double, in size: CGSize) {
        let (r, u, _) = axes
        let scale = kind.isOrthographic ? 1 / zoom : distance / focal(size)
        center -= (r * dx - u * dy) * scale
    }

    /// 拡大縮小 (ホイール)。factor > 1 で拡大。
    mutating func zoomBy(_ factor: Double) {
        if kind.isOrthographic {
            zoom = min(500, max(5, zoom * factor))
        } else {
            distance = min(200, max(1.5, distance / factor))
        }
    }

    /// 視点を回転 (Blender の中ボタンドラッグ)。透視図だけ有効。
    mutating func orbit(dx: Double, dy: Double) {
        guard kind == .perspective else { return }
        yaw -= dx * 0.01
        pitch = min(1.5, max(-1.5, pitch + dy * 0.01))   // 真上/真下で反転しないよう制限
    }
}
