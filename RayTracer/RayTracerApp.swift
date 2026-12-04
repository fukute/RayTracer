import SwiftUI

@main
struct RayTracerApp: App {
    /// レンダリング側の状態 (メイン画面とエディタで共有)
    @StateObject private var renderVM = RenderViewModel()
    /// エディタ側のシーン編集状態
    @StateObject private var editor = EditorState()
    /// glTF エディタの状態
    @StateObject private var gltfEditor = GLTFEditorState()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup {
            ContentView(vm: renderVM)
                .environmentObject(editor)
                .frame(minWidth: 1200, minHeight: 800)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        // 別ウィンドウ: シーンエディタ (3面図 + 立体図 + タイムライン)
        Window("シーンエディタ", id: "editor") {
            EditorWindow(state: editor, renderVM: renderVM)
        }
        // 別ウィンドウ: glTF エディタ (glTF / GLB の配置・材質を編集して保存)
        Window("glTF エディタ", id: "gltf-editor") {
            GLTFEditorWindow(state: gltfEditor, renderVM: renderVM)
        }
        .commands {
            CommandMenu("エディタ") {
                Button("シーンエディタを開く") { openWindow(id: "editor") }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Button("glTF エディタを開く") { openWindow(id: "gltf-editor") }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .newItem) {
                Button("シーンを開く...") {
                    NotificationCenter.default.post(name: .openScene, object: nil)
                }
                .keyboardShortcut("o")
            }
        }
    }
}

extension Notification.Name {
    static let openScene = Notification.Name("openScene")
    static let renderFrame = Notification.Name("renderFrame")
    static let exportAnimation = Notification.Name("exportAnimation")
}
