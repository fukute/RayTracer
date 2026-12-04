import Foundation
import simd

// =====================================================================
// Denoiser.swift  — ノイズ除去 (エッジを保つ À-Trous ウェーブレット・フィルタ)
// ---------------------------------------------------------------------
// 【学習ポイント】サンプル数を減らしてもきれいに見せる仕組み
//   パストレーシングの画像のざらつき (ノイズ) は、周りの画素と平均すれば減ります。
//   ただ単純にぼかすと、物体の輪郭や模様までぼやけてしまいます。そこで
//     ・面の向き (法線) が違う画素      → 別の面なので混ぜない
//     ・カメラからの距離が大きく違う画素 → 前後で別の物なので混ぜない
//     ・明るさの差が「ノイズの大きさ」より大きい画素 → 本物の模様なので混ぜない
//   という重みを付けて平均します (エッジ停止関数)。
//
//   さらに「地の色 (アルベド)」で割ってから平均し、最後に掛け戻します (デモジュレーション)。
//   テクスチャの模様はぼかさず、光の当たり方 (照明) のノイズだけを取り除けます。
//
//   À-Trous ("穴あき" の意味) は、5×5 の小さなフィルタを、間隔を 1, 2, 4, 8, 16 画素と
//   広げながら 5 回かけます。少ない計算で広い範囲 (約 65 画素) を平均できます。
//   (SVGF: Schied et al. 2017 / Dammertz et al. 2010 を簡略化したもの)
// =====================================================================

/// ノイズ除去に使う「補助情報」(最初に当たった面の情報)
struct DenoiseAux {
    var albedo: [SIMD3<Float>]      // 地の色
    var normal: [SIMD3<Float>]      // 面の向き
    var depth: [Float]              // カメラからの距離 (当たらなければ ∞)
}

enum Denoiser {

