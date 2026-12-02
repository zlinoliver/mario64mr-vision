import Foundation
import Metal
import MetalKit
import simd

/// macOS 3D world-space debug renderer (free-flying camera + side-by-side 6.4 cm stereo mode).
public final class WorldDebugRenderer: NSObject, MTKViewDelegate {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let snapshotRenderer: SnapshotRenderer
    public let worldRenderer: WorldSpaceRenderer
    private weak var gameLoop: GameLoop?

    // Free camera in SM64 game units (initialized from first Castle Grounds camera)
    public var camPos = SIMD3<Float>(0, 900, 3500)
    public var camYaw: Float = 0.0
    public var camPitch: Float = -0.25
    public var stereoSideBySide: Bool = false
    private var initializedFromGameCam = false

    public var fixedDelaySeconds: Double = 0.012

    public init?(device: MTLDevice, gameLoop: GameLoop, baseZipURL: URL?) {
        self.device = device
        guard let queue = device.makeCommandQueue(),
              let snap = SnapshotRenderer(device: device),
              let world = WorldSpaceRenderer(snapshotRenderer: snap, baseZipURL: baseZipURL) else {
            return nil
        }
        self.commandQueue = queue
        self.snapshotRenderer = snap
        self.worldRenderer = world
        self.gameLoop = gameLoop
        super.init()
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func moveCamera(forward: Float, right: Float, up: Float) {
        let dir = SIMD3<Float>(
            -sinf(camYaw) * cosf(camPitch),
            sinf(camPitch),
            -cosf(camYaw) * cosf(camPitch)
        )
        let rightVec = simd_normalize(simd_cross(dir, SIMD3<Float>(0, 1, 0)))
        camPos += dir * forward + rightVec * right + SIMD3<Float>(0, 1, 0) * up
    }

    public func rotateCamera(deltaYaw: Float, deltaPitch: Float) {
        camYaw += deltaYaw
        camPitch = max(-1.45, min(1.45, camPitch + deltaPitch))
    }

    public func draw(in view: MTKView) {
        guard let gameLoop else { return }
        let targetTime = MachClock.nowSeconds() - fixedDelaySeconds
        guard let snapshot = gameLoop.ringBuffer.select(for: targetTime) else { return }

        if !initializedFromGameCam && snapshot.stage == 3 {
            let gameCam = SM64WorldMath.matrixFromBridge(snapshot.camera)
            let camInv = gameCam.inverse
            let gPos = SIMD3<Float>(camInv.columns.3.x, camInv.columns.3.y, camInv.columns.3.z)
            camPos = gPos + SIMD3<Float>(600, 450, 400)
            initializedFromGameCam = true
        }

        guard let drawable = view.currentDrawable,
              let passDesc = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.08, green: 0.1, blue: 0.14, alpha: 1.0)
        passDesc.depthAttachment.loadAction = .clear
        passDesc.depthAttachment.clearDepth = 1.0

        let slot = snapshotRenderer.beginFrame(commandBuffer: commandBuffer)
        let w = Double(view.drawableSize.width)
        let h = Double(view.drawableSize.height)
        guard w > 0, h > 0 else { return }

        let forward = SIMD3<Float>(
            -sinf(camYaw) * cosf(camPitch),
            sinf(camPitch),
            -cosf(camYaw) * cosf(camPitch)
        )
        let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else { return }
        defer { encoder.endEncoding() }

        if stereoSideBySide {
            // 6.4 cm IPD converted to game units (~94 game units at 1000 units = 0.679 m)
            let halfIPD: Float = 0.032 / (0.679 / 1000.0)
            let halfW = w * 0.5
            let aspect = Float(halfW / h)
            let proj = SM64WorldMath.perspectiveRH(fovyRadians: 60.0 * .pi / 180.0, aspect: aspect, near: 20.0, far: 40000.0)

            for eyeIdx in 0..<2 {
                let offset: Float = (eyeIdx == 0) ? -halfIPD : halfIPD
                let eyePos = camPos + right * offset
                let viewMtx = SM64WorldMath.lookAtRH(eye: eyePos, target: eyePos + forward * 1000.0, up: SIMD3(0, 1, 0))
                var viewNoTrans = viewMtx
                viewNoTrans.columns.3 = SIMD4<Float>(0, 0, 0, 1)

                encoder.setViewport(MTLViewport(originX: Double(eyeIdx) * halfW, originY: 0, width: halfW, height: h, znear: 0, zfar: 1))
                encoder.setScissorRect(MTLScissorRect(x: Int(Double(eyeIdx) * halfW), y: 0, width: Int(halfW), height: Int(h)))

                let params = WorldSpaceRenderer.ViewParams(
                    worldToClip0: proj * viewMtx,
                    reverseZ: false,
                    useStencil: false,
                    colorFormat: view.colorPixelFormat,
                    depthFormat: view.depthStencilPixelFormat
                )
                worldRenderer.encodeWorldAndHUD(
                    encoder: encoder,
                    snapshot: snapshot,
                    skyTilePaths: gameLoop.skyTilePaths,
                    textureStore: gameLoop.textureStore,
                    slot: slot,
                    params: params,
                    skyViewProj0: proj * viewNoTrans,
                    drawHUD: false
                )
            }
        } else {
            let aspect = Float(w / h)
            let proj = SM64WorldMath.perspectiveRH(fovyRadians: 60.0 * .pi / 180.0, aspect: aspect, near: 20.0, far: 40000.0)
            let viewMtx = SM64WorldMath.lookAtRH(eye: camPos, target: camPos + forward * 1000.0, up: SIMD3(0, 1, 0))
            var viewNoTrans = viewMtx
            viewNoTrans.columns.3 = SIMD4<Float>(0, 0, 0, 1)

            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: w, height: h, znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: Int(w), height: Int(h)))

