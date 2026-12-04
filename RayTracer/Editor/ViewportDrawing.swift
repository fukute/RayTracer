import AppKit
import simd

// =====================================================================
// ViewportDrawing.swift
// ---------------------------------------------------------------------
// ViewportNSView の「描画」部分です。Core Graphics (CGContext) で
// 線や塗りつぶしを直接描きます。
//
// 描画の順番 (後から描いたものが手前に見えます):
//   1. 背景  2. グリッド  3. 各要素(奥から)  4. 軸矢印  5. 文字など
//
// 【学習ポイント】ペインターズ・アルゴリズム
//   奥にあるものから順番に塗り重ねると、手前の物が奥の物を隠します。
//   Z バッファのような仕組みが無くても、簡易的な表示ならこれで十分です。
//   (本物のシェーディング結果は「レンダリング」ボタンで確認します)
// =====================================================================

extension ViewportNSView {

    func drawViewport(_ ctx: CGContext) {
        let size = bounds.size
        // 1. 背景
        ctx.setFillColor(NSColor(white: 0.16, alpha: 1).cgColor)
        ctx.fill(bounds)
        // 2. グリッド
        if cam.kind.isOrthographic { drawOrthoGrid(ctx, size) } else { drawGroundGrid(ctx) }
        // 3. 各要素
        refreshItems()
        drawItems(ctx)
        // 4. 軸矢印
        drawGizmo(ctx)
        // 5. 文字・軸ラベル・枠
        drawOverlay(ctx, size)
    }

    // =================================================================
    // MARK: - グリッド
    // =================================================================

    /// 軸の色 (X=赤, Y=緑, Z=青)。ベクトルが最も向いている軸で決める。
    private func axisColor(_ v: Vec3, alpha: CGFloat = 0.9) -> NSColor {
        let i = (0..<3).max { abs(v[$0]) < abs(v[$1]) }!
        return [NSColor.systemRed, .systemGreen, .systemBlue][i].withAlphaComponent(alpha)
    }

    private func stroke(_ ctx: CGContext, _ a: CGPoint, _ b: CGPoint, _ color: NSColor, _ width: CGFloat = 1) {
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(width)
        ctx.move(to: a); ctx.addLine(to: b)
        ctx.strokePath()
    }

    /// 3面図のグリッド。画面の縦横に平行な直線を、一定間隔で引く。
    private func drawOrthoGrid(_ ctx: CGContext, _ size: CGSize) {
        let (r, u, _) = cam.axes
        let w = Double(size.width), h = Double(size.height)
        let ca = cam.center.dot(r), cb = cam.center.dot(u)     // 画面中央のグリッド座標
        let halfW = w / 2 / cam.zoom, halfH = h / 2 / cam.zoom  // 見えている範囲(ワールド単位)
        let step = cam.zoom >= 18 ? 1.0 : 5.0                  // 縮小時は間隔を粗くする

        // 縦線 (a = 一定)
        var a = floor((ca - halfW) / step) * step
        while a <= ca + halfW {
            let x = CGFloat(w / 2 + (a - ca) * cam.zoom)
            let isAxis = abs(a) < 1e-9
            let major = abs(a.truncatingRemainder(dividingBy: 5)) < 1e-9
            let color = isAxis ? axisColor(u) : NSColor(white: major ? 0.34 : 0.24, alpha: 1)
            stroke(ctx, CGPoint(x: x, y: 0), CGPoint(x: x, y: size.height), color, isAxis ? 1.5 : 1)
            a += step
        }
        // 横線 (b = 一定)
        var b = floor((cb - halfH) / step) * step
        while b <= cb + halfH {
            let y = CGFloat(h / 2 - (b - cb) * cam.zoom)
            let isAxis = abs(b) < 1e-9
            let major = abs(b.truncatingRemainder(dividingBy: 5)) < 1e-9
            let color = isAxis ? axisColor(r) : NSColor(white: major ? 0.34 : 0.24, alpha: 1)
            stroke(ctx, CGPoint(x: 0, y: y), CGPoint(x: size.width, y: y), color, isAxis ? 1.5 : 1)
            b += step
        }
    }

