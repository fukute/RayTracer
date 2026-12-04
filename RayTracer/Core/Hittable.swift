import Foundation
import simd

// MARK: - Hittable Protocol
protocol Hittable: AnyObject {
    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord?
    func boundingBox() -> AABB?
}

// MARK: - Sphere
final class Sphere: Hittable {
    let center: Vec3
    let radius: Double
    let material: Material

    init(center: Vec3, radius: Double, material: Material) {
        self.center = center
        self.radius = radius
        self.material = material
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let oc = ray.origin - center
        let a = ray.direction.lengthSquared
        let halfB = oc.dot(ray.direction)
        let c = oc.lengthSquared - radius * radius
        let discriminant = halfB * halfB - a * c
        guard discriminant > 0 else { return nil }

        let sqrtD = sqrt(discriminant)
        var root = (-halfB - sqrtD) / a
        if root < tMin || root > tMax {
            root = (-halfB + sqrtD) / a
            if root < tMin || root > tMax { return nil }
        }

        let p = ray.at(root)
        let outwardNormal = (p - center) / radius
        var rec = HitRecord(t: root, point: p, normal: outwardNormal,
                            u: 0, v: 0, frontFace: true, material: material)
        rec.setFaceNormal(ray: ray, outwardNormal: outwardNormal)
        let (u, v) = sphereUV(outwardNormal)
        rec.u = u; rec.v = v
        return rec
    }

    private func sphereUV(_ p: Vec3) -> (Double, Double) {
        let theta = acos(-p.y)
        let phi   = atan2(-p.z, p.x) + .pi
        return (phi / (2 * .pi), theta / .pi)
    }

    func boundingBox() -> AABB? {
        let r = Vec3(radius, radius, radius)
        return AABB(min: center - r, max: center + r)
    }
}

// MARK: - Box (AABB-based)
final class Box: Hittable {
    let minP: Vec3
    let maxP: Vec3
    let material: Material
    private let sides: [Hittable]

    init(min: Vec3, max: Vec3, material: Material) {
        self.minP = min; self.maxP = max; self.material = material
        var s: [Hittable] = []
        // 6 faces as rectangles
        s.append(Rect(axis: .xy, a0: min.x, a1: max.x, b0: min.y, b1: max.y, k: max.z,  flip: false, material: material))
        s.append(Rect(axis: .xy, a0: min.x, a1: max.x, b0: min.y, b1: max.y, k: min.z,  flip: true,  material: material))
        s.append(Rect(axis: .xz, a0: min.x, a1: max.x, b0: min.z, b1: max.z, k: max.y,  flip: false, material: material))
        s.append(Rect(axis: .xz, a0: min.x, a1: max.x, b0: min.z, b1: max.z, k: min.y,  flip: true,  material: material))
        s.append(Rect(axis: .yz, a0: min.y, a1: max.y, b0: min.z, b1: max.z, k: max.x,  flip: false, material: material))
        s.append(Rect(axis: .yz, a0: min.y, a1: max.y, b0: min.z, b1: max.z, k: min.x,  flip: true,  material: material))
        self.sides = s
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        var closest: HitRecord? = nil
        var tClosest = tMax
        for side in sides {
            if let rec = side.hit(ray, tMin: tMin, tMax: tClosest) {
                closest = rec; tClosest = rec.t
            }
        }
        return closest
    }
    func boundingBox() -> AABB? { AABB(min: minP, max: maxP) }
}

// MARK: - Axis-aligned Rectangle
enum RectAxis { case xy, xz, yz }

final class Rect: Hittable {
    let axis: RectAxis
    let a0, a1, b0, b1, k: Double
    let flip: Bool
    let material: Material

    init(axis: RectAxis, a0: Double, a1: Double, b0: Double, b1: Double,
         k: Double, flip: Bool, material: Material) {
        self.axis = axis; self.a0 = a0; self.a1 = a1
        self.b0 = b0; self.b1 = b1; self.k = k
        self.flip = flip; self.material = material
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let (kI, aI, bI): (Int, Int, Int)
        switch axis {
        case .xy: (kI, aI, bI) = (2, 0, 1)
        case .xz: (kI, aI, bI) = (1, 0, 2)
        case .yz: (kI, aI, bI) = (0, 1, 2)
        }
        let t = (k - ray.origin[kI]) / ray.direction[kI]
        guard t > tMin && t < tMax else { return nil }
        let a = ray.origin[aI] + t * ray.direction[aI]
        let b = ray.origin[bI] + t * ray.direction[bI]
        guard a >= a0 && a <= a1 && b >= b0 && b <= b1 else { return nil }

        let u = (a - a0) / (a1 - a0)
        let v = (b - b0) / (b1 - b0)
        var outNormal: Vec3 = .zero
        outNormal[kI] = flip ? -1.0 : 1.0
        var rec = HitRecord(t: t, point: ray.at(t), normal: outNormal, u: u, v: v, frontFace: true, material: material)
        rec.setFaceNormal(ray: ray, outwardNormal: outNormal)
        return rec
    }
    func boundingBox() -> AABB? {
        switch axis {
        case .xy: return AABB(min: Vec3(a0,b0,k-0.0001), max: Vec3(a1,b1,k+0.0001))
        case .xz: return AABB(min: Vec3(a0,k-0.0001,b0), max: Vec3(a1,k+0.0001,b1))
        case .yz: return AABB(min: Vec3(k-0.0001,a0,b0), max: Vec3(k+0.0001,a1,b1))
        }
    }
}