            let params = WorldSpaceRenderer.ViewParams(
                worldToClip0: proj * viewMtx,
                reverseZ: false,
                useStencil: false,
                colorFormat: view.colorPixelFormat,
                depthFormat: view.depthStencilPixelFormat
            )
            worldRenderer.encodeWorldAndHUD(
                encoder: encoder,
                snapshot: snapshot,
                skyTilePaths: gameLoop.skyTilePaths,
                textureStore: gameLoop.textureStore,
                slot: slot,
                params: params,
                skyViewProj0: proj * viewNoTrans,
                drawHUD: false
            )
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// Renders an offscreen PNG from a fixed debug camera (mono or side-by-side stereo 6.4 cm IPD).
    public func renderOffscreenDebugPNG(
        snapshot: FrameSnapshot,
        skyTilePaths: [[String?]],
        textureStore: SM64TextureStore,
        eye: SIMD3<Float>,
        target: SIMD3<Float>,
        stereoSideBySide: Bool,
        width: Int = 1280,
        height: Int = 720,
        to url: URL
    ) throws {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .shared
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        depthDesc.usage = .renderTarget
        depthDesc.storageMode = .private

        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw NSError(domain: "WorldDebugRenderer", code: 1)
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = colorTex
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.08, green: 0.1, blue: 0.14, alpha: 1.0)
        passDesc.depthAttachment.texture = depthTex
        passDesc.depthAttachment.loadAction = .clear
        passDesc.depthAttachment.storeAction = .dontCare
        passDesc.depthAttachment.clearDepth = 1.0

