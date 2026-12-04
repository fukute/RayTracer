import Foundation
import simd

// MARK: - Vec3
typealias Vec3 = SIMD3<Double>
typealias Vec3f = SIMD3<Float>

extension SIMD3 where Scalar == Double {
    var length: Double { simd_length(self) }
    var normalized: Vec3 { simd_normalize(self) }
    var lengthSquared: Double { simd_length_squared(self) }

    func dot(_ other: Vec3) -> Double { simd_dot(self, other) }
    func cross(_ other: Vec3) -> Vec3 { simd_cross(self, other) }
    func reflect(normal: Vec3) -> Vec3 {
        self - 2.0 * dot(normal) * normal
    }
    func refract(normal: Vec3, ni_over_nt: Double) -> Vec3? {
        let uv = self.normalized
        let dt = uv.dot(normal)
        let discriminant = 1.0 - ni_over_nt * ni_over_nt * (1 - dt * dt)
        guard discriminant > 0 else { return nil }
        return ni_over_nt * (uv - normal * dt) - normal * sqrt(discriminant)
    }

    static func random() -> Vec3 {
        Vec3(Rand.double(), Rand.double(), Rand.double())
    }
    static func randomInUnitSphere() -> Vec3 {
        var p: Vec3
        repeat {
            p = 2.0 * Vec3(Rand.double(), Rand.double(), Rand.double()) - Vec3(1,1,1)
        } while p.lengthSquared >= 1.0
        return p
    }
    static func randomInUnitDisk() -> Vec3 {
        var p: Vec3
        repeat {
            p = 2.0 * Vec3(Rand.double(), Rand.double(), 0) - Vec3(1,1,0)
        } while p.dot(p) >= 1.0
        return p
    }

    var toFloat: Vec3f { Vec3f(Float(x), Float(y), Float(z)) }
    
    // Clamp to [0,1]
    var clamped: Vec3 {
        Vec3(min(max(x, 0), 1), min(max(y, 0), 1), min(max(z, 0), 1))
    }
}

// MARK: - Color
typealias Color3 = SIMD3<Double>

extension SIMD3 where Scalar == Double {
    static let black  = Vec3(0, 0, 0)
    static let white  = Vec3(1, 1, 1)
    static let red    = Vec3(1, 0, 0)
    static let green  = Vec3(0, 1, 0)
    static let blue   = Vec3(0, 0, 1)
}

// MARK: - Vec3 Arithmetic helpers
// Element-wise multiply
func vecMul(_ a: Vec3, _ b: Vec3) -> Vec3 { a * b }

// Explicit overloads to resolve ambiguity between Double*Vec3 and Vec3*Vec3
func * (lhs: Double, rhs: Vec3) -> Vec3 { Vec3(lhs * rhs.x, lhs * rhs.y, lhs * rhs.z) }
func / (lhs: Vec3, rhs: Vec3) -> Vec3   { Vec3(lhs.x / rhs.x, lhs.y / rhs.y, lhs.z / rhs.z) }

// MARK: - Ray
struct Ray {
    let origin: Vec3
    let direction: Vec3

    func at(_ t: Double) -> Vec3 {
        origin + t * direction
    }
}

// MARK: - AABB
struct AABB {
    var min: Vec3
    var max: Vec3

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> Bool {
        var tMin = tMin, tMax = tMax
        for i in 0..<3 {
            let invD = 1.0 / ray.direction[i]
            var t0 = (min[i] - ray.origin[i]) * invD
            var t1 = (max[i] - ray.origin[i]) * invD
            if invD < 0 { swap(&t0, &t1) }
            tMin = Swift.max(t0, tMin)
            tMax = Swift.min(t1, tMax)
            if tMax <= tMin { return false }
        }
        return true
    }

    static func surrounding(_ a: AABB, _ b: AABB) -> AABB {
        let small = Vec3(Swift.min(a.min.x, b.min.x), Swift.min(a.min.y, b.min.y), Swift.min(a.min.z, b.min.z))
        let big   = Vec3(Swift.max(a.max.x, b.max.x), Swift.max(a.max.y, b.max.y), Swift.max(a.max.z, b.max.z))
        return AABB(min: small, max: big)
    }
}

// MARK: - Transform
struct Transform {
    var position: Vec3
    var rotation: Vec3   // Euler angles in degrees
    var scale: Vec3

    init(position: Vec3 = .zero, rotation: Vec3 = .zero, scale: Vec3 = Vec3(1,1,1)) {
        self.position = position
        self.rotation = rotation
        self.scale = scale
    }

    var matrix: simd_double4x4 {
        let t = translationMatrix(position)
        let rx = rotationMatrixX(rotation.x * .pi / 180)
        let ry = rotationMatrixY(rotation.y * .pi / 180)
        let rz = rotationMatrixZ(rotation.z * .pi / 180)
        let s  = scaleMatrix(scale)
        return t * ry * rx * rz * s
    }
    var inverseMatrix: simd_double4x4 { matrix.inverse }
}

func translationMatrix(_ v: Vec3) -> simd_double4x4 {
    var m = matrix_identity_double4x4
    m.columns.3 = SIMD4(v.x, v.y, v.z, 1)
    return m
}
func scaleMatrix(_ v: Vec3) -> simd_double4x4 {
    simd_double4x4(diagonal: SIMD4(v.x, v.y, v.z, 1))
}
func rotationMatrixX(_ a: Double) -> simd_double4x4 {
    var m = matrix_identity_double4x4
    m.columns.1.y =  cos(a); m.columns.1.z = sin(a)
    m.columns.2.y = -sin(a); m.columns.2.z = cos(a)
    return m
}
func rotationMatrixY(_ a: Double) -> simd_double4x4 {
    var m = matrix_identity_double4x4
    m.columns.0.x = cos(a); m.columns.0.z = -sin(a)
    m.columns.2.x = sin(a); m.columns.2.z =  cos(a)
    return m
}
func rotationMatrixZ(_ a: Double) -> simd_double4x4 {
    var m = matrix_identity_double4x4
    m.columns.0.x =  cos(a); m.columns.0.y = sin(a)
    m.columns.1.x = -sin(a); m.columns.1.y = cos(a)
    return m
}

func transformPoint(_ p: Vec3, by m: simd_double4x4) -> Vec3 {
    let v4 = m * SIMD4(p.x, p.y, p.z, 1)
    return Vec3(v4.x, v4.y, v4.z) / v4.w
}
func transformDir(_ d: Vec3, by m: simd_double4x4) -> Vec3 {
    let v4 = m * SIMD4(d.x, d.y, d.z, 0)
    return Vec3(v4.x, v4.y, v4.z)
}
