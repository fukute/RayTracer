import Foundation
import CoreGraphics
import simd

// =====================================================================
// Wireframe.swift
// ---------------------------------------------------------------------
// シーン内の各要素(オブジェクト・光源・カメラ)を「線分の集まり」に
// 変換します。エディタはこの線分を投影して描くだけで、ワイヤーフレーム
// 表示・クリック選択・光源アイコンのすべてを実現できます。
//
// 【学習ポイント】ワイヤーフレームの作り方
//   1. 物体ごとに「ローカル座標(原点中心)」で線分を作る
//   2. Transform の行列でワールド座標へ変換する
//      (レンダラと同じ Transform を使うので、見た目が一致する)
//   円は「中心 + U*cosθ + V*sinθ」で、直線をつないだ多角形で近似します。
// =====================================================================

/// 3D 空間の線分1本
struct WireLine {
    var a: Vec3
    var b: Vec3
}

/// エディタ上で選択できる1つの要素
struct SceneItem {
    enum Kind { case object, light, camera }
    var selection: Selection
    var kind: Kind
    var lines: [WireLine]
    /// 位置の目印。光源アイコンの描画やクリック判定に使う
    var anchor: Vec3
    var name: String
    var hidden: Bool = false
}

enum Wireframe {

    // -----------------------------------------------------------------
    // MARK: 基本部品
    // -----------------------------------------------------------------

    /// 円を線分の列にする。u, v は円が乗る平面を作る直交ベクトル。
    static func circle(_ c: Vec3, _ u: Vec3, _ v: Vec3, _ r: Double, _ n: Int = 32) -> [WireLine] {
        var out: [WireLine] = []
        var prev = c + u * r                       // 角度0の点からスタート
        for i in 1...n {
            let a = Double(i) / Double(n) * 2 * .pi
            let p = c + u * (r * cos(a)) + v * (r * sin(a))
            out.append(WireLine(a: prev, b: p))
            prev = p
        }
        return out
    }

    private static let X = Vec3(1, 0, 0)
    private static let Y = Vec3(0, 1, 0)
    private static let Z = Vec3(0, 0, 1)

    // -----------------------------------------------------------------
    // MARK: オブジェクト
    // -----------------------------------------------------------------

