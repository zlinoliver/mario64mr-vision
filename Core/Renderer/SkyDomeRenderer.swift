import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd

/// Renders SM64's 8x8 panorama skybox tiles (loaded from `base.zip`) onto a surrounding sky dome.
public final class SkyDomeRenderer: @unchecked Sendable {
    private struct SkyKey: Hashable {
        let background: Int32
        let color: Int32
    }

    private struct PipelineKey: Hashable {
        let colorFormat: MTLPixelFormat
        let depthFormat: MTLPixelFormat
        let stencilFormat: MTLPixelFormat
        let ampCount: Int
        let convertSRGB: Bool
    }

    private struct SkyUniforms {
        var viewProj0: simd_float4x4
        var viewProj1: simd_float4x4
        var reverseZ: Int32
        var _pad0: Int32 = 0
        var _pad1: Int32 = 0
        var _pad2: Int32 = 0
    }

    private let device: MTLDevice
    private let zipReader: ZipArchiveReader?
    private let vertexBuffer: MTLBuffer
    private let indexBuffer: MTLBuffer
    private let indexCount: Int
    private let sampler: MTLSamplerState

    private var skyTextures: [SkyKey: MTLTexture] = [:]
    private var pipelines: [PipelineKey: MTLRenderPipelineState] = [:]
    private let depthNoStencil: MTLDepthStencilState
    private let depthStencilEqual: MTLDepthStencilState
    private let depthStencilNotEqual: MTLDepthStencilState

    public init?(device: MTLDevice, baseZipURL: URL?) {
        self.device = device
        self.zipReader = baseZipURL.flatMap { ZipArchiveReader(url: $0) }

        let lonSegs = 32
        let latSegs = 16
        var verts: [Float] = []
        verts.reserveCapacity((lonSegs + 1) * (latSegs + 1) * 5)

        for lat in 0...latSegs {
            let v = Float(lat) / Float(latSegs)
            let phi = (0.5 - v) * Float.pi
            let cosPhi = cosf(phi)
            let sinPhi = sinf(phi)
            for lon in 0...lonSegs {
                let u = Float(lon) / Float(lonSegs)
                let theta = u * 2.0 * Float.pi
                let x = cosPhi * sinf(theta)
                let y = sinPhi
                let z = cosPhi * cosf(theta)
                verts.append(contentsOf: [x, y, z, u, v])
            }
        }

        var indices: [UInt16] = []
        for lat in 0..<latSegs {
            for lon in 0..<lonSegs {
                let a = UInt16(lat * (lonSegs + 1) + lon)
                let b = UInt16((lat + 1) * (lonSegs + 1) + lon)
                let c = UInt16((lat + 1) * (lonSegs + 1) + (lon + 1))
                let d = UInt16(lat * (lonSegs + 1) + (lon + 1))
                indices.append(contentsOf: [a, b, d, b, c, d])
            }
        }

        guard let vb = device.makeBuffer(bytes: verts, length: verts.count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let ib = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            return nil
        }
        self.vertexBuffer = vb
        self.indexBuffer = ib
        self.indexCount = indices.count

        let sDesc = MTLSamplerDescriptor()
        sDesc.minFilter = .linear
        sDesc.magFilter = .linear
        sDesc.sAddressMode = .repeat
        sDesc.tAddressMode = .clampToEdge
        guard let samp = device.makeSamplerState(descriptor: sDesc) else { return nil }
        self.sampler = samp

        let ds0 = MTLDepthStencilDescriptor()
        ds0.depthCompareFunction = .always
        ds0.isDepthWriteEnabled = true  // see far-depth note in the vertex shader
        guard let d0 = device.makeDepthStencilState(descriptor: ds0) else { return nil }
        self.depthNoStencil = d0

        func makeStencilState(_ cmp: MTLCompareFunction) -> MTLDepthStencilState? {
            let ds = MTLDepthStencilDescriptor()
            ds.depthCompareFunction = .always
            ds.isDepthWriteEnabled = true
            let st = MTLStencilDescriptor()
            st.stencilCompareFunction = cmp
            st.readMask = 0xFF
            st.writeMask = 0x00
            ds.frontFaceStencil = st
            ds.backFaceStencil = st
            return device.makeDepthStencilState(descriptor: ds)
        }
        guard let dEq = makeStencilState(.equal),
              let dNeq = makeStencilState(.notEqual) else { return nil }
        self.depthStencilEqual = dEq
        self.depthStencilNotEqual = dNeq
    }

