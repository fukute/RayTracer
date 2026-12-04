import Foundation
import simd

// MARK: - Light Protocol
protocol Light {
    func illuminate(point: Vec3, normal: Vec3, world: World, time: Double) -> LightSample
}

struct LightSample {
    var color: Vec3         // Light contribution color
    var direction: Vec3     // Direction FROM point TO light
    var distance: Double    // Distance to light source
    var inShadow: Bool
}

// MARK: - Ambient Light
struct AmbientLight: Light {
    var color: Vec3
    var intensity: Double

    func illuminate(point: Vec3, normal: Vec3, world: World, time: Double) -> LightSample {
        LightSample(color: color * intensity, direction: normal, distance: .infinity, inShadow: false)
    }
}

// MARK: - Point Light
struct PointLight: Light {
    var position: Vec3
    var color: Vec3
    var intensity: Double
    var radius: Double      // Soft shadow radius
    var castShadows: Bool
    var animKeyframes: [(Double, Vec3)]  // (time, position)

    func currentPosition(time: Double) -> Vec3 {
        guard !animKeyframes.isEmpty else { return position }
        return interpolatePos(keyframes: animKeyframes, time: time)
    }

    func illuminate(point: Vec3, normal: Vec3, world: World, time: Double) -> LightSample {
        let pos = currentPosition(time: time)
        var inShadow = false

        if castShadows {
            let numSamples = radius > 0 ? 4 : 1
            var shadowCount = 0
            for _ in 0..<numSamples {
                let jitter = radius > 0 ? radius * Vec3.randomInUnitSphere() : .zero
                let lightPos = pos + jitter
                let shadowDir = (lightPos - point).normalized
                let shadowRay = Ray(origin: point + shadowDir * 1e-4, direction: shadowDir)
                let dist = (lightPos - point).length
                if world.hit(shadowRay, tMin: 1e-4, tMax: dist - 1e-4) != nil {
                    shadowCount += 1
                }
            }
            inShadow = shadowCount == numSamples
        }

        let dir = (pos - point).normalized
        let dist = (pos - point).length
        let attenuation = 1.0 / (dist * dist + 1e-6)
        return LightSample(
            color: color * intensity * attenuation,
            direction: dir,
            distance: dist,
            inShadow: inShadow
        )
    }
}

// MARK: - Directional Light (Sun)
struct DirectionalLight: Light {
    var direction: Vec3      // Direction the light COMES FROM
    var color: Vec3
    var intensity: Double
    var castShadows: Bool
    var softRadius: Double   // Angular softness for soft shadows

    func illuminate(point: Vec3, normal: Vec3, world: World, time: Double) -> LightSample {
        var inShadow = false
        if castShadows {
            let numSamples = softRadius > 0 ? 8 : 1
            var shadowCount = 0
            for _ in 0..<numSamples {
                // 太陽に大きさがあるものとして、光の向きを少しランダムにずらす → 影のふちがぼける
                let jitter = softRadius > 0 ? softRadius * Vec3.randomInUnitSphere() : .zero
                let lightDir = (direction.normalized + jitter).normalized
                let shadowRay = Ray(origin: point + lightDir * 1e-4, direction: lightDir)
                if world.hit(shadowRay, tMin: 1e-4, tMax: 1e10) != nil {
                    shadowCount += 1
                }
            }
            inShadow = shadowCount == numSamples
            // 半影: 一部のサンプルだけ遮られた場合は、その割合だけ暗くする
            let visible = 1.0 - Double(shadowCount) / Double(numSamples)
            return LightSample(
                color: color * intensity * visible,
                direction: direction.normalized,
                distance: .infinity,
                inShadow: inShadow
            )
        }
        return LightSample(
            color: color * intensity,
            direction: direction.normalized,
            distance: .infinity,
            inShadow: inShadow
        )
    }
}

// MARK: - Area Light (Rect)
struct AreaLight: Light {
    var center: Vec3
    var u: Vec3              // Half-extent in u direction
    var v: Vec3              // Half-extent in v direction
    var normal: Vec3
    var color: Vec3
    var intensity: Double
    var castShadows: Bool
    var samples: Int

    func illuminate(point: Vec3, normal: Vec3, world: World, time: Double) -> LightSample {
        var totalColor = Vec3.zero
        var shadowCount = 0

        for _ in 0..<samples {
            let s = Rand.double(in: -1...1)
            let t = Rand.double(in: -1...1)
            let lightPoint = center + s * self.u + t * self.v

            let dir = (lightPoint - point).normalized
            let dist = (lightPoint - point).length

            var shadow = false
            if castShadows {
                let shadowRay = Ray(origin: point + dir * 1e-4, direction: dir)
                if world.hit(shadowRay, tMin: 1e-4, tMax: dist - 1e-4) != nil {
                    shadow = true
                }
            }
            if !shadow {
                let attenuation = 1.0 / (dist * dist + 1e-6)
                let nDotL = max(0, self.normal.dot(-dir))
                totalColor = totalColor + color * intensity * attenuation * nDotL
            } else {
                shadowCount += 1
            }
        }

        let avgColor = totalColor / Double(samples)
        let isShadow = shadowCount == samples

        let avgDir = (center - point).normalized
        let avgDist = (center - point).length
        return LightSample(color: avgColor, direction: avgDir, distance: avgDist, inShadow: isShadow)
    }
}