    /// ローカル座標(原点中心)での形状。回転・移動は後で行列で掛ける。
    private static func localLines(_ o: ObjectConfig) -> [WireLine] {
        switch o.type {
        case "sphere":
            // 直交する3つの円 (赤道と経線2本) で球を表す
            let r = o.radius ?? 1
            return circle(.zero, X, Y, r) + circle(.zero, X, Z, r) + circle(.zero, Y, Z, r)

        case "box":
            let h = vec(o.size, default: Vec3(2, 2, 2)) / 2
            // 8頂点を作る。ビット(1,2,4)が X,Y,Z の ±側に対応
            var c: [Vec3] = []
            for i in 0..<8 {
                c.append(Vec3((i & 1) == 0 ? -h.x : h.x,
                              (i & 2) == 0 ? -h.y : h.y,
                              (i & 4) == 0 ? -h.z : h.z))
            }
            // 辺 = ビットが1つだけ違う頂点どうし (全部で12本)
            var out: [WireLine] = []
            for i in 0..<8 {
                for bit in [1, 2, 4] where (i & bit) == 0 {
                    out.append(WireLine(a: c[i], b: c[i | bit]))
                }
            }
            return out

        case "cylinder", "cone":
            // 注意: レンダラ側では cone も円柱として扱っているため、
            //       見た目を一致させるここも円柱で描く。
            let r = o.radius ?? 1, h = (o.height ?? 2) / 2
            var out = circle(Vec3(0, -h, 0), X, Z, r) + circle(Vec3(0, h, 0), X, Z, r)
            for k in 0..<4 {                         // 縦線を90度ごとに4本
                let a = Double(k) * .pi / 2
                let p = Vec3(r * cos(a), 0, r * sin(a))
                out.append(WireLine(a: p + Vec3(0, -h, 0), b: p + Vec3(0, h, 0)))
            }
            return out

        case "torus":
            // 軸は Y。外周・内周・上下の円 + 管の断面を12個
            let R = o.radius ?? 1, r = o.innerRadius ?? 0.3
            var out = circle(.zero, X, Z, R + r) + circle(.zero, X, Z, R - r)
                    + circle(Vec3(0, r, 0), X, Z, R) + circle(Vec3(0, -r, 0), X, Z, R)
            for k in 0..<12 {
                let a = Double(k) / 12 * 2 * .pi
                let radial = Vec3(cos(a), 0, sin(a))    // 中心から管の中心へ向かう方向
                out += circle(radial * R, radial, Y, r, 16)
            }
            return out

        case "sierpinski":
            // 外形の正四面体の6辺だけ描く (内部の穴は描かない)
            let v = ShapeBuilder.tetraVertices(edge: o.radius ?? 2)
            var out: [WireLine] = []
            for i in 0..<4 { for j in (i + 1)..<4 { out.append(WireLine(a: v[i], b: v[j])) } }
            return out

        case "sdf":
            // 描画範囲 (bounds) の箱を描く。中の形は式で決まるので線では表せない
            return boxWire(vec(o.bounds, default: Vec3(2, 2, 2)))

        case "voxel":
            guard let v = o.voxels else { return boxWire(Vec3(1, 1, 1)) }
            let ny = Double(v.layers.count)
            let nz = Double(v.layers.map { $0.count }.max() ?? 1)
            let nx = Double(v.layers.flatMap { $0 }.map { $0.count }.max() ?? 1)
            return boxWire(Vec3(nx, ny, nz) * v.cellSize / 2)

        case "mesh":
            // ファイルは読まず、fit (最大幅) の箱で代用する
            let h = (o.mesh?.fit ?? 2) / 2
            let lines = boxWire(Vec3(h, h, h))
            // anchor "bottom" のモデルは底面が原点なので、箱も上にずらす
            guard o.mesh?.anchor == "bottom" else { return lines }
            return lines.map { WireLine(a: $0.a + Vec3(0, h, 0), b: $0.b + Vec3(0, h, 0)) }

        case "holedcube":
            let h = (o.size?.first ?? 2) / 2
            var out: [WireLine] = []
            for i in 0..<8 {
                let p = Vec3((i & 1) == 0 ? -h : h, (i & 2) == 0 ? -h : h, (i & 4) == 0 ? -h : h)
                for bit in [1, 2, 4] where (i & bit) == 0 {
                    let q = Vec3(((i | bit) & 1) == 0 ? -h : h, ((i | bit) & 2) == 0 ? -h : h, ((i | bit) & 4) == 0 ? -h : h)
                    out.append(WireLine(a: p, b: q))
                }
            }
            return out

        case "gear":
            let R = o.radius ?? 0.6, r = o.innerRadius ?? 0.25
            return circle(.zero, X, Z, R + r) + circle(.zero, X, Z, R - r)
                 + circle(Vec3(0, r, 0), X, Z, R) + circle(Vec3(0, -r, 0), X, Z, R)

        case "cubeframe":
            let h = (o.size?.first ?? 2) / 2
            var out: [WireLine] = []
            for i in 0..<8 {
                let p = Vec3((i & 1) == 0 ? -h : h, (i & 2) == 0 ? -h : h, (i & 4) == 0 ? -h : h)
                for bit in [1, 2, 4] where (i & bit) == 0 {
                    let q = Vec3(((i | bit) & 1) == 0 ? -h : h, ((i | bit) & 2) == 0 ? -h : h, ((i | bit) & 4) == 0 ? -h : h)
                    out.append(WireLine(a: p, b: q))
                }
            }
            return out

        default:
            return []
        }
    }

