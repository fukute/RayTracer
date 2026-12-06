// =====================================================================
// rt_math.h — ベクトル・行列・乱数 (RayTracer 共通コア / portable core)
// Swift 版 (Core/Math.swift) と同じ約束:
//   ・回転はオイラー角 [度]、行列 = T · Ry · Rx · Rz · S
//   ・右手系、Y が上
// =====================================================================
#pragma once
#include <cmath>
#include <cstdint>
#include <algorithm>
#include <limits>

namespace rt {

constexpr double kPi = 3.14159265358979323846;
constexpr double kInf = std::numeric_limits<double>::infinity();

struct Vec3 {
    double x = 0, y = 0, z = 0;
    Vec3() = default;
    constexpr Vec3(double a, double b, double c) : x(a), y(b), z(c) {}
    double operator[](int i) const { return i == 0 ? x : (i == 1 ? y : z); }
    double& operator[](int i) { return i == 0 ? x : (i == 1 ? y : z); }
    Vec3 operator-() const { return {-x, -y, -z}; }
    Vec3& operator+=(const Vec3& o) { x += o.x; y += o.y; z += o.z; return *this; }
    Vec3& operator*=(double s) { x *= s; y *= s; z *= s; return *this; }
    double dot(const Vec3& o) const { return x * o.x + y * o.y + z * o.z; }
    Vec3 cross(const Vec3& o) const { return {y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x}; }
    double length2() const { return dot(*this); }
    double length() const { return std::sqrt(length2()); }
    Vec3 normalized() const { double l = length(); return l > 0 ? Vec3(x / l, y / l, z / l) : *this; }
    double maxComp() const { return std::max(x, std::max(y, z)); }
    bool finite() const { return std::isfinite(x) && std::isfinite(y) && std::isfinite(z); }
};
inline Vec3 operator+(const Vec3& a, const Vec3& b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
inline Vec3 operator-(const Vec3& a, const Vec3& b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
inline Vec3 operator*(const Vec3& a, const Vec3& b) { return {a.x * b.x, a.y * b.y, a.z * b.z}; }
inline Vec3 operator*(const Vec3& a, double s) { return {a.x * s, a.y * s, a.z * s}; }
inline Vec3 operator*(double s, const Vec3& a) { return {a.x * s, a.y * s, a.z * s}; }
inline Vec3 operator/(const Vec3& a, double s) { return {a.x / s, a.y / s, a.z / s}; }
inline Vec3 operator/(const Vec3& a, const Vec3& b) { return {a.x / b.x, a.y / b.y, a.z / b.z}; }
inline Vec3 vmin(const Vec3& a, const Vec3& b) { return {std::min(a.x, b.x), std::min(a.y, b.y), std::min(a.z, b.z)}; }
inline Vec3 vmax(const Vec3& a, const Vec3& b) { return {std::max(a.x, b.x), std::max(a.y, b.y), std::max(a.z, b.z)}; }
inline Vec3 reflect(const Vec3& v, const Vec3& n) { return v - n * (2 * v.dot(n)); }
inline bool refract(const Vec3& uv, const Vec3& n, double eta, Vec3& out) {
    double cosT = std::min(-uv.dot(n), 1.0);
    Vec3 perp = (uv + n * cosT) * eta;
    double k = 1.0 - perp.length2();
    if (k < 0) return false;
    out = perp - n * std::sqrt(k);
    return true;
}

struct Ray {
    Vec3 o, d;
    Vec3 at(double t) const { return o + d * t; }
};

// 4x4 行列 (行優先 m[row][col])
struct Mat4 {
    double m[4][4] = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}};
    static Mat4 identity() { return Mat4(); }
    Mat4 operator*(const Mat4& b) const {
        Mat4 r;
        for (int i = 0; i < 4; ++i)
            for (int j = 0; j < 4; ++j) {
                double s = 0;
                for (int k = 0; k < 4; ++k) s += m[i][k] * b.m[k][j];
                r.m[i][j] = s;
            }
        return r;
    }
    Vec3 point(const Vec3& p) const {
        return {m[0][0] * p.x + m[0][1] * p.y + m[0][2] * p.z + m[0][3],
                m[1][0] * p.x + m[1][1] * p.y + m[1][2] * p.z + m[1][3],
                m[2][0] * p.x + m[2][1] * p.y + m[2][2] * p.z + m[2][3]};
    }
    Vec3 dir(const Vec3& d) const {
        return {m[0][0] * d.x + m[0][1] * d.y + m[0][2] * d.z,
                m[1][0] * d.x + m[1][1] * d.y + m[1][2] * d.z,
                m[2][0] * d.x + m[2][1] * d.y + m[2][2] * d.z};
    }
    // 法線用: (逆行列)の転置を掛ける = 逆行列の列で掛ける
    Vec3 normalByInverse(const Vec3& n) const {
        return {m[0][0] * n.x + m[1][0] * n.y + m[2][0] * n.z,
                m[0][1] * n.x + m[1][1] * n.y + m[2][1] * n.z,
                m[0][2] * n.x + m[1][2] * n.y + m[2][2] * n.z};
    }
    Mat4 inverse() const;   // rt_math.cpp 無しで済むよう、下で inline 定義
};

inline Mat4 Mat4::inverse() const {
    // 一般の 4x4 逆行列 (ガウス・ジョルダン)
    double a[4][8];
    for (int i = 0; i < 4; ++i)
        for (int j = 0; j < 8; ++j) a[i][j] = j < 4 ? m[i][j] : (j - 4 == i ? 1 : 0);
    for (int c = 0; c < 4; ++c) {
        int p = c;
        for (int r = c + 1; r < 4; ++r)
            if (std::fabs(a[r][c]) > std::fabs(a[p][c])) p = r;
        if (std::fabs(a[p][c]) < 1e-300) return Mat4();
        if (p != c)
            for (int j = 0; j < 8; ++j) std::swap(a[p][j], a[c][j]);
        double inv = 1.0 / a[c][c];
        for (int j = 0; j < 8; ++j) a[c][j] *= inv;
        for (int r = 0; r < 4; ++r)
            if (r != c) {
                double f = a[r][c];
                for (int j = 0; j < 8; ++j) a[r][j] -= f * a[c][j];
            }
    }
    Mat4 r;
    for (int i = 0; i < 4; ++i)
        for (int j = 0; j < 4; ++j) r.m[i][j] = a[i][j + 4];
    return r;
}

inline Mat4 translate(const Vec3& v) { Mat4 r; r.m[0][3] = v.x; r.m[1][3] = v.y; r.m[2][3] = v.z; return r; }
inline Mat4 scaleM(const Vec3& v) { Mat4 r; r.m[0][0] = v.x; r.m[1][1] = v.y; r.m[2][2] = v.z; return r; }
inline Mat4 rotX(double a) { Mat4 r; double c = std::cos(a), s = std::sin(a); r.m[1][1] = c; r.m[1][2] = -s; r.m[2][1] = s; r.m[2][2] = c; return r; }
inline Mat4 rotY(double a) { Mat4 r; double c = std::cos(a), s = std::sin(a); r.m[0][0] = c; r.m[0][2] = s; r.m[2][0] = -s; r.m[2][2] = c; return r; }
inline Mat4 rotZ(double a) { Mat4 r; double c = std::cos(a), s = std::sin(a); r.m[0][0] = c; r.m[0][1] = -s; r.m[1][0] = s; r.m[1][1] = c; return r; }

/// 位置・回転 [度]・拡大 → 行列 (T · Ry · Rx · Rz · S、Swift 版と同じ順番)
inline Mat4 trsMatrix(const Vec3& p, const Vec3& rDeg, const Vec3& s) {
    const double k = kPi / 180;
    return translate(p) * rotY(rDeg.y * k) * rotX(rDeg.x * k) * rotZ(rDeg.z * k) * scaleM(s);
}

// 速い乱数 (xoshiro256**)。スレッドごとに 1 つ持つ
struct Rng {
    uint64_t s[4];
    explicit Rng(uint64_t seed = 0x9E3779B97F4A7C15ull) {
        for (auto& v : s) { seed += 0x9E3779B97F4A7C15ull; uint64_t z = seed;
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull; z = (z ^ (z >> 27)) * 0x94D049BB133111EBull; v = z ^ (z >> 31); }
    }
    static uint64_t rotl(uint64_t x, int k) { return (x << k) | (x >> (64 - k)); }
    uint64_t next() {
        uint64_t r = rotl(s[1] * 5, 7) * 9, t = s[1] << 17;
        s[2] ^= s[0]; s[3] ^= s[1]; s[1] ^= s[2]; s[0] ^= s[3]; s[2] ^= t; s[3] = rotl(s[3], 45);
        return r;
    }
    double uniform() { return (next() >> 11) * (1.0 / 9007199254740992.0); }   // [0,1)
    double range(double a, double b) { return a + (b - a) * uniform(); }
    Vec3 inUnitSphere() {
        for (;;) { Vec3 p(range(-1, 1), range(-1, 1), range(-1, 1)); if (p.length2() < 1) return p; }
    }
    Vec3 unitVector() { return inUnitSphere().normalized(); }
    Vec3 inUnitDisk() {
        for (;;) { Vec3 p(range(-1, 1), range(-1, 1), 0); if (p.length2() < 1) return p; }
    }
};

}  // namespace rt