    public func encode(
        encoder: MTLRenderCommandEncoder,
        skyTilePaths: [[String?]],
        background: Int32,
        color: Int32,
        viewProjNoTranslation0: simd_float4x4,
        viewProjNoTranslation1: simd_float4x4 = matrix_identity_float4x4,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        stencilFormat: MTLPixelFormat,
        ampCount: Int = 1,
        useStencil: Bool = false,
        invertStencil: Bool = false,
        reverseZ: Bool = false
    ) {
        let convertSRGB = (colorFormat == .bgra8Unorm_srgb || colorFormat == .rgba8Unorm_srgb)
        guard background >= 0,
              let tex = texture(for: background, color: color, skyTilePaths: skyTilePaths),
              let pipe = pipeline(
                colorFormat: colorFormat,
                depthFormat: depthFormat,
                stencilFormat: stencilFormat,
                ampCount: ampCount,
                convertSRGB: convertSRGB
              ) else {
            return
        }

        var uniforms = SkyUniforms(
            viewProj0: viewProjNoTranslation0,
            viewProj1: viewProjNoTranslation1,
            reverseZ: reverseZ ? 1 : 0
        )
        encoder.setRenderPipelineState(pipe)
        if useStencil {
            encoder.setDepthStencilState(invertStencil ? depthStencilNotEqual : depthStencilEqual)
            encoder.setStencilReferenceValue(1)
        } else {
            encoder.setDepthStencilState(depthNoStencil)
        }
        encoder.setCullMode(.none)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SkyUniforms>.stride, index: 1)
        encoder.setFragmentTexture(tex, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        encoder.drawIndexedPrimitives(
            type: .triangle,
            indexCount: indexCount,
            indexType: .uint16,
            indexBuffer: indexBuffer,
            indexBufferOffset: 0
        )
    }

