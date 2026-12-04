import SwiftUI
import AppKit

// =====================================================================
// LanguageMenu.swift — 画面の言語の切り替え (日本語 / English)
// ---------------------------------------------------------------------
// 選んだ言語は UserDefaults に保存し、アプリの再起動で切り替わります。
// どちらの言語で表示中でも読めるよう、ここの文言は日本語と英語を並べて書いています。
// =====================================================================

enum LanguageSwitcher {
    /// 言語を保存して、再起動するか尋ねる
    @MainActor
    static func choose(_ lang: AppLanguage) {
        guard lang != AppLanguage.saved else { return }
        UserDefaults.standard.set(lang.rawValue, forKey: AppLanguage.storageKey)
        // macOS が用意するメニュー (終了・編集など) も、できるだけ同じ言語にする
        switch lang {
        case .system: UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .japanese: UserDefaults.standard.set(["ja"], forKey: "AppleLanguages")
        case .english: UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        }
        let a = NSAlert()
        a.messageText = "言語の設定を変更しました / Language changed"
        a.informativeText = "アプリを再起動すると切り替わります。\nRestart the app to apply the new language."
        a.addButton(withTitle: "今すぐ再起動 / Restart Now")
        a.addButton(withTitle: "あとで / Later")
        if a.runModal() == .alertFirstButtonReturn { relaunch() }
    }

    /// 同じアプリを新しく起動してから、今のアプリを終了する
    @MainActor
    static func relaunch() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

/// ツールバー・メニュー用の言語メニュー
struct LanguageMenu: View {
    @AppStorage(AppLanguage.storageKey) private var saved = AppLanguage.system.rawValue

    var body: some View {
        Menu {
            ForEach(AppLanguage.allCases) { lang in
                Button {
                    LanguageSwitcher.choose(lang)
                    saved = AppLanguage.saved.rawValue
                } label: {
                    if lang.rawValue == saved { Label(lang.displayName, systemImage: "checkmark") } else { Text(lang.displayName) }
                }
            }
        } label: {
            Label("言語 / Language", systemImage: "globe")
        }
        .help("画面の言語 / Display language")
    }
}

/// 設定ウィンドウ (⌘,)
struct LanguageSettingsView: View {
    @AppStorage(AppLanguage.storageKey) private var saved = AppLanguage.system.rawValue

    var body: some View {
        Form {
            Picker("言語 / Language", selection: Binding(
                get: { AppLanguage(rawValue: saved) ?? .system },
                set: { LanguageSwitcher.choose($0); saved = AppLanguage.saved.rawValue })) {
                ForEach(AppLanguage.allCases) { Text($0.displayName).tag($0) }
            }
            Text("変更はアプリの再起動後に反映されます。\nChanges take effect after restarting the app.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 420)
    }
}
