import Foundation
import Metal
import os

/// View-independent, thread-safe Metal renderer that encodes draw commands for a `FrameSnapshot`.
/// Uses a `maxFramesInFlight = 3` ring of GPU vertex buffers guarded by a `DispatchSemaphore`
/// so the CPU never overwrites vertex data while the GPU is still reading it.
public final class SnapshotRenderer: @unchecked Sendable {
    public static let maxFramesInFlight = 3
    public static let gameWidth = 1280
    public static let gameHeight = 720

    /// Known shader_ids observed in the Stage 0/1 smoke test (precompiled in background at init).
    public static let knownShaderIDs: [UInt32] = [
        0x00000045, 0x00000200, 0x0000038D, 0x00000551, 0x00000A00,
        0x01045045, 0x01045A00, 0x01081081, 0x01200045, 0x01200200,
        0x01200A00, 0x01A00045, 0x01A00A00, 0x05045045, 0x05A00A00,
    ]

    public struct PipelineKey: Hashable, Sendable {
        public let shaderId: UInt32
        public let blend: Bool
        public let colorFormat: MTLPixelFormat
        public let depthFormat: MTLPixelFormat
        public let stencilFormat: MTLPixelFormat
        public let vertexAmplificationCount: Int
    }

    public struct CompiledShader: @unchecked Sendable {
        public let pipeline: MTLRenderPipelineState
        public let numFloats: Int
        public let usedTex0: Bool
        public let usedTex1: Bool
        public let usedNoise: Bool
    }

    private struct SamplerKey: Hashable {
        let linear: Bool
        let wrapS: Int32
        let wrapT: Int32
        let quality: SM64TextureQualityTier
    }

    private struct GPUTextureEntry {
        let texture: MTLTexture
        let version: Int32
        var mipmapsGenerated: Bool
    }

    public struct EncodeResult {
        public var drawnBatches: Int = 0
        public var droppedBatches: Int = 0
    }

    public let device: MTLDevice
    public let fallbackTexture: MTLTexture

    private let depthStates: [MTLDepthStencilState] // index = (depthTest ? 2 : 0) | (depthWrite ? 1 : 0)

    private var shaderCacheLock = os_unfair_lock_s()
    private var shaderCache: [PipelineKey: CompiledShader] = [:]

    private var samplerCache: [SamplerKey: MTLSamplerState] = [:]
    private var textureCache: [UInt32: GPUTextureEntry] = [:]

    /// Texture filtering quality from `UNITY_OPT_TEXTURES` (defaults to upstream Aniso 8x).
    public var textureQuality: SM64TextureQualityTier = .aniso8x

    // Triple-buffered GPU vertex ring
    private let inFlightSemaphore = DispatchSemaphore(value: maxFramesInFlight)
    private var vertexBuffers: [MTLBuffer?] = Array(repeating: nil, count: maxFramesInFlight)
    private var vertexBufferCapacities: [Int] = Array(repeating: 0, count: maxFramesInFlight)
    private var currentSlot: Int = 0
    private var frameCounter: UInt32 = 0

    // Telemetry for mismatched batches
    private var loggedDroppedShaders = Set<UInt32>()

    public var compiledShaderCount: Int {
        os_unfair_lock_lock(&shaderCacheLock)
        let c = shaderCache.count
        os_unfair_lock_unlock(&shaderCacheLock)
        return c
    }

    public init?(device: MTLDevice, precompileColorFormat: MTLPixelFormat = .bgra8Unorm, precompileDepthFormat: MTLPixelFormat = .depth32Float) {
        self.device = device

        // 1x1 white fallback texture
        let fbDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        fbDesc.usage = .shaderRead
        guard let fbTex = device.makeTexture(descriptor: fbDesc) else { return nil }
        var whitePixel: [UInt8] = [255, 255, 255, 255]
        fbTex.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            withBytes: &whitePixel,
            bytesPerRow: 4
        )
        self.fallbackTexture = fbTex

        // Prebuild 4 depth-stencil states (GL_LEQUAL when depthTest is enabled)
        var builtDepthStates: [MTLDepthStencilState] = []
        for idx in 0..<4 {
            let test = (idx & 2) != 0
            let write = (idx & 1) != 0
            let ds = MTLDepthStencilDescriptor()
            ds.depthCompareFunction = test ? .lessEqual : .always
            ds.isDepthWriteEnabled = write
            guard let state = device.makeDepthStencilState(descriptor: ds) else { return nil }
            builtDepthStates.append(state)
        }
        self.depthStates = builtDepthStates