// MARK: - Spot Light
struct SpotLight: Light {
    var position: Vec3
    var direction: Vec3   // Spot direction
    var color: Vec3
    var intensity: Double
    var angle: Double     // Half-angle in degrees
    var falloff: Double   // Falloff angle in degrees
    var castShadows: Bool

    func illuminate(point: Vec3, normal: Vec3, world: World, time: Double) -> LightSample {
        let toLight = (position - point)
        let dir = toLight.normalized
        let dist = toLight.length
        let spotDir = self.direction.normalized

        // Check if point is within spot cone
        let cosAngle = (-dir).dot(spotDir)
        let cosHalfAngle = cos(angle * .pi / 180)
        let cosHalfFalloff = cos((angle + falloff) * .pi / 180)
        guard cosAngle > cosHalfFalloff else {
            return LightSample(color: .black, direction: dir, distance: dist, inShadow: true)
        }

        let spotFactor = (cosAngle - cosHalfFalloff) / (cosHalfAngle - cosHalfFalloff)
        let attenuation = min(spotFactor, 1.0) / (dist * dist + 1e-6)

        var inShadow = false
        if castShadows {
            let shadowRay = Ray(origin: point + dir * 1e-4, direction: dir)
            if world.hit(shadowRay, tMin: 1e-4, tMax: dist - 1e-4) != nil {
                inShadow = true
            }
        }

        return LightSample(
            color: color * intensity * attenuation,
            direction: dir,
            distance: dist,
            inShadow: inShadow
        )
    }
}

// MARK: - Light Factory
final class LightFactory {
    static func makeLights(from configs: [LightConfig], time: Double = 0) -> [Light] {
        configs.compactMap { config in
            let color = config.colorVec
            let intensity = config.intensity
            let castShadows = config.castShadows ?? true

            switch config.type {
            case "ambient":
                return AmbientLight(color: color, intensity: intensity) as Light

            case "point":
                // 位置は AnimEval で「時刻 time の位置」を求める (キーフレーム対応)
                let pos = AnimEval.lightPosition(of: config, at: time) ?? .zero
                return PointLight(
                    position: pos, color: color, intensity: intensity,
                    radius: config.radius ?? 0, castShadows: castShadows,
                    animKeyframes: []) as Light

            case "directional", "sun":
                // JSON の direction は「光が進む向き」(例: 下向き [0,-1,0])。
                // DirectionalLight は「物体から光源へ向かう向き」を期待するので符号を反転する。
                let travel = config.dirVec ?? Vec3(0, -1, 0)
                return DirectionalLight(
                    direction: -travel, color: color, intensity: intensity,
                    castShadows: castShadows, softRadius: config.radius ?? 0) as Light

            case "area":
                let pos = AnimEval.lightPosition(of: config, at: time) ?? .zero
                let size = config.radius ?? 1.0
                return AreaLight(
                    center: pos, u: Vec3(size,0,0), v: Vec3(0,0,size),
                    normal: Vec3(0,-1,0), color: color, intensity: intensity,
                    castShadows: castShadows, samples: 4) as Light

            case "spot":
                let pos = AnimEval.lightPosition(of: config, at: time) ?? .zero
                let dir = config.dirVec ?? Vec3(0, -1, 0)
                return SpotLight(
                    position: pos, direction: dir, color: color, intensity: intensity,
                    angle: config.spotAngle ?? 30, falloff: config.spotFalloff ?? 10,
                    castShadows: castShadows) as Light

            default: return nil
            }
        }
    }
}

// MARK: - Helper
private func interpolatePos(keyframes: [(Double, Vec3)], time: Double) -> Vec3 {
    guard !keyframes.isEmpty else { return .zero }
    if time <= keyframes.first!.0 { return keyframes.first!.1 }
    if time >= keyframes.last!.0  { return keyframes.last!.1  }
    for i in 0..<keyframes.count-1 {
        let t0 = keyframes[i].0; let t1 = keyframes[i+1].0
        if time >= t0 && time <= t1 {
            let alpha = (time - t0) / (t1 - t0)
            let t = alpha * alpha * (3 - 2 * alpha)
            return keyframes[i].1 + t * (keyframes[i+1].1 - keyframes[i].1)
        }
    }
    return keyframes.last!.1
}
