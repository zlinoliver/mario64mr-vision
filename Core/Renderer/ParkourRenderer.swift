import CoreGraphics
import CoreText
import Foundation
import Metal
import simd

/// Draws the parkour pieces (flat-shaded, vertex colours), the building tray and the timer panel.
public final class ParkourRenderer {
    public struct Target {
        public var viewProj0: simd_float4x4
        public var viewProj1: simd_float4x4
        public var ampCount: Int
        public var colorFormat: MTLPixelFormat
        public var depthFormat: MTLPixelFormat
        public var stencilFormat: MTLPixelFormat
        public init(viewProj0: simd_float4x4, viewProj1: simd_float4x4 = matrix_identity_float4x4, ampCount: Int,
                    colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, stencilFormat: MTLPixelFormat) {
            self.viewProj0 = viewProj0; self.viewProj1 = viewProj1; self.ampCount = ampCount
            self.colorFormat = colorFormat; self.depthFormat = depthFormat; self.stencilFormat = stencilFormat
        }
    }

    private struct Uniforms {
        var viewProj0: simd_float4x4
        var viewProj1: simd_float4x4
        var model: simd_float4x4
        var tint: SIMD4<Float>     // rgb multiplier, w = 1: text panel, 2: loaded model
    }

    private let device: MTLDevice
    private let vertices: MTLBuffer
    private let ranges: [ClosedRange<Int>]      // per kind, then tray, then panel
    private let depthState: MTLDepthStencilState
    private let sampler: MTLSamplerState
    private let modelSampler: MTLSamplerState
    private struct ModelPart { var vertices: MTLBuffer; var count: Int; var texture: MTLTexture }
    private var models: [ParkourKind: [ModelPart]] = [:]
    public var modelKinds: Set<ParkourKind> { Set(models.keys) }
    private var pipelines: [String: MTLRenderPipelineState] = [:]

    public static let panelSize = SIMD2<Float>(0.34, 0.06)
    private static let textSize = (w: 680, h: 120)
    private var panels: [MTLTexture] = []     // cycled: a frame in flight may still read the previous one
    private var panelIndex = 0
    private var panelText = ""