        let slot = snapshotRenderer.beginFrame(commandBuffer: commandBuffer)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            throw NSError(domain: "WorldDebugRenderer", code: 2)
        }

        let forward = simd_normalize(target - eye)
        let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))

        if stereoSideBySide {
            let halfIPD: Float = 0.032 / (0.679 / 1000.0)
            let halfW = width / 2
            let aspect = Float(halfW) / Float(height)
            let proj = SM64WorldMath.perspectiveRH(fovyRadians: 55.0 * .pi / 180.0, aspect: aspect, near: 20.0, far: 40000.0)

            for eyeIdx in 0..<2 {
                let offset: Float = (eyeIdx == 0) ? -halfIPD : halfIPD
                let eyePos = eye + right * offset
                let viewMtx = SM64WorldMath.lookAtRH(eye: eyePos, target: target + right * offset, up: SIMD3(0, 1, 0))
                var viewNoTrans = viewMtx
                viewNoTrans.columns.3 = SIMD4<Float>(0, 0, 0, 1)

                encoder.setViewport(MTLViewport(originX: Double(eyeIdx * halfW), originY: 0, width: Double(halfW), height: Double(height), znear: 0, zfar: 1))
                encoder.setScissorRect(MTLScissorRect(x: eyeIdx * halfW, y: 0, width: halfW, height: height))

                let params = WorldSpaceRenderer.ViewParams(
                    worldToClip0: proj * viewMtx,
                    reverseZ: false,
                    useStencil: false,
                    colorFormat: .bgra8Unorm,
                    depthFormat: .depth32Float
                )
                worldRenderer.encodeWorldAndHUD(
                    encoder: encoder,
                    snapshot: snapshot,
                    skyTilePaths: skyTilePaths,
                    textureStore: textureStore,
                    slot: slot,
                    params: params,
                    skyViewProj0: proj * viewNoTrans,
                    drawHUD: false
                )
            }
        } else {
            let aspect = Float(width) / Float(height)
            let proj = SM64WorldMath.perspectiveRH(fovyRadians: 55.0 * .pi / 180.0, aspect: aspect, near: 20.0, far: 40000.0)
            let viewMtx = SM64WorldMath.lookAtRH(eye: eye, target: target, up: SIMD3(0, 1, 0))
            var viewNoTrans = viewMtx
            viewNoTrans.columns.3 = SIMD4<Float>(0, 0, 0, 1)

            encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: height))

            let params = WorldSpaceRenderer.ViewParams(
                worldToClip0: proj * viewMtx,
                reverseZ: false,
                useStencil: false,
                colorFormat: .bgra8Unorm,
                depthFormat: .depth32Float
            )
            worldRenderer.encodeWorldAndHUD(
                encoder: encoder,
                snapshot: snapshot,
                skyTilePaths: skyTilePaths,
                textureStore: textureStore,
                slot: slot,
                params: params,
                skyViewProj0: proj * viewNoTrans,
                drawHUD: false
            )
        }

        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        try SM64MetalRenderer.saveBGRA8Texture(colorTex, to: url)
    }

    /// B6: Renders an offscreen PNG of the synthetic room (floor + 80 cm table) with Mario standing on it.
    public func renderRoomDebugPNG(
        snapshot: FrameSnapshot,
        skyTilePaths: [[String?]],
        textureStore: SM64TextureStore,
        floorVerts: [SIMD3<Float>],
        tableVerts: [SIMD3<Float>],
        tableLegVerts: [SIMD3<Float>],
        eye: SIMD3<Float>,
        target: SIMD3<Float>,
        width: Int = 1280,
        height: Int = 720,
        to url: URL
    ) throws {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .shared
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        depthDesc.usage = [.renderTarget]
        depthDesc.storageMode = .private

        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw NSError(domain: "WorldDebugRenderer", code: 3)
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = colorTex
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.12, green: 0.15, blue: 0.20, alpha: 1.0)
        passDesc.depthAttachment.texture = depthTex
        passDesc.depthAttachment.loadAction = .clear
        passDesc.depthAttachment.storeAction = .dontCare
        passDesc.depthAttachment.clearDepth = 1.0

        let slot = snapshotRenderer.beginFrame(commandBuffer: commandBuffer)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            throw NSError(domain: "WorldDebugRenderer", code: 4)
        }

        let aspect = Float(width) / Float(height)
        let proj = SM64WorldMath.perspectiveRH(fovyRadians: 50.0 * .pi / 180.0, aspect: aspect, near: 10.0, far: 25000.0)
        let viewMtx = SM64WorldMath.lookAtRH(eye: eye, target: target, up: SIMD3(0, 1, 0))
        let roomToClip = proj * viewMtx

        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1))
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: height))

        let params = WorldSpaceRenderer.ViewParams(
            worldToClip0: roomToClip,
            reverseZ: false,
            useStencil: false,
            colorFormat: .bgra8Unorm,
            depthFormat: .depth32Float,
            roomToClip0: roomToClip,
            renderMarioInRoom: true
        )

        worldRenderer.encodeDebugTriangles(
            encoder: encoder,
            vertices: floorVerts,
            color: SIMD4<Float>(0.26, 0.30, 0.35, 1.0),
            transformToClip0: roomToClip,
            params: params
        )
        worldRenderer.encodeDebugTriangles(
            encoder: encoder,
            vertices: tableLegVerts,
            color: SIMD4<Float>(0.42, 0.28, 0.16, 1.0),
            transformToClip0: roomToClip,
            params: params
        )
        worldRenderer.encodeDebugTriangles(
            encoder: encoder,
            vertices: tableVerts,
            color: SIMD4<Float>(0.72, 0.52, 0.32, 1.0),
            transformToClip0: roomToClip,
            params: params
        )

        var roomOnlyParams = params
        roomOnlyParams.worldToClip0 = simd_float4x4(0)
        worldRenderer.encodeWorldAndHUD(
            encoder: encoder,
            snapshot: snapshot,
            skyTilePaths: skyTilePaths,
            textureStore: textureStore,
            slot: slot,
            params: roomOnlyParams,
            skyViewProj0: nil,
            drawHUD: false
        )

        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        try SM64MetalRenderer.saveBGRA8Texture(colorTex, to: url)
    }

    /// Stage 4 Part A: Renders an offscreen PNG of the tabletop diorama (0.6 m pedestal + cylinder-clipped level + Mario).
    public func renderDioramaDebugPNG(
        snapshot: FrameSnapshot,
        skyTilePaths: [[String?]],
        textureStore: SM64TextureStore,
        diorama: DioramaController,
        width: Int = 1280,
        height: Int = 720,
        to url: URL
    ) throws {
        let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        colorDesc.usage = [.renderTarget, .shaderRead]
        colorDesc.storageMode = .shared
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        depthDesc.usage = [.renderTarget]
        depthDesc.storageMode = .private

        guard let colorTex = device.makeTexture(descriptor: colorDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw NSError(domain: "WorldDebugRenderer", code: 5)
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = colorTex
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.10, green: 0.13, blue: 0.18, alpha: 1.0)
        passDesc.depthAttachment.texture = depthTex
        passDesc.depthAttachment.loadAction = .clear
        passDesc.depthAttachment.storeAction = .dontCare
        passDesc.depthAttachment.clearDepth = 1.0

        let slot = snapshotRenderer.beginFrame(commandBuffer: commandBuffer)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            throw NSError(domain: "WorldDebugRenderer", code: 6)
        }

        let pedPos = diorama.pedestalPosition
        let eye = pedPos + SIMD3<Float>(0.52, 0.48, 0.62)
        let target = pedPos + SIMD3<Float>(0.0, 0.06, 0.0)
        let aspect = Float(width) / Float(height)
        let proj = SM64WorldMath.perspectiveRH(fovyRadians: 42.0 * .pi / 180.0, aspect: aspect, near: 0.05, far: 20.0)
        let viewMtx = SM64WorldMath.lookAtRH(eye: eye, target: target, up: SIMD3(0, 1, 0))

        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1))
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: height))

        let params = WorldSpaceRenderer.ViewParams(
            worldToClip0: proj * viewMtx * diorama.hostFromGameWorld,
            windowFromGameWorld: diorama.pedestalFromGameWorld,
            clipFrontOfWindow: false,
            reverseZ: false,
            useStencil: false,
            colorFormat: .bgra8Unorm,
            depthFormat: .depth32Float,
            clipCylinder: true,
            cylinderRadius: DioramaController.pedestalRadiusMeters,
            cylinderHeight: diorama.cylinderHeightMeters
        )

        let pedVerts = DioramaController.buildPedestalTriangles()
        worldRenderer.encodeDebugTriangles(
            encoder: encoder,
            vertices: pedVerts,
            color: SIMD4<Float>(0.24, 0.27, 0.32, 1.0),
            transformToClip0: proj * viewMtx * diorama.hostFromPedestal,
            params: params
        )
        worldRenderer.encodeWorldAndHUD(
            encoder: encoder,
            snapshot: snapshot,
            skyTilePaths: skyTilePaths,
            textureStore: textureStore,
            slot: slot,
            params: params,
            skyViewProj0: nil,
            drawHUD: false
        )

        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        try SM64MetalRenderer.saveBGRA8Texture(colorTex, to: url)
    }
}
