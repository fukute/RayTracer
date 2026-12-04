import Foundation
import simd

// MARK: - Hit Record
struct HitRecord {
    var t: Double
    var point: Vec3
    var normal: Vec3
    var u: Double       // UV coordinates
    var v: Double
    var frontFace: Bool
    // weak だと参照のたびに「サイドテーブル」への原子操作が起き、多数のスレッドが同じ材質を
    // 読むと激しく競合して遅くなる。材質は各物体が強く保持しているので unowned(unsafe) で十分。
    unowned(unsafe) var material: Material?

    mutating func setFaceNormal(ray: Ray, outwardNormal: Vec3) {
        frontFace = ray.direction.dot(outwardNormal) < 0
        normal = frontFace ? outwardNormal : -outwardNormal
    }
}

// MARK: - Scatter Result
struct ScatterResult {
    var attenuation: Vec3
    var scattered: Ray
    var emitted: Vec3
}

// MARK: - Material Protocol
protocol Material: AnyObject {
    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult?
    func emitted(u: Double, v: Double, point: Vec3) -> Vec3
    func albedo(u: Double, v: Double, point: Vec3) -> Vec3
}
extension Material {
    func emitted(u: Double, v: Double, point: Vec3) -> Vec3 { .black }
}

// MARK: - Diffuse (Lambertian)
final class DiffuseMaterial: Material {
    let texture: Texture
    init(texture: Texture) { self.texture = texture }
    init(color: Vec3) { self.texture = SolidTexture(color) }

    func albedo(u: Double, v: Double, point: Vec3) -> Vec3 {
        texture.sample(u: u, v: v, point: point)
    }
    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult? {
        var scatterDir = hit.normal + Vec3.randomInUnitSphere().normalized
        if abs(scatterDir.x) < 1e-8 && abs(scatterDir.y) < 1e-8 && abs(scatterDir.z) < 1e-8 {
            scatterDir = hit.normal
        }
        return ScatterResult(
            attenuation: albedo(u: hit.u, v: hit.v, point: hit.point),
            scattered: Ray(origin: hit.point, direction: scatterDir.normalized),
            emitted: .black
        )
    }
}

// MARK: - Metal / Mirror
final class MetalMaterial: Material {
    let texture: Texture
    let fuzz: Double
    let reflectivity: Double

    init(texture: Texture, fuzz: Double = 0.0, reflectivity: Double = 1.0) {
        self.texture = texture
        self.fuzz = min(fuzz, 1.0)
        self.reflectivity = reflectivity
    }
    init(color: Vec3, fuzz: Double = 0.0, reflectivity: Double = 1.0) {
        self.texture = SolidTexture(color)
        self.fuzz = min(fuzz, 1.0)
        self.reflectivity = reflectivity
    }

    func albedo(u: Double, v: Double, point: Vec3) -> Vec3 {
        texture.sample(u: u, v: v, point: point)
    }
    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult? {
        let reflected = ray.direction.normalized.reflect(normal: hit.normal)
        let scattered = Ray(origin: hit.point,
                           direction: (reflected + fuzz * Vec3.randomInUnitSphere()).normalized)
        guard scattered.direction.dot(hit.normal) > 0 else { return nil }
        return ScatterResult(
            attenuation: albedo(u: hit.u, v: hit.v, point: hit.point) * reflectivity,
            scattered: scattered,
            emitted: .black
        )
    }
}

// MARK: - Dielectric (Glass / Transparent)
final class DielectricMaterial: Material {
    let ior: Double
    let color: Vec3
    let transparency: Double

    init(ior: Double = 1.5, color: Vec3 = .white, transparency: Double = 1.0) {
        self.ior = ior
        self.color = color
        self.transparency = transparency
    }

    func albedo(u: Double, v: Double, point: Vec3) -> Vec3 { color }