    /// 原点中心・半サイズ h の箱の12辺
    private static func boxWire(_ h: Vec3) -> [WireLine] {
        var out: [WireLine] = []
        func corner(_ i: Int) -> Vec3 {
            Vec3((i & 1) == 0 ? -h.x : h.x, (i & 2) == 0 ? -h.y : h.y, (i & 4) == 0 ? -h.z : h.z)
        }
        for i in 0..<8 {
            for bit in [1, 2, 4] where (i & bit) == 0 { out.append(WireLine(a: corner(i), b: corner(i | bit))) }
        }
        return out
    }

    /// 無限平面は有限のグリッドで表す。レンダラと同じく位置と法線だけを使う。
    private static func planeLines(_ o: ObjectConfig, at t: Double) -> [WireLine] {
        let p = AnimEval.transform(of: o, at: t).position
        let n = vec(o.normal, default: Y).normalized
        // 法線に直交する2つの軸 a, b を作る
        let a = n.cross(abs(n.y) < 0.9 ? Y : X).normalized
        let b = n.cross(a)
        var out: [WireLine] = []
        for i in -5...5 {
            let k = Double(i)
            out.append(WireLine(a: p + a * -5 + b * k, b: p + a * 5 + b * k))
            out.append(WireLine(a: p + a * k + b * -5, b: p + a * k + b * 5))
        }
        return out
    }

    /// オブジェクトの線分(ワールド座標)。時刻 t のアニメーション姿勢を反映。
    static func lines(for obj: ObjectConfig, at t: Double) -> [WireLine] {
        if obj.type == "plane" { return planeLines(obj, at: t) }
        let m = AnimEval.transform(of: obj, at: t).matrix   // ローカル→ワールドの行列
        return localLines(obj).map {
            WireLine(a: transformPoint($0.a, by: m), b: transformPoint($0.b, by: m))
        }
    }

    // -----------------------------------------------------------------
    // MARK: 光源
    // -----------------------------------------------------------------

    static func lines(for l: LightConfig, at t: Double) -> [WireLine] {
        guard let p = AnimEval.lightPosition(of: l, at: t) else { return [] }
        switch l.type {
        case "point":
            // 小さな球 (3つの円)
            return circle(p, X, Y, 0.25, 16) + circle(p, X, Z, 0.25, 16) + circle(p, Y, Z, 0.25, 16)

        case "area":
            // 正方形のパネル + 下向きの法線
            let s = l.radius ?? 1
            let c = [p + Vec3(-s, 0, -s), p + Vec3(s, 0, -s), p + Vec3(s, 0, s), p + Vec3(-s, 0, s)]
            var out = (0..<4).map { WireLine(a: c[$0], b: c[($0 + 1) % 4]) }
            out.append(WireLine(a: p, b: p + Vec3(0, -1, 0)))
            return out

        case "spot":
            // 光の円錐: 先端 p から長さ3の位置に底円を描く
            let d = vec(l.direction, default: Vec3(0, -1, 0)).normalized
            let len = 3.0
            let rad = len * tan((l.spotAngle ?? 30) * .pi / 180)
            let u = d.cross(abs(d.y) < 0.9 ? Y : X).normalized
            let v = d.cross(u)
            let c = p + d * len
            var out = circle(c, u, v, rad, 24)
            for k in 0..<4 {
                let a = Double(k) * .pi / 2
                out.append(WireLine(a: p, b: c + u * (rad * cos(a)) + v * (rad * sin(a))))
            }
            out.append(WireLine(a: p, b: c))
            return out

        case "directional":
            // 太陽光: 進む向きを示す矢印 (長さ2)
            let d = vec(l.direction, default: Vec3(0, -1, 0)).normalized
            let tip = p + d * 2
            let u = d.cross(abs(d.y) < 0.9 ? Y : X).normalized
            var out = [WireLine(a: p, b: tip)]
            for s in [-1.0, 1.0] {                  // 矢じりの左右2本
                out.append(WireLine(a: tip, b: tip - d * 0.4 + u * (0.2 * s)))
            }
            return out + circle(p, X, Z, 0.3, 16)

        default:
            return []
        }
    }

