import CoreGraphics
import Foundation
import ImageIO
import Metal
import MetalKit
import UniformTypeIdentifiers

/// Thin `MTKViewDelegate` wrapper around `SnapshotRenderer` for flat 1280x720 offscreen rendering + aspect-fit present.
public final class SM64MetalRenderer: NSObject, MTKViewDelegate {
    public static let gameWidth = SnapshotRenderer.gameWidth
    public static let gameHeight = SnapshotRenderer.gameHeight

    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let snapshotRenderer: SnapshotRenderer
    private weak var gameLoop: GameLoop?

    private let offscreenColor: MTLTexture
    private let offscreenDepth: MTLTexture
    private let presentPipeline: MTLRenderPipelineState
    private let presentSampler: MTLSamplerState

    // Frame pacing & telemetry (12 ms delay fits inside the 3-slot 60 Hz ring buffer span)
    public var fixedDelaySeconds: Double = 0.012
    private var lastRenderedSequence: UInt64 = 0
    private var statsWindowStart: Double = MachClock.nowSeconds()
    private var windowRenderedFrames: UInt64 = 0
    private var windowRepeatedSnapshots: UInt64 = 0
    private var windowSkippedSnapshots: UInt64 = 0
    private var windowDroppedBatches: UInt64 = 0

    public private(set) var totalRenderedFrames: UInt64 = 0
    public private(set) var totalRepeatedSnapshots: UInt64 = 0
    public private(set) var totalSkippedSnapshots: UInt64 = 0
    public private(set) var totalDroppedBatches: UInt64 = 0