// MARK: - Infinite Plane
final class Plane: Hittable {
    let point: Vec3
    let normal: Vec3
    let material: Material

    init(point: Vec3, normal: Vec3, material: Material) {
        self.point = point
        self.normal = normal.normalized
        self.material = material
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let denom = normal.dot(ray.direction)
        guard abs(denom) > 1e-6 else { return nil }
        let t = (point - ray.origin).dot(normal) / denom
        guard t > tMin && t < tMax else { return nil }
        let p = ray.at(t)
        let u = p.x - floor(p.x)
        let v = p.z - floor(p.z)
        var rec = HitRecord(t: t, point: p, normal: normal, u: u, v: v, frontFace: true, material: material)
        rec.setFaceNormal(ray: ray, outwardNormal: normal)
        return rec
    }
    func boundingBox() -> AABB? { nil } // Infinite plane has no bounding box
}

// MARK: - Cylinder
final class Cylinder: Hittable {
    let center: Vec3
    let radius: Double
    let height: Double
    let material: Material

    init(center: Vec3, radius: Double, height: Double, material: Material) {
        self.center = center; self.radius = radius; self.height = height
        self.material = material
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let oc = Vec3(ray.origin.x - center.x, 0, ray.origin.z - center.z)
        let dir2D = Vec3(ray.direction.x, 0, ray.direction.z)
        let a = dir2D.lengthSquared
        let halfB = oc.dot(dir2D)
        let c = oc.lengthSquared - radius * radius

        var best: HitRecord? = nil
        var tBest = tMax

        if abs(a) > 1e-8 {
            let discriminant = halfB*halfB - a*c
            if discriminant > 0 {
                let sqD = sqrt(discriminant)
                for root in [(-halfB - sqD)/a, (-halfB + sqD)/a] {
                    if root > tMin && root < tBest {
                        let p = ray.at(root)
                        let yLocal = p.y - center.y
                        if yLocal >= 0 && yLocal <= height {
                            let outN = Vec3((p.x - center.x)/radius, 0, (p.z - center.z)/radius)
                            let u = (atan2(p.z - center.z, p.x - center.x) + .pi) / (2 * .pi)
                            let v = yLocal / height
                            var rec = HitRecord(t: root, point: p, normal: outN, u: u, v: v, frontFace: true, material: material)
                            rec.setFaceNormal(ray: ray, outwardNormal: outN)
                            best = rec; tBest = root
                        }
                    }
                }
            }
        }
        // Cap top/bottom
        for (capY, capNorm) in [(center.y, Vec3(0,-1,0)), (center.y+height, Vec3(0,1,0))] {
            let denom = ray.direction.y
            guard abs(denom) > 1e-8 else { continue }
            let t = (capY - ray.origin.y) / denom
            if t > tMin && t < tBest {
                let p = ray.at(t)
                let dx = p.x - center.x; let dz = p.z - center.z
                if dx*dx + dz*dz <= radius*radius {
                    let u = (dx/radius + 1) * 0.5
                    let v = (dz/radius + 1) * 0.5
                    var rec = HitRecord(t: t, point: p, normal: capNorm, u: u, v: v, frontFace: true, material: material)
                    rec.setFaceNormal(ray: ray, outwardNormal: capNorm)
                    best = rec; tBest = t
                }
            }
        }
        return best
    }
    func boundingBox() -> AABB? {
        let r = Vec3(radius, 0, radius)
        return AABB(min: center - r, max: center + Vec3(radius, height, radius))
    }
}

// MARK: - Torus
final class Torus: Hittable {
    let center: Vec3
    let majorR: Double   // Major radius (from center to tube center)
    let minorR: Double   // Minor radius (tube radius)
    let material: Material

    init(center: Vec3, majorR: Double, minorR: Double, material: Material) {
        self.center = center; self.majorR = majorR; self.minorR = minorR
        self.material = material
    }

    // Numerically solve quartic for torus intersection
    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let ox = ray.origin.x - center.x
        let oy = ray.origin.y - center.y
        let oz = ray.origin.z - center.z
        let dx = ray.direction.x; let dy = ray.direction.y; let dz = ray.direction.z