    /// 立体図の地面グリッド (y=0 の平面)。奥行き方向に細かく分割して描く。
    private func drawGroundGrid(_ ctx: CGContext) {
        let size = bounds.size
        let n = 10
        func seg(_ p: Vec3, _ q: Vec3, _ color: NSColor, _ width: CGFloat) {
            // カメラの後ろにはみ出す線を避けるため、短い区間ごとに投影する
            let parts = 10
            for k in 0..<parts {
                let t0 = Double(k) / Double(parts), t1 = Double(k + 1) / Double(parts)
                guard let a = cam.project(p + (q - p) * t0, in: size),
                      let b = cam.project(p + (q - p) * t1, in: size) else { continue }
                stroke(ctx, a, b, color, width)
            }
        }
        for i in -n...n {
            let k = Double(i)
            let isAxis = i == 0
            let c = NSColor(white: i % 5 == 0 ? 0.34 : 0.24, alpha: 1)
            seg(Vec3(k, 0, Double(-n)), Vec3(k, 0, Double(n)), isAxis ? NSColor.systemBlue.withAlphaComponent(0.9) : c, isAxis ? 1.5 : 1)
            seg(Vec3(Double(-n), 0, k), Vec3(Double(n), 0, k), isAxis ? NSColor.systemRed.withAlphaComponent(0.9) : c, isAxis ? 1.5 : 1)
        }
        seg(.zero, Vec3(0, 3, 0), NSColor.systemGreen.withAlphaComponent(0.9), 1.5)   // Y 軸
    }

    // =================================================================
    // MARK: - 各要素 (オブジェクト・光源・カメラ)
    // =================================================================

    /// 材質から塗りつぶし色を決める (ソリッド表示用)
    private func fillColor(forObject i: Int) -> NSColor {
        guard state.scene.objects.indices.contains(i) else { return .gray }
        let o = state.scene.objects[i]
        guard let m = state.scene.materials[o.material] else { return .gray }
        var c = m.albedoVec
        switch m.type {
        case "glass", "dielectric":
            return NSColor(red: 0.7, green: 0.85, blue: 1, alpha: 0.35)    // 半透明で透明体を表現
        case "emissive":
            c = m.emissionVec
        default:
            if let cb = m.checkerboard { c = vec(cb.colorA) }
        }
        return NSColor(red: CGFloat(min(c.x, 1)), green: CGFloat(min(c.y, 1)),
                       blue: CGFloat(min(c.z, 1)), alpha: 0.92)
    }