    /// - Parameter modelFolder: optional `.glb` replacements, see `ParkourModels`.
    public init?(device: MTLDevice, modelFolder: URL? = Bundle.main.resourceURL?.appendingPathComponent("ParkourModels")) {
        self.device = device
        let loaded = ParkourModels.load(from: modelFolder)      // first: it sets the sizes used below
        var data: [Float] = []
        var spans: [ClosedRange<Int>] = []
        func append(_ tris: [ParkourVertex], uv: [SIMD2<Float>] = []) {
            let first = data.count / 11
            for i in stride(from: 0, to: tris.count, by: 3) {
                let n = simd_normalize(simd_cross(tris[i + 1].position - tris[i].position, tris[i + 2].position - tris[i].position))
                for k in 0..<3 {
                    let v = tris[i + k], t = uv.isEmpty ? SIMD2<Float>.zero : uv[i + k]
                    data += [v.position.x, v.position.y, v.position.z, n.x, n.y, n.z, v.color.x, v.color.y, v.color.z, t.x, t.y]
                }
            }
            spans.append(first...(data.count / 11 - 1))
        }
        for k in ParkourKind.allCases { append(ParkourMesh.mesh(k)) }
        // Tray: a thin board under the pieces.
        let hx = ParkourController.traySpacing * Float(ParkourKind.allCases.count) / 2 + 0.015, hz: Float = 0.06
        let board = SIMD3<Float>(0.20, 0.22, 0.27)
        func v(_ x: Float, _ y: Float, _ z: Float) -> ParkourVertex { ParkourVertex(position: SIMD3(x, y, z), color: board) }
        append([v(-hx, 0, -hz), v(-hx, 0, hz), v(hx, 0, hz), v(-hx, 0, -hz), v(hx, 0, hz), v(hx, 0, -hz),
                v(-hx, -0.008, hz), v(hx, -0.008, hz), v(hx, 0, hz), v(-hx, -0.008, hz), v(hx, 0, hz), v(-hx, 0, hz)])
        let w = Self.panelSize.x / 2, h = Self.panelSize.y / 2
        append([v(-w, -h, 0), v(w, -h, 0), v(w, h, 0), v(-w, -h, 0), v(w, h, 0), v(-w, h, 0)],
               uv: [SIMD2(0, 1), SIMD2(1, 1), SIMD2(1, 0), SIMD2(0, 1), SIMD2(1, 0), SIMD2(0, 0)])
        // Guide: an arrow along -Z (a four-sided head and a shaft).
        let lit = SIMD3<Float>(1.0, 0.86, 0.25), dim = SIMD3<Float>(0.85, 0.62, 0.12)
        func box(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>) -> [ParkourVertex] {
            let c = (0..<8).map { SIMD3<Float>($0 & 1 == 0 ? lo.x : hi.x, $0 & 2 == 0 ? lo.y : hi.y, $0 & 4 == 0 ? lo.z : hi.z) }
            return [(0, 2, 3, 1), (4, 5, 7, 6), (0, 1, 5, 4), (2, 6, 7, 3), (0, 4, 6, 2), (1, 3, 7, 5)].flatMap { q in
                [q.0, q.1, q.2, q.0, q.2, q.3].map { ParkourVertex(position: c[$0], color: lit) }
            }
        }
        let tip = SIMD3<Float>(0, 0, -0.055)
        let ring = [SIMD3<Float>(0.028, 0, -0.005), SIMD3(0, 0.014, -0.005), SIMD3(-0.028, 0, -0.005), SIMD3(0, -0.014, -0.005)]
        var arrow = box(SIMD3(-0.009, -0.006, -0.005), SIMD3(0.009, 0.006, 0.045))
        for i in 0..<4 {
            for p in [tip, ring[i], ring[(i + 1) % 4]] { arrow.append(ParkourVertex(position: p, color: i < 2 ? lit : dim)) }
        }
        for i in [0, 1, 2, 0, 2, 3] { arrow.append(ParkourVertex(position: ring[i], color: dim)) }
        append(arrow)
        // Unit box for the outline of a level on the floor.
        append(box(SIMD3(-0.5, 0, -0.5), SIMD3(0.5, 1, 0.5)).map { ParkourVertex(position: $0.position, color: SIMD3(repeating: 1)) })

        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .greaterEqual   // reverse-Z
        dd.isDepthWriteEnabled = true
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear; sd.magFilter = .linear
        guard let vb = device.makeBuffer(bytes: data, length: data.count * 4, options: .storageModeShared),
              let ds = device.makeDepthStencilState(descriptor: dd), let s = device.makeSamplerState(descriptor: sd) else { return nil }
        sd.mipFilter = .linear; sd.maxAnisotropy = 8
        sd.sAddressMode = .repeat; sd.tAddressMode = .repeat
        guard let ms = device.makeSamplerState(descriptor: sd) else { return nil }
        vertices = vb; depthState = ds; sampler = s; modelSampler = ms; ranges = spans
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: Self.textSize.w, height: Self.textSize.h, mipmapped: false)
        td.usage = .shaderRead
        for _ in 0..<4 {
            guard let t = device.makeTexture(descriptor: td) else { return nil }
            panels.append(t)
        }
        setText(" ")
        upload(loaded)
    }

    private func upload(_ loaded: [ParkourKind: GLBModel]) {
        guard !loaded.isEmpty, let cmd = device.makeCommandQueue()?.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return }
        func texture(_ image: CGImage?) -> MTLTexture? {
            // Larger pictures are scaled down; no picture = one white pixel.
            let k = image.map { min(1, 1024 / CGFloat(max($0.width, $0.height))) } ?? 1
            let w = image.map { max(1, Int(CGFloat($0.width) * k)) } ?? 1, h = image.map { max(1, Int(CGFloat($0.height) * k)) } ?? 1
            var px = [UInt8](repeating: 255, count: w * h * 4)
            if let image {
                guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: w, height: h, mipmapped: w > 1 || h > 1)
            td.usage = .shaderRead
            guard let t = device.makeTexture(descriptor: td) else { return nil }
            t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: px, bytesPerRow: w * 4)
            if t.mipmapLevelCount > 1 { blit.generateMipmaps(for: t) }
            return t
        }
        let white = texture(nil)
        for (kind, model) in loaded {
            let textures = model.images.map(texture)
            let parts = model.parts.compactMap { part -> ModelPart? in
                let data = part.vertices.flatMap { v in [v.position.x, v.position.y, v.position.z, v.normal.x, v.normal.y, v.normal.z,
                                                         v.color.x, v.color.y, v.color.z, v.uv.x, v.uv.y] }
                guard let b = device.makeBuffer(bytes: data, length: data.count * 4, options: .storageModeShared),
                      let t = part.image.flatMap({ textures[$0] }) ?? white else { return nil }
                return ModelPart(vertices: b, count: part.vertices.count, texture: t)
            }
            if parts.count == model.parts.count { models[kind] = parts }
        }
        blit.endEncoding()
        cmd.commit()
    }

    /// Redraws the panel only when the text changes.
    public func setText(_ text: String) {
        guard text != panelText else { return }
        panelText = text
        let (w, h) = Self.textSize
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        func line(_ size: CGFloat) -> CTLine {
            let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
            let attrs = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(red: 1, green: 1, blue: 1, alpha: 1)] as CFDictionary
            return CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attrs)!)
        }
        var l = line(56)
        var b = CTLineGetBoundsWithOptions(l, .useOpticalBounds)
        if b.width > CGFloat(w) - 40 { l = line(56 * (CGFloat(w) - 40) / b.width); b = CTLineGetBoundsWithOptions(l, .useOpticalBounds) }
        ctx.textPosition = CGPoint(x: (CGFloat(w) - b.width) / 2 - b.minX, y: (CGFloat(h) - b.height) / 2 - b.minY)
        CTLineDraw(l, ctx)
        panelIndex = (panelIndex + 1) % panels.count
        panels[panelIndex].replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: px, bytesPerRow: w * 4)
    }

    public func encode(encoder: MTLRenderCommandEncoder, course: ParkourController, panel: simd_float4x4?, guideFrom feet: SIMD3<Float>? = nil, now: Double, target t: Target) {
        guard course.isBuilding || !course.pieces.isEmpty, let pipe = pipeline(t) else { return }
        encoder.setRenderPipelineState(pipe)
        encoder.setDepthStencilState(depthState)
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
        encoder.setCullMode(.none)
        encoder.setVertexBuffer(vertices, offset: 0, index: 0)
        encoder.setFragmentTexture(panels[panelIndex], index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        func draw(_ mesh: Int, _ model: simd_float4x4, tint: SIMD3<Float> = SIMD3(repeating: 1), textured: Bool = false) {
            var u = Uniforms(viewProj0: t.viewProj0, viewProj1: t.viewProj1, model: model, tint: SIMD4(tint, textured ? 1 : 0))
            encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: ranges[mesh].lowerBound, vertexCount: ranges[mesh].count)
        }
        func drawPiece(_ k: ParkourKind, _ model: simd_float4x4, tint: SIMD3<Float> = SIMD3(repeating: 1)) {
            guard let parts = models[k] else { draw(k.rawValue, model, tint: tint); return }
            var u = Uniforms(viewProj0: t.viewProj0, viewProj1: t.viewProj1, model: model, tint: SIMD4(tint, 2))
            encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentSamplerState(modelSampler, index: 0)
            for p in parts {
                encoder.setVertexBuffer(p.vertices, offset: 0, index: 0)
                encoder.setFragmentTexture(p.texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: p.count)
            }
            encoder.setVertexBuffer(vertices, offset: 0, index: 0)
            encoder.setFragmentTexture(panels[panelIndex], index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
        }
        let spin = simd_float4x4(simd_quatf(angle: Float((now * 1.8).truncatingRemainder(dividingBy: 2 * .pi)), axis: SIMD3(0, 1, 0)))
        // The next target glows gently, and a crystal also grows and shrinks a little.
        let next = feet.flatMap { course.nextTarget(from: $0) }
        let pulse = Float(0.5 + 0.5 * sin(now * 5))
        for p in course.pieces where !p.collected {
            let isNext = p.id == next?.id
            var m = p.kind == .crystal ? p.transform * spin : p.transform
            if isNext && p.kind == .crystal {
                let k = 1 + 0.18 * pulse, c = ParkourKind.crystalCentre
                var grow = simd_float4x4(diagonal: SIMD4(k, k, k, 1))
                grow.columns.3.y = c * (1 - k)
                m = m * grow
            }
            drawPiece(p.kind, m, tint: SIMD3(repeating: p.id == course.heldID ? 1.35 : isNext ? 1 + 0.35 * pulse : 1))
        }
        if course.isMovingLevel, let level = course.level {
            let pose = ParkourLevel.pose(course.levelPosition, course.levelYaw), w: Float = 0.012
            let tint = course.levelFits ? SIMD3<Float>(0.35, 0.9, 0.55) : SIMD3<Float>(1, 0.25, 0.2)
            for (size, at) in [(SIMD2(level.size.x + w, w), SIMD2<Float>(0, level.size.y / 2)), (SIMD2(level.size.x + w, w), SIMD2(0, -level.size.y / 2)),
                               (SIMD2(w, level.size.y), SIMD2(level.size.x / 2, 0)), (SIMD2(w, level.size.y), SIMD2(-level.size.x / 2, 0))] {
                var m = simd_float4x4(diagonal: SIMD4(size.x, 0.003, size.y, 1))
                m.columns.3 = SIMD4(at.x, 0.001, at.y, 1)
                draw(ParkourKind.allCases.count + 3, pose * m, tint: tint)
            }
        }
        for d in course.debris {
            let age = Float(now - d.start), size = ParkourKind.block.size
            guard age >= 0, age < Float(ParkourController.debrisSeconds) else { continue }
            for i in 0..<8 {
                let side = SIMD3<Float>(i & 1 == 0 ? -1 : 1, i & 2 == 0 ? -1 : 1, i & 4 == 0 ? -1 : 1)
                var at = SIMD3(0, size.y / 2, 0) + side * size / 4
                at += SIMD3(side.x * 0.22, side.y * 0.25 + 0.75, side.z * 0.22) * age
                at.y -= 2.6 * age * age
                let k = 0.42 * (1 - age / Float(ParkourController.debrisSeconds) * 0.6)
                let turn = simd_float4x4(simd_quatf(angle: age * 11, axis: simd_normalize(SIMD3(side.z, 0.4, -side.x))))
                var m = turn * simd_float4x4(diagonal: SIMD4(k, k, k, 1))
                m.columns.3 = SIMD4(at, 1)
                drawPiece(.block, d.transform * m)
            }
        }
        // Dark outline on the surface where the held piece will land.
        if let l = course.landing, let held = course.pieces.first(where: { $0.id == course.heldID }) {
            var m = l * simd_float4x4(diagonal: SIMD4(1.08, 0.01, 1.08, 1))
            m.columns.3.y += 0.003
            draw(held.kind.rawValue, m, tint: SIMD3(repeating: 0.4))
        }
        let tray = ParkourKind.allCases.count
        if course.isBuilding {
            draw(tray, course.trayTransform)
            for k in ParkourKind.allCases { drawPiece(k, course.trayItemTransform(k)) }
        }
        if let feet, let next {
            draw(tray + 2, ParkourController.arrowTransform(feet: feet, to: next))
        }
        if let panel { draw(tray + 1, panel, textured: true) }
    }

    private func pipeline(_ t: Target) -> MTLRenderPipelineState? {
        let key = "\(t.colorFormat.rawValue)-\(t.depthFormat.rawValue)-\(t.stencilFormat.rawValue)-\(t.ampCount)"
        if let p = pipelines[key] { return p }
        let toLinear = t.colorFormat == .bgra8Unorm_srgb || t.colorFormat == .rgba8Unorm_srgb
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct U { float4x4 viewProj0; float4x4 viewProj1; float4x4 model; float4 tint; };
        struct V { float4 position [[position]]; float3 normal; float3 color; float2 uv; float textured; };
        vertex V parkour_vs(uint vid [[vertex_id]], device const float *v [[buffer(0)]], constant U &u [[buffer(1)]]\(t.ampCount > 1 ? ", ushort ampId [[amplification_id]]" : "")) {
            device const float *p = v + vid * 11;
            V o;
            o.position = \(t.ampCount > 1 ? "(ampId == 0 ? u.viewProj0 : u.viewProj1)" : "u.viewProj0") * (u.model * float4(p[0], p[1], p[2], 1));
            o.normal = (u.model * float4(p[3], p[4], p[5], 0)).xyz;
            o.color = float3(p[6], p[7], p[8]) * u.tint.rgb;
            o.uv = float2(p[9], p[10]);
            o.textured = u.tint.w;
            return o;
        }
        fragment float4 parkour_fs(V in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
            float light = 0.5 + 0.5 * max(dot(normalize(in.normal), normalize(float3(0.35, 0.85, 0.45))), 0.0);
            if (in.textured > 1.5) {
                float3 m = saturate(tex.sample(s, in.uv).rgb * in.color) * light;
                return float4(\(toLinear ? "m" : "pow(m, float3(1.0 / 2.2))"), 1);
            }
            if (in.textured > 0.5) { return float4(tex.sample(s, in.uv).rgb, 1); }
            float3 c = saturate(in.color);
            \(toLinear ? "c = pow(c, float3(2.2));" : "")
            return float4(c * light, 1);
        }
        """
        do {
            let lib = try device.makeLibrary(source: src, options: nil)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "parkour_vs")
            d.fragmentFunction = lib.makeFunction(name: "parkour_fs")
            d.colorAttachments[0].pixelFormat = t.colorFormat
            d.depthAttachmentPixelFormat = t.depthFormat
            if t.stencilFormat != .invalid { d.stencilAttachmentPixelFormat = t.stencilFormat }
            if t.ampCount > 1 { d.maxVertexAmplificationCount = t.ampCount }
            let p = try device.makeRenderPipelineState(descriptor: d)
            pipelines[key] = p
            return p
        } catch {
            NSLog("[parkour] pipeline compile failed: \(error)")
            return nil
        }
    }
}
