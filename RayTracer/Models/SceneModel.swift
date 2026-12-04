import Foundation
import simd

// MARK: - Scene JSON Model

struct SceneFile: Codable {
    var settings: RenderSettings
    var camera: CameraConfig
    var lights: [LightConfig]
    var materials: [String: MaterialConfig]
    var objects: [ObjectConfig]
    var animation: AnimationConfig?
    var skybox: SkyboxConfig?
}

// MARK: - Render Settings
struct RenderSettings: Codable {
    var width: Int
    var height: Int
    var samplesPerPixel: Int
    var maxDepth: Int
    var gamma: Double
    var toneMapping: String   // "none", "reinhard", "aces"

    init() {
        width = 800; height = 600
        samplesPerPixel = 64; maxDepth = 50
        gamma = 2.2; toneMapping = "aces"
    }
}

// MARK: - Camera
struct CameraConfig: Codable {
    var position: [Double]
    var target: [Double]
    var up: [Double]
    var fov: Double
    var aperture: Double
    var focusDistance: Double?
    var animation: CameraAnimConfig?

    var posVec: Vec3 { Vec3(position[0], position[1], position[2]) }
    var targetVec: Vec3 { Vec3(target[0], target[1], target[2]) }
    var upVec: Vec3 { Vec3(up[0], up[1], up[2]) }
}

struct CameraAnimConfig: Codable {
    var keyframes: [CameraKeyframe]
    var interpolation: String   // "linear", "bezier", "catmullrom"
}

struct CameraKeyframe: Codable {
    var time: Double
    var position: [Double]
    var target: [Double]
    var up: [Double]? = nil     // カメラの「上」の向き (傾き)。省略時は camera.up。宙返りする動きで使う
}

// MARK: - Light
struct LightConfig: Codable {
    var type: String         // "point", "directional", "area", "spot", "ambient"
    var position: [Double]?
    var direction: [Double]?
    var color: [Double]
    var intensity: Double
    var radius: Double?      // For area lights / soft shadows
    var spotAngle: Double?
    var spotFalloff: Double?
    var castShadows: Bool?
    var animation: LightAnimConfig?

    var colorVec: Vec3 { Vec3(color[0], color[1], color[2]) }
    var posVec: Vec3? { position.map { Vec3($0[0], $0[1], $0[2]) } }
    var dirVec: Vec3? { direction.map { Vec3($0[0], $0[1], $0[2]) } }
}

struct LightAnimConfig: Codable {
    var keyframes: [LightKeyframe]
}
struct LightKeyframe: Codable {
    var time: Double
    var position: [Double]?
    var intensity: Double?
    var color: [Double]?
}

// MARK: - Material
struct MaterialConfig: Codable {
    var type: String            // "diffuse","metal","glass","emissive","phong","pbr"
    var albedo: [Double]?       // Base color [r,g,b]
    var emission: [Double]?     // Emission color [r,g,b]
    var emissionStrength: Double?
    var roughness: Double?
    var metallic: Double?
    var fuzz: Double?           // Metal fuzz
    var ior: Double?            // Index of refraction (glass)
    var transparency: Double?   // 0=opaque, 1=fully transparent
    var texture: TextureConfig?
    var normalMap: TextureConfig?
    var roughnessMap: TextureConfig?
    var specular: [Double]?     // Phong specular color
    var shininess: Double?      // Phong shininess
    var reflectivity: Double?   // Mirror reflectivity 0-1
    var checkerboard: CheckerboardConfig?

    var albedoVec: Vec3 { albedo.map { Vec3($0[0], $0[1], $0[2]) } ?? .white }
    var emissionVec: Vec3 { emission.map { Vec3($0[0], $0[1], $0[2]) } ?? .black }
    var specularVec: Vec3 { specular.map { Vec3($0[0], $0[1], $0[2]) } ?? Vec3(0.5,0.5,0.5) }
}

struct TextureConfig: Codable {
    var file: String
    var uvScale: [Double]?
    var uvOffset: [Double]?
    var wrapMode: String?    // "repeat","clamp","mirror"
    var filter: String?      // "linear","nearest"
}

struct CheckerboardConfig: Codable {
    var colorA: [Double]
    var colorB: [Double]
    var scale: Double
    var gridColor: [Double]?    // 指定すると「格子線の床」になる (地の色 = colorA)
    var lineWidth: Double?      // 格子線の太さ (既定 0.04)。間隔は 1/scale
}

// MARK: - Object
struct ObjectConfig: Codable {
    var type: String        // "sphere","box","plane","mesh","cylinder","cone","torus"
    var name: String?
    var material: String    // References key in materials dict
    var transform: TransformConfig?
    var visible: Bool?

    // Geometry parameters
    var radius: Double?
    var size: [Double]?         // box: [w,h,d]
    var normal: [Double]?       // plane normal
    var height: Double?
    var innerRadius: Double?    // torus inner radius
    var mesh: MeshConfig?

    var animation: ObjectAnimConfig?
    var levels: Int?            // sierpinski: 再帰の深さ / gear: 歯の数
    var sdf: SDFNode?           // type "sdf": 形の式 (木構造)
    var bounds: [Double]?       // type "sdf": 描画範囲の半サイズ [x,y,z] (既定 [2,2,2])
    var stepScale: Double?      // type "sdf": レイマーチの刻み係数 (小さいほど正確で遅い。既定 0.7)
    var voxels: VoxelConfig?    // type "voxel": ボクセルモデル
}