    private func pipeline(
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        stencilFormat: MTLPixelFormat,
        ampCount: Int,
        convertSRGB: Bool
    ) -> MTLRenderPipelineState? {
        let key = PipelineKey(
            colorFormat: colorFormat,
            depthFormat: depthFormat,
            stencilFormat: stencilFormat,
            ampCount: ampCount,
            convertSRGB: convertSRGB
        )
        if let cached = pipelines[key] { return cached }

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

        struct SkyUniforms {
            float4x4 viewProj0;
            float4x4 viewProj1;
            int reverseZ;
            int _pad0;
            int _pad1;
            int _pad2;
        };

        struct SkyOut {
            float4 position [[position]];
            float2 uv;
        };

        vertex SkyOut sky_vs(uint vid [[vertex_id]],
                             device const float *verts [[buffer(0)]],
                             constant SkyUniforms &u [[buffer(1)]]\(ampParam)) {
            device const float *v = verts + vid * 5;
            SkyOut out;
            float4 pos = \(vpExpr) * float4(v[0], v[1], v[2], 1.0);
            // Far but NOT zero: the visionOS compositor treats depth == 0 (reverse-Z infinity) as
            // "no content" and shows passthrough there, so the sky must carry a small non-zero depth.
            float z = (u.reverseZ != 0) ? (pos.w * 1.0e-5) : (pos.w * 0.9999);
            out.position = float4(pos.x, pos.y, z, pos.w);
            out.uv = float2(v[3], v[4]);
            return out;
        }

        fragment float4 sky_fs(SkyOut in [[stage_in]],
                               texture2d<float> tex [[texture(0)]],
                               sampler samp [[sampler(0)]]) {
            float3 rgb = tex.sample(samp, in.uv).rgb;
            if (kConvertSRGBToLinear) {
                rgb = srgbToLinear(rgb);
            }
            return float4(rgb, 1.0);
        }
        """
        do {
            let lib = try device.makeLibrary(source: src, options: nil)
            let constants = MTLFunctionConstantValues()
            var flag = convertSRGB
            constants.setConstantValue(&flag, type: .bool, index: 0)

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "sky_vs")
            desc.fragmentFunction = try lib.makeFunction(name: "sky_fs", constantValues: constants)
            desc.colorAttachments[0].pixelFormat = colorFormat
            desc.depthAttachmentPixelFormat = depthFormat
            if stencilFormat != .invalid {
                desc.stencilAttachmentPixelFormat = stencilFormat
            }
            if ampCount > 1 {
                desc.maxVertexAmplificationCount = ampCount
            }
            let state = try device.makeRenderPipelineState(descriptor: desc)
            pipelines[key] = state
            return state
        } catch {
            NSLog("[sky] Failed to compile sky dome pipeline: \(error)")
            return nil
        }
    }

    private func texture(for background: Int32, color: Int32, skyTilePaths: [[String?]]) -> MTLTexture? {
        let key = SkyKey(background: background, color: color)
        if let cached = skyTextures[key] { return cached }
        guard let zipReader else { return nil }
        let bgIdx = Int(background)
        guard bgIdx >= 0 && bgIdx < skyTilePaths.count else { return nil }
        let tileRow = skyTilePaths[bgIdx]

        let tileW = 32
        let tileH = 32
        let fullW = tileW * 8
        let fullH = tileH * 8
        var atlas = [UInt8](repeating: 255, count: fullW * fullH * 4)

        let tintR: Float = (color == 0) ? (80.0 / 255.0) : 1.0
        let tintG: Float = (color == 0) ? (100.0 / 255.0) : 1.0
        let tintB: Float = (color == 0) ? (90.0 / 255.0) : 1.0

        var decodedTileCache: [String: [UInt8]] = [:]
        var loadedCount = 0

        for row in 0..<8 {
            for col in 0..<8 {
                let idx = row * 10 + col
                guard idx < tileRow.count, let relPath = tileRow[idx] else { continue }
                let zipEntry = "gfx/" + relPath + ".png"

                let tilePixels: [UInt8]
                if let cached = decodedTileCache[zipEntry] {
                    tilePixels = cached
                } else if let pngData = zipReader.readEntry(zipEntry),
                          let rgba = decodePNGToRGBA32x32(pngData) {
                    decodedTileCache[zipEntry] = rgba
                    tilePixels = rgba
                } else {
                    continue
                }

                loadedCount += 1
                for ty in 0..<tileH {
                    let dstY = row * tileH + ty
                    let dstRowOff = (dstY * fullW + col * tileW) * 4
                    let srcRowOff = ty * tileW * 4
                    for tx in 0..<tileW {
                        let s = srcRowOff + tx * 4
                        let d = dstRowOff + tx * 4
                        atlas[d + 0] = UInt8(min(255, Int(Float(tilePixels[s + 0]) * tintR)))
                        atlas[d + 1] = UInt8(min(255, Int(Float(tilePixels[s + 1]) * tintG)))
                        atlas[d + 2] = UInt8(min(255, Int(Float(tilePixels[s + 2]) * tintB)))
                        atlas[d + 3] = 255
                    }
                }
            }
        }

        guard loadedCount > 0 else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: fullW,
            height: fullH,
            mipmapped: false
        )
        desc.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        atlas.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, fullW, fullH),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: fullW * 4
                )
            }
        }
        skyTextures[key] = tex
        NSLog("[sky] Built 256x256 sky dome texture for bg=%d color=%d (%d/64 tiles)", background, color, loadedCount)
        return tex
    }

    private func decodePNGToRGBA32x32(_ pngData: Data) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        var rgba = [UInt8](repeating: 0, count: 32 * 32 * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 32, height: 32))
        return rgba
    }
}
