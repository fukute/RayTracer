import Foundation

// MARK: - Sample Scene Generator
enum SampleSceneGenerator {
    static func generate() -> SceneFile {
        let settings = RenderSettings()

        let camera = CameraConfig(
            position: [0, 3, 8],
            target: [0, 0, 0],
            up: [0, 1, 0],
            fov: 45,
            aperture: 0.05,
            focusDistance: 8.0,
            animation: CameraAnimConfig(
                keyframes: [
                    CameraKeyframe(time: 0,   position: [0, 3, 8],  target: [0, 0, 0]),
                    CameraKeyframe(time: 2.5, position: [6, 4, 6],  target: [0, 0, 0]),
                    CameraKeyframe(time: 5.0, position: [0, 3, 8],  target: [0, 0, 0])
                ],
                interpolation: "catmullrom"
            )
        )

        let lights: [LightConfig] = [
            // Ambient
            LightConfig(type: "ambient",  position: nil, direction: nil,
                        color: [0.15, 0.15, 0.2], intensity: 1.0,
                        radius: nil, spotAngle: nil, spotFalloff: nil,
                        castShadows: false, animation: nil),
            // Main sun
            LightConfig(type: "directional", position: nil, direction: [0.5, -1.0, -0.3],
                        color: [1.0, 0.95, 0.85], intensity: 3.0,
                        radius: 0.05, spotAngle: nil, spotFalloff: nil,
                        castShadows: true, animation: nil),
            // Fill light
            LightConfig(type: "point", position: [-4, 3, 2], direction: nil,
                        color: [0.3, 0.5, 1.0], intensity: 20.0,
                        radius: 0.2, spotAngle: nil, spotFalloff: nil,
                        castShadows: true, animation: LightAnimConfig(keyframes: [
                            LightKeyframe(time: 0,   position: [-4, 3, 2], intensity: 20, color: nil),
                            LightKeyframe(time: 2.5, position: [4, 3, 2],  intensity: 30, color: nil),
                            LightKeyframe(time: 5.0, position: [-4, 3, 2], intensity: 20, color: nil)
                        ])),
            // Spot light
            LightConfig(type: "spot", position: [0, 6, 0], direction: [0, -1, 0],
                        color: [1.0, 0.9, 0.7], intensity: 60.0,
                        radius: nil, spotAngle: 25, spotFalloff: 15,
                        castShadows: true, animation: nil)
        ]

        let materials: [String: MaterialConfig] = [
            // Ground - checkerboard
            "ground": MaterialConfig(
                type: "phong",
                albedo: nil, emission: nil, emissionStrength: nil,
                roughness: 0.8, metallic: nil, fuzz: nil, ior: nil,
                transparency: nil,
                texture: nil,
                normalMap: nil, roughnessMap: nil,
                specular: [0.1, 0.1, 0.1], shininess: 8,
                reflectivity: 0.05,
                checkerboard: CheckerboardConfig(
                    colorA: [0.9, 0.9, 0.9],
                    colorB: [0.2, 0.2, 0.2],
                    scale: 5.0)),

            // Glass sphere
            "glass": MaterialConfig(
                type: "glass",
                albedo: [0.9, 0.95, 1.0], emission: nil, emissionStrength: nil,
                roughness: nil, metallic: nil, fuzz: nil, ior: 1.52,
                transparency: 1.0,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: nil, shininess: nil, reflectivity: nil,
                checkerboard: nil),

            // Mirror sphere
            "mirror": MaterialConfig(
                type: "metal",
                albedo: [0.95, 0.95, 0.95], emission: nil, emissionStrength: nil,
                roughness: nil, metallic: nil, fuzz: 0.02, ior: nil,
                transparency: nil,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: nil, shininess: nil, reflectivity: 1.0,
                checkerboard: nil),

            // Gold metal
            "gold": MaterialConfig(
                type: "metal",
                albedo: [1.0, 0.76, 0.33], emission: nil, emissionStrength: nil,
                roughness: nil, metallic: nil, fuzz: 0.1, ior: nil,
                transparency: nil,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: nil, shininess: nil, reflectivity: 0.9,
                checkerboard: nil),

            // Diffuse red
            "red_diffuse": MaterialConfig(
                type: "diffuse",
                albedo: [0.8, 0.1, 0.1], emission: nil, emissionStrength: nil,
                roughness: nil, metallic: nil, fuzz: nil, ior: nil,
                transparency: nil,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: nil, shininess: nil, reflectivity: nil,
                checkerboard: nil),

            // Blue Phong
            "blue_phong": MaterialConfig(
                type: "phong",
                albedo: [0.2, 0.3, 0.9], emission: nil, emissionStrength: nil,
                roughness: nil, metallic: nil, fuzz: nil, ior: nil,
                transparency: nil,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: [0.8, 0.8, 1.0], shininess: 64,
                reflectivity: 0.1,
                checkerboard: nil),

            // Glowing emissive
            "glow_orange": MaterialConfig(
                type: "emissive",
                albedo: nil, emission: [1.0, 0.4, 0.0], emissionStrength: 5.0,
                roughness: nil, metallic: nil, fuzz: nil, ior: nil,
                transparency: nil,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: nil, shininess: nil, reflectivity: nil,
                checkerboard: nil),

            // PBR material
            "pbr_rust": MaterialConfig(
                type: "pbr",
                albedo: [0.7, 0.3, 0.1], emission: nil, emissionStrength: nil,
                roughness: 0.7, metallic: 0.8, fuzz: nil, ior: nil,
                transparency: nil,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: nil, shininess: nil, reflectivity: nil,
                checkerboard: nil),

            // Torus material
            "torus_metal": MaterialConfig(
                type: "metal",
                albedo: [0.6, 0.8, 0.9], emission: nil, emissionStrength: nil,
                roughness: nil, metallic: nil, fuzz: 0.05, ior: nil,
                transparency: nil,
                texture: nil, normalMap: nil, roughnessMap: nil,
                specular: nil, shininess: nil, reflectivity: 0.85,
                checkerboard: nil)
        ]

        let objects: [ObjectConfig] = [
            // Ground plane
            ObjectConfig(type: "plane", name: "Ground", material: "ground",
                         transform: TransformConfig(position: [0,-1,0], rotation: nil, scale: nil),
                         visible: true, radius: nil, size: nil,
                         normal: [0,1,0], height: nil, innerRadius: nil, mesh: nil,
                         animation: nil),

            // Center glass sphere (animated)
            ObjectConfig(type: "sphere", name: "Glass Sphere", material: "glass",
                         transform: TransformConfig(position: [0, 0, 0], rotation: nil, scale: nil),
                         visible: true, radius: 1.0, size: nil,
                         normal: nil, height: nil, innerRadius: nil, mesh: nil,
                         animation: ObjectAnimConfig(keyframes: [
                            ObjectKeyframe(time: 0,   position: [0, 0, 0],  rotation: nil, scale: [1,1,1]),
                            ObjectKeyframe(time: 2.5, position: [0, 1.5, 0],rotation: nil, scale: [1.2,1.2,1.2]),
                            ObjectKeyframe(time: 5.0, position: [0, 0, 0],  rotation: nil, scale: [1,1,1])
                         ], interpolation: "bezier")),

            // Left mirror sphere
            ObjectConfig(type: "sphere", name: "Mirror Sphere", material: "mirror",
                         transform: TransformConfig(position: [-2.5, 0, 0], rotation: nil, scale: nil),
                         visible: true, radius: 1.0, size: nil,
                         normal: nil, height: nil, innerRadius: nil, mesh: nil,
                         animation: nil),

            // Right gold sphere
            ObjectConfig(type: "sphere", name: "Gold Sphere", material: "gold",
                         transform: TransformConfig(position: [2.5, 0, 0], rotation: nil, scale: nil),
                         visible: true, radius: 1.0, size: nil,
                         normal: nil, height: nil, innerRadius: nil, mesh: nil,
                         animation: nil),

            // Small red sphere
            ObjectConfig(type: "sphere", name: "Red Sphere", material: "red_diffuse",
                         transform: TransformConfig(position: [-1.5, -0.5, 2], rotation: nil, scale: nil),
                         visible: true, radius: 0.5, size: nil,
                         normal: nil, height: nil, innerRadius: nil, mesh: nil,
                         animation: nil),

            // Blue box (rotating)
            ObjectConfig(type: "box", name: "Blue Box", material: "blue_phong",
                         transform: TransformConfig(position: [1.5, -0.5, 2], rotation: [0, 30, 0], scale: nil),
                         visible: true, radius: nil, size: [1.0, 1.0, 1.0],
                         normal: nil, height: nil, innerRadius: nil, mesh: nil,
                         animation: ObjectAnimConfig(keyframes: [
                            ObjectKeyframe(time: 0,   position: nil, rotation: [0, 0, 0],   scale: nil),
                            ObjectKeyframe(time: 5.0, position: nil, rotation: [0, 360, 0], scale: nil)
                         ], interpolation: "linear")),

            // Glowing emissive sphere
            ObjectConfig(type: "sphere", name: "Glow Sphere", material: "glow_orange",
                         transform: TransformConfig(position: [0, 3, -2], rotation: nil, scale: nil),
                         visible: true, radius: 0.4, size: nil,
                         normal: nil, height: nil, innerRadius: nil, mesh: nil,
                         animation: nil),

            // PBR cylinder
            ObjectConfig(type: "cylinder", name: "PBR Cylinder", material: "pbr_rust",
                         transform: TransformConfig(position: [-4, -0.5, -1], rotation: nil, scale: nil),
                         visible: true, radius: 0.6, size: nil,
                         normal: nil, height: 2.0, innerRadius: nil, mesh: nil,
                         animation: nil),

            // Torus
            ObjectConfig(type: "torus", name: "Metal Torus", material: "torus_metal",
                         transform: TransformConfig(position: [4, 0, -2], rotation: [90, 0, 0], scale: nil),
                         visible: true, radius: 1.0, size: nil,
                         normal: nil, height: nil, innerRadius: 0.3, mesh: nil,
                         animation: ObjectAnimConfig(keyframes: [
                            ObjectKeyframe(time: 0,   position: nil, rotation: [90, 0,   0],   scale: nil),
                            ObjectKeyframe(time: 5.0, position: nil, rotation: [90, 360, 0],   scale: nil)
                         ], interpolation: "linear"))
        ]

        let animation = AnimationConfig(
            duration: 5.0,
            fps: 24,
            startTime: 0,
            endTime: 5.0,
            outputFormat: "png_sequence",
            outputPath: nil)

        let skybox = SkyboxConfig(
            type: "procedural",
            topColor: [0.3, 0.6, 1.0],
            bottomColor: [1.0, 1.0, 1.0],
            file: nil,
            intensity: 1.0)

        var sf = SceneFile(
            settings: settings,
            camera: camera,
            lights: lights,
            materials: materials,
            objects: objects,
            animation: animation,
            skybox: skybox)
        sf.settings.width = 800
        sf.settings.height = 600
        sf.settings.samplesPerPixel = 64
        sf.settings.maxDepth = 8
        sf.settings.gamma = 2.2
        sf.settings.toneMapping = "aces"
        return sf
    }
}