    private func schlick(cosine: Double, refIdx: Double) -> Double {
        var r0 = (1 - refIdx) / (1 + refIdx)
        r0 = r0 * r0
        return r0 + (1 - r0) * pow(1 - cosine, 5)
    }

    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult? {
        let attenuation = color
        let refRatio = hit.frontFace ? (1.0 / ior) : ior
        let unitDir = ray.direction.normalized
        let cosTheta = min(-unitDir.dot(hit.normal), 1.0)
        let sinTheta = sqrt(1.0 - cosTheta * cosTheta)
        let cannotRefract = refRatio * sinTheta > 1.0
        let reflectProb = schlick(cosine: cosTheta, refIdx: refRatio)

        let direction: Vec3
        if cannotRefract || Rand.double() < reflectProb {
            direction = unitDir.reflect(normal: hit.normal)
        } else {
            direction = unitDir.refract(normal: hit.normal, ni_over_nt: refRatio) ?? unitDir.reflect(normal: hit.normal)
        }
        return ScatterResult(
            attenuation: attenuation,
            scattered: Ray(origin: hit.point, direction: direction.normalized),
            emitted: .black
        )
    }
}

// MARK: - Emissive
final class EmissiveMaterial: Material {
    let texture: Texture
    let strength: Double

    init(texture: Texture, strength: Double = 1.0) {
        self.texture = texture; self.strength = strength
    }
    init(color: Vec3, strength: Double = 1.0) {
        self.texture = SolidTexture(color); self.strength = strength
    }

    func albedo(u: Double, v: Double, point: Vec3) -> Vec3 { .black }
    func emitted(u: Double, v: Double, point: Vec3) -> Vec3 {
        texture.sample(u: u, v: v, point: point) * strength
    }
    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult? { nil }
}

// MARK: - Phong Material
final class PhongMaterial: Material {
    let diffuse: Texture
    let specular: Vec3
    let shininess: Double
    let ambient: Vec3
    let normalMap: Texture?
    let reflectivity: Double

    init(diffuse: Texture, specular: Vec3 = Vec3(0.5,0.5,0.5),
         shininess: Double = 32, ambient: Vec3 = Vec3(0.1,0.1,0.1),
         normalMap: Texture? = nil, reflectivity: Double = 0) {
        self.diffuse = diffuse
        self.specular = specular
        self.shininess = shininess
        self.ambient = ambient
        self.normalMap = normalMap
        self.reflectivity = reflectivity
    }

    func albedo(u: Double, v: Double, point: Vec3) -> Vec3 {
        diffuse.sample(u: u, v: v, point: point)
    }
    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult? {
        // Combine diffuse + specular in Phong model
        // Actual light calculations happen in integrator
        let target = hit.point + hit.normal + Vec3.randomInUnitSphere()
        if reflectivity > 0 {
            // フレネル (Schlick 近似): 真上から見る反射率 = reflectivity、
            // 浅い角度で見るほど 1 に近づく。濡れた床が遠くで鏡のように見える現象。
            let cosTheta = max(0, min(1, -ray.direction.normalized.dot(hit.normal)))
            let fresnel = reflectivity + (1 - reflectivity) * pow(1 - cosTheta, 5)
            if Rand.double() < fresnel {
                let reflected = ray.direction.normalized.reflect(normal: hit.normal)
                // 光沢反射は物体の色に染まらない (白) ので attenuation = 1
                return ScatterResult(
                    attenuation: Vec3(1, 1, 1),
                    scattered: Ray(origin: hit.point, direction: reflected),
                    emitted: .black
                )
            }
        }
        return ScatterResult(
            attenuation: albedo(u: hit.u, v: hit.v, point: hit.point),
            scattered: Ray(origin: hit.point, direction: (target - hit.point).normalized),
            emitted: .black
        )
    }
}

// MARK: - PBR Material (Metallic-Roughness)
final class PBRMaterial: Material {
    let albedoTex: Texture
    let roughnessTex: Texture
    let metallic: Double
    let normalMap: Texture?
    let emissionTex: Texture?
    let emissionStrength: Double

    init(albedo: Texture, roughness: Texture, metallic: Double = 0,
         normalMap: Texture? = nil, emission: Texture? = nil, emissionStrength: Double = 0) {
        self.albedoTex = albedo
        self.roughnessTex = roughness
        self.metallic = metallic
        self.normalMap = normalMap
        self.emissionTex = emission
        self.emissionStrength = emissionStrength
    }