        let R2 = majorR * majorR; let r2 = minorR * minorR
        let d2 = dx*dx + dy*dy + dz*dz
        let od = ox*dx + oy*dy + oz*dz
        let o2 = ox*ox + oy*oy + oz*oz

        // Coefficients of quartic At^4 + Bt^3 + Ct^2 + Dt + E = 0
        let c4 = d2 * d2
        let c3 = 4 * d2 * od
        let c2 = 2 * d2 * (o2 - r2 - R2) + 4 * od * od + 4 * R2 * dy * dy
        let c1 = 4 * od * (o2 - r2 - R2) + 8 * R2 * oy * dy
        let c0 = (o2 - r2 - R2) * (o2 - r2 - R2) - 4 * R2 * (r2 - oy*oy)

        let roots = solveQuartic(c4: c4, c3: c3, c2: c2, c1: c1, c0: c0)
        let validRoots = roots.filter { $0 > tMin && $0 < tMax }.sorted()
        guard let t = validRoots.first else { return nil }

        let p = ray.at(t)
        let px = p.x - center.x; let py = p.y - center.y; let pz = p.z - center.z
        let dist = sqrt(px*px + pz*pz)
        let nx = px - majorR * px / dist
        let ny = py
        let nz = pz - majorR * pz / dist
        let outN = Vec3(nx, ny, nz).normalized

        let u = (atan2(pz, px) + .pi) / (2 * .pi)
        let v = (atan2(py, dist - majorR) + .pi) / (2 * .pi)

        var rec = HitRecord(t: t, point: p, normal: outN, u: u, v: v, frontFace: true, material: material)
        rec.setFaceNormal(ray: ray, outwardNormal: outN)
        return rec
    }

    func boundingBox() -> AABB? {
        let r = majorR + minorR
        return AABB(
            min: center - Vec3(r, minorR, r),
            max: center + Vec3(r, minorR, r))
    }
}

// Quartic solver (numerical Newton's method)
private func solveQuartic(c4: Double, c3: Double, c2: Double, c1: Double, c0: Double) -> [Double] {
    guard abs(c4) > 1e-8 else { return [] }
    var roots: [Double] = []
    // Sample and refine
    var t = 0.001
    while t < 100.0 {
        let f0 = poly(t, c4, c3, c2, c1, c0)
        let f1 = poly(t + 0.01, c4, c3, c2, c1, c0)
        if f0 * f1 <= 0 {
            // Bisect
            var lo = t, hi = t + 0.01
            for _ in 0..<20 {
                let mid = (lo + hi) * 0.5
                if poly(lo, c4, c3, c2, c1, c0) * poly(mid, c4, c3, c2, c1, c0) <= 0 {
                    hi = mid
                } else {
                    lo = mid
                }
            }
            roots.append((lo + hi) * 0.5)
        }
        t += 0.01
    }
    return roots
}

private func poly(_ t: Double, _ c4: Double, _ c3: Double, _ c2: Double, _ c1: Double, _ c0: Double) -> Double {
    ((((c4 * t) + c3) * t + c2) * t + c1) * t + c0
}

// MARK: - Transformed Object (Wraps any Hittable with a Transform)
final class TransformedObject: Hittable {
    let inner: Hittable
    let transform: Transform

    init(_ inner: Hittable, transform: Transform) {
        self.inner = inner
        self.transform = transform
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        let inv = transform.inverseMatrix
        let oLocal = transformPoint(ray.origin, by: inv)
        let dLocal = transformDir(ray.direction, by: inv)
        let localRay = Ray(origin: oLocal, direction: dLocal)
        guard var rec = inner.hit(localRay, tMin: tMin, tMax: tMax) else { return nil }
        let fwd = transform.matrix
        rec.point = transformPoint(rec.point, by: fwd)
        let worldNormal = transformDir(rec.normal, by: inv.transpose).normalized
        rec.setFaceNormal(ray: ray, outwardNormal: worldNormal)
        return rec
    }

    func boundingBox() -> AABB? {
        guard let local = inner.boundingBox() else { return nil }
        // Transform all 8 corners
        let corners = [
            Vec3(local.min.x, local.min.y, local.min.z),
            Vec3(local.max.x, local.min.y, local.min.z),
            Vec3(local.min.x, local.max.y, local.min.z),
            Vec3(local.max.x, local.max.y, local.min.z),
            Vec3(local.min.x, local.min.y, local.max.z),
            Vec3(local.max.x, local.min.y, local.max.z),
            Vec3(local.min.x, local.max.y, local.max.z),
            Vec3(local.max.x, local.max.y, local.max.z),
        ].map { transformPoint($0, by: transform.matrix) }
        let mn = corners.reduce(corners[0]) { Vec3(Swift.min($0.x,$1.x), Swift.min($0.y,$1.y), Swift.min($0.z,$1.z)) }
        let mx = corners.reduce(corners[0]) { Vec3(Swift.max($0.x,$1.x), Swift.max($0.y,$1.y), Swift.max($0.z,$1.z)) }
        return AABB(min: mn, max: mx)
    }
}