struct TransformConfig: Codable {
    var position: [Double]?
    var rotation: [Double]?
    var scale: [Double]?

    var posVec: Vec3 { position.map { Vec3($0[0], $0[1], $0[2]) } ?? .zero }
    var rotVec: Vec3 { rotation.map { Vec3($0[0], $0[1], $0[2]) } ?? .zero }
    var scaVec: Vec3 { scale.map { Vec3($0[0], $0[1], $0[2]) } ?? Vec3(1,1,1) }
}

// ---------------------------------------------------------------------
// SDF (符号付き距離関数) の式を表す木。type ごとに使う項目が違います。
//   図形   : sphere(radius) / box(size, round) / roundbox / torus(radius, innerRadius)
//            / cylinder(radius, height) / plane (y=0 より下が内側)
//   合成   : union / intersect / subtract(最初の子から残りを引く) / smoothunion(k=なめらかさ)
//            / smoothsubtract(k)
//   変形   : twist(k=1単位あたりの角度[度], axis) / bend(k=角度/単位)
//            / translate(position) / rotate(rotation[度]) / scale(k=倍率) / shell(k=厚み)
//   子は children に入れる (変形は子が1つ、合成は2つ以上)。
// ---------------------------------------------------------------------
struct SDFNode: Codable {
    var type: String
    var radius: Double?
    var size: [Double]?
    var innerRadius: Double?
    var height: Double?
    var k: Double?
    var axis: String?          // twist の軸 "x" / "y" / "z" (既定 y)
    var round: Double?
    var position: [Double]?
    var rotation: [Double]?
    var children: [SDFNode]?
}

// ---------------------------------------------------------------------
// ボクセルモデル。layers[y][z][x] の文字で 1マスずつ指定する。
//   layers[0] が一番下の層。各層の最初の行が奥 (-Z)、各行の最初の文字が左 (-X)。
//   ' ' と '.' は空。それ以外の文字は palette で材質名に対応づける
//   (palette に無い文字は、オブジェクト自身の material を使う)。
// ---------------------------------------------------------------------
struct VoxelConfig: Codable {
    var cellSize: Double
    var palette: [String: String]?
    var layers: [[String]]
}

struct MeshConfig: Codable {
    var file: String       // .obj / .stl file path (JSON からの相対パス)
    var smooth: Bool?      // 法線が無いとき頂点法線を計算してなめらかに見せる (既定 true)
    var fit: Double?       // 指定すると、モデルを最大幅=fit に拡大縮小して原点中心に置く
    var anchor: String?    // "center" (既定: 中心を原点) / "bottom" (底面を y=0、床に置くとき)
    var maxTextureSize: Int?      // glTF: テクスチャの最大辺 (既定 2048。大きい画像は縮小して省メモリ)
    var useFileMaterials: Bool?   // glTF: ファイルの材質を使う (既定 true)。false ならオブジェクトの material
    var hideNodes: [String]?      // glTF: 名前にこの文字を含むノード (と子) を読み込まない (背景の板など)
    var useFileLights: Bool?      // glTF: ファイル内の光源を使う (環境光以外のシーンの光源と置き換える)
    var useFileCamera: Bool?      // glTF: ファイル内のカメラをシーンのカメラにする
    var playAnimation: Bool?      // glTF: ファイル内のアニメーションを再生する (既定 true)
    var animationIndex: Int?      // glTF: 再生するアニメーションの番号 (既定 0)
    var animationSpeed: Double?   // glTF: 再生の速さ (既定 1)
    var loop: Bool?               // glTF: 最後まで行ったら繰り返す (既定 true)
}

struct ObjectAnimConfig: Codable {
    var keyframes: [ObjectKeyframe]
    var interpolation: String?
}
struct ObjectKeyframe: Codable {
    var time: Double
    var position: [Double]?
    var rotation: [Double]?
    var scale: [Double]?
}

// MARK: - Animation
struct AnimationConfig: Codable {
    var duration: Double       // seconds
    var fps: Double
    var startTime: Double?
    var endTime: Double?
    var outputFormat: String?  // "png_sequence","mp4","gif"
    var outputPath: String?
}

// MARK: - Skybox
struct SkyboxConfig: Codable {
    var type: String           // "color","gradient","hdri","procedural"
    var topColor: [Double]?
    var bottomColor: [Double]?
    var file: String?
    var intensity: Double?
    /// 間接光 (物体に当たって跳ね返る光) として使うときの強さの倍率。
    /// 背景として見える明るさ(intensity)とは別に、周囲光だけ弱めたいときに使う (既定 1)。
    var lightScale: Double?
    /// 距離フォグの濃さ (0=なし)。遠くほど背景色に溶けて、地平線で床と空がなじむ。
    var fogDensity: Double?

    var topColorVec: Vec3 { topColor.map { Vec3($0[0], $0[1], $0[2]) } ?? Vec3(0.5, 0.7, 1.0) }
    var bottomColorVec: Vec3 { bottomColor.map { Vec3($0[0], $0[1], $0[2]) } ?? Vec3(1, 1, 1) }
}
