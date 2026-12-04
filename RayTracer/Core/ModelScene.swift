import Foundation

// =====================================================================
// ModelScene.swift  — 3D モデル単体を開いたときの「お試しシーン」
// ---------------------------------------------------------------------
// glTF / GLB / OBJ / STL ファイルを直接開くと、このシーンに置いて表示します。
//   ・格子の床 (映り込みあり)・太陽・空のグラデーション・カメラを自動で用意
//   ・モデルは最大幅 3 にそろえ、底面を床 (y=0) に置く
// シーン JSON の文字列を作り、いつもの SceneFile として読み込みます。
// =====================================================================
enum ModelScene {

    static let modelExtensions: Set<String> = ["gltf", "glb", "obj", "stl"]

    /// JSON の文字列として安全な形 ("…" 付き) にする
    private static func quoted(_ s: String) -> String {
        if let d = try? JSONSerialization.data(withJSONObject: [s]),
           let t = String(data: d, encoding: .utf8) {
            return String(t.dropFirst().dropLast())           // ["…"] の [ ] を外す
        }
        return "\"model\""
    }

    /// - Parameter modelFile: シーンの基準フォルダからの相対パス (または絶対パス)
    static func make(modelFile: String, name: String) -> SceneFile? {
        // カメラが 6 秒でモデルの周りを一周するキーフレーム (ターンテーブル)。0.25 秒ごと
        let r = (3.6 * 3.6 + 4.6 * 4.6).squareRoot(), a0 = atan2(3.6, 4.6)
        let orbitKeys = (0...24).map { i -> String in
            let a = a0 + 2 * Double.pi * Double(i) / 24
            return String(format: "{\"time\": %.3f, \"position\": [%.4f, 2.0, %.4f], \"target\": [0, 0.6, 0]}",
                          6.0 * Double(i) / 24, r * sin(a), r * cos(a))
        }.joined(separator: ", ")
        let json = """
        {
          "settings": { "width": 960, "height": 540, "samplesPerPixel": 64, "maxDepth": 8,
                        "gamma": 2.2, "toneMapping": "none" },
          "camera": { "position": [3.6, 2.0, 4.6], "target": [0, 0.6, 0], "up": [0, 1, 0],
                      "fov": 40, "aperture": 0.0,
                      "animation": { "interpolation": "linear", "keyframes": [\(orbitKeys)] } },
          "animation": { "duration": 6, "fps": 24, "startTime": 0, "endTime": 6, "outputFormat": "mp4" },
          "lights": [
            { "type": "ambient", "color": [0.55, 0.65, 0.9], "intensity": 0.3, "castShadows": false },
            { "type": "directional", "direction": [-0.5, -1.0, -0.6], "color": [1.0, 0.97, 0.92],
              "intensity": 1.0, "radius": 0.05, "castShadows": true }
          ],
          "materials": {
            "floor": { "type": "phong",
                       "checkerboard": { "colorA": [0.62, 0.64, 0.68], "colorB": [0.62, 0.64, 0.68], "scale": 2.0,
                                         "gridColor": [0.02, 0.02, 0.02], "lineWidth": 0.02 },
                       "specular": [0.3, 0.3, 0.3], "shininess": 64, "reflectivity": 0.2 },
            "model": { "type": "phong", "albedo": [0.55, 0.55, 0.58], "specular": [0.4, 0.4, 0.4],
                       "shininess": 48, "reflectivity": 0.05 }
          },
          "objects": [
            { "type": "plane", "name": "床", "material": "floor", "normal": [0, 1, 0], "visible": true,
              "transform": { "position": [0, 0, 0], "rotation": [0, 0, 0], "scale": [1, 1, 1] } },
            { "type": "mesh", "name": \(quoted(name)), "material": "model", "visible": true,
              "mesh": { "file": \(quoted(modelFile)), "fit": 3.0, "anchor": "bottom",
                        "useFileLights": true, "useFileCamera": true },
              "transform": { "position": [0, 0, 0], "rotation": [0, 0, 0], "scale": [1, 1, 1] } }
          ],
          "skybox": { "type": "gradient", "topColor": [0.27, 0.53, 1.0], "bottomColor": [0.88, 0.92, 1.0],
                      "intensity": 1.0, "lightScale": 0.5, "fogDensity": 0.01 }
        }
        """
        do {
            return try JSONDecoder().decode(SceneFile.self, from: Data(json.utf8))
        } catch {
            print(loc("⚠️ モデル用シーンを作れません: \(error)"))
            return nil
        }
    }
}