    private func drawItems(_ ctx: CGContext) {
        let size = bounds.size
        let f = cam.axes.f
        let eye = cam.kind.isOrthographic ? cam.center : cam.eye

        // 奥 → 手前の順に並べる。平面(床)は常に一番奥として先に描く。
        func depth(_ it: SceneItem) -> Double {
            if case .object(let i) = it.selection, state.scene.objects.indices.contains(i),
               state.scene.objects[i].type == "plane" { return .infinity }
            return (it.anchor - eye).dot(f)
        }
        let sorted = items.sorted { depth($0) > depth($1) }

        for item in sorted {
            let selected = state.selection == item.selection
            let fade: CGFloat = item.hidden ? 0.25 : 1     // 非表示オブジェクトは薄く

            // --- ソリッド表示: 投影した点群の凸包を塗りつぶす ---
            if state.shadeMode == .solid, item.kind == .object, !item.hidden,
               case .object(let i) = item.selection {
                let pts = item.lines.flatMap { [$0.a, $0.b] }.compactMap { cam.project($0, in: size) }
                let hull = Wireframe.convexHull(pts)
                if hull.count >= 3 {
                    ctx.setFillColor(fillColor(forObject: i).cgColor)
                    ctx.move(to: hull[0])
                    hull.dropFirst().forEach { ctx.addLine(to: $0) }
                    ctx.closePath()
                    ctx.fillPath()
                }
            }

            // --- 線 ---
            let color: NSColor
            switch item.kind {
            case .light:  color = NSColor(red: 1, green: 0.85, blue: 0.2, alpha: 1)
            case .camera: color = NSColor(red: 0.45, green: 0.8, blue: 1, alpha: 1)
            case .object: color = state.shadeMode == .solid ? NSColor(white: 0.05, alpha: 0.55)
                                                            : NSColor(white: 0.8, alpha: 1)
            }
            ctx.setStrokeColor((selected ? NSColor(red: 1, green: 0.6, blue: 0.1, alpha: 1) : color)
                                .withAlphaComponent(fade).cgColor)
            ctx.setLineWidth(selected ? 2 : 1)
            for l in item.lines {
                guard let a = cam.project(l.a, in: size), let b = cam.project(l.b, in: size) else { continue }
                ctx.move(to: a); ctx.addLine(to: b)
            }
            ctx.strokePath()

            // --- アイコン (光源・カメラ) と選択マーカー ---
            guard let p = cam.project(item.anchor, in: size) else { continue }
            if item.kind == .light {
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
            } else if item.kind == .camera {
                ctx.setFillColor(color.cgColor)
                ctx.fill(CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
            }
            if selected {                                   // オレンジの輪
                ctx.setStrokeColor(NSColor(red: 1, green: 0.6, blue: 0.1, alpha: 1).cgColor)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16))
            }
        }
    }

    // =================================================================
    // MARK: - 軸矢印 (ギズモ)
    // =================================================================

    private func drawGizmo(_ ctx: CGContext) {
        for g in gizmoAxes() {
            stroke(ctx, g.from, g.to, g.color, 2.5)
            // 矢じり: 先端から少し戻った位置の左右に点を置いた三角形
            let dx = g.to.x - g.from.x, dy = g.to.y - g.from.y
            let len = hypot(dx, dy)
            let ux = dx / len, uy = dy / len                    // 進行方向の単位ベクトル
            let base = CGPoint(x: g.to.x - ux * 10, y: g.to.y - uy * 10)
            ctx.setFillColor(g.color.cgColor)
            ctx.move(to: g.to)
            ctx.addLine(to: CGPoint(x: base.x - uy * 4, y: base.y + ux * 4))
            ctx.addLine(to: CGPoint(x: base.x + uy * 4, y: base.y - ux * 4))
            ctx.closePath()
            ctx.fillPath()
        }
    }

    // =================================================================
    // MARK: - 文字・軸ラベル・枠
    // =================================================================

    private func drawText(_ s: String, at p: CGPoint, size: CGFloat = 12, color: NSColor = NSColor(white: 0.85, alpha: 1)) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: color
        ]
        (s as NSString).draw(at: p, withAttributes: attrs)
    }

    private func drawOverlay(_ ctx: CGContext, _ size: CGSize) {
        // ビュー名 (左上)
        drawText(cam.kind.localizedName, at: CGPoint(x: 10, y: 8), size: 13)

        // マウス位置のワールド座標 (3面図の右下)
        if cam.kind.isOrthographic, !mouseText.isEmpty {
            let w = (mouseText as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width
            drawText(mouseText, at: CGPoint(x: size.width - w - 10, y: size.height - 20), size: 11,
                     color: NSColor(white: 0.7, alpha: 1))
        }

        // 軸インジケータ (左下): 各ワールド軸が画面上でどちらを向くかを示す
        let (r, u, _) = cam.axes
        let origin = CGPoint(x: 38, y: size.height - 38)
        let defs: [(String, Vec3, NSColor)] = [
            ("X", Vec3(1, 0, 0), .systemRed), ("Y", Vec3(0, 1, 0), .systemGreen), ("Z", Vec3(0, 0, 1), .systemBlue)
        ]
        for (name, axis, color) in defs {
            // 画面方向 = (右成分, -上成分)  ※画面のYは下向きなので符号反転
            let sx = CGFloat(axis.dot(r)) * 24, sy = CGFloat(-axis.dot(u)) * 24
            guard hypot(sx, sy) > 3 else { continue }          // 視線と平行な軸は点になるので省略
            let tip = CGPoint(x: origin.x + sx, y: origin.y + sy)
            stroke(ctx, origin, tip, color, 2)
            drawText(name, at: CGPoint(x: tip.x + (sx >= 0 ? 3 : -11), y: tip.y - 7), size: 10, color: color)
        }

        // 枠: 操作対象のビューはオレンジ
        let active = window?.firstResponder === self
        ctx.setStrokeColor((active ? NSColor(red: 1, green: 0.6, blue: 0.1, alpha: 0.8)
                                   : NSColor(white: 0.32, alpha: 1)).cgColor)
        ctx.setLineWidth(active ? 2 : 1)
        ctx.stroke(bounds.insetBy(dx: 1, dy: 1))
    }
}