    /// - Parameters:
    ///   - color: 画素の色 (リニア、トーンマップ前)
    ///   - variance: 画素の明るさの分散 (平均値の分散)。nil なら周囲 3×3 から推定する
    static func denoise(color: [SIMD3<Float>], aux: DenoiseAux, variance: [Float]?,
                        width W: Int, height H: Int, iterations: Int = 5) -> [SIMD3<Float>] {
        let n = W * H
        guard color.count == n, aux.albedo.count == n, aux.normal.count == n, aux.depth.count == n, n > 0 else { return color }

        func lum(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
        let eps: Float = 0.02

        // 1) 地の色で割る (テクスチャの模様を守る)
        var cur = [SIMD3<Float>](repeating: .zero, count: n)
        for i in 0..<n { cur[i] = color[i] / simd_max(aux.albedo[i], SIMD3(repeating: eps)) }

        // 2) 分散 (ノイズの大きさ)。与えられなければ周囲 3×3 のばらつきで代用
        var vari = [Float](repeating: 0, count: n)
        if let v = variance, v.count == n {
            for i in 0..<n {
                let a = max(lum(simd_max(aux.albedo[i], SIMD3(repeating: eps))), eps)
                vari[i] = v[i] / (a * a)
            }
        } else {
            for y in 0..<H { for x in 0..<W {
                var s: Float = 0, s2: Float = 0, k: Float = 0
                for dy in -1...1 { for dx in -1...1 {
                    let xx = x + dx, yy = y + dy
                    guard xx >= 0, yy >= 0, xx < W, yy < H else { continue }
                    let l = lum(cur[yy * W + xx]); s += l; s2 += l * l; k += 1
                }}
                vari[y * W + x] = max(0, s2 / k - (s / k) * (s / k))
            }}
        }

        let kernel: [Float] = [1.0 / 16, 1.0 / 4, 3.0 / 8, 1.0 / 4, 1.0 / 16]
        var next = cur
        var nextVar = vari
        for it in 0..<iterations {
            let step = 1 << it
            cur.withUnsafeBufferPointer { cIn in
            vari.withUnsafeBufferPointer { vIn in
            next.withUnsafeMutableBufferPointer { cOut in
            nextVar.withUnsafeMutableBufferPointer { vOut in
                DispatchQueue.concurrentPerform(iterations: H) { y in
                    for x in 0..<W {
                        let p = y * W + x
                        let zp = aux.depth[p]
                        guard zp.isFinite else { cOut[p] = cIn[p]; vOut[p] = vIn[p]; continue }   // 空はそのまま
                        let np = aux.normal[p]
                        let lp = lum(cIn[p])
                        let sigmaL = 4 * vIn[p].squareRoot() + 1e-4
                        var sumW: Float = 0, sumV: Float = 0
                        var sumC = SIMD3<Float>(0, 0, 0)
                        for dy in -2...2 {
                            let yy = y + dy * step
                            guard yy >= 0, yy < H else { continue }
                            for dx in -2...2 {
                                let xx = x + dx * step
                                guard xx >= 0, xx < W else { continue }
                                let q = yy * W + xx
                                let zq = aux.depth[q]
                                guard zq.isFinite else { continue }
                                let h = kernel[dx + 2] * kernel[dy + 2]
                                let wn = pow(max(0, simd_dot(np, aux.normal[q])), 64)                // 面の向き
                                let wz = exp(-abs(zp - zq) / (0.02 * zp * Float(step) + 1e-4))       // 距離
                                let wl = exp(-abs(lp - lum(cIn[q])) / sigmaL)                         // 明るさ
                                let w = h * wn * wz * wl
                                sumW += w
                                sumC += cIn[q] * w
                                sumV += w * w * vIn[q]
                            }
                        }
                        if sumW > 1e-8 {
                            cOut[p] = sumC / sumW
                            vOut[p] = sumV / (sumW * sumW)
                        } else {
                            cOut[p] = cIn[p]; vOut[p] = vIn[p]
                        }
                    }
                }
            }}}}
            swap(&cur, &next)
            swap(&vari, &nextVar)
        }

        // 3) 地の色を掛け戻す。空 (当たらなかった画素) は元の色のまま
        var out = [SIMD3<Float>](repeating: .zero, count: n)
        for i in 0..<n {
            out[i] = aux.depth[i].isFinite ? cur[i] * simd_max(aux.albedo[i], SIMD3(repeating: eps)) : color[i]
        }
        return out
    }
}

// MARK: - 適応サンプリング (収束した画素は早めに打ち切る)
// 【学習ポイント】
//   画素ごとに「明るさの合計」と「明るさの 2 乗の合計」を記録すると、平均と分散が分かります。
//   平均の誤差 (標準誤差) = √(分散 / サンプル数)。これが平均に比べて十分小さくなった画素は、
//   それ以上サンプルを足しても見た目が変わらないので、計算を打ち切ります。
//   空や単色の壁はすぐ収束し、ガラスや影のふちなど難しい所にだけ計算を集中できます。
final class AdaptiveSampler {
    let width: Int, height: Int
    /// 打ち切りの目安 (相対誤差)。小さいほど丁寧
    var threshold: Float = 0.012
    /// これだけ撮るまでは打ち切らない
    var minSamples = 16
    private(set) var lumSum: [Float]
    private(set) var lumSq: [Float]
    private(set) var count: [Int32]
    private(set) var active: [Bool]
    private(set) var activeCount: Int

    init(width: Int, height: Int) {
        self.width = width; self.height = height
        let n = width * height
        lumSum = [Float](repeating: 0, count: n)
        lumSq = [Float](repeating: 0, count: n)
        count = [Int32](repeating: 0, count: n)
        active = [Bool](repeating: true, count: n)
        activeCount = n
    }

    static func luminance(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    /// 外部 (GPU) で集計した値をまとめて設定する
    func load(lumSum s: [Float], lumSq q: [Float], count c: [Int32]) {
        lumSum = s; lumSq = q; count = c
    }

    /// 画素の分散 (平均値の分散 = サンプルの分散 / 数)
    func varianceOfMean(_ i: Int) -> Float {
        let n = Float(max(count[i], 1))
        let m = lumSum[i] / n
        return max(0, lumSq[i] / n - m * m) / n
    }

    var variances: [Float] { (0..<(width * height)).map { varianceOfMean($0) } }

    /// 収束判定をやり直す。戻り値: まだ計算が必要な画素数
    @discardableResult
    func updateActive() -> Int {
        var remaining = 0
        for i in 0..<(width * height) {
            if !active[i] { continue }
            let n = Int(count[i])
            if n < minSamples { remaining += 1; continue }
            let mean = lumSum[i] / Float(n)
            let se = varianceOfMean(i).squareRoot()
            // 暗い所は誤差が目立ちにくいので、分母に少し足しておく
            if se / (mean + 0.05) < threshold { active[i] = false } else { remaining += 1 }
        }
        activeCount = remaining
        return remaining
    }
}
