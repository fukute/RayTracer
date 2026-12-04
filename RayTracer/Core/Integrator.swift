import Foundation
import simd

// MARK: - Integrator
final class Integrator {
    let maxDepth: Int
    let lights: [Light]
    let skybox: SkyboxConfig?

    init(maxDepth: Int, lights: [Light], skybox: SkyboxConfig? = nil) {
        self.maxDepth = maxDepth
        self.lights = lights
        self.skybox = skybox
    }

    func color(ray: Ray, world: World, depth: Int = 0) -> Vec3 {
        guard depth < maxDepth else { return .black }

        guard let hit = world.hit(ray, tMin: 1e-4, tMax: .infinity) else {
            return background(ray: ray)
        }

        let mat = hit.material!
        let emitted = mat.emitted(u: hit.u, v: hit.v, point: hit.point)

        guard let scatter = mat.scatter(ray: ray, hit: hit) else {
            return emitted
        }

        // Phong lighting contribution for phong materials
        var lightContrib = Vec3.zero
        if let phong = mat as? PhongMaterial {
            lightContrib = phongShading(hit: hit, viewDir: -ray.direction, material: phong, world: world)
        } else {
            // Simple diffuse direct lighting
            lightContrib = directLighting(hit: hit, world: world)
        }

        let indirect = color(ray: scatter.scattered, world: world, depth: depth + 1)
        return emitted + lightContrib + scatter.attenuation * indirect
    }

    // MARK: - Phong Shading
    private func phongShading(hit: HitRecord, viewDir: Vec3, material: PhongMaterial, world: World) -> Vec3 {
        var result = material.ambient * material.albedo(u: hit.u, v: hit.v, point: hit.point)

        for light in lights {
            let sample = light.illuminate(point: hit.point, normal: hit.normal, world: world, time: 0)
            guard !sample.inShadow else { continue }

            let nDotL = max(0, hit.normal.dot(sample.direction))
            let diffuseColor = material.albedo(u: hit.u, v: hit.v, point: hit.point)
            let diffuse = diffuseColor * nDotL * sample.color

            let reflected = (-sample.direction).reflect(normal: hit.normal)
            let rDotV = max(0, reflected.dot(viewDir))
            let specFactor = Double(pow(rDotV, material.shininess))
            let specular = material.specular * specFactor * sample.color

            result = result + diffuse + specular
        }
        return result
    }

    // MARK: - Direct Lighting (for non-Phong materials)
    private func directLighting(hit: HitRecord, world: World) -> Vec3 {
        var result = Vec3.zero
        for light in lights {
            guard !(light is AmbientLight) else {
                result = result + (light as! AmbientLight).color * (light as! AmbientLight).intensity * 0.1
                continue
            }
            let sample = light.illuminate(point: hit.point, normal: hit.normal, world: world, time: 0)
            guard !sample.inShadow else { continue }
            let nDotL = max(0, hit.normal.dot(sample.direction))
            result = result + sample.color * nDotL * 0.3
        }
        return result
    }

    // MARK: - Background / Skybox
    private func background(ray: Ray) -> Vec3 {
        guard let skybox = skybox else {
            // Default gradient sky
            let t = 0.5 * (ray.direction.normalized.y + 1.0)
            return (1 - t) * Vec3(1.0, 1.0, 1.0) + t * Vec3(0.5, 0.7, 1.0)
        }

        switch skybox.type {
        case "color":
            return skybox.topColorVec

        case "gradient":
            let t = 0.5 * (ray.direction.normalized.y + 1.0)
            return (1 - t) * skybox.bottomColorVec + t * skybox.topColorVec

        case "procedural":
            return proceduralSky(dir: ray.direction.normalized, skybox: skybox)

        default:
            let t = 0.5 * (ray.direction.normalized.y + 1.0)
            return (1 - t) * Vec3(1, 1, 1) + t * Vec3(0.5, 0.7, 1.0)
        }
    }

    private func proceduralSky(dir: Vec3, skybox: SkyboxConfig) -> Vec3 {
        let intensity = skybox.intensity ?? 1.0
        let sunDir = Vec3(0.6, 0.8, 0.2).normalized
        let sunDot = max(0, dir.dot(sunDir))
        let sun = Vec3(1.0, 0.95, 0.8) * (Double(pow(sunDot, 128)) * 10.0)

        let t = max(0, dir.y)
        let sky = (1-t) * Vec3(0.7, 0.85, 1.0) + t * Vec3(0.3, 0.6, 1.0)
        let horizon = Vec3(0.9, 0.85, 0.75)
        let blend = exp(-abs(dir.y) * 4)
        let skyColor = (1-blend) * sky + blend * horizon
        return (skyColor + sun) * intensity
    }
}

// MARK: - Tone Mapping
enum ToneMapping {
    case none, reinhard, aces

    func apply(_ color: Vec3) -> Vec3 {
        switch self {
        case .none:     return color
        case .reinhard: return color / (color + Vec3(1,1,1))
        case .aces:
            let a = 2.51; let b = 0.03; let c = 2.43; let d = 0.59; let e = 0.14
            let x = color
            let num = x * (x * a + Vec3(b,b,b))
            let den = x * (x * c + Vec3(d,d,d)) + Vec3(e,e,e)
            return (num / den).clamped
        }
    }
}

func applyGamma(_ color: Vec3, gamma: Double) -> Vec3 {
    let g = 1.0 / gamma
    return Vec3(pow(color.x, g), pow(color.y, g), pow(color.z, g))
}

// MARK: - Pixel Buffer
struct PixelBuffer {
    let width: Int
    let height: Int
    var data: [UInt8]  // RGBA

    init(width: Int, height: Int) {
        self.width  = width
        self.height = height
        self.data   = [UInt8](repeating: 0, count: width * height * 4)
    }

    mutating func setPixel(x: Int, y: Int, color: Vec3) {
        let idx = (y * width + x) * 4
        data[idx]   = UInt8(min(255, Int(color.x * 255.999)))
        data[idx+1] = UInt8(min(255, Int(color.y * 255.999)))
        data[idx+2] = UInt8(min(255, Int(color.z * 255.999)))
        data[idx+3] = 255
    }

    mutating func accumulatePixel(x: Int, y: Int, color: Vec3, samples: Int) {
        let c = (color / Double(samples)).clamped
        setPixel(x: x, y: y, color: c)
    }
}
