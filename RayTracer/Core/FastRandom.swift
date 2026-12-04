import Foundation

// =====================================================================
// FastRandom.swift  — スレッドごとの高速な乱数
// ---------------------------------------------------------------------
// 【学習ポイント】並列処理と乱数
//   Swift 標準の Double.random は安全だがやや遅く、レイトレーシングでは
//   1ピクセルあたり何十回も呼ぶので、全体の足を引っ張ります。
//   ここでは xorshift64* という軽量な乱数を使い、状態は「スレッドごと」に
//   持たせます (pthread のスレッドローカル領域)。
//     ・スレッドごとに状態が別 → ロックが要らず、コア数に比例して速くなる
//     ・各スレッドの初期値は OS の乱数で決める → スレッド間で同じ列にならない
// =====================================================================
enum Rand {
    private static let key: pthread_key_t = {
        var k = pthread_key_t()
        pthread_key_create(&k, nil)        // 状態は 8 バイトなので、終了時の解放は省略
        return k
    }()

    @inline(__always)
    private static func state() -> UnsafeMutablePointer<UInt64> {
        if let p = pthread_getspecific(key) {
            return p.assumingMemoryBound(to: UInt64.self)
        }
        let p = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        p.pointee = UInt64.random(in: 1...UInt64.max)      // このスレッド専用の種
        pthread_setspecific(key, p)
        return p
    }

    /// 0 以上 1 未満の乱数
    @inline(__always)
    static func double() -> Double {
        let s = state()
        var x = s.pointee
        x ^= x >> 12; x ^= x << 25; x ^= x >> 27          // xorshift
        s.pointee = x
        let r = x &* 2685821657736338717                    // 上位ビットの質を上げる掛け算
        return Double(r >> 11) * (1.0 / 9007199254740992.0) // 53bit → [0,1)
    }

    @inline(__always)
    static func double(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + (range.upperBound - range.lowerBound) * double()
    }
}