// MARK: - BVH Node (Bounding Volume Hierarchy)
final class BVHNode: Hittable {
    // let にすると Swift が参照カウント操作を省ける → 並列時の競合が減る
    let left: Hittable
    let right: Hittable
    let box: AABB

    /// 外から呼ぶ入口: 各物体の境界箱を「1回だけ」計算してから木を作る。
    /// (並べ替えの比較のたびに boundingBox() を呼ぶと、変換つき物体で非常に遅かった)
    convenience init(_ objects: [Hittable], time0: Double = 0, time1: Double = 1) {
        let items = objects.map { (obj: $0, box: $0.boundingBox() ?? AABB(min: .zero, max: .zero)) }
        self.init(items: items)
    }

    /// 木の構築本体。重心が最も広がっている軸で並べ替え、真ん中で2分割する。
    private init(items: [(obj: Hittable, box: AABB)]) {
        var sorted = items
        if sorted.count > 2 {
            var lo = Vec3(repeating: .infinity), hi = Vec3(repeating: -.infinity)
            for it in sorted {
                let c = (it.box.min + it.box.max) * 0.5
                lo = Vec3(Swift.min(lo.x, c.x), Swift.min(lo.y, c.y), Swift.min(lo.z, c.z))
                hi = Vec3(Swift.max(hi.x, c.x), Swift.max(hi.y, c.y), Swift.max(hi.z, c.z))
            }
            let ext = hi - lo
            let axis = (ext.x >= ext.y && ext.x >= ext.z) ? 0 : (ext.y >= ext.z ? 1 : 2)
            sorted.sort { ($0.box.min[axis] + $0.box.max[axis]) < ($1.box.min[axis] + $1.box.max[axis]) }
        }
        switch sorted.count {
        case 1:
            left = sorted[0].obj; right = sorted[0].obj
            box = sorted[0].box
        case 2:
            left = sorted[0].obj; right = sorted[1].obj
            box = AABB.surrounding(sorted[0].box, sorted[1].box)
        default:
            let mid = sorted.count / 2
            let l = BVHNode(items: Array(sorted[..<mid]))
            let r = BVHNode(items: Array(sorted[mid...]))
            left = l; right = r
            box = AABB.surrounding(l.box, r.box)
        }
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        guard box.hit(ray, tMin: tMin, tMax: tMax) else { return nil }
        let hitLeft  = left.hit(ray, tMin: tMin, tMax: tMax)
        let hitRight = right.hit(ray, tMin: tMin, tMax: hitLeft?.t ?? tMax)
        return hitRight ?? hitLeft
    }
    func boundingBox() -> AABB? { box }
}

// MARK: - Scene (World)
final class World: Hittable {
    var objects: [Hittable] = []
    var bvh: BVHNode?
    /// 境界箱を持たない物体 (無限平面など)。BVH に入れると箱が壊れて
    /// 「床がごく一部にしか映らない」不具合になるので、別に持って毎回調べる。
    private var unbounded: [Hittable] = []

    func add(_ obj: Hittable) { objects.append(obj) }

    func buildBVH() {
        guard !objects.isEmpty else { return }
        let bounded = objects.filter { $0.boundingBox() != nil }
        unbounded = objects.filter { $0.boundingBox() == nil }
        bvh = bounded.isEmpty ? nil : BVHNode(bounded)
    }

    func hit(_ ray: Ray, tMin: Double, tMax: Double) -> HitRecord? {
        if let bvh = bvh {
            var closest = bvh.hit(ray, tMin: tMin, tMax: tMax)
            for obj in unbounded {                      // 無限平面は必ず調べる
                if let rec = obj.hit(ray, tMin: tMin, tMax: closest?.t ?? tMax) { closest = rec }
            }
            return closest
        }
        if !unbounded.isEmpty && bvh == nil && objects.count == unbounded.count {
            // 全部が無限物体の場合
            var closest: HitRecord? = nil
            for obj in unbounded {
                if let rec = obj.hit(ray, tMin: tMin, tMax: closest?.t ?? tMax) { closest = rec }
            }
            return closest
        }
        var closest: HitRecord? = nil
        var tClosest = tMax
        for obj in objects {
            if let rec = obj.hit(ray, tMin: tMin, tMax: tClosest) {
                closest = rec; tClosest = rec.t
            }
        }
        return closest
    }
    func boundingBox() -> AABB? { unbounded.isEmpty ? bvh?.boundingBox() : nil }
}
