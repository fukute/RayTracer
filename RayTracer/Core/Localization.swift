import Foundation

// =====================================================================
// Localization.swift — 画面の言語 (日本語 / English)
// ---------------------------------------------------------------------
// 【しくみ】
//   コードの中の日本語の文字列は loc("…") で囲んであります。
//   英語モードのときは、その日本語を「鍵」にして英訳の表 (LocalizationEnglish.swift) を引きます。
//     loc("保存しました: \(name)")   → 鍵は「保存しました: {0}」、{0} に name が入る
//   表に無い文字列は日本語のまま表示します (訳し漏れがあっても止まらない)。
//   enum の表示名 (rawValue) のように、文字列が変数で来るときは locd(…) を使います。
//
//   言語は「設定」(⌘,) やメイン画面のメニューで選び、アプリの再起動で切り替わります
//   (起動時に決めた言語で、一覧などの表示用の文字列を作るため)。
// =====================================================================

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, japanese = "ja", english = "en"
    var id: String { rawValue }

    /// 言語の名前 (どちらの言語でも、その言語自身の書き方で表示する)
    var displayName: String {
        switch self {
        case .system: return Loc.isEnglish ? "System default" : "システムの設定に合わせる"
        case .japanese: return "日本語"
        case .english: return "English"
        }
    }

    static let storageKey = "appLanguage"

    /// 保存されている設定
    static var saved: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "system") ?? .system
    }
}

enum Loc {
    /// 起動時に決めた言語 (英語なら true)。途中で設定を変えても、再起動までは変わらない
    static let isEnglish: Bool = {
        switch AppLanguage.saved {
        case .english: return true
        case .japanese: return false
        case .system:
            // macOS の言語の優先順位で、日本語より先に英語などが来ていれば英語
            for lang in Locale.preferredLanguages {
                if lang.hasPrefix("ja") { return false }
                if lang.hasPrefix("en") { return true }
            }
            return true
        }
    }()

    /// 英訳の表 (日本語の鍵 → 英語)
    static let english: [String: String] = {
        guard let data = LocalizationEnglish.json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            print("⚠️ English translation table could not be read")
            return [:]
        }
        return dict
    }()

    /// 鍵を今の言語の文にして、{0} {1} … に値を入れる
    static func translate(_ key: String, _ args: [String]) -> String {
        var s = isEnglish ? (english[key] ?? key) : key
        if args.isEmpty { return s }
        for (i, a) in args.enumerated() {
            s = s.replacingOccurrences(of: "{\(i)}", with: a)
        }
        return s
    }
}

/// 日本語の文字列リテラル (「\(値)」の埋め込みも可) を、今の言語の文字列にする
struct LocKey: ExpressibleByStringInterpolation {
    var key: String
    var args: [String] = []

    init(stringLiteral value: String) { key = value }
    init(stringInterpolation s: Interpolation) { key = s.key; args = s.args }

    struct Interpolation: StringInterpolationProtocol {
        var key = ""
        var args: [String] = []
        init(literalCapacity: Int, interpolationCount: Int) {}

        mutating func appendLiteral(_ literal: String) { key += literal }
        private mutating func add(_ s: String) { key += "{\(args.count)}"; args.append(s) }

        mutating func appendInterpolation<T>(_ value: T) { add(String(describing: value)) }
        mutating func appendInterpolation(_ value: String) { add(value) }
        mutating func appendInterpolation(_ value: Double, specifier: String) { add(String(format: specifier, value)) }
        mutating func appendInterpolation(_ value: Float, specifier: String) { add(String(format: specifier, value)) }
        mutating func appendInterpolation(_ value: Int, specifier: String) { add(String(format: specifier, value)) }
        mutating func appendInterpolation<F: FormatStyle>(_ value: F.FormatInput, format: F) where F.FormatOutput == String {
            add(format.format(value))
        }
    }
}

/// 文字列リテラルを今の言語に (例: loc("保存"), loc("\(n) 個"))
func loc(_ k: LocKey) -> String { Loc.translate(k.key, k.args) }

/// 変数で来る日本語 (enum の rawValue など) を今の言語に
func locd(_ s: String) -> String { Loc.translate(s, []) }

extension RawRepresentable where RawValue == String {
    /// enum の表示名 (rawValue の日本語を今の言語に)
    var localizedName: String { locd(rawValue) }
}
