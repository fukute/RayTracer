import Foundation
import simd

// MARK: - Camera
final class Camera {
    private var origin: Vec3
    private var lowerLeftCorner: Vec3
    private var horizontal: Vec3
    private var vertical: Vec3
    private let lensRadius: Double
    private let u: Vec3, v: Vec3, w: Vec3

    init(config: CameraConfig, aspectRatio: Double, time: Double = 0) {
        let pos    = Camera.interpolatePosition(config: config, time: time)
        let target = Camera.interpolateTarget(config: config, time: time)
        let up     = AnimEval.cameraUp(of: config, at: time)
        let fov    = config.fov
        let aperture = config.aperture
        let focusDist = config.focusDistance ?? (pos - target).length

        let theta    = fov * .pi / 180
        let h        = tan(theta / 2)
        let vpHeight = 2.0 * h
        let vpWidth  = aspectRatio * vpHeight

        w = (pos - target).normalized
        u = up.cross(w).normalized
        v = w.cross(u)

        origin = pos
        horizontal = focusDist * vpWidth * u
        vertical   = focusDist * vpHeight * v
        lowerLeftCorner = origin - horizontal/2 - vertical/2 - focusDist * w
        lensRadius = aperture / 2
    }

    func getRay(s: Double, t: Double) -> Ray {
        let rd = lensRadius * Vec3.randomInUnitDisk()
        let offset = u * rd.x + v * rd.y
        return Ray(
            origin: origin + offset,
            direction: (lowerLeftCorner + s*horizontal + t*vertical - origin - offset).normalized
        )
    }

    // MARK: - Keyframe Interpolation
    private static func interpolatePosition(config: CameraConfig, time: Double) -> Vec3 {
        guard let anim = config.animation, !anim.keyframes.isEmpty else {
            return config.posVec
        }
        return interpolateVec(keyframes: anim.keyframes.map { ($0.time, $0.position) }, time: time, linear: anim.interpolation == "linear",
                              curve: anim.interpolation == "catmullrom")
    }

    private static func interpolateTarget(config: CameraConfig, time: Double) -> Vec3 {
        guard let anim = config.animation, !anim.keyframes.isEmpty else {
            return config.targetVec
        }
        return interpolateVec(keyframes: anim.keyframes.map { ($0.time, $0.target) }, time: time, linear: anim.interpolation == "linear",
                              curve: anim.interpolation == "catmullrom")
    }

    /// curve = true: キーを必ず通るなめらかな曲線 (Catmull-Rom)。少ないキーで円や曲線の動きが作れる
    static func interpolateVec(keyframes: [(Double, [Double])], time: Double, linear: Bool = false, curve: Bool = false) -> Vec3 {
        guard !keyframes.isEmpty else { return .zero }
        if keyframes.count == 1 { return Vec3(keyframes[0].1[0], keyframes[0].1[1], keyframes[0].1[2]) }
        if time <= keyframes.first!.0 {
            let v = keyframes.first!.1
            return Vec3(v[0], v[1], v[2])
        }
        if time >= keyframes.last!.0 {
            let v = keyframes.last!.1
            return Vec3(v[0], v[1], v[2])
        }
        for i in 0..<keyframes.count-1 {
            let t0 = keyframes[i].0; let t1 = keyframes[i+1].0
            if time >= t0 && time <= t1 {
                let alpha = (time - t0) / (t1 - t0)
                if curve {
                    // Catmull-Rom: 前後のキー (p0, p3) も使って、キーの所で速さ・向きが急に変わらないようにする
                    func v(_ k: Int) -> Vec3 {
                        let a = keyframes[min(max(k, 0), keyframes.count - 1)].1
                        return Vec3(a[0], a[1], a[2])
                    }
                    let p0 = v(i - 1), p1 = v(i), p2 = v(i + 1), p3 = v(i + 2)
                    let u = alpha, u2 = u * u, u3 = u2 * u
                    return 0.5 * (2 * p1 + (p2 - p0) * u + (2 * p0 - 5 * p1 + 4 * p2 - p3) * u2
                                  + (3 * p1 - p0 - 3 * p2 + p3) * u3)
                }
                // Smooth step interpolation
                // linear 指定なら一定速度、そうでなければ smoothstep (始終がゆっくり)
                let t = linear ? alpha : alpha * alpha * (3 - 2 * alpha)
                let v0 = keyframes[i].1; let v1 = keyframes[i+1].1
                return Vec3(
                    v0[0] + t * (v1[0] - v0[0]),
                    v0[1] + t * (v1[1] - v0[1]),
                    v0[2] + t * (v1[2] - v0[2])
                )
            }
        }
        let v = keyframes.last!.1
        return Vec3(v[0], v[1], v[2])
    }
}