    public init?(device: MTLDevice, gameLoop: GameLoop) {
        self.device = device
        guard let queue = device.makeCommandQueue(),
              let coreRenderer = SnapshotRenderer(device: device) else {
            return nil
        }
        self.commandQueue = queue
        self.snapshotRenderer = coreRenderer
        self.gameLoop = gameLoop

        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Self.gameWidth,
            height: Self.gameHeight,
            mipmapped: false
        )
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .shared
        guard let colorTex = device.makeTexture(descriptor: colorDesc) else { return nil }
        self.offscreenColor = colorTex

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: Self.gameWidth,
            height: Self.gameHeight,
            mipmapped: false
        )
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private
        guard let depthTex = device.makeTexture(descriptor: depthDesc) else { return nil }
        self.offscreenDepth = depthTex

        let presentSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct PresentOut {
            float4 position [[position]];
            float2 uv;
        };

        struct PresentParams {
            float2 scale;
        };

        vertex PresentOut present_vs(uint vid [[vertex_id]], constant PresentParams &params [[buffer(0)]]) {
            const float2 pos[4] = {
                float2(-1.0, -1.0),
                float2( 1.0, -1.0),
                float2(-1.0,  1.0),
                float2( 1.0,  1.0)
            };
            const float2 uv[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };
            PresentOut out;
            out.position = float4(pos[vid] * params.scale, 0.0, 1.0);
            out.uv = uv[vid];
            return out;
        }

        fragment float4 present_fs(PresentOut in [[stage_in]],
                                   texture2d<float> tex [[texture(0)]],
                                   sampler samp [[sampler(0)]]) {
            return tex.sample(samp, in.uv);
        }
        """
        do {
            let lib = try device.makeLibrary(source: presentSource, options: nil)
            let pDesc = MTLRenderPipelineDescriptor()
            pDesc.vertexFunction = lib.makeFunction(name: "present_vs")
            pDesc.fragmentFunction = lib.makeFunction(name: "present_fs")
            pDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.presentPipeline = try device.makeRenderPipelineState(descriptor: pDesc)
        } catch {
            NSLog("[render] Failed to build present pipeline: \(error)")
            return nil
        }

        let psDesc = MTLSamplerDescriptor()
        psDesc.minFilter = .linear
        psDesc.magFilter = .linear
        psDesc.sAddressMode = .clampToEdge
        psDesc.tAddressMode = .clampToEdge
        guard let ps = device.makeSamplerState(descriptor: psDesc) else { return nil }
        self.presentSampler = ps

        super.init()
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard let gameLoop else { return }

        let now = MachClock.nowSeconds()
        let targetTime = now - fixedDelaySeconds
        guard let snapshot = gameLoop.ringBuffer.select(for: targetTime) else {
            return
        }

        if snapshot.sequence == lastRenderedSequence {
            windowRepeatedSnapshots += 1
            totalRepeatedSnapshots += 1
        } else if lastRenderedSequence != 0 && snapshot.sequence > lastRenderedSequence + 1 {
            let skipped = snapshot.sequence - lastRenderedSequence - 1
            windowSkippedSnapshots += skipped
            totalSkippedSnapshots += skipped
        }
        lastRenderedSequence = snapshot.sequence
        windowRenderedFrames += 1
        totalRenderedFrames += 1

        guard let drawable = view.currentDrawable,
              let viewPassDesc = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        let slot = snapshotRenderer.beginFrame(commandBuffer: commandBuffer)
        let offscreenPass = makeOffscreenPassDescriptor()
        let encodeResult = snapshotRenderer.encodeFlatPass(
            snapshot: snapshot,
            textureStore: gameLoop.textureStore,
            commandBuffer: commandBuffer,
            renderPassDescriptor: offscreenPass,
            slot: slot
        )
        windowDroppedBatches += UInt64(encodeResult.droppedBatches)
        totalDroppedBatches += UInt64(encodeResult.droppedBatches)

        encodePresentPass(
            commandBuffer: commandBuffer,
            renderPassDescriptor: viewPassDesc,
            drawableSize: view.drawableSize
        )

        commandBuffer.present(drawable)
        commandBuffer.commit()

        if now - statsWindowStart >= 1.0 {
            let elapsed = now - statsWindowStart
            let fps = Double(windowRenderedFrames) / elapsed
            let audioBuf = gameLoop.audio?.bufferedFrames ?? 0
            let underruns = gameLoop.audio?.underrunCount ?? 0
            NSLog(
                "[stats] fps=%.1f total_frames=%llu repeated=%llu skipped=%llu dropped_batches=%llu stage=%d err=%d audio_buf=%d audio_underruns=%llu shaders=%d",
                fps,
                totalRenderedFrames,
                windowRepeatedSnapshots,
                windowSkippedSnapshots,
                windowDroppedBatches,
                snapshot.stage,
                snapshot.bridgeError,
                audioBuf,
                underruns,
                snapshotRenderer.compiledShaderCount
            )
            statsWindowStart = now
            windowRenderedFrames = 0
            windowRepeatedSnapshots = 0
            windowSkippedSnapshots = 0
            windowDroppedBatches = 0
        }
    }

    public func renderOffscreenAndSavePNG(snapshot: FrameSnapshot, textureStore: SM64TextureStore, to url: URL) throws {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw NSError(domain: "SM64MetalRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "No command buffer"])
        }
        let slot = snapshotRenderer.beginFrame(commandBuffer: commandBuffer)
        let offscreenPass = makeOffscreenPassDescriptor()
        snapshotRenderer.encodeFlatPass(
            snapshot: snapshot,
            textureStore: textureStore,
            commandBuffer: commandBuffer,
            renderPassDescriptor: offscreenPass,
            slot: slot
        )
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        try Self.saveBGRA8Texture(offscreenColor, to: url)
    }

    public static func saveBGRA8Texture(_ texture: MTLTexture, to url: URL) throws {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        texture.getBytes(
            &pixels,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let b = pixels[i]
            pixels[i] = pixels[i + 2]
            pixels[i + 2] = b
            pixels[i + 3] = 255
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw NSError(domain: "SM64MetalRenderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to build CGImage"])
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "SM64MetalRenderer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        if !CGImageDestinationFinalize(dest) {
            throw NSError(domain: "SM64MetalRenderer", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to write PNG"])
        }
    }

    private func makeOffscreenPassDescriptor() -> MTLRenderPassDescriptor {
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = offscreenColor
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        passDesc.depthAttachment.texture = offscreenDepth
        passDesc.depthAttachment.loadAction = .clear
        passDesc.depthAttachment.storeAction = .dontCare
        passDesc.depthAttachment.clearDepth = 1.0
        return passDesc
    }

    private func encodePresentPass(
        commandBuffer: MTLCommandBuffer,
        renderPassDescriptor: MTLRenderPassDescriptor,
        drawableSize: CGSize
    ) {
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else { return }
        defer { encoder.endEncoding() }

        let dstAspect = drawableSize.height > 0 ? Float(drawableSize.width / drawableSize.height) : (16.0 / 9.0)
        let srcAspect = Float(Self.gameWidth) / Float(Self.gameHeight)
        var scale = SIMD2<Float>(1.0, 1.0)
        if dstAspect > srcAspect {
            scale.x = srcAspect / dstAspect
        } else {
            scale.y = dstAspect / srcAspect
        }

        encoder.setRenderPipelineState(presentPipeline)
        encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        encoder.setFragmentTexture(offscreenColor, index: 0)
        encoder.setFragmentSamplerState(presentSampler, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
}
