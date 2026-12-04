import Foundation
import simd

// =====================================================================
// AnimEval.swift
// ---------------------------------------------------------------------
// 「時刻 t のときの姿勢」を計算する関数群です。
//
// 【学習ポイント】キーフレームアニメーション
//   キーフレームとは「この時刻にはこの値」という目印のことです。
//   目印と目印の間は、コンピュータが補間(interpolation)して滑らかに
//   つなぎます。Blender の Dope Sheet や Unity の Animation ウィンドウ
//   でも、同じ仕組みを使っています。
//
//   補間そのものは Camera.interpolateVec (smoothstep) を再利用します。
//   レンダラと同じ関数を使うので、エディタの表示と最終レンダリングが
//   ずれません。
// =====================================================================

enum AnimEval {

    /// オブジェクトの時刻 t での Transform (キーフレームが無ければ基本値)
    static func transform(of obj: ObjectConfig, at t: Double) -> Transform {
        var pos = vec(obj.transform?.position)
        var rot = vec(obj.transform?.rotation)
        var sca = vec(obj.transform?.scale, default: Vec3(1, 1, 1))

        if let kfs = obj.animation?.keyframes, !kfs.isEmpty {
            let lin = obj.animation?.interpolation == "linear"   // 補間方法
            let cur = obj.animation?.interpolation == "catmullrom"
            // 値を持っているキーだけ取り出して補間する
            let p = kfs.compactMap { k in k.position.map { (k.time, $0) } }
            let r = kfs.compactMap { k in k.rotation.map { (k.time, $0) } }
            let s = kfs.compactMap { k in k.scale.map { (k.time, $0) } }
            if !p.isEmpty { pos = Camera.interpolateVec(keyframes: p, time: t, linear: lin, curve: cur) }
            if !r.isEmpty { rot = Camera.interpolateVec(keyframes: r, time: t, linear: lin, curve: cur) }
            if !s.isEmpty { sca = Camera.interpolateVec(keyframes: s, time: t, linear: lin, curve: cur) }
        }
        return Transform(position: pos, rotation: rot, scale: sca)
    }

    /// 光源の時刻 t での位置 (位置を持たない光源は nil)
    static func lightPosition(of light: LightConfig, at t: Double) -> Vec3? {
        guard var pos = light.position.map({ vec($0) }) else { return nil }
        if let kfs = light.animation?.keyframes {
            let p = kfs.compactMap { k in k.position.map { (k.time, $0) } }
            if !p.isEmpty { pos = Camera.interpolateVec(keyframes: p, time: t) }
        }
        return pos
    }

    /// カメラの時刻 t での「上」の向き (キーに up があれば補間、無ければ camera.up)
    static func cameraUp(of cam: CameraConfig, at t: Double) -> Vec3 {
        let base = vec(cam.up, default: Vec3(0, 1, 0))
        guard let anim = cam.animation, anim.keyframes.contains(where: { $0.up != nil }) else { return base }
        let u = Camera.interpolateVec(keyframes: anim.keyframes.map { ($0.time, $0.up ?? cam.up) }, time: t,
                                      linear: anim.interpolation == "linear", curve: anim.interpolation == "catmullrom")
        return u.lengthSquared > 1e-12 ? u.normalized : base
    }

    /// カメラの時刻 t での (位置, 注視点)
    static func cameraPose(of cam: CameraConfig, at t: Double) -> (pos: Vec3, target: Vec3) {
        var pos = vec(cam.position)
        var tgt = vec(cam.target)
        if let kfs = cam.animation?.keyframes, !kfs.isEmpty {
            let lin = cam.animation?.interpolation == "linear"
            let cur = cam.animation?.interpolation == "catmullrom"
            pos = Camera.interpolateVec(keyframes: kfs.map { ($0.time, $0.position) }, time: t, linear: lin, curve: cur)
            tgt = Camera.interpolateVec(keyframes: kfs.map { ($0.time, $0.target) }, time: t, linear: lin, curve: cur)
        }
        return (pos, tgt)
    }

    // -----------------------------------------------------------------
    // 各対象が持つキーフレーム時刻の一覧 (タイムライン表示用)
    // -----------------------------------------------------------------
    static func keyTimes(of obj: ObjectConfig) -> [Double] {
        (obj.animation?.keyframes ?? []).map { $0.time }
    }
    static func keyTimes(of light: LightConfig) -> [Double] {
        (light.animation?.keyframes ?? []).map { $0.time }
    }
    static func keyTimes(of cam: CameraConfig) -> [Double] {
        (cam.animation?.keyframes ?? []).map { $0.time }
    }
}
