// =====================================================================
// rt_geometry.cpp — 形 (球・箱・平面・円柱・トーラス・メッシュ・SDF・ボクセルなど) と BVH
// Shapes and acceleration structures (ported from the Swift version).
// =====================================================================
#include <array>
#include <cctype>
#include <tuple>
#include <cstring>
#include <fstream>
#include <functional>
#include <map>
#include <sstream>
#include "rt_internal.h"

namespace rt {

// ================================================================ 三角形への分割 (GPU 用) の道具
/// 経度・緯度の格子で曲面を三角形にする。f(u, v, p, n) が点と法線を返す
template <class F>
static void gridSurface(TriSink& s, const Mat4& M, const Mat4& Mi, int nu, int nv, const Material* m, F f,
                        double u0 = 0, double u1 = 1, double v0 = 0, double v1 = 1) {
    std::vector<Vec3> P((size_t)(nu + 1) * (nv + 1)), N(P.size());
    for (int j = 0; j <= nv; ++j)
        for (int i = 0; i <= nu; ++i) f(u0 + (u1 - u0) * i / nu, v0 + (v1 - v0) * j / nv, P[(size_t)j * (nu + 1) + i], N[(size_t)j * (nu + 1) + i]);
    for (int j = 0; j < nv; ++j)
        for (int i = 0; i < nu; ++i) {
            size_t a = (size_t)j * (nu + 1) + i, b = a + 1, c = a + nu + 1, d = c + 1;
            double ua = u0 + (u1 - u0) * i / nu, ub = u0 + (u1 - u0) * (i + 1) / nu;
            double va = v0 + (v1 - v0) * j / nv, vb = v0 + (v1 - v0) * (j + 1) / nv;
            for (int t = 0; t < 2; ++t) {
                size_t id[3]; double uv[6];
                if (t == 0) { id[0] = a; id[1] = b; id[2] = d; double u[6] = {ua, va, ub, va, ub, vb}; std::copy(u, u + 6, uv); }
                else { id[0] = a; id[1] = d; id[2] = c; double u[6] = {ua, va, ub, vb, ua, vb}; std::copy(u, u + 6, uv); }
                Vec3 p[3] = {P[id[0]], P[id[1]], P[id[2]]}, n[3] = {N[id[0]], N[id[1]], N[id[2]]};
                Vec3 g = (p[1] - p[0]).cross(p[2] - p[0]);
                if (g.length2() < 1e-30) continue;
                if (g.dot(n[0] + n[1] + n[2]) < 0) { std::swap(p[1], p[2]); std::swap(n[1], n[2]); std::swap(uv[2], uv[4]); std::swap(uv[3], uv[5]); }
                s.add(M, Mi, p, n, uv, m);
            }
        }
}

/// 中と外の判定だけで形を三角形にする (マーチング・テトラヘドラ法)。
/// inside(p) で格子点を分け、refine(a, b, p, n) で辺の上の境目の点と法線を求める
template <class In, class Ref, class UV>
static void implicitSurface(TriSink& s, const Mat4& M, const Mat4& Mi, const AABB& box, int res, const Material* m,
                            In inside, Ref refine, UV uvOf) {
    Vec3 ext = box.hi - box.lo;
    double cell = ext.maxComp() / res;
    int nx = std::max(2, (int)std::ceil(ext.x / cell)) + 1, ny = std::max(2, (int)std::ceil(ext.y / cell)) + 1, nz = std::max(2, (int)std::ceil(ext.z / cell)) + 1;
    Vec3 o = box.lo - Vec3(cell, cell, cell) * 0.5;
    nx += 1; ny += 1; nz += 1;
    std::vector<char> in((size_t)nx * ny * nz);
    auto P = [&](int x, int y, int z) { return o + Vec3(x, y, z) * cell; };
    for (int z = 0; z < nz; ++z) for (int y = 0; y < ny; ++y) for (int x = 0; x < nx; ++x)
        in[((size_t)z * ny + y) * nx + x] = inside(P(x, y, z)) ? 1 : 0;
    static const int C[8][3] = {{0,0,0},{1,0,0},{1,1,0},{0,1,0},{0,0,1},{1,0,1},{1,1,1},{0,1,1}};
    static const int T[6][4] = {{0,5,1,6},{0,1,2,6},{0,2,3,6},{0,3,7,6},{0,7,4,6},{0,4,5,6}};
    auto edge = [&](const Vec3& a, bool ia, const Vec3& b, Vec3& p, Vec3& n) {
        if (ia) refine(a, b, p, n); else { refine(b, a, p, n); }
    };
    for (int z = 0; z + 1 < nz; ++z) for (int y = 0; y + 1 < ny; ++y) for (int x = 0; x + 1 < nx; ++x) {
        Vec3 cp[8]; bool ci[8]; int cnt = 0;
        for (int k = 0; k < 8; ++k) {
            cp[k] = P(x + C[k][0], y + C[k][1], z + C[k][2]);
            ci[k] = in[((size_t)(z + C[k][2]) * ny + (y + C[k][1])) * nx + (x + C[k][0])] != 0;
            cnt += ci[k];
        }
        if (cnt == 0 || cnt == 8) continue;
        for (auto& t : T) {
            int ins[4], outs[4], ni = 0, no = 0;
            for (int k = 0; k < 4; ++k) (ci[t[k]] ? ins[ni++] : outs[no++]) = t[k];
            auto emit = [&](Vec3 p[3], Vec3 n[3]) {
                Vec3 g = (p[1] - p[0]).cross(p[2] - p[0]);
                if (g.length2() < 1e-30) return;
                if (g.dot(n[0] + n[1] + n[2]) < 0) { std::swap(p[1], p[2]); std::swap(n[1], n[2]); }
                double uv[6];
                for (int k = 0; k < 3; ++k) uvOf(p[k], uv[2 * k], uv[2 * k + 1]);
                s.add(M, Mi, p, n, uv, m);
            };
            if (ni == 1 || ni == 3) {
                int a = ni == 1 ? ins[0] : outs[0];
                const int* others = ni == 1 ? outs : ins;
                Vec3 p[3], n[3];
                for (int k = 0; k < 3; ++k) edge(cp[a], ci[a], cp[others[k]], p[k], n[k]);
                emit(p, n);
            } else if (ni == 2) {
                Vec3 p[4], n[4];
                edge(cp[ins[0]], true, cp[outs[0]], p[0], n[0]);
                edge(cp[ins[0]], true, cp[outs[1]], p[1], n[1]);
                edge(cp[ins[1]], true, cp[outs[1]], p[2], n[2]);
                edge(cp[ins[1]], true, cp[outs[0]], p[3], n[3]);
                Vec3 a[3] = {p[0], p[1], p[2]}, an[3] = {n[0], n[1], n[2]};
                Vec3 b[3] = {p[0], p[2], p[3]}, bn[3] = {n[0], n[2], n[3]};
                emit(a, an); emit(b, bn);
            }
        }
    }
}

static void sphereUV(const Vec3& p, double& u, double& v) {
    u = 0.5 + std::atan2(p.z, p.x) / (2 * kPi);
    v = 0.5 - std::asin(std::max(-1.0, std::min(1.0, p.y / std::max(p.length(), 1e-9)))) / kPi;
}

// ================================================================ BVH (物体)
BVH::BVH(std::vector<HittablePtr> objs) {
    std::vector<std::pair<AABB, HittablePtr>> items;
    for (auto& o : objs) {
        AABB b;
        if (o && o->bounds(b)) items.emplace_back(b, o);
    }
    if (items.empty()) return;
    nodes_.reserve(items.size() * 2);
    build(items, 0, (int)items.size());
    box_ = nodes_[0].box;
    objs_.reserve(items.size());
    for (auto& it : items) objs_.push_back(it.second);
}

int BVH::build(std::vector<std::pair<AABB, HittablePtr>>& items, int begin, int end) {
    int id = (int)nodes_.size();
    nodes_.push_back(Node());
    AABB box, cb;
    for (int i = begin; i < end; ++i) { box.grow(items[i].first); cb.grow(items[i].first.center()); }
    nodes_[id].box = box;
    if (end - begin <= 2) { nodes_[id].first = begin; nodes_[id].count = end - begin; return id; }
    Vec3 ext = cb.hi - cb.lo;
    int axis = (ext.x >= ext.y && ext.x >= ext.z) ? 0 : (ext.y >= ext.z ? 1 : 2);
    int mid = (begin + end) / 2;
    std::nth_element(items.begin() + begin, items.begin() + mid, items.begin() + end,
                     [axis](const std::pair<AABB, HittablePtr>& a, const std::pair<AABB, HittablePtr>& b) {
                         return a.first.center()[axis] < b.first.center()[axis];
                     });
    int l = build(items, begin, mid);
    int r = build(items, mid, end);
    nodes_[id].left = l; nodes_[id].right = r;
    return id;
}

bool BVH::hit(const Ray& r, double tmin, double tmax, Hit& h) const {
    if (nodes_.empty()) return false;
    Vec3 inv(1.0 / r.d.x, 1.0 / r.d.y, 1.0 / r.d.z);
    int stack[64]; int sp = 0; stack[sp++] = 0;
    bool any = false;
    while (sp) {
        const Node& n = nodes_[stack[--sp]];
        if (!n.box.hit(r, inv, tmin, tmax)) continue;
        if (n.left < 0) {
            for (int i = 0; i < n.count; ++i)
                if (objs_[n.first + i]->hit(r, tmin, tmax, h)) { any = true; tmax = h.t; }
        } else if (sp < 62) {
            stack[sp++] = n.left; stack[sp++] = n.right;
        }
    }
    return any;
}

// ================================================================ 球
class Sphere : public Hittable {
public:
    Sphere(double r, const Material* m) : r_(r), m_(m) {}
    bool hit(const Ray& ray, double tmin, double tmax, Hit& h) const override {
        double a = ray.d.length2(), hb = ray.o.dot(ray.d), c = ray.o.length2() - r_ * r_;
        double disc = hb * hb - a * c;
        if (disc <= 0) return false;
        double sq = std::sqrt(disc);
        double t = (-hb - sq) / a;
        if (t < tmin || t > tmax) { t = (-hb + sq) / a; if (t < tmin || t > tmax) return false; }
        h.t = t; h.p = ray.at(t);
        Vec3 n = h.p / r_;
        h.setFaceNormal(ray, n);
        h.u = (std::atan2(-n.z, n.x) + kPi) / (2 * kPi);
        h.v = std::acos(std::max(-1.0, std::min(1.0, -n.y))) / kPi;
        h.mat = m_;
        return true;
    }
    bool bounds(AABB& b) const override { b.lo = Vec3(-r_, -r_, -r_); b.hi = Vec3(r_, r_, r_); return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override {
        // hit() と同じ UV: u = (atan2(-z, x) + π) / 2π, v = acos(-y) / π
        gridSurface(s, M, Mi, 64, 32, m_, [this](double u, double v, Vec3& p, Vec3& n) {
            double th = u * 2 * kPi - kPi, ph = v * kPi;
            double y = -std::cos(ph), rr = std::sin(ph);
            n = Vec3(std::cos(th) * rr, y, -std::sin(th) * rr);
            p = n * r_;
        });
    }
private:
    double r_; const Material* m_;
};
HittablePtr makeSphere(double r, const Material* m) { return std::make_shared<Sphere>(r, m); }

// ================================================================ 箱 (面ごとの UV は Swift 版の Rect と同じ)
class Box : public Hittable {
public:
    Box(const Vec3& lo, const Vec3& hi, const Material* m) : lo_(lo), hi_(hi), m_(m) {}
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override {
        bool any = false;
        // 6 枚の長方形 (xy: z=±, xz: y=±, yz: x=±)
        static const int K[3] = {2, 1, 0}, A[3] = {0, 0, 1}, B[3] = {1, 2, 2};
        for (int f = 0; f < 3; ++f) {
            int k = K[f], a = A[f], b = B[f];
            if (std::fabs(r.d[k]) < 1e-15) continue;
            for (int s = 0; s < 2; ++s) {
                double kk = s == 0 ? hi_[k] : lo_[k];
                double t = (kk - r.o[k]) / r.d[k];
                if (!(t > tmin && t < tmax)) continue;
                double pa = r.o[a] + t * r.d[a], pb = r.o[b] + t * r.d[b];
                if (pa < lo_[a] || pa > hi_[a] || pb < lo_[b] || pb > hi_[b]) continue;
                tmax = t; any = true;
                h.t = t; h.p = r.at(t);
                h.u = (pa - lo_[a]) / (hi_[a] - lo_[a]);
                h.v = (pb - lo_[b]) / (hi_[b] - lo_[b]);
                Vec3 n; n[k] = s == 0 ? 1 : -1;
                h.setFaceNormal(r, n);
                h.mat = m_;
            }
        }
        return any;
    }
    bool bounds(AABB& b) const override { b.lo = lo_; b.hi = hi_; return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override {
        static const int K[3] = {2, 1, 0}, A[3] = {0, 0, 1}, B[3] = {1, 2, 2};
        for (int f = 0; f < 3; ++f) {
            int k = K[f], a = A[f], b = B[f];
            for (int sd = 0; sd < 2; ++sd) {
                double kk = sd == 0 ? hi_[k] : lo_[k];
                Vec3 n; n[k] = sd == 0 ? 1 : -1;
                Vec3 q[4]; double uv[8] = {0, 0, 1, 0, 1, 1, 0, 1};
                for (int c = 0; c < 4; ++c) {
                    q[c][k] = kk;
                    q[c][a] = uv[2 * c] > 0.5 ? hi_[a] : lo_[a];
                    q[c][b] = uv[2 * c + 1] > 0.5 ? hi_[b] : lo_[b];
                }
                int tri[2][3] = {{0, 1, 2}, {0, 2, 3}};
                for (auto& t : tri) {
                    Vec3 p[3] = {q[t[0]], q[t[1]], q[t[2]]}, nn[3] = {n, n, n};
                    double u2[6] = {uv[2 * t[0]], uv[2 * t[0] + 1], uv[2 * t[1]], uv[2 * t[1] + 1], uv[2 * t[2]], uv[2 * t[2] + 1]};
                    if ((p[1] - p[0]).cross(p[2] - p[0]).dot(n) < 0) { std::swap(p[1], p[2]); std::swap(u2[2], u2[4]); std::swap(u2[3], u2[5]); }
                    s.add(M, Mi, p, nn, u2, m_);
                }
            }
        }
    }
private:
    Vec3 lo_, hi_; const Material* m_;
};
HittablePtr makeBox(const Vec3& lo, const Vec3& hi, const Material* m) { return std::make_shared<Box>(lo, hi, m); }

// ================================================================ 無限平面
class Plane : public Hittable {
public:
    Plane(const Vec3& p, const Vec3& n, const Material* m) : p_(p), n_(n.normalized()), m_(m) {}
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override {
        double den = n_.dot(r.d);
        if (std::fabs(den) <= 1e-6) return false;
        double t = (p_ - r.o).dot(n_) / den;
        if (!(t > tmin && t < tmax)) return false;
        h.t = t; h.p = r.at(t);
        h.u = h.p.x - std::floor(h.p.x); h.v = h.p.z - std::floor(h.p.z);
        h.setFaceNormal(r, n_);
        h.mat = m_;
        return true;
    }
    bool bounds(AABB&) const override { return false; }
private:
    Vec3 p_, n_; const Material* m_;
};
HittablePtr makePlane(const Vec3& p, const Vec3& n, const Material* m) { return std::make_shared<Plane>(p, n, m); }

// ================================================================ 円柱 (中心原点、高さ方向 Y、ふた付き)
class Cylinder : public Hittable {
public:
    Cylinder(double r, double h, const Material* m) : r_(r), y0_(-h / 2), h_(h), m_(m) {}
    bool hit(const Ray& ray, double tmin, double tmax, Hit& h) const override {
        bool any = false;
        double a = ray.d.x * ray.d.x + ray.d.z * ray.d.z;
        double hb = ray.o.x * ray.d.x + ray.o.z * ray.d.z;
        double c = ray.o.x * ray.o.x + ray.o.z * ray.o.z - r_ * r_;
        if (std::fabs(a) > 1e-8) {
            double disc = hb * hb - a * c;
            if (disc > 0) {
                double sq = std::sqrt(disc);
                for (double t : {(-hb - sq) / a, (-hb + sq) / a}) {
                    if (!(t > tmin && t < tmax)) continue;
                    Vec3 p = ray.at(t);
                    double yl = p.y - y0_;
                    if (yl < 0 || yl > h_) continue;
                    tmax = t; any = true;
                    h.t = t; h.p = p;
                    h.setFaceNormal(ray, Vec3(p.x / r_, 0, p.z / r_));
                    h.u = (std::atan2(p.z, p.x) + kPi) / (2 * kPi); h.v = yl / h_;
                    h.mat = m_;
                }
            }
        }
        if (std::fabs(ray.d.y) > 1e-8) {
            for (int s = 0; s < 2; ++s) {
                double cy = s == 0 ? y0_ : y0_ + h_;
                double t = (cy - ray.o.y) / ray.d.y;
                if (!(t > tmin && t < tmax)) continue;
                Vec3 p = ray.at(t);
                if (p.x * p.x + p.z * p.z > r_ * r_) continue;
                tmax = t; any = true;
                h.t = t; h.p = p;
                h.setFaceNormal(ray, Vec3(0, s == 0 ? -1 : 1, 0));
                h.u = (p.x / r_ + 1) * 0.5; h.v = (p.z / r_ + 1) * 0.5;
                h.mat = m_;
            }
        }
        return any;
    }
    bool bounds(AABB& b) const override { b.lo = Vec3(-r_, y0_, -r_); b.hi = Vec3(r_, y0_ + h_, r_); return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override {
        gridSurface(s, M, Mi, 64, 1, m_, [this](double u, double v, Vec3& p, Vec3& n) {
            double a = u * 2 * kPi - kPi;
            n = Vec3(std::cos(a), 0, std::sin(a));
            p = Vec3(n.x * r_, y0_ + v * h_, n.z * r_);
        });
        for (int sd = 0; sd < 2; ++sd) {     // ふた
            double y = sd == 0 ? y0_ : y0_ + h_;
            Vec3 n(0, sd == 0 ? -1 : 1, 0);
            for (int i = 0; i < 64; ++i) {
                double a0 = 2 * kPi * i / 64, a1 = 2 * kPi * (i + 1) / 64;
                Vec3 p[3] = {Vec3(0, y, 0), Vec3(std::cos(a0) * r_, y, std::sin(a0) * r_), Vec3(std::cos(a1) * r_, y, std::sin(a1) * r_)};
                Vec3 nn[3] = {n, n, n};
                double uv[6];
                for (int k = 0; k < 3; ++k) { uv[2 * k] = (p[k].x / r_ + 1) * 0.5; uv[2 * k + 1] = (p[k].z / r_ + 1) * 0.5; }
                if ((p[1] - p[0]).cross(p[2] - p[0]).dot(n) < 0) { std::swap(p[1], p[2]); std::swap(uv[2], uv[4]); std::swap(uv[3], uv[5]); }
                s.add(M, Mi, p, nn, uv, m_);
            }
        }
    }
private:
    double r_, y0_, h_; const Material* m_;
};
HittablePtr makeCylinder(double r, double h, const Material* m) { return std::make_shared<Cylinder>(r, h, m); }

// ================================================================ トーラス (Y 軸まわり)
// 外接球の範囲を細かく区切って符号の変わる所を探し、二分法で詰める (4 次方程式を安定に解く方法)
class Torus : public Hittable {
public:
    Torus(double R, double r, const Material* m) : R_(R), r_(r), m_(m) {}
    double f(const Vec3& p) const {
        double q = std::sqrt(p.x * p.x + p.z * p.z) - R_;
        return q * q + p.y * p.y - r_ * r_;
    }
    bool hit(const Ray& ray, double tmin, double tmax, Hit& h) const override {
        // 外接球 (半径 R+r) との交差で探す範囲を決める
        double B = R_ + r_;
        double a = ray.d.length2(), hb = ray.o.dot(ray.d), c = ray.o.length2() - B * B;
        double disc = hb * hb - a * c;
        if (disc <= 0) return false;
        double sq = std::sqrt(disc);
        double t0 = std::max(tmin, (-hb - sq) / a), t1 = std::min(tmax, (-hb + sq) / a);
        if (t0 >= t1) return false;
        const int N = 160;
        double dt = (t1 - t0) / N;
        double prevT = t0, prevF = f(ray.at(t0));
        for (int i = 1; i <= N; ++i) {
            double t = t0 + dt * i, fv = f(ray.at(t));
            if ((prevF > 0) != (fv > 0)) {
                double lo = prevT, hi = t, flo = prevF;
                for (int k = 0; k < 40; ++k) {
                    double mid = 0.5 * (lo + hi), fm = f(ray.at(mid));
                    if ((flo > 0) != (fm > 0)) hi = mid; else { lo = mid; flo = fm; }
                }
                double th = 0.5 * (lo + hi);
                if (th <= tmin || th >= tmax) return false;
                Vec3 p = ray.at(th);
                double d = std::sqrt(p.x * p.x + p.z * p.z);
                Vec3 n = Vec3(p.x - R_ * p.x / d, p.y, p.z - R_ * p.z / d).normalized();
                h.t = th; h.p = p;
                h.setFaceNormal(ray, n);
                h.u = (std::atan2(p.z, p.x) + kPi) / (2 * kPi);
                h.v = (std::atan2(p.y, d - R_) + kPi) / (2 * kPi);
                h.mat = m_;
                return true;
            }
            prevT = t; prevF = fv;
        }
        return false;
    }
    bool bounds(AABB& b) const override { double e = R_ + r_; b.lo = Vec3(-e, -r_, -e); b.hi = Vec3(e, r_, e); return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override {
        gridSurface(s, M, Mi, 96, 32, m_, [this](double u, double v, Vec3& p, Vec3& n) {
            double a = u * 2 * kPi - kPi, b = v * 2 * kPi - kPi;
            Vec3 c(std::cos(a) * R_, 0, std::sin(a) * R_);
            n = Vec3(std::cos(a) * std::cos(b), std::sin(b), std::sin(a) * std::cos(b));
            p = c + n * r_;
        });
    }
private:
    double R_, r_; const Material* m_;
};
HittablePtr makeTorus(double R, double r, const Material* m) { return std::make_shared<Torus>(R, r, m); }

// ================================================================ 変換 (位置・回転・拡大)
class Transformed : public Hittable {
public:
    Transformed(HittablePtr in, const Mat4& m) : in_(std::move(in)), m_(m), inv_(m.inverse()) {}
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override {
        Ray lr{inv_.point(r.o), inv_.dir(r.d)};
        if (!in_->hit(lr, tmin, tmax, h)) return false;
        h.p = m_.point(h.p);
        // 局所の法線 (向きは局所の光線に合わせてある) を、元の外向きに戻してから変換
        Vec3 nLocal = h.front ? h.n : -h.n;
        h.setFaceNormal(r, inv_.normalByInverse(nLocal).normalized());
        return true;
    }
    bool bounds(AABB& b) const override {
        AABB l;
        if (!in_->bounds(l)) return false;
        b = AABB();
        for (int i = 0; i < 8; ++i)
            b.grow(m_.point(Vec3(i & 1 ? l.hi.x : l.lo.x, i & 2 ? l.hi.y : l.lo.y, i & 4 ? l.hi.z : l.lo.z)));
        return true;
    }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override { in_->tessellate(s, M * m_, inv_ * Mi); }
private:
    HittablePtr in_; Mat4 m_, inv_;
};
HittablePtr makeTransformed(HittablePtr inner, const Mat4& m) { return std::make_shared<Transformed>(std::move(inner), m); }

// ================================================================ 三角形メッシュ
void TriangleMesh::build() {
    size_t n = triangleCount();
    std::vector<AABB> tb(n);
    std::vector<Vec3> tc(n);
    order_.resize(n);
    box_ = AABB();
    for (size_t t = 0; t < n; ++t) {
        AABB b;
        for (int k = 0; k < 3; ++k) b.grow(pos[idx[3 * t + k]]);
        b.lo = b.lo - Vec3(1e-7, 1e-7, 1e-7); b.hi = b.hi + Vec3(1e-7, 1e-7, 1e-7);
        tb[t] = b; tc[t] = b.center(); order_[t] = (uint32_t)t;
        box_.grow(b);
    }
    nodes_.clear();
    if (n) { nodes_.reserve(2 * n / 2 + 2); buildNode(tb, tc, 0, (int)n); }
}

int TriangleMesh::buildNode(std::vector<AABB>& tb, std::vector<Vec3>& tc, int begin, int end) {
    int id = (int)nodes_.size();
    nodes_.push_back(Node());
    AABB box, cb;
    for (int i = begin; i < end; ++i) { box.grow(tb[order_[i]]); cb.grow(tc[order_[i]]); }
    nodes_[id].box = box;
    if (end - begin <= 4) { nodes_[id].first = begin; nodes_[id].count = end - begin; return id; }
    Vec3 ext = cb.hi - cb.lo;
    int axis = (ext.x >= ext.y && ext.x >= ext.z) ? 0 : (ext.y >= ext.z ? 1 : 2);
    int mid = (begin + end) / 2;
    std::nth_element(order_.begin() + begin, order_.begin() + mid, order_.begin() + end,
                     [&](uint32_t a, uint32_t b) { return tc[a][axis] < tc[b][axis]; });
    int l = buildNode(tb, tc, begin, mid);
    int r = buildNode(tb, tc, mid, end);
    nodes_[id].left = l; nodes_[id].right = r;
    return id;
}

bool TriangleMesh::hitTri(uint32_t t, const Ray& r, double tmin, double& tbest, Hit& h) const {
    const Vec3& a = pos[idx[3 * t]]; const Vec3& b = pos[idx[3 * t + 1]]; const Vec3& c = pos[idx[3 * t + 2]];
    Vec3 e1 = b - a, e2 = c - a;
    Vec3 p = r.d.cross(e2);
    double det = e1.dot(p);
    if (std::fabs(det) < 1e-14) return false;
    double inv = 1.0 / det;
    Vec3 s = r.o - a;
    double u = s.dot(p) * inv;
    if (u < 0 || u > 1) return false;
    Vec3 q = s.cross(e1);
    double v = r.d.dot(q) * inv;
    if (v < 0 || u + v > 1) return false;
    double tt = e2.dot(q) * inv;
    if (tt < tmin || tt > tbest) return false;
    uint32_t i0 = idx[3 * t], i1 = idx[3 * t + 1], i2 = idx[3 * t + 2];
    double w0 = 1 - u - v;
    double hu = u, hv = v;
    if (!uv.empty()) {
        hu = uv[2 * i0] * w0 + uv[2 * i1] * u + uv[2 * i2] * v;
        hv = uv[2 * i0 + 1] * w0 + uv[2 * i1 + 1] * u + uv[2 * i2 + 1] * v;
    }
    if (mat && mat->hasAlpha()) {      // 切り抜き・半透明: 素通りする点なら当たらない
        uint64_t seed = (uint64_t)t * 0x9E3779B97F4A7C15ull;
        double key[4] = {r.o.x + r.o.y * 3.1 + r.o.z * 7.7, r.d.x, r.d.y, r.d.z};
        for (double k : key) { uint64_t b; std::memcpy(&b, &k, 8); seed = (seed ^ b) * 0x100000001B3ull; }
        if (mat->passThrough(hu, hv, seed)) return false;
    }
    tbest = tt;
    h.t = tt; h.p = r.at(tt);
    Vec3 gn = e1.cross(e2).normalized();
    Vec3 n = nrm.empty() ? gn : (nrm[i0] * w0 + nrm[i1] * u + nrm[i2] * v).normalized();
    if (n.length2() < 1e-20) n = gn;
    bool front = r.d.dot(n) < 0;
    if (mat && mat->hasNormalMap() && !uv.empty()) {   // 法線マップ: UV の向き (接線) から法線を曲げる
        double du1 = uv[2 * i1] - uv[2 * i0], dv1 = uv[2 * i1 + 1] - uv[2 * i0 + 1];
        double du2 = uv[2 * i2] - uv[2 * i0], dv2 = uv[2 * i2 + 1] - uv[2 * i0 + 1];
        double det2 = du1 * dv2 - du2 * dv1;
        if (std::fabs(det2) > 1e-14) {
            double ri = 1.0 / det2;
            Vec3 dpdu = (e1 * dv2 - e2 * dv1) * ri, dpdv = (e2 * du1 - e1 * du2) * ri;
            n = mat->perturbNormal(n, dpdu, dpdv, hu, hv);
        }
    }
    h.front = front;
    h.n = front ? n : -n;
    h.u = hu; h.v = hv;
    h.prim = t;
    h.mat = mat;
    return true;
}

bool TriangleMesh::hit(const Ray& r, double tmin, double tmax, Hit& h) const {
    if (nodes_.empty()) return false;
    Vec3 inv(1.0 / r.d.x, 1.0 / r.d.y, 1.0 / r.d.z);
    int stack[96]; int sp = 0; stack[sp++] = 0;
    bool any = false;
    double best = tmax;
    while (sp) {
        const Node& n = nodes_[stack[--sp]];
        if (!n.box.hit(r, inv, tmin, best)) continue;
        if (n.left < 0) {
            for (int i = 0; i < n.count; ++i) if (hitTri(order_[n.first + i], r, tmin, best, h)) any = true;
        } else if (sp < 94) {
            stack[sp++] = n.left; stack[sp++] = n.right;
        }
    }
    return any;
}

void TriangleMesh::tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const {
    for (size_t t = 0; t + 2 < idx.size(); t += 3) {
        Vec3 p[3], n[3]; double u[6] = {0, 0, 1, 0, 0, 1};
        for (int k = 0; k < 3; ++k) {
            uint32_t i = idx[t + k];
            p[k] = pos[i];
            if (!uv.empty()) { u[2 * k] = uv[2 * i]; u[2 * k + 1] = uv[2 * i + 1]; }
        }
        Vec3 g = (p[1] - p[0]).cross(p[2] - p[0]);
        for (int k = 0; k < 3; ++k) n[k] = nrm.empty() ? g : nrm[idx[t + k]];
        s.add(M, Mi, p, n, u, mat);
    }
}

/// 頂点法線を面の向きの平均で作る
static void smoothNormals(TriangleMesh& m) {
    m.nrm.assign(m.pos.size(), Vec3());
    for (size_t t = 0; t + 2 < m.idx.size(); t += 3) {
        const Vec3& a = m.pos[m.idx[t]]; const Vec3& b = m.pos[m.idx[t + 1]]; const Vec3& c = m.pos[m.idx[t + 2]];
        Vec3 f = (b - a).cross(c - a);
        for (int k = 0; k < 3; ++k) m.nrm[m.idx[t + k]] += f;
    }
    for (auto& n : m.nrm) { double l = n.length(); n = l > 0 ? n / l : Vec3(0, 1, 0); }
}

// 円錐 (中心原点・高さ方向 Y・底面付き)。Swift 版と同じく三角形で表す
std::shared_ptr<TriangleMesh> makeCone(double r, double h, const Material* mat) {
    auto m = std::make_shared<TriangleMesh>();
    const int nu = 96, nv = 12;
    auto grid = [&](int nu_, int nv_, const std::function<void(double, double, Vec3&, Vec3&)>& f) {
        uint32_t base = (uint32_t)m->pos.size();
        for (int i = 0; i <= nu_; ++i)
            for (int j = 0; j <= nv_; ++j) {
                Vec3 p, n; f((double)i / nu_, (double)j / nv_, p, n);
                m->pos.push_back(p); m->nrm.push_back(n.normalized());
                m->uv.push_back((double)i / nu_); m->uv.push_back(1 - (double)j / nv_);
            }
        uint32_t row = (uint32_t)nv_ + 1;
        for (uint32_t i = 0; i < (uint32_t)nu_; ++i)
            for (uint32_t j = 0; j < (uint32_t)nv_; ++j) {
                uint32_t a = base + i * row + j, b = a + row, c = b + 1, d = a + 1;
                for (auto tri : {std::array<uint32_t, 3>{a, b, c}, std::array<uint32_t, 3>{a, c, d}}) {
                    Vec3 face = (m->pos[tri[1]] - m->pos[tri[0]]).cross(m->pos[tri[2]] - m->pos[tri[0]]);
                    Vec3 avg = m->nrm[tri[0]] + m->nrm[tri[1]] + m->nrm[tri[2]];
                    if (face.dot(avg) < 0) std::swap(tri[1], tri[2]);
                    m->idx.insert(m->idx.end(), tri.begin(), tri.end());
                }
            }
    };
    grid(nu, nv, [&](double s, double t, Vec3& p, Vec3& n) {
        double th = s * 2 * kPi;
        p = Vec3((1 - t) * r * std::cos(th), -h / 2 + t * h, (1 - t) * r * std::sin(th));
        n = Vec3(std::cos(th) * h, r, std::sin(th) * h);
    });
    grid(nu, 1, [&](double s, double t, Vec3& p, Vec3& n) {
        double th = s * 2 * kPi;
        p = Vec3(t * r * std::cos(th), -h / 2, t * r * std::sin(th));
        n = Vec3(0, -1, 0);
    });
    m->mat = mat;
    m->build();
    return m;
}

// シェルピンスキーの四面体 (radius = 1 辺, 底面が y=0)
HittablePtr makeSierpinski(double e, int levels, const Material* mat) {
    auto m = std::make_shared<TriangleMesh>();
    double R = e / std::sqrt(3.0), H = e * std::sqrt(2.0 / 3.0);
    std::array<Vec3, 4> v0 = {Vec3(R, 0, 0), Vec3(-R / 2, 0, R * std::sqrt(3.0) / 2), Vec3(-R / 2, 0, -R * std::sqrt(3.0) / 2), Vec3(0, H, 0)};
    std::function<void(const std::array<Vec3, 4>&, int)> rec = [&](const std::array<Vec3, 4>& v, int lv) {
        if (lv == 0) {
            Vec3 c = (v[0] + v[1] + v[2] + v[3]) / 4;
            static const int F[4][3] = {{0, 1, 2}, {0, 1, 3}, {1, 2, 3}, {0, 2, 3}};
            for (auto& f : F) {
                Vec3 a = v[f[0]], b = v[f[1]], cc = v[f[2]];
                Vec3 n = (b - a).cross(cc - a);
                if (n.dot((a + b + cc) / 3 - c) < 0) std::swap(b, cc);
                uint32_t base = (uint32_t)m->pos.size();
                m->pos.push_back(a); m->pos.push_back(b); m->pos.push_back(cc);
                m->idx.push_back(base); m->idx.push_back(base + 1); m->idx.push_back(base + 2);
            }
            return;
        }
        for (int i = 0; i < 4; ++i) {
            std::array<Vec3, 4> s;
            for (int j = 0; j < 4; ++j) s[j] = i == j ? v[i] : (v[i] + v[j]) / 2;
            rec(s, lv - 1);
        }
    };
    rec(v0, std::max(0, std::min(levels, 5)));
    m->mat = mat;
    m->build();
    return m;
}

HittablePtr makeCubeFrame(double size, double bar, const Material* m) {
    double h = size / 2;
    std::vector<HittablePtr> parts;
    for (double sx : {-1.0, 1.0}) for (double sy : {-1.0, 1.0}) for (double sz : {-1.0, 1.0})
        parts.push_back(makeTransformed(makeSphere(bar * 1.3, m), translate(Vec3(sx * h, sy * h, sz * h))));
    for (double s1 : {-1.0, 1.0}) for (double s2 : {-1.0, 1.0}) {
        parts.push_back(makeBox(Vec3(-h, s1 * h - bar, s2 * h - bar), Vec3(h, s1 * h + bar, s2 * h + bar), m));
        parts.push_back(makeBox(Vec3(s1 * h - bar, -h, s2 * h - bar), Vec3(s1 * h + bar, h, s2 * h + bar), m));
        parts.push_back(makeBox(Vec3(s1 * h - bar, s2 * h - bar, -h), Vec3(s1 * h + bar, s2 * h + bar, h), m));
    }
    return std::make_shared<BVH>(parts);
}

// 穴あき立方体: 立方体 ∩ 大きな球 − 6 つの球
class HoledCube : public Hittable {
public:
    HoledCube(double size, double holeR, const Material* m) : half_(size / 2), bigR_(size * 0.8), holeR_(holeR), m_(m) {
        double d = half_ + holeR * 0.45;
        for (double s : {-1.0, 1.0}) { holes_.push_back(Vec3(s * d, 0, 0)); holes_.push_back(Vec3(0, s * d, 0)); holes_.push_back(Vec3(0, 0, s * d)); }
    }
    bool inside(const Vec3& p) const {
        if (std::fabs(p.x) > half_ || std::fabs(p.y) > half_ || std::fabs(p.z) > half_) return false;
        if (p.length2() > bigR_ * bigR_) return false;
        for (auto& c : holes_) if ((p - c).length2() < holeR_ * holeR_) return false;
        return true;
    }
    void sphereCands(const Ray& r, const Vec3& c, double rad, bool flip, std::vector<std::pair<double, Vec3>>& out) const {
        Vec3 oc = r.o - c;
        double a = r.d.length2(), hb = oc.dot(r.d), cc = oc.length2() - rad * rad, disc = hb * hb - a * cc;
        if (disc <= 0) return;
        double sq = std::sqrt(disc);
        for (double t : {(-hb - sq) / a, (-hb + sq) / a}) {
            Vec3 n = (r.at(t) - c).normalized();
            out.emplace_back(t, flip ? -n : n);
        }
    }
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override {
        std::vector<std::pair<double, Vec3>> c;
        for (int a = 0; a < 3; ++a) {
            if (std::fabs(r.d[a]) < 1e-12) continue;
            for (double s : {-1.0, 1.0}) { Vec3 n; n[a] = s; c.emplace_back((s * half_ - r.o[a]) / r.d[a], n); }
        }
        sphereCands(r, Vec3(), bigR_, false, c);
        for (auto& hc : holes_) sphereCands(r, hc, holeR_, true, c);
        std::sort(c.begin(), c.end(), [](const std::pair<double, Vec3>& a, const std::pair<double, Vec3>& b) { return a.first < b.first; });
        const double d = 1e-5;
        for (auto& cand : c) {
            double t = cand.first;
            if (!(t > tmin && t < tmax)) continue;
            if (inside(r.at(t - d)) != inside(r.at(t + d))) {
                Vec3 p = r.at(t);
                h.t = t; h.p = p;
                h.setFaceNormal(r, cand.second);
                h.u = 0.5 + std::atan2(p.z, p.x) / (2 * kPi);
                h.v = 0.5 - std::asin(std::max(-1.0, std::min(1.0, p.y / std::max(p.length(), 1e-9)))) / kPi;
                h.mat = m_;
                return true;
            }
        }
        return false;
    }
    bool bounds(AABB& b) const override { double e = half_ + 1e-4; b.lo = Vec3(-e, -e, -e); b.hi = Vec3(e, e, e); return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override {
        AABB b; bounds(b);
        implicitSurface(s, M, Mi, b, 56, m_, [this](const Vec3& p) { return inside(p); },
            [this](const Vec3& a, const Vec3& o, Vec3& p, Vec3& n) {     // 中の点 a から外の点 o へ光線を飛ばして境目を探す
                Ray r{a, o - a}; Hit h;
                if (hit(r, 0, 1.0 + 1e-9, h)) { p = h.p; n = h.front ? h.n : -h.n; n = -n; if (n.dot(o - a) < 0) n = -n; }
                else { p = (a + o) * 0.5; n = (o - a).normalized(); }
            }, sphereUV);
    }
private:
    double half_, bigR_, holeR_; const Material* m_; std::vector<Vec3> holes_;
};
HittablePtr makeHoledCube(double size, double holeR, const Material* m) { return std::make_shared<HoledCube>(size, holeR, m); }

HittablePtr makeGear(double R, double r, int teeth, const Material* m) {
    std::vector<HittablePtr> parts{makeTorus(R, r, m)};
    int n = std::max(6, teeth);
    double rim = R + r * 0.85, width = 2 * kPi * rim / n * 0.45;
    for (int k = 0; k < n; ++k) {
        double a = 2 * kPi * k / n;
        auto box = makeBox(Vec3(-r * 0.3, -r * 0.95, -width / 2), Vec3(r * 0.3, r * 0.95, width / 2), m);
        parts.push_back(makeTransformed(box, trsMatrix(Vec3(std::cos(a) * rim, 0, std::sin(a) * rim),
                                                       Vec3(0, -a * 180 / kPi, 0), Vec3(1, 1, 1))));
    }
    return std::make_shared<BVH>(parts);
}

// ================================================================ SDF (形の式) — Swift の SDFBuilder と同じ
using SDF = std::function<double(const Vec3&)>;

static Vec3 jv3(const Json& a, const Vec3& d) {
    if (!a.isArray() || a.size() < 3) return d;
    return Vec3(a[0].number(), a[1].number(), a[2].number());
}
static double smin(double a, double b, double k) {
    double h = std::max(k - std::fabs(a - b), 0.0) / k;
    return std::min(a, b) - h * h * k * 0.25;
}

static SDF compileSDF(const Json& n) {
    std::vector<SDF> kids;
    for (auto& c : n["children"].array()) kids.push_back(compileSDF(c));
    double k = n.num("k", 0);
    SDF empty = [](const Vec3&) { return 1e9; };
    std::string t = n.str("type");
    if (t == "sphere") { double r = n.num("radius", 1); return [r](const Vec3& p) { return p.length() - r; }; }
    if (t == "box" || t == "roundbox") {
        Vec3 half = jv3(n["size"], Vec3(2, 2, 2)) / 2;
        double rd = n.num("round", t == "roundbox" ? 0.1 : 0);
        Vec3 b = half - Vec3(rd, rd, rd);
        return [b, rd](const Vec3& p) {
            Vec3 q(std::fabs(p.x) - b.x, std::fabs(p.y) - b.y, std::fabs(p.z) - b.z);
            double out = Vec3(std::max(q.x, 0.0), std::max(q.y, 0.0), std::max(q.z, 0.0)).length();
            return out + std::min(std::max(q.x, std::max(q.y, q.z)), 0.0) - rd;
        };
    }
    if (t == "torus") {
        double R = n.num("radius", 1), r = n.num("innerRadius", 0.3);
        return [R, r](const Vec3& p) { return std::hypot(std::hypot(p.x, p.z) - R, p.y) - r; };
    }
    if (t == "cylinder") {
        double r = n.num("radius", 1), h = n.num("height", 2) / 2;
        return [r, h](const Vec3& p) {
            double dx = std::hypot(p.x, p.z) - r, dy = std::fabs(p.y) - h;
            return std::min(std::max(dx, dy), 0.0) + std::hypot(std::max(dx, 0.0), std::max(dy, 0.0));
        };
    }
    if (t == "plane") return [](const Vec3& p) { return p.y; };
    if (t == "union") {
        if (kids.empty()) return empty;
        return [kids](const Vec3& p) { double d = kInf; for (auto& f : kids) d = std::min(d, f(p)); return d; };
    }
    if (t == "intersect") {
        if (kids.empty()) return empty;
        return [kids](const Vec3& p) { double d = -kInf; for (auto& f : kids) d = std::max(d, f(p)); return d; };
    }
    if (t == "subtract") {
        if (kids.empty()) return empty;
        return [kids](const Vec3& p) { double d = kids[0](p); for (size_t i = 1; i < kids.size(); ++i) d = std::max(d, -kids[i](p)); return d; };
    }
    if (t == "smoothunion") {
        if (kids.empty()) return empty;
        double kk = std::max(k, 1e-6);
        return [kids, kk](const Vec3& p) { double d = kids[0](p); for (size_t i = 1; i < kids.size(); ++i) d = smin(d, kids[i](p), kk); return d; };
    }
    if (t == "smoothsubtract") {
        if (kids.empty()) return empty;
        double kk = std::max(k, 1e-6);
        return [kids, kk](const Vec3& p) { double d = kids[0](p); for (size_t i = 1; i < kids.size(); ++i) d = -smin(-d, kids[i](p), kk); return d; };
    }
    if (t == "twist") {
        if (kids.empty()) return empty;
        SDF f = kids[0];
        double dpu = k * kPi / 180;
        std::string ax = n.str("axis", "y");
        int axis = (ax == "x" || ax == "X") ? 0 : ((ax == "z" || ax == "Z") ? 2 : 1);
        return [f, dpu, axis](const Vec3& p) {
            double c = p[axis], cs = std::cos(dpu * c), sn = std::sin(dpu * c);
            if (axis == 0) return f(Vec3(p.x, cs * p.y - sn * p.z, sn * p.y + cs * p.z));
            if (axis == 1) return f(Vec3(cs * p.x - sn * p.z, p.y, sn * p.x + cs * p.z));
            return f(Vec3(cs * p.x - sn * p.y, sn * p.x + cs * p.y, p.z));
        };
    }
    if (t == "bend") {
        if (kids.empty()) return empty;
        SDF f = kids[0];
        double dpu = k * kPi / 180;
        return [f, dpu](const Vec3& p) {
            double cs = std::cos(dpu * p.x), sn = std::sin(dpu * p.x);
            return f(Vec3(cs * p.x - sn * p.y, sn * p.x + cs * p.y, p.z));
        };
    }
    if (t == "translate") {
        if (kids.empty()) return empty;
        SDF f = kids[0]; Vec3 off = jv3(n["position"], Vec3());
        return [f, off](const Vec3& p) { return f(p - off); };
    }
    if (t == "rotate") {
        if (kids.empty()) return empty;
        SDF f = kids[0]; Mat4 inv = trsMatrix(Vec3(), jv3(n["rotation"], Vec3()), Vec3(1, 1, 1)).inverse();
        return [f, inv](const Vec3& p) { return f(inv.point(p)); };
    }
    if (t == "scale") {
        if (kids.empty()) return empty;
        SDF f = kids[0]; double s = k == 0 ? 1 : k;
        return [f, s](const Vec3& p) { return f(p / s) * s; };
    }
    if (t == "shell") {
        if (kids.empty()) return empty;
        SDF f = kids[0];
        return [f, k](const Vec3& p) { return std::fabs(f(p)) - k; };
    }
    logMessage("⚠️ Unknown SDF node: " + t);
    return empty;
}

class SDFObject : public Hittable {
public:
    SDFObject(SDF f, const Vec3& half, double step, const Material* m)
        : f_(std::move(f)), half_(half), step_(std::max(0.05, std::min(step, 1.0))), m_(m) {}
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override {
        double t0 = -kInf, t1 = kInf;
        for (int i = 0; i < 3; ++i) {
            double d = r.d[i], o = r.o[i];
            if (std::fabs(d) < 1e-12) { if (o < -half_[i] || o > half_[i]) return false; continue; }
            double a = (-half_[i] - o) / d, b = (half_[i] - o) / d;
            if (a > b) std::swap(a, b);
            t0 = std::max(t0, a); t1 = std::min(t1, b);
        }
        if (t0 > t1) return false;
        double dl = r.d.length();
        double t = std::max(t0, tmin), tEnd = std::min(t1, tmax);
        for (int s = 0; t <= tEnd && s < 320; ++s) {
            Vec3 p = r.at(t);
            double d = f_(p);
            if (d < 2e-5) {
                const double e = 5e-4;
                Vec3 n(f_(p + Vec3(e, 0, 0)) - f_(p - Vec3(e, 0, 0)), f_(p + Vec3(0, e, 0)) - f_(p - Vec3(0, e, 0)),
                       f_(p + Vec3(0, 0, e)) - f_(p - Vec3(0, 0, e)));
                n = n.length() > 1e-12 ? n.normalized() : Vec3(0, 1, 0);
                h.t = t; h.p = p;
                h.setFaceNormal(r, n);
                h.u = 0.5 + std::atan2(p.z, p.x) / (2 * kPi);
                h.v = 0.5 - std::asin(std::max(-1.0, std::min(1.0, p.y / std::max(p.length(), 1e-9)))) / kPi;
                h.mat = m_;
                return true;
            }
            t += d * step_ / dl;
        }
        return false;
    }
    bool bounds(AABB& b) const override { b.lo = -half_; b.hi = half_; return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override {
        AABB b; bounds(b);
        implicitSurface(s, M, Mi, b, 96, m_, [this](const Vec3& p) { return f_(p) < 0; },
            [this](const Vec3& a, const Vec3& o, Vec3& p, Vec3& n) {     // 二分法で f = 0 の点を詰める
                Vec3 lo = a, hi = o;
                for (int i = 0; i < 24; ++i) { Vec3 m = (lo + hi) * 0.5; if (f_(m) < 0) lo = m; else hi = m; }
                p = (lo + hi) * 0.5;
                const double e = 5e-4;
                n = Vec3(f_(p + Vec3(e, 0, 0)) - f_(p - Vec3(e, 0, 0)), f_(p + Vec3(0, e, 0)) - f_(p - Vec3(0, e, 0)),
                         f_(p + Vec3(0, 0, e)) - f_(p - Vec3(0, 0, e)));
                n = n.length2() > 1e-24 ? n.normalized() : (o - a).normalized();
            }, sphereUV);
    }
private:
    SDF f_; Vec3 half_; double step_; const Material* m_;
};
HittablePtr makeSDF(const Json& node, const Vec3& half, double step, const Material* m) {
    return std::make_shared<SDFObject>(compileSDF(node), half, step, m);
}

// ================================================================ ボクセル (3D DDA) — Swift の VoxelGrid と同じ
class VoxelGrid : public Hittable {
public:
    int nx, ny, nz; double cell; Vec3 origin;
    std::vector<int16_t> cells;
    std::vector<const Material*> mats;
    int index(int x, int y, int z) const { return (y * nz + z) * nx + x; }
    bool hit(const Ray& r, double tmin, double tmax, Hit& h) const override {
        int dims[3] = {nx, ny, nz};
        Vec3 bmin = origin, bmax = origin + Vec3(nx, ny, nz) * cell;
        double t0 = tmin, t1 = tmax;
        int enterAxis = -1; double enterSign = 0;
        for (int i = 0; i < 3; ++i) {
            double d = r.d[i], o = r.o[i];
            if (std::fabs(d) < 1e-12) { if (o < bmin[i] || o > bmax[i]) return false; continue; }
            double a = (bmin[i] - o) / d, b = (bmax[i] - o) / d;
            if (a > b) std::swap(a, b);
            if (a > t0) { t0 = a; enterAxis = i; enterSign = d > 0 ? -1 : 1; }
            if (b < t1) t1 = b;
        }
        if (t0 > t1) return false;
        Vec3 p = r.at(t0);
        int idx[3], step[3] = {0, 0, 0};
        double tNext[3] = {kInf, kInf, kInf}, tDelta[3] = {kInf, kInf, kInf};
        for (int i = 0; i < 3; ++i) {
            int k = (int)std::floor((p[i] - origin[i]) / cell);
            idx[i] = std::max(0, std::min(dims[i] - 1, k));
            double d = r.d[i];
            if (std::fabs(d) > 1e-12) {
                step[i] = d > 0 ? 1 : -1;
                double boundary = origin[i] + (idx[i] + (d > 0 ? 1 : 0)) * cell;
                tNext[i] = (boundary - r.o[i]) / d;
                tDelta[i] = cell / std::fabs(d);
            }
        }
        double t = t0;
        int lastAxis = enterAxis; double lastSign = enterSign;
        for (int guard = 0; guard < 100000; ++guard) {
            int m = cells[index(idx[0], idx[1], idx[2])];
            if (m >= 0) {
                Vec3 n;
                if (lastAxis >= 0) n[lastAxis] = lastSign; else n = -r.d.normalized();
                Vec3 hp = r.at(t);
                int ax = lastAxis >= 0 ? lastAxis : 1, a1 = (ax + 1) % 3, a2 = (ax + 2) % 3;
                h.t = t; h.p = hp;
                h.u = std::fabs(std::fmod((hp[a1] - origin[a1]) / cell, 1.0));
                h.v = std::fabs(std::fmod((hp[a2] - origin[a2]) / cell, 1.0));
                h.setFaceNormal(r, n);
                h.mat = mats[(size_t)m];
                return true;
            }
            int axis = 0;
            if (tNext[1] < tNext[axis]) axis = 1;
            if (tNext[2] < tNext[axis]) axis = 2;
            t = tNext[axis];
            if (t > t1) return false;
            idx[axis] += step[axis];
            if (idx[axis] < 0 || idx[axis] >= dims[axis]) return false;
            tNext[axis] += tDelta[axis];
            lastAxis = axis; lastSign = -(double)step[axis];
        }
        return false;
    }
    bool bounds(AABB& b) const override { b.lo = origin; b.hi = origin + Vec3(nx, ny, nz) * cell; return true; }
    void tessellate(TriSink& s, const Mat4& M, const Mat4& Mi) const override {
        auto filled = [&](int x, int y, int z) {
            return x >= 0 && y >= 0 && z >= 0 && x < nx && y < ny && z < nz && cells[index(x, y, z)] >= 0;
        };
        for (int y = 0; y < ny; ++y) for (int z = 0; z < nz; ++z) for (int x = 0; x < nx; ++x) {
            int m = cells[index(x, y, z)];
            if (m < 0) continue;
            Vec3 lo = origin + Vec3(x, y, z) * cell, hi = lo + Vec3(cell, cell, cell);
            for (int ax = 0; ax < 3; ++ax) for (int sd = -1; sd <= 1; sd += 2) {
                int d[3] = {0, 0, 0}; d[ax] = sd;
                if (filled(x + d[0], y + d[1], z + d[2])) continue;      // 隣が埋まっている面は見えない
                int a1 = (ax + 1) % 3, a2 = (ax + 2) % 3;
                Vec3 n; n[ax] = sd;
                Vec3 q[4]; double uv[8] = {0, 0, 1, 0, 1, 1, 0, 1};
                for (int c = 0; c < 4; ++c) {
                    q[c][ax] = sd > 0 ? hi[ax] : lo[ax];
                    q[c][a1] = uv[2 * c] > 0.5 ? hi[a1] : lo[a1];
                    q[c][a2] = uv[2 * c + 1] > 0.5 ? hi[a2] : lo[a2];
                }
                int tri[2][3] = {{0, 1, 2}, {0, 2, 3}};
                for (auto& t : tri) {
                    Vec3 p[3] = {q[t[0]], q[t[1]], q[t[2]]}, nn[3] = {n, n, n};
                    double u2[6] = {uv[2 * t[0]], uv[2 * t[0] + 1], uv[2 * t[1]], uv[2 * t[1] + 1], uv[2 * t[2]], uv[2 * t[2] + 1]};
                    if ((p[1] - p[0]).cross(p[2] - p[0]).dot(n) < 0) { std::swap(p[1], p[2]); std::swap(u2[2], u2[4]); std::swap(u2[3], u2[5]); }
                    s.add(M, Mi, p, nn, u2, mats[(size_t)m]);
                }
            }
        }
    }
};

HittablePtr makeVoxel(const Json& cfg, const std::vector<const Material*>& palette,
                      const std::vector<std::string>& chars, const Material* fallback) {
    const Json& layers = cfg["layers"];
    int ny = (int)layers.size(), nz = 0, nx = 0;
    for (auto& l : layers.array()) {
        nz = std::max(nz, (int)l.size());
        for (auto& row : l.array()) nx = std::max(nx, (int)row.string().size());   // ASCII の文字を想定
    }
    if (ny == 0 || nz == 0 || nx == 0) return nullptr;
    auto g = std::make_shared<VoxelGrid>();
    g->nx = nx; g->ny = ny; g->nz = nz; g->cell = cfg.num("cellSize", 0.1);
    g->origin = Vec3(-nx, -ny, -nz) * g->cell / 2;
    g->cells.assign((size_t)nx * ny * nz, -1);
    g->mats.push_back(fallback);
    std::map<char, int16_t> lut;
    for (size_t i = 0; i < chars.size(); ++i)
        if (!chars[i].empty() && palette[i]) { lut[chars[i][0]] = (int16_t)g->mats.size(); g->mats.push_back(palette[i]); }
    int filled = 0;
    for (int y = 0; y < ny; ++y) {
        const Json& l = layers[(size_t)y];
        for (int z = 0; z < (int)l.size(); ++z) {
            const std::string& row = l[(size_t)z].string();
            for (int x = 0; x < (int)row.size(); ++x) {
                char ch = row[(size_t)x];
                if (ch == ' ' || ch == '.') continue;
                auto it = lut.find(ch);
                g->cells[(size_t)g->index(x, y, z)] = it != lut.end() ? it->second : 0;
                ++filled;
            }
        }
    }
    if (filled == 0) return nullptr;
    return g;
}

// ================================================================ OBJ / STL の読み込み
static bool readFile(const std::string& path, std::string& out) { return readFileBytes(path, out); }

static bool loadOBJ(const std::string& text, TriangleMesh& m) {
    std::vector<Vec3> P, N; std::vector<double> T;
    std::map<std::tuple<int, int, int>, uint32_t> remap;
    bool anyN = false, anyT = false;
    std::istringstream in(text);
    std::string line;
    auto fix = [](int i, size_t n) { return i < 0 ? (int)n + i : i - 1; };
    while (std::getline(in, line)) {
        std::istringstream ls(line);
        std::string tag; ls >> tag;
        if (tag == "v") { double x, y, z; ls >> x >> y >> z; P.emplace_back(x, y, z); }
        else if (tag == "vn") { double x, y, z; ls >> x >> y >> z; N.emplace_back(x, y, z); }
        else if (tag == "vt") { double u = 0, v = 0; ls >> u >> v; T.push_back(u); T.push_back(v); }
        else if (tag == "f") {
            std::vector<uint32_t> poly;
            std::string tok;
            while (ls >> tok) {
                int vi = 0, ti = 0, ni = 0;
                size_t s1 = tok.find('/');
                vi = std::atoi(tok.substr(0, s1).c_str());
                if (s1 != std::string::npos) {
                    size_t s2 = tok.find('/', s1 + 1);
                    std::string ts = tok.substr(s1 + 1, s2 == std::string::npos ? std::string::npos : s2 - s1 - 1);
                    if (!ts.empty()) ti = std::atoi(ts.c_str());
                    if (s2 != std::string::npos) ni = std::atoi(tok.substr(s2 + 1).c_str());
                }
                int a = fix(vi, P.size()), b = ti ? fix(ti, T.size() / 2) : -1, c = ni ? fix(ni, N.size()) : -1;
                if (a < 0 || a >= (int)P.size()) continue;
                auto key = std::make_tuple(a, b, c);
                auto it = remap.find(key);
                uint32_t id;
                if (it == remap.end()) {
                    id = (uint32_t)m.pos.size();
                    m.pos.push_back(P[(size_t)a]);
                    m.nrm.push_back(c >= 0 && c < (int)N.size() ? N[(size_t)c] : Vec3());
                    m.uv.push_back(b >= 0 ? T[2 * (size_t)b] : 0); m.uv.push_back(b >= 0 ? T[2 * (size_t)b + 1] : 0);
                    anyN |= c >= 0; anyT |= b >= 0;
                    remap[key] = id;
                } else id = it->second;
                poly.push_back(id);
            }
            for (size_t k = 1; k + 1 < poly.size(); ++k) { m.idx.push_back(poly[0]); m.idx.push_back(poly[k]); m.idx.push_back(poly[k + 1]); }
        }
    }
    if (!anyN) m.nrm.clear();
    if (!anyT) m.uv.clear();
    return !m.idx.empty();
}

static bool loadSTL(const std::string& data, TriangleMesh& m) {
    auto addTri = [&](const Vec3& a, const Vec3& b, const Vec3& c) {
        uint32_t base = (uint32_t)m.pos.size();
        m.pos.push_back(a); m.pos.push_back(b); m.pos.push_back(c);
        m.idx.push_back(base); m.idx.push_back(base + 1); m.idx.push_back(base + 2);
    };
    if (data.size() >= 84) {
        uint32_t n; std::memcpy(&n, data.data() + 80, 4);
        if (84 + (size_t)n * 50 == data.size()) {           // バイナリ STL
            for (uint32_t t = 0; t < n; ++t) {
                const char* p = data.data() + 84 + (size_t)t * 50 + 12;
                float v[9]; std::memcpy(v, p, 36);
                addTri(Vec3(v[0], v[1], v[2]), Vec3(v[3], v[4], v[5]), Vec3(v[6], v[7], v[8]));
            }
            return !m.idx.empty();
        }
    }
    std::istringstream in(data);                              // ASCII STL
    std::string tok; std::vector<Vec3> vs;
    while (in >> tok) {
        if (tok == "vertex") { double x, y, z; in >> x >> y >> z; vs.emplace_back(x, y, z);
            if (vs.size() == 3) { addTri(vs[0], vs[1], vs[2]); vs.clear(); } }
    }
    return !m.idx.empty();
}

std::shared_ptr<TriangleMesh> loadMeshFile(const std::string& path, bool smooth, double fit, bool anchorBottom,
                                           const Material* mat, std::string* error) {
    std::string data;
    if (!readFile(path, data)) { if (error) *error = "cannot read " + path; return nullptr; }
    auto m = std::make_shared<TriangleMesh>();
    std::string ext = path.size() > 4 ? path.substr(path.size() - 4) : "";
    for (auto& c : ext) c = (char)std::tolower((unsigned char)c);
    bool ok = ext == ".stl" ? loadSTL(data, *m) : (ext == ".obj" ? loadOBJ(data, *m) : false);
    if (!ok) { if (error) *error = "unsupported or empty mesh: " + path + " (.obj / .stl)"; return nullptr; }
    if (fit > 0) {                                              // 最大幅を fit にそろえて原点中心へ
        AABB b; for (auto& p : m->pos) b.grow(p);
        Vec3 ext3 = b.hi - b.lo;
        double s = fit / std::max(ext3.maxComp(), 1e-12);
        Vec3 c = b.center(); if (anchorBottom) c.y = b.lo.y;
        for (auto& p : m->pos) p = (p - c) * s;
    }
    if (m->nrm.empty() && smooth) smoothNormals(*m);
    m->mat = mat;
    m->build();
    return m;
}

}  // namespace rt