    // -----------------------------------------------------------------
    // MARK: レンダリング用カメラ
    // -----------------------------------------------------------------

    /// カメラの視錐台(四角錐)。仕上がり画像に写る範囲を表す。
    static func lines(for cam: CameraConfig, aspect: Double, at t: Double) -> [WireLine] {
        let (p, target) = AnimEval.cameraPose(of: cam, at: t)
        let f = (target - p).normalized
        let r = f.cross(AnimEval.cameraUp(of: cam, at: t)).normalized
        let u = r.cross(f)
        let dist = 1.5                                  // 表示用の奥行き
        let hh = dist * tan(cam.fov * .pi / 360)         // 半分の高さ
        let hw = hh * aspect                            // 半分の幅
        let c = p + f * dist
        let corners = [c - r * hw - u * hh, c + r * hw - u * hh,
                       c + r * hw + u * hh, c - r * hw + u * hh]
        var out: [WireLine] = []
        for i in 0..<4 {
            out.append(WireLine(a: p, b: corners[i]))                        // 頂点から四隅
            out.append(WireLine(a: corners[i], b: corners[(i + 1) % 4]))     // 手前の枠
        }
        // 注視点の十字
        out.append(WireLine(a: target - X * 0.2, b: target + X * 0.2))
        out.append(WireLine(a: target - Z * 0.2, b: target + Z * 0.2))
        return out
    }

    // -----------------------------------------------------------------
    // MARK: シーン全体 -> 選択可能な要素の一覧
    // -----------------------------------------------------------------

    static func items(of scene: SceneFile, at t: Double) -> [SceneItem] {
        var out: [SceneItem] = []
        for (i, o) in scene.objects.enumerated() {
            out.append(SceneItem(selection: .object(i), kind: .object,
                                 lines: lines(for: o, at: t),
                                 anchor: AnimEval.transform(of: o, at: t).position,
                                 name: o.name ?? o.type, hidden: o.visible == false))
        }
        for (i, l) in scene.lights.enumerated() {
            // 位置を持たない光源 (環境光) は3D空間に置けないので除外
            guard let p = AnimEval.lightPosition(of: l, at: t) else { continue }
            out.append(SceneItem(selection: .light(i), kind: .light,
                                 lines: lines(for: l, at: t), anchor: p, name: l.type))
        }
        let aspect = Double(scene.settings.width) / Double(max(1, scene.settings.height))
        let pose = AnimEval.cameraPose(of: scene.camera, at: t)
        out.append(SceneItem(selection: .camera, kind: .camera,
                             lines: lines(for: scene.camera, aspect: aspect, at: t),
                             anchor: pose.pos, name: "Camera"))
        return out
    }

    // -----------------------------------------------------------------
    // MARK: 2D 幾何ヘルパー
    // -----------------------------------------------------------------

    /// 点から線分までの距離 (クリック判定に使う)
    static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let abx = b.x - a.x, aby = b.y - a.y
        let len2 = abx * abx + aby * aby
        // 射影の位置 t を 0...1 に収める (線分の外側なら端点との距離になる)
        var t: CGFloat = len2 > 0 ? ((p.x - a.x) * abx + (p.y - a.y) * aby) / len2 : 0
        t = min(1, max(0, t))
        return hypot(p.x - (a.x + t * abx), p.y - (a.y + t * aby))
    }

    /// 凸包 (点群を包む最小の凸多角形)。ソリッド表示の塗りつぶしに使う。
    /// Andrew の monotone chain 法。
    static func convexHull(_ pts: [CGPoint]) -> [CGPoint] {
        let p = pts.sorted { $0.x < $1.x || ($0.x == $1.x && $0.y < $1.y) }
        guard p.count > 2 else { return p }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = [], upper: [CGPoint] = []
        for q in p {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], q) <= 0 { lower.removeLast() }
            lower.append(q)
        }
        for q in p.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], q) <= 0 { upper.removeLast() }
            upper.append(q)
        }
        lower.removeLast(); upper.removeLast()
        return lower + upper
    }
}
