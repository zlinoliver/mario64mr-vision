import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd

/// Draws the game cartridge: a lit grey shell with a label on its front. The label is made at runtime from the
/// user's own base.zip (one tile of the title screen's "SUPER MARIO 64" background); nothing
/// of the game ships with the app.
public final class CartridgeRenderer {
    /// Strips (80x20 each, top to bottom) of the title screen background tile in base.zip.
    static let labelStripPaths = [
        "gfx/textures/title_screen_bg/title_screen_bg.001C0.rgba16.png",
        "gfx/textures/title_screen_bg/title_screen_bg.00E40.rgba16.png",
        "gfx/textures/title_screen_bg/title_screen_bg.01AC0.rgba16.png",
        "gfx/textures/title_screen_bg/title_screen_bg.02740.rgba16.png",
    ]

    private let device: MTLDevice
    private let vertexBuffer: MTLBuffer
    private let vertexCount: Int
    private let labelTexture: MTLTexture
    private let sampler: MTLSamplerState
    private var pipelines: [String: MTLRenderPipelineState] = [:]
    private var depthStates: [Bool: MTLDepthStencilState] = [:]
    public let hasGameLabel: Bool

    private struct Uniforms {
        var viewProj0: simd_float4x4
        var viewProj1: simd_float4x4
        var model: simd_float4x4
    }

    public init?(device: MTLDevice, baseZipURL: URL?) {
        self.device = device
        let verts = Self.buildMesh(size: CartridgeController.size)
        vertexCount = verts.count / 9
        guard let vb = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<Float>.stride, options: .storageModeShared)
        else { return nil }
        vertexBuffer = vb