    func albedo(u: Double, v: Double, point: Vec3) -> Vec3 {
        albedoTex.sample(u: u, v: v, point: point)
    }
    func emitted(u: Double, v: Double, point: Vec3) -> Vec3 {
        emissionTex.map { $0.sample(u: u, v: v, point: point) * emissionStrength } ?? .black
    }

    func scatter(ray: Ray, hit: HitRecord) -> ScatterResult? {
        let col = albedoTex.sample(u: hit.u, v: hit.v, point: hit.point)
        let roughness = roughnessTex.sample(u: hit.u, v: hit.v, point: hit.point).x

        if metallic > 0.5 {
            let reflected = ray.direction.normalized.reflect(normal: hit.normal)
            let fuzzed = reflected + roughness * Vec3.randomInUnitSphere()
            guard fuzzed.dot(hit.normal) > 0 else { return nil }
            return ScatterResult(attenuation: col, scattered: Ray(origin: hit.point, direction: fuzzed.normalized), emitted: .black)
        } else {
            let target = hit.point + hit.normal + Vec3.randomInUnitSphere().normalized
            return ScatterResult(attenuation: col, scattered: Ray(origin: hit.point, direction: (target-hit.point).normalized), emitted: .black)
        }
    }
}

// MARK: - Material Factory
final class MaterialFactory {
    static func make(config: MaterialConfig, basePath: String) -> Material {
        let albedoTex: Texture
        if let texConf = config.texture {
            albedoTex = TextureCache.shared.texture(for: texConf) ?? SolidTexture(config.albedoVec)
        } else if let cb = config.checkerboard, let g = cb.gridColor, g.count >= 3 {
            albedoTex = GridTexture(
                base: Vec3(cb.colorA[0], cb.colorA[1], cb.colorA[2]),
                line: Vec3(g[0], g[1], g[2]),
                spacing: 1.0 / max(cb.scale, 1e-6), width: cb.lineWidth ?? 0.04)
        } else if let cb = config.checkerboard {
            albedoTex = CheckerTexture(
                a: SolidTexture(Vec3(cb.colorA[0], cb.colorA[1], cb.colorA[2])),
                b: SolidTexture(Vec3(cb.colorB[0], cb.colorB[1], cb.colorB[2])),
                scale: cb.scale)
        } else {
            albedoTex = SolidTexture(config.albedoVec)
        }

        let normalMap: Texture? = config.normalMap.flatMap {
            NormalMapTexture(config: $0, basePath: basePath)
        }

        switch config.type {
        case "metal", "mirror":
            return MetalMaterial(
                texture: albedoTex,
                fuzz: config.fuzz ?? 0.0,
                reflectivity: config.reflectivity ?? 1.0)

        case "glass", "dielectric":
            return DielectricMaterial(
                ior: config.ior ?? 1.5,
                color: config.albedoVec,
                transparency: config.transparency ?? 1.0)

        case "emissive":
            return EmissiveMaterial(
                texture: SolidTexture(config.emissionVec),
                strength: config.emissionStrength ?? 1.0)

        case "phong":
            return PhongMaterial(
                diffuse: albedoTex,
                specular: config.specularVec,
                shininess: config.shininess ?? 32,
                ambient: Vec3(0.1,0.1,0.1),
                normalMap: normalMap,
                reflectivity: config.reflectivity ?? 0)

        case "pbr":
            let roughTex: Texture
            if let rMap = config.roughnessMap {
                roughTex = TextureCache.shared.texture(for: rMap) ?? SolidTexture(Vec3(config.roughness ?? 0.5, 0, 0))
            } else {
                roughTex = SolidTexture(Vec3(config.roughness ?? 0.5, 0, 0))
            }
            let emitTex: Texture? = config.emissionStrength ?? 0 > 0 ? SolidTexture(config.emissionVec) : nil
            return PBRMaterial(
                albedo: albedoTex,
                roughness: roughTex,
                metallic: config.metallic ?? 0,
                normalMap: normalMap,
                emission: emitTex,
                emissionStrength: config.emissionStrength ?? 0)

        default: // "diffuse"
            return DiffuseMaterial(texture: albedoTex)
        }
    }
}