        // Background precompilation of the 15 known shader_ids to avoid first-frame hitching
        precompileKnownShaders(colorFormat: precompileColorFormat, depthFormat: precompileDepthFormat)
    }

    private func precompileKnownShaders(colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var count = 0
            for sid in Self.knownShaderIDs {
                for blend in [false, true] {
                    if self.compiledFlatShader(
                        shaderId: sid,
                        blend: blend,
                        colorFormat: colorFormat,
                        depthFormat: depthFormat
                    ) != nil {
                        count += 1
                    }
                }
            }
            NSLog("[render] Background precompiled %d flat pipelines (%d known shader_ids)", count, Self.knownShaderIDs.count)
        }
    }

    /// Acquires the next in-flight GPU buffer slot and registers completion signaling on `commandBuffer`.
    /// Must be called once per frame before encoding draw calls that upload per-frame vertex data.
    public func beginFrame(commandBuffer: MTLCommandBuffer) -> Int {
        inFlightSemaphore.wait()
        let slot = currentSlot
        currentSlot = (currentSlot + 1) % Self.maxFramesInFlight
        let sem = inFlightSemaphore
        commandBuffer.addCompletedHandler { _ in
            sem.signal()
        }
        return slot
    }

    public func syncTextures(
        snapshot: FrameSnapshot,
        textureStore: SM64TextureStore,
        commandBuffer: MTLCommandBuffer? = nil
    ) {
        var pendingMipTextures: [MTLTexture] = []
        for (texId, version) in snapshot.usedTextures {
            if let existing = textureCache[texId], existing.version == version {
                if !existing.mipmapsGenerated && existing.texture.mipmapLevelCount > 1 && commandBuffer != nil {
                    pendingMipTextures.append(existing.texture)
                    textureCache[texId]?.mipmapsGenerated = true
                }
                continue
            }
            guard let texData = textureStore.get(id: texId) else { continue }
            let wantMips = (texData.width > 1 || texData.height > 1)
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: texData.width,
                height: texData.height,
                mipmapped: wantMips
            )
            desc.usage = .shaderRead
            guard let mtlTex = device.makeTexture(descriptor: desc) else { continue }
            texData.rgba.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    mtlTex.replace(
                        region: MTLRegionMake2D(0, 0, texData.width, texData.height),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: texData.width * 4
                    )
                }
            }
            var mipsDone = !wantMips || mtlTex.mipmapLevelCount <= 1
            if !mipsDone && commandBuffer != nil {
                pendingMipTextures.append(mtlTex)
                mipsDone = true
            }
            textureCache[texId] = GPUTextureEntry(texture: mtlTex, version: texData.version, mipmapsGenerated: mipsDone)
        }
        if !pendingMipTextures.isEmpty, let cb = commandBuffer, let blit = cb.makeBlitCommandEncoder() {
            for tex in pendingMipTextures {
                blit.generateMipmaps(for: tex)
            }
            blit.endEncoding()
        }
    }

    public func gpuTexture(for id: UInt32) -> MTLTexture {
        textureCache[id]?.texture ?? fallbackTexture
    }

    public func uploadVertices(_ vertices: [Float], slot: Int) -> MTLBuffer? {
        guard !vertices.isEmpty else { return nil }
        let byteLength = vertices.count * MemoryLayout<Float>.stride
        if vertexBuffers[slot] == nil || vertexBufferCapacities[slot] < byteLength {
            let newCap = max(byteLength, 1024 * 1024)
            vertexBuffers[slot] = device.makeBuffer(length: newCap, options: .storageModeShared)
            vertexBufferCapacities[slot] = newCap
        }
        guard let buf = vertexBuffers[slot] else { return nil }
        vertices.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(buf.contents(), src, byteLength)
            }
        }
        return buf
    }

    /// Encodes flat 2D clip-space rendering (1280x720) into `renderPassDescriptor`.
    @discardableResult
    public func encodeFlatPass(
        snapshot: FrameSnapshot,
        textureStore: SM64TextureStore,
        commandBuffer: MTLCommandBuffer,
        renderPassDescriptor: MTLRenderPassDescriptor,
        slot: Int,
        colorFormat: MTLPixelFormat = .bgra8Unorm,
        depthFormat: MTLPixelFormat = .depth32Float
    ) -> EncodeResult {
        var result = EncodeResult()
        syncTextures(snapshot: snapshot, textureStore: textureStore, commandBuffer: commandBuffer)
        frameCounter &+= 1

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return result
        }
        defer { encoder.endEncoding() }

        guard let vbuf = uploadVertices(snapshot.vertices, slot: slot), !snapshot.batches.isEmpty else {
            return result
        }
        encoder.setVertexBuffer(vbuf, offset: 0, index: 0)
        encoder.setCullMode(.none)

        var frameCountFloat = Float(frameCounter)

        for batch in snapshot.batches {
            guard batch.triangle_count > 0, batch.float_count > 0 else { continue }
            guard let shader = compiledFlatShader(
                shaderId: batch.shader_id,
                blend: batch.blend != 0,
                colorFormat: colorFormat,
                depthFormat: depthFormat
            ) else {
                result.droppedBatches += 1
                continue
            }

            let expectedFloats = Int(batch.triangle_count) * 3 * shader.numFloats
            if expectedFloats != Int(batch.float_count) {
                result.droppedBatches += 1
                if loggedDroppedShaders.insert(batch.shader_id).inserted {
                    NSLog(
                        "[render] Dropped batch for shader_id=0x%08X: float_count=%d != expected %d (tris=%d, stride=%d)",
                        batch.shader_id, batch.float_count, expectedFloats, batch.triangle_count, shader.numFloats
                    )
                }
                continue
            }

            let vx = Int(batch.viewport.0)
            let vy = Int(batch.viewport.1)
            let vw = Int(batch.viewport.2)
            let vh = Int(batch.viewport.3)
            guard vw > 0, vh > 0 else { continue }
            let metalVP = MTLViewport(
                originX: Double(vx),
                originY: Double(Self.gameHeight - (vy + vh)),
                width: Double(vw),
                height: Double(vh),
                znear: 0.0,
                zfar: 1.0
            )
            encoder.setViewport(metalVP)

            let sx = Int(batch.scissor.0)
            let sy = Int(batch.scissor.1)
            let sw = Int(batch.scissor.2)
            let sh = Int(batch.scissor.3)
            let flippedY = Self.gameHeight - (sy + sh)
            let x0 = max(0, min(Self.gameWidth, sx))
            let y0 = max(0, min(Self.gameHeight, flippedY))
            let x1 = max(0, min(Self.gameWidth, sx + sw))
            let y1 = max(0, min(Self.gameHeight, flippedY + sh))
            guard x1 > x0, y1 > y0 else { continue }
            encoder.setScissorRect(MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))

            encoder.setRenderPipelineState(shader.pipeline)
            let dsIdx = (batch.depth_test != 0 ? 2 : 0) | (batch.depth_write != 0 ? 1 : 0)
            encoder.setDepthStencilState(depthStates[dsIdx])

            if batch.decal != 0 {
                encoder.setDepthBias(-2.0, slopeScale: -2.0, clamp: 0.0)
            } else {
                encoder.setDepthBias(0.0, slopeScale: 0.0, clamp: 0.0)
            }

            if shader.usedTex0 {
                encoder.setFragmentTexture(gpuTexture(for: batch.texture0), index: 0)
                encoder.setFragmentSamplerState(
                    samplerState(linear: batch.filter0 != 0, wrapS: batch.wraps0, wrapT: batch.wrapt0),
                    index: 0
                )
            }
            if shader.usedTex1 {
                encoder.setFragmentTexture(gpuTexture(for: batch.texture1), index: 1)
                encoder.setFragmentSamplerState(
                    samplerState(linear: batch.filter1 != 0, wrapS: batch.wraps1, wrapT: batch.wrapt1),
                    index: 1
                )
            }
            if shader.usedNoise {
                encoder.setFragmentBytes(&frameCountFloat, length: MemoryLayout<Float>.stride, index: 0)
            }

            let byteOffset = Int(batch.first_float) * MemoryLayout<Float>.stride
            encoder.setVertexBufferOffset(byteOffset, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Int(batch.triangle_count) * 3)
            result.drawnBatches += 1
        }

        return result
    }

    // MARK: - Sampler Cache

    private func addressMode(for cm: Int32) -> MTLSamplerAddressMode {
        if (cm & 0x2) != 0 { return .clampToEdge }
        return (cm & 0x1) != 0 ? .mirrorRepeat : .repeat
    }

    public func samplerDescriptor(
        linear: Bool,
        wrapS: Int32,
        wrapT: Int32,
        quality: SM64TextureQualityTier? = nil
    ) -> MTLSamplerDescriptor {
        let tier = quality ?? textureQuality
        let desc = MTLSamplerDescriptor()
        let filter: MTLSamplerMinMagFilter = linear ? .linear : .nearest
        desc.minFilter = filter
        desc.magFilter = filter
        desc.mipFilter = tier.usesMipmaps ? .linear : .notMipmapped
        desc.maxAnisotropy = tier.maxAnisotropy
        desc.sAddressMode = addressMode(for: wrapS)
        desc.tAddressMode = addressMode(for: wrapT)
        return desc
    }

    public func samplerState(linear: Bool, wrapS: Int32, wrapT: Int32) -> MTLSamplerState {
        let tier = textureQuality
        let key = SamplerKey(linear: linear, wrapS: wrapS, wrapT: wrapT, quality: tier)
        if let cached = samplerCache[key] { return cached }
        let desc = samplerDescriptor(linear: linear, wrapS: wrapS, wrapT: wrapT, quality: tier)
        let state = device.makeSamplerState(descriptor: desc)!
        samplerCache[key] = state
        return state
    }

    // MARK: - Color Combiner MSL Shader Generator

    public func compiledFlatShader(
        shaderId: UInt32,
        blend: Bool,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat
    ) -> CompiledShader? {
        let key = PipelineKey(
            shaderId: shaderId,
            blend: blend,
            colorFormat: colorFormat,
            depthFormat: depthFormat,
            stencilFormat: .invalid,
            vertexAmplificationCount: 1
        )
        os_unfair_lock_lock(&shaderCacheLock)
        if let cached = shaderCache[key] {
            os_unfair_lock_unlock(&shaderCacheLock)
            return cached
        }
        os_unfair_lock_unlock(&shaderCacheLock)

        let generated = Self.generateFlatMSL(shaderId: shaderId)
        do {
            let lib = try device.makeLibrary(source: generated.source, options: nil)
            let pDesc = MTLRenderPipelineDescriptor()
            pDesc.vertexFunction = lib.makeFunction(name: "sm64_vs")
            pDesc.fragmentFunction = lib.makeFunction(name: "sm64_fs")
            pDesc.colorAttachments[0].pixelFormat = colorFormat
            pDesc.depthAttachmentPixelFormat = depthFormat
            if blend {
                pDesc.colorAttachments[0].isBlendingEnabled = true
                pDesc.colorAttachments[0].rgbBlendOperation = .add
                pDesc.colorAttachments[0].alphaBlendOperation = .add
                pDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                pDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                pDesc.colorAttachments[0].sourceAlphaBlendFactor = .sourceAlpha
                pDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            let pipeline = try device.makeRenderPipelineState(descriptor: pDesc)
            let compiled = CompiledShader(
                pipeline: pipeline,
                numFloats: generated.numFloats,
                usedTex0: generated.usedTex0,
                usedTex1: generated.usedTex1,
                usedNoise: generated.usedNoise
            )
            os_unfair_lock_lock(&shaderCacheLock)
            shaderCache[key] = compiled
            os_unfair_lock_unlock(&shaderCacheLock)
            return compiled
        } catch {
            NSLog("[render] Failed to compile MSL for shader_id=0x%08X: \(error)\n%@", shaderId, generated.source)
            return nil
        }
    }

    public static func shaderItemExpr(
        _ item: UInt32,
        withAlpha: Bool,
        onlyAlpha: Bool,
        inputsHaveAlpha: Bool,
        hintSingle: Bool
    ) -> String {
        if !onlyAlpha {
            switch item {
            case 0: return withAlpha ? "float4(0.0, 0.0, 0.0, 0.0)" : "float3(0.0, 0.0, 0.0)"
            case 1: return withAlpha || !inputsHaveAlpha ? "in.vInput1" : "in.vInput1.rgb"
            case 2: return withAlpha || !inputsHaveAlpha ? "in.vInput2" : "in.vInput2.rgb"
            case 3: return withAlpha || !inputsHaveAlpha ? "in.vInput3" : "in.vInput3.rgb"
            case 4: return withAlpha || !inputsHaveAlpha ? "in.vInput4" : "in.vInput4.rgb"
            case 5: return withAlpha ? "texVal0" : "texVal0.rgb"
            case 6:
                if hintSingle { return "texVal0.a" }
                return withAlpha ? "float4(texVal0.a)" : "float3(texVal0.a)"
            case 7: return withAlpha ? "texVal1" : "texVal1.rgb"
            default: return withAlpha ? "float4(0.0)" : "float3(0.0)"
            }
        } else {
            switch item {
            case 0: return "0.0"
            case 1: return "in.vInput1.a"
            case 2: return "in.vInput2.a"
            case 3: return "in.vInput3.a"
            case 4: return "in.vInput4.a"
            case 5, 6: return "texVal0.a"
            case 7: return "texVal1.a"
            default: return "0.0"
            }
        }
    }

    public static func formulaExpr(
        c: [[UInt32]],
        onlyAlpha: Bool,
        doSingle: Bool,
        doMultiply: Bool,
        doMix: Bool,
        withAlpha: Bool,
        optAlpha: Bool
    ) -> String {
        let row = onlyAlpha ? 1 : 0
        if doSingle {
            return shaderItemExpr(c[row][3], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: false)
        } else if doMultiply {
            let a = shaderItemExpr(c[row][0], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: false)
            let b = shaderItemExpr(c[row][2], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: true)
            return "(\(a) * \(b))"
        } else if doMix {
            let x = shaderItemExpr(c[row][1], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: false)
            let y = shaderItemExpr(c[row][0], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: false)
            let t = shaderItemExpr(c[row][2], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: true)
            return "mix(\(x), \(y), \(t))"
        } else {
            let a = shaderItemExpr(c[row][0], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: false)
            let b = shaderItemExpr(c[row][1], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: false)
            let m = shaderItemExpr(c[row][2], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: true)
            let d = shaderItemExpr(c[row][3], withAlpha: withAlpha, onlyAlpha: onlyAlpha, inputsHaveAlpha: optAlpha, hintSingle: false)
            return "((\(a) - \(b)) * \(m) + \(d))"
        }
    }

    public static func generateFlatMSL(shaderId: UInt32) -> (source: String, numFloats: Int, usedTex0: Bool, usedTex1: Bool, usedNoise: Bool) {
        var c: [[UInt32]] = [[0, 0, 0, 0], [0, 0, 0, 0]]
        for i in 0..<4 {
            c[0][i] = (shaderId >> (i * 3)) & 7
            c[1][i] = (shaderId >> (12 + i * 3)) & 7
        }
        let optAlpha = (shaderId & (1 << 24)) != 0
        let optFog = (shaderId & (1 << 25)) != 0
        let optTextureEdge = (shaderId & (1 << 26)) != 0
        let optNoise = (shaderId & (1 << 27)) != 0

        var usedTex0 = false
        var usedTex1 = false
        var numInputs = 0
        for i in 0..<2 {
            for j in 0..<4 {
                let item = c[i][j]
                if item >= 1 && item <= 4 && Int(item) > numInputs {
                    numInputs = Int(item)
                }
                if item == 5 || item == 6 { usedTex0 = true }
                if item == 7 { usedTex1 = true }
            }
        }

        let doSingle = [c[0][2] == 0, c[1][2] == 0]
        let doMultiply = [c[0][1] == 0 && c[0][3] == 0, c[1][1] == 0 && c[1][3] == 0]
        let doMix = [c[0][1] == c[0][3], c[1][1] == c[1][3]]
        let colorAlphaSame = (shaderId & 0xFFF) == ((shaderId >> 12) & 0xFFF)
        let usedNoise = optAlpha && optNoise

        var offset = 4
        var vOutFields = "    float4 position [[position]];\n"
        var vBody = "    out.position = float4(v[0], v[1], (v[2] + v[3]) * 0.5, v[3]);\n"

        if usedTex0 || usedTex1 {
            vOutFields += "    float2 vTexCoord;\n"
            vBody += "    out.vTexCoord = float2(v[\(offset)], v[\(offset + 1)]);\n"
            offset += 2
        }
        if optFog {
            vOutFields += "    float4 vFog;\n"
            vBody += "    out.vFog = float4(v[\(offset)], v[\(offset + 1)], v[\(offset + 2)], v[\(offset + 3)]);\n"
            offset += 4
        }
        for i in 0..<numInputs {
            if optAlpha {
                vOutFields += "    float4 vInput\(i + 1);\n"
                vBody += "    out.vInput\(i + 1) = float4(v[\(offset)], v[\(offset + 1)], v[\(offset + 2)], v[\(offset + 3)]);\n"
                offset += 4
            } else {
                vOutFields += "    float3 vInput\(i + 1);\n"
                vBody += "    out.vInput\(i + 1) = float3(v[\(offset)], v[\(offset + 1)], v[\(offset + 2)]);\n"
                offset += 3
            }
        }
        let numFloats = offset

        var fParams = "VOut in [[stage_in]]"
        if usedTex0 {
            fParams += ", texture2d<float> uTex0 [[texture(0)]], sampler uSamp0 [[sampler(0)]]"
        }
        if usedTex1 {
            fParams += ", texture2d<float> uTex1 [[texture(1)]], sampler uSamp1 [[sampler(1)]]"
        }
        if usedNoise {
            fParams += ", constant float &frame_count [[buffer(0)]]"
        }

        var fBody = ""
        if usedTex0 {
            fBody += "    float4 texVal0 = uTex0.sample(uSamp0, in.vTexCoord);\n"
        }
        if usedTex1 {
            fBody += "    float4 texVal1 = uTex1.sample(uSamp1, in.vTexCoord);\n"
        }

        if !colorAlphaSame && optAlpha {
            let rgbExpr = formulaExpr(c: c, onlyAlpha: false, doSingle: doSingle[0], doMultiply: doMultiply[0], doMix: doMix[0], withAlpha: false, optAlpha: true)
            let aExpr = formulaExpr(c: c, onlyAlpha: true, doSingle: doSingle[1], doMultiply: doMultiply[1], doMix: doMix[1], withAlpha: true, optAlpha: true)
            fBody += "    float4 texel = float4(\(rgbExpr), \(aExpr));\n"
        } else {
            let expr = formulaExpr(c: c, onlyAlpha: false, doSingle: doSingle[0], doMultiply: doMultiply[0], doMix: doMix[0], withAlpha: optAlpha, optAlpha: optAlpha)
            fBody += optAlpha ? "    float4 texel = \(expr);\n" : "    float3 texel = \(expr);\n"
        }

        if optTextureEdge && optAlpha {
            fBody += "    if (texel.a > 0.3) { texel.a = 1.0; } else { discard_fragment(); }\n"
        }
        if optFog {
            if optAlpha {
                fBody += "    texel = float4(mix(texel.rgb, in.vFog.rgb, in.vFog.a), texel.a);\n"
            } else {
                fBody += "    texel = mix(texel, in.vFog.rgb, in.vFog.a);\n"
            }
        }
        if usedNoise {
            fBody += "    texel.a *= floor(sm64_random(floor(float3(in.position.xy, frame_count))) + 0.5);\n"
        }
        fBody += optAlpha ? "    return texel;\n" : "    return float4(texel, 1.0);\n"

        let noiseHelper = usedNoise ? """
        static float sm64_random(float3 value) {
            float r = dot(sin(value), float3(12.9898, 78.233, 37.719));
            return fract(sin(r) * 143758.5453);
        }
        """ : ""

        let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct VOut {
        \(vOutFields)};

        \(noiseHelper)

        vertex VOut sm64_vs(uint vid [[vertex_id]], device const float *verts [[buffer(0)]]) {
            device const float *v = verts + vid * \(numFloats);
            VOut out;
        \(vBody)    return out;
        }

        fragment float4 sm64_fs(\(fParams)) {
        \(fBody)}
        """
        return (source, numFloats, usedTex0, usedTex1, usedNoise)
    }
}