        let label = baseZipURL.flatMap { ZipArchiveReader(url: $0) }.flatMap { Self.makeLabelRGBA(zip: $0) }
        hasGameLabel = label != nil
        let (rgba, w, h) = label ?? (Self.fallbackLabel(), 2, 1)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: w, height: h, mipmapped: false)
        td.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        rgba.withUnsafeBytes { tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        labelTexture = tex

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        guard let s = device.makeSamplerState(descriptor: sd) else { return nil }
        sampler = s
    }

    /// Encodes the cartridge at `hostFromCartridge` into an open render encoder (depth-tested, writes depth).
    public func encode(
        encoder: MTLRenderCommandEncoder,
        hostFromCartridge: simd_float4x4,
        viewProj0: simd_float4x4,
        viewProj1: simd_float4x4 = matrix_identity_float4x4,
        ampCount: Int,
        reverseZ: Bool,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        stencilFormat: MTLPixelFormat
    ) {
        let convertSRGB = (colorFormat == .bgra8Unorm_srgb || colorFormat == .rgba8Unorm_srgb)
        guard let pipe = pipeline(colorFormat: colorFormat, depthFormat: depthFormat, stencilFormat: stencilFormat,
                                  ampCount: ampCount, convertSRGB: convertSRGB),
              let ds = depthState(reverseZ: reverseZ) else { return }
        var u = Uniforms(viewProj0: viewProj0, viewProj1: viewProj1, model: hostFromCartridge)
        encoder.setRenderPipelineState(pipe)
        encoder.setDepthStencilState(ds)
        encoder.setCullMode(.none)  // closed box + depth test; avoids depending on winding conventions
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentTexture(labelTexture, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
    }

    // MARK: - Mesh

    /// Interleaved floats per vertex: position (3), normal (3), uv (2), material (1: 0 shell, 1 label).
    static func buildMesh(size: SIMD3<Float>) -> [Float] {
        var v: [Float] = []
        let h = size * 0.5
        func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, n: SIMD3<Float>,
                  uv: (SIMD2<Float>, SIMD2<Float>, SIMD2<Float>, SIMD2<Float>) = (.zero, .zero, .zero, .zero), mat: Float = 0) {
            // a b c d counter-clockwise seen from outside (along -n)
            for (p, t) in [(a, uv.0), (b, uv.1), (c, uv.2), (a, uv.0), (c, uv.2), (d, uv.3)] {
                v += [p.x, p.y, p.z, n.x, n.y, n.z, t.x, t.y, mat]
            }
        }
        // Shell: the top part is a little thinner, like a real cartridge's grip.
        let x = h.x, y = h.y, z = h.z
        quad(SIMD3(-x, -y, z), SIMD3(x, -y, z), SIMD3(x, y, z), SIMD3(-x, y, z), n: SIMD3(0, 0, 1))      // front
        quad(SIMD3(x, -y, -z), SIMD3(-x, -y, -z), SIMD3(-x, y, -z), SIMD3(x, y, -z), n: SIMD3(0, 0, -1)) // back
        quad(SIMD3(-x, y, z), SIMD3(x, y, z), SIMD3(x, y, -z), SIMD3(-x, y, -z), n: SIMD3(0, 1, 0))      // top
        quad(SIMD3(-x, -y, -z), SIMD3(x, -y, -z), SIMD3(x, -y, z), SIMD3(-x, -y, z), n: SIMD3(0, -1, 0)) // bottom
        quad(SIMD3(x, -y, z), SIMD3(x, -y, -z), SIMD3(x, y, -z), SIMD3(x, y, z), n: SIMD3(1, 0, 0))      // right
        quad(SIMD3(-x, -y, -z), SIMD3(-x, -y, z), SIMD3(-x, y, z), SIMD3(-x, y, -z), n: SIMD3(-1, 0, 0)) // left
        // Label on the front, slightly proud of the shell: the square title tile, a little wider than tall.
        let lw = size.x * 0.32, lTop = y - size.y * 0.08, lBot = lTop - size.y * 0.66
        let lz = z + 0.0006
        quad(SIMD3(-lw, lBot, lz), SIMD3(lw, lBot, lz), SIMD3(lw, lTop, lz), SIMD3(-lw, lTop, lz), n: SIMD3(0, 0, 1),
             uv: (SIMD2(0, 1), SIMD2(1, 1), SIMD2(1, 0), SIMD2(0, 0)), mat: 1)
        // Grip ridges below the label.
        for i in 0..<4 {
            let ry = lBot - size.y * 0.06 - Float(i) * size.y * 0.035
            let rz = z + 0.0012
            quad(SIMD3(-lw, ry - 0.0012, rz), SIMD3(lw, ry - 0.0012, rz), SIMD3(lw, ry, rz), SIMD3(-lw, ry, rz),
                 n: SIMD3(0, 0.7, 0.7), mat: 2)
        }
        return v
    }

    // MARK: - Label from base.zip

    /// The 80x80 title background tile ("SUPER MARIO 64"), or nil if base.zip lacks it.
    static func makeLabelRGBA(zip: ZipArchiveReader) -> ([UInt8], Int, Int)? {
        let tileW = 80, stripH = 20, w = tileW, h = stripH * 4
        var out = [UInt8](repeating: 0, count: w * h * 4)
        for (row, path) in labelStripPaths.enumerated() {
            guard let data = zip.readEntry(path), let strip = decodePNG(data, width: tileW, height: stripH) else { return nil }
            for yy in 0..<stripH {
                for xx in 0..<tileW {
                    let s = (yy * tileW + xx) * 4
                    let d = (((row * stripH) + yy) * w + xx) * 4
                    out[d] = strip[s]; out[d + 1] = strip[s + 1]; out[d + 2] = strip[s + 2]; out[d + 3] = 255
                }
            }
        }
        return (out, w, h)
    }

    static func decodePNG(_ data: Data, width: Int, height: Int) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return rgba
    }

    /// Plain dark blue label when base.zip has no title tiles.
    static func fallbackLabel() -> [UInt8] { [30, 30, 110, 255, 30, 30, 110, 255] }

    // MARK: - Pipeline

    private func depthState(reverseZ: Bool) -> MTLDepthStencilState? {
        if let s = depthStates[reverseZ] { return s }
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = reverseZ ? .greaterEqual : .lessEqual
        d.isDepthWriteEnabled = true
        let s = device.makeDepthStencilState(descriptor: d)
        depthStates[reverseZ] = s
        return s
    }

    private func pipeline(colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, stencilFormat: MTLPixelFormat,
                          ampCount: Int, convertSRGB: Bool) -> MTLRenderPipelineState? {
        let key = "\(colorFormat.rawValue)-\(depthFormat.rawValue)-\(stencilFormat.rawValue)-\(ampCount)-\(convertSRGB)"
        if let p = pipelines[key] { return p }
        let ampParam = ampCount > 1 ? ", ushort ampId [[amplification_id]]" : ""
        let vpExpr = ampCount > 1 ? "(ampId == 0 ? u.viewProj0 : u.viewProj1)" : "u.viewProj0"
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        constant bool kConvertSRGBToLinear [[function_constant(0)]];
        static float3 srgbToLinear(float3 c) {
            float3 lo = c / 12.92;
            float3 hi = pow(max((c + 0.055) / 1.055, float3(0.0)), float3(2.4));
            return select(hi, lo, c <= 0.04045);
        }
        struct U { float4x4 viewProj0; float4x4 viewProj1; float4x4 model; };
        struct VOut { float4 position [[position]]; float3 normal; float2 uv; float mat; };
        vertex VOut cart_vs(uint vid [[vertex_id]], device const float *v [[buffer(0)]], constant U &u [[buffer(1)]]\(ampParam)) {
            device const float *p = v + vid * 9;
            VOut o;
            float4 world = u.model * float4(p[0], p[1], p[2], 1.0);
            o.position = \(vpExpr) * world;
            o.normal = normalize((u.model * float4(p[3], p[4], p[5], 0.0)).xyz);
            o.uv = float2(p[6], p[7]);
            o.mat = p[8];
            return o;
        }
        fragment float4 cart_fs(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
            // Grey plastic shell, the label (already linear: sRGB texture), darker ridges.
            float3 base;
            if (in.mat > 1.5) { base = float3(0.16); }
            else if (in.mat > 0.5) { base = tex.sample(s, in.uv).rgb; }
            else { base = kConvertSRGBToLinear ? srgbToLinear(float3(0.62, 0.62, 0.64)) : float3(0.62, 0.62, 0.64); }
            float3 L = normalize(float3(0.35, 0.85, 0.45));
            float light = 0.45 + 0.55 * max(dot(normalize(in.normal), L), 0.0);
            return float4(base * light, 1.0);
        }
        """
        do {
            let lib = try device.makeLibrary(source: src, options: nil)
            let fc = MTLFunctionConstantValues()
            var flag = convertSRGB
            fc.setConstantValue(&flag, type: .bool, index: 0)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "cart_vs")
            d.fragmentFunction = try lib.makeFunction(name: "cart_fs", constantValues: fc)
            d.colorAttachments[0].pixelFormat = colorFormat
            d.depthAttachmentPixelFormat = depthFormat
            if stencilFormat != .invalid { d.stencilAttachmentPixelFormat = stencilFormat }
            if ampCount > 1 { d.maxVertexAmplificationCount = ampCount }
            let p = try device.makeRenderPipelineState(descriptor: d)
            pipelines[key] = p
            return p
        } catch {
            NSLog("[cartridge] pipeline compile failed: \(error)")
            return nil
        }
    }
}
