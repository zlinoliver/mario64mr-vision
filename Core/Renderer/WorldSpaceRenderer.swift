import Foundation
import Metal
import os
import simd

/// Math utilities for SM64 clip-space -> world-space unprojection and MR portal window mapping.
public enum SM64WorldMath {
    /// Horizontal aspect-ratio scaling factor applied by sm64ex `gfx_adjust_x_for_aspect_ratio` at 1280x720.
    public static let aspectXScale: Float = (4.0 / 3.0) / (1280.0 / 720.0) // 0.75

    /// Default reference distance in SM64 game units mapped to the portal window plane (approx. camera-to-Mario distance).
    public static let defaultReferenceDistance: Float = 1000.0

    /// Loads 16 floats from sm64ex (C row-major, row-vector convention) directly into `simd_float4x4` columns
    /// (column-vector convention: `clip = P * V * world`).
    public static func matrixFromBridge(_ floats: [Float], offset: Int = 0) -> simd_float4x4 {
        guard offset + 16 <= floats.count else { return matrix_identity_float4x4 }
        return simd_float4x4(
            SIMD4<Float>(floats[offset + 0], floats[offset + 1], floats[offset + 2], floats[offset + 3]),
            SIMD4<Float>(floats[offset + 4], floats[offset + 5], floats[offset + 6], floats[offset + 7]),
            SIMD4<Float>(floats[offset + 8], floats[offset + 9], floats[offset + 10], floats[offset + 11]),
            SIMD4<Float>(floats[offset + 12], floats[offset + 13], floats[offset + 14], floats[offset + 15])
        )
    }

    /// Orthographic projection has 4th row (0, 0, 0, 1) in column-vector form (4th column in C row-major).
    public static func isOrtho(_ p: simd_float4x4) -> Bool {
        abs(p.columns.0.w) < 1e-5 &&
        abs(p.columns.1.w) < 1e-5 &&
        abs(p.columns.2.w) < 1e-5 &&
        abs(p.columns.3.w - 1.0) < 1e-4
    }

    /// Perspective projection has 4th row (0, 0, -1, 0) in column-vector form.
    public static func isPerspective(_ p: simd_float4x4) -> Bool {
        abs(p.columns.2.w + 1.0) < 1e-3 &&
        abs(p.columns.3.w) < 1e-4
    }

    /// Unprojects a single SM64 clip-space vertex to game world space (matches GPU shader and C verification).
    public static func unprojectClipToWorld(
        clip: SIMD4<Float>,
        projection: simd_float4x4,
        camera: simd_float4x4
    ) -> SIMD3<Float> {
        let unscaled = SIMD4<Float>(clip.x / aspectXScale, clip.y, clip.z, clip.w)
        let world4 = camera.inverse * (projection.inverse * unscaled)
        let invW = abs(world4.w) > 1e-6 ? (1.0 / world4.w) : 1.0
        return SIMD3<Float>(world4.x * invW, world4.y * invW, world4.z * invW)
    }

    /// Extracts effective widescreen horizontal FOV (radians) from a 3D perspective projection matrix.
    public static func horizontalFOV(from projection: simd_float4x4) -> Float {
        let m00 = abs(projection.columns.0.x) * aspectXScale
        guard m00 > 1e-4 else { return 70.0 * .pi / 180.0 }
        return 2.0 * atanf(1.0 / m00)
    }

    public struct PortalMapping {
        public let hostFromGameWorld: simd_float4x4
        public let windowFromGameWorld: simd_float4x4
        public let virtualEyeDistance: Float
        public let metersPerGameUnit: Float
        public let hfovRadians: Float
    }

    /// Maps SM64 world coordinates behind a portal window of size `windowWidth` meters.
    /// Window local coordinates: origin at center, +X right, +Y up, +Z toward user, -Z into game world.
    public static func computePortalMapping(
        hostFromWindow: simd_float4x4,
        gameCamera: simd_float4x4,
        firstPerspectiveProj: simd_float4x4,
        windowWidth: Float = 1.0,
        referenceDistance: Float = defaultReferenceDistance
    ) -> PortalMapping {
        let hfov = horizontalFOV(from: firstPerspectiveProj)
        let d = (windowWidth * 0.5) / max(0.1, tanf(hfov * 0.5))
        let s = d / referenceDistance

        let scale = simd_float4x4(diagonal: SIMD4<Float>(s, s, s, 1.0))
        var translate = matrix_identity_float4x4
        translate.columns.3 = SIMD4<Float>(0, 0, d, 1.0)

        let windowFromGameView = translate * scale
        let windowFromGameWorld = windowFromGameView * gameCamera
        let hostFromGameWorld = hostFromWindow * windowFromGameWorld

        return PortalMapping(
            hostFromGameWorld: hostFromGameWorld,
            windowFromGameWorld: windowFromGameWorld,
            virtualEyeDistance: d,
            metersPerGameUnit: s,
            hfovRadians: hfov
        )
    }

    /// Flat (2D) window: projects window-local points from the game camera at (0, 0, d) onto the window plane,
    /// so both eyes see the same picture on it, from anywhere. Depth keeps its order in a thin layer.
    public static func flatten(virtualEyeDistance d: Float, thickness: Float = 0.015) -> simd_float4x4 {
        simd_float4x4(SIMD4<Float>(1, 0, 0, 0), SIMD4<Float>(0, 1, 0, 0),
                      SIMD4<Float>(0, 0, thickness, -1 / max(0.01, d)), SIMD4<Float>(0, 0, 0, 1))
    }

    /// Game world -> clip and sky directions -> clip for one eye, through the window as a portal or flat on it.
    public static func eyeMatrices(proj: simd_float4x4, view: simd_float4x4, hostFromWindow: simd_float4x4,
                                   mapping: PortalMapping, flat: Bool) -> (world: simd_float4x4, sky: simd_float4x4) {
        if flat {
            let toClip = proj * view * hostFromWindow * flatten(virtualEyeDistance: mapping.virtualEyeDistance)
            var directions = mapping.windowFromGameWorld
            directions.columns.3 = .zero
            return (toClip * mapping.windowFromGameWorld, toClip * directions)
        }
        var sky = view * mapping.hostFromGameWorld
        sky.columns.3 = SIMD4<Float>(0, 0, 0, 1)
        return (proj * view * mapping.hostFromGameWorld, proj * sky)
    }

    /// Mario 64 MR (device fix): reference distance (game units) that puts Mario `behindPlaneMeters`
    /// behind the window plane. With the fixed 1000-unit reference, everything nearer than 1000 units to
    /// the game camera landed in front of the window and was clipped, and the follow camera sits about
    /// that far from Mario, so Mario was usually invisible while the hill behind the camera showed.
    /// Returns nil when Mario is not in front of the camera.
    public static func marioFocusReferenceDistance(
        gameCamera: simd_float4x4,
        marioCenter: SIMD3<Float>,
        firstPerspectiveProj: simd_float4x4,
        windowWidth: Float,
        behindPlaneMeters: Float = 0.12
    ) -> Float? {
        guard let depth = marioFocusDepth(gameCamera: gameCamera, marioCenter: marioCenter) else { return nil }
        return referenceDistance(forFocusDepth: depth, firstPerspectiveProj: firstPerspectiveProj,
                                 windowWidth: windowWidth, behindPlaneMeters: behindPlaneMeters)
    }

    /// Camera-space depth (game units) of Mario's centre, or nil when he is not in front of the camera.
    public static func marioFocusDepth(gameCamera: simd_float4x4, marioCenter: SIMD3<Float>) -> Float? {
        let v = gameCamera * SIMD4<Float>(marioCenter.x, marioCenter.y, marioCenter.z, 1)
        let depth = -v.z
        return depth > 50 ? depth : nil
    }

    /// Reference distance for a given focus depth and the CURRENT window width / FOV. Smooth the depth, not
    /// this result: it depends on the window width, and smoothing it made the world pump while resizing.
    public static func referenceDistance(forFocusDepth depth: Float, firstPerspectiveProj: simd_float4x4,
                                         windowWidth: Float, behindPlaneMeters: Float = 0.12) -> Float {
        let hfov = horizontalFOV(from: firstPerspectiveProj)
        let d = (windowWidth * 0.5) / max(0.1, tanf(hfov * 0.5))
        let ref = depth * d / (d + behindPlaneMeters)
        // Lower bound 500: close-ups (camera ~300 units from Mario) otherwise blew the world up ~5x
        // (s_room reached 0.0038 m/unit on device); 500 keeps Mario at most ~2x his usual size.
        return min(5000, max(500, ref))
    }

    public static func perspectiveRH(fovyRadians: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let ys = 1.0 / tanf(fovyRadians * 0.5)
        let xs = ys / aspect
        let zs = far / (near - far)
        return simd_float4x4(
            SIMD4<Float>(xs, 0, 0, 0),
            SIMD4<Float>(0, ys, 0, 0),
            SIMD4<Float>(0, 0, zs, -1),
            SIMD4<Float>(0, 0, zs * near, 0)
        )
    }

    public static func lookAtRH(eye: SIMD3<Float>, target: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross(up, z))
        let y = simd_cross(z, x)
        return simd_float4x4(
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
        )
    }
}

/// Renders unprojected 3D SM64 world geometry, portal stencil mask, window border, and 2D HUD plane.
/// Shares `SnapshotRenderer`'s texture cache, sampler cache, and triple-buffered vertex ring.
public final class WorldSpaceRenderer: @unchecked Sendable {
    public struct ViewParams {
        public var worldToClip0: simd_float4x4
        public var worldToClip1: simd_float4x4
        public var windowToClip0: simd_float4x4
        public var windowToClip1: simd_float4x4
        public var windowFromGameWorld: simd_float4x4
        public var clipFrontOfWindow: Bool
        public var reverseZ: Bool
        public var useStencil: Bool
        /// When true (head inside window), stencil test is `.notEqual` (game fills everywhere EXCEPT looking back through the window hole).
        public var invertStencil: Bool
        public var colorFormat: MTLPixelFormat
        public var depthFormat: MTLPixelFormat
        public var stencilFormat: MTLPixelFormat
        public var ampCount: Int
        public var windowWidth: Float
        public var windowHeight: Float
        /// Stage 3 (B5): when Mario is out in the room (`carryMode >= 2`), tag 1 & 2 batches are rendered
        /// with these room-space matrices, outside the portal stencil and without front-of-window clipping.
        public var roomToClip0: simd_float4x4?
        public var roomToClip1: simd_float4x4?
        public var renderMarioInRoom: Bool
        /// Stage 4 Part A: Diorama vertical cylinder clipping (in pedestal local space, meters).
        public var clipCylinder: Bool
        public var cylinderRadius: Float
        public var cylinderHeight: Float
        /// Front-of-window clip plane (window-local z, meters toward the user). 0 = the window plane.
        /// Clipping exactly at the plane removed the ground between the game camera and the plane, so the
        /// window's lower edge showed what lies under the terrain (the castle-grounds water). The portal
        /// sets it just in front of the game camera (its near plane) so that ground pokes out instead.
        public var frontClipZ: Float = 0
        /// Flat window: give the whole picture the depth of the window plane (the compositor reprojects by
        /// depth, and the sky's far depth would make it swim on a flat picture).
        public var flat = false

        public init(
            worldToClip0: simd_float4x4,
            worldToClip1: simd_float4x4 = matrix_identity_float4x4,
            windowToClip0: simd_float4x4 = matrix_identity_float4x4,
            windowToClip1: simd_float4x4 = matrix_identity_float4x4,
            windowFromGameWorld: simd_float4x4 = matrix_identity_float4x4,
            clipFrontOfWindow: Bool = false,
            reverseZ: Bool = false,
            useStencil: Bool = false,
            invertStencil: Bool = false,
            colorFormat: MTLPixelFormat = .bgra8Unorm,
            depthFormat: MTLPixelFormat = .depth32Float,
            stencilFormat: MTLPixelFormat = .invalid,
            ampCount: Int = 1,
            windowWidth: Float = 1.0,
            windowHeight: Float = 9.0 / 16.0,
            roomToClip0: simd_float4x4? = nil,
            roomToClip1: simd_float4x4? = nil,
            renderMarioInRoom: Bool = false,
            clipCylinder: Bool = false,
            cylinderRadius: Float = 0.30,
            cylinderHeight: Float = 0.60
        ) {
            self.worldToClip0 = worldToClip0
            self.worldToClip1 = worldToClip1
            self.windowToClip0 = windowToClip0
            self.windowToClip1 = windowToClip1
            self.windowFromGameWorld = windowFromGameWorld
            self.clipFrontOfWindow = clipFrontOfWindow
            self.reverseZ = reverseZ
            self.useStencil = useStencil
            self.invertStencil = invertStencil
            self.colorFormat = colorFormat
            self.depthFormat = depthFormat
            self.stencilFormat = stencilFormat
            self.ampCount = ampCount
            self.windowWidth = windowWidth
            self.windowHeight = windowHeight
            self.roomToClip0 = roomToClip0
            self.roomToClip1 = roomToClip1
            self.renderMarioInRoom = renderMarioInRoom
            self.clipCylinder = clipCylinder
            self.cylinderRadius = cylinderRadius
            self.cylinderHeight = cylinderHeight
        }
    }

    private struct WorldPipelineKey: Hashable {
        let shaderId: UInt32
        let blend: Bool
        let colorFormat: MTLPixelFormat
        let depthFormat: MTLPixelFormat
        let stencilFormat: MTLPixelFormat
        let ampCount: Int
        let isHUD: Bool
        let convertSRGB: Bool
    }

    private struct AuxPipelineKey: Hashable {
        let colorFormat: MTLPixelFormat
        let depthFormat: MTLPixelFormat
        let stencilFormat: MTLPixelFormat
        let ampCount: Int
        let stencilOnly: Bool
        let convertSRGB: Bool
    }

    private struct DepthStencilKey: Hashable {
        let depthTest: Bool
        let depthWrite: Bool
        let reverseZ: Bool
        let useStencil: Bool
        let invertStencil: Bool
    }

    private struct WorldBatchUniforms {
        var unproj: simd_float4x4
        var worldToClip0: simd_float4x4
        var worldToClip1: simd_float4x4
        var windowFromGameWorld: simd_float4x4
        var aspectXScale: Float
        var clipMode: Int32         // 0 = none, 1 = front-of-window (z > 0), 2 = diorama cylinder
        var cylinderRadius: Float
        var cylinderHeight: Float
    }

    private struct HUDUniforms {
        var windowToClip0: simd_float4x4
        var windowToClip1: simd_float4x4
        var halfWidth: Float
        var halfHeight: Float
        var zOffset: Float
        /// > 0: override clip-space depth (z = forcedDepth * w), used to push backdrop layers far away.
        var forcedDepth: Float = 0
    }

    private struct QuadUniforms {
        var windowToClip0: simd_float4x4
        var windowToClip1: simd_float4x4
        var color: SIMD4<Float>
    }

    public let snapshotRenderer: SnapshotRenderer
    public let skyDome: SkyDomeRenderer?

    private var lock = os_unfair_lock_s()
    private var worldPipelines: [WorldPipelineKey: SnapshotRenderer.CompiledShader] = [:]
    private var auxPipelines: [AuxPipelineKey: MTLRenderPipelineState] = [:]
    private var depthStates: [DepthStencilKey: MTLDepthStencilState] = [:]
    private let stencilWriteDepthState: MTLDepthStencilState
    private let borderDepthStateStd: MTLDepthStencilState
    private let borderDepthStateRev: MTLDepthStencilState

    private var frameCounter: UInt32 = 0
    private var loggedDroppedShaders = Set<UInt32>()

    public init?(snapshotRenderer: SnapshotRenderer, baseZipURL: URL?) {
        self.snapshotRenderer = snapshotRenderer
        self.skyDome = SkyDomeRenderer(device: snapshotRenderer.device, baseZipURL: baseZipURL)

        let sw = MTLDepthStencilDescriptor()
        sw.depthCompareFunction = .always
        sw.isDepthWriteEnabled = false
        let st = MTLStencilDescriptor()
        st.stencilCompareFunction = .always
        st.stencilFailureOperation = .replace
        st.depthFailureOperation = .replace
        st.depthStencilPassOperation = .replace
        st.readMask = 0xFF
        st.writeMask = 0xFF
        sw.frontFaceStencil = st
        sw.backFaceStencil = st
        guard let swState = snapshotRenderer.device.makeDepthStencilState(descriptor: sw) else { return nil }
        self.stencilWriteDepthState = swState

        let bdStd = MTLDepthStencilDescriptor()
        bdStd.depthCompareFunction = .lessEqual
        bdStd.isDepthWriteEnabled = true
        guard let b0 = snapshotRenderer.device.makeDepthStencilState(descriptor: bdStd) else { return nil }
        self.borderDepthStateStd = b0

        let bdRev = MTLDepthStencilDescriptor()
        bdRev.depthCompareFunction = .greaterEqual
        bdRev.isDepthWriteEnabled = true
        guard let b1 = snapshotRenderer.device.makeDepthStencilState(descriptor: bdRev) else { return nil }
        self.borderDepthStateRev = b1
    }

    /// Writes `1` into the stencil buffer across the portal window rectangle (`[-W/2, +W/2] x [-H/2, +H/2]`, `z=0`).
    public func encodePortalStencilMask(encoder: MTLRenderCommandEncoder, params: ViewParams) {
        encodeWindowQuad(encoder: encoder, params: params, depthState: stencilWriteDepthState)
    }

    private func encodeWindowPlaneDepth(encoder: MTLRenderCommandEncoder, params: ViewParams) {
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
        encodeWindowQuad(encoder: encoder, params: params, depthState: depthStencilState(
            depthTest: false, depthWrite: true, reverseZ: params.reverseZ, useStencil: true, invertStencil: false))
    }

    /// The window rectangle without colour: only stencil or depth, as the state says.
    private func encodeWindowQuad(encoder: MTLRenderCommandEncoder, params: ViewParams, depthState: MTLDepthStencilState) {
        let convertSRGB = (params.colorFormat == .bgra8Unorm_srgb || params.colorFormat == .rgba8Unorm_srgb)
        guard let pipe = auxPipeline(
            colorFormat: params.colorFormat,
            depthFormat: params.depthFormat,
            stencilFormat: params.stencilFormat,
            ampCount: params.ampCount,
            stencilOnly: true,
            convertSRGB: convertSRGB
        ) else { return }

        let hw = params.windowWidth * 0.5
        let hh = params.windowHeight * 0.5
        let verts: [SIMD3<Float>] = [
            SIMD3(-hw, -hh, 0), SIMD3( hw, -hh, 0), SIMD3(-hw,  hh, 0),
            SIMD3( hw, -hh, 0), SIMD3( hw,  hh, 0), SIMD3(-hw,  hh, 0),
        ]
        var u = QuadUniforms(windowToClip0: params.windowToClip0, windowToClip1: params.windowToClip1, color: SIMD4(0, 0, 0, 1))
        encoder.setRenderPipelineState(pipe)
        encoder.setDepthStencilState(depthState)
        encoder.setStencilReferenceValue(1)
        encoder.setCullMode(.none)
        encoder.setVertexBytes(verts, length: verts.count * MemoryLayout<SIMD3<Float>>.stride, index: 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: verts.count)
    }

    /// Draws an opaque frame border around the portal window rectangle (alpha forced to 1.0 for `.mixed`).
    public func encodeWindowBorder(
        encoder: MTLRenderCommandEncoder,
        params: ViewParams,
        thickness: Float = 0.03,
        highlighted: Bool = false
    ) {
        let convertSRGB = (params.colorFormat == .bgra8Unorm_srgb || params.colorFormat == .rgba8Unorm_srgb)
        guard let pipe = auxPipeline(
            colorFormat: params.colorFormat,
            depthFormat: params.depthFormat,
            stencilFormat: params.stencilFormat,
            ampCount: params.ampCount,
            stencilOnly: false,
            convertSRGB: convertSRGB
        ) else { return }

        let hw = params.windowWidth * 0.5
        let hh = params.windowHeight * 0.5
        let t = thickness
        let z: Float = 0.0005

        func rectTris(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) -> [SIMD3<Float>] {
            [
                SIMD3(x0, y0, z), SIMD3(x1, y0, z), SIMD3(x0, y1, z),
                SIMD3(x1, y0, z), SIMD3(x1, y1, z), SIMD3(x0, y1, z),
            ]
        }

        var verts: [SIMD3<Float>] = []
        verts += rectTris(-hw - t,  hh,     hw + t, hh + t)
        verts += rectTris(-hw - t, -hh - t, hw + t, -hh)
        verts += rectTris(-hw - t, -hh,    -hw,     hh)
        verts += rectTris( hw,     -hh,     hw + t, hh)

        let borderColor: SIMD4<Float> = highlighted
            ? SIMD4<Float>(1.0, 0.85, 0.25, 1.0)
            : SIMD4<Float>(0.92, 0.94, 0.98, 1.0)

        var u = QuadUniforms(
            windowToClip0: params.windowToClip0,
            windowToClip1: params.windowToClip1,
            color: borderColor
        )
        encoder.setRenderPipelineState(pipe)
        encoder.setDepthStencilState(params.reverseZ ? borderDepthStateRev : borderDepthStateStd)
        encoder.setCullMode(.none)
        encoder.setVertexBytes(verts, length: verts.count * MemoryLayout<SIMD3<Float>>.stride, index: 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: verts.count)
    }

    /// Encodes sky dome + 3D world-space batches + optional 2D HUD plane + room-space Mario (B5).
    @discardableResult
    public func encodeWorldAndHUD(
        encoder: MTLRenderCommandEncoder,
        snapshot: FrameSnapshot,
        skyTilePaths: [[String?]],
        textureStore: SM64TextureStore,
        slot: Int,
        params: ViewParams,
        skyViewProj0: simd_float4x4?,
        skyViewProj1: simd_float4x4? = nil,
        drawHUD: Bool = true,
        beforeRoomMario: (() -> Void)? = nil
    ) -> SnapshotRenderer.EncodeResult {
        var result = SnapshotRenderer.EncodeResult()
        snapshotRenderer.syncTextures(snapshot: snapshot, textureStore: textureStore)
        frameCounter &+= 1

        let convertSRGB = (params.colorFormat == .bgra8Unorm_srgb || params.colorFormat == .rgba8Unorm_srgb)

        // 1. Sky dome (drawn first inside stencil region, alpha = 1.0, no depth write)
        if snapshot.skyBackground >= 0, let svp0 = skyViewProj0 {
            skyDome?.encode(
                encoder: encoder,
                skyTilePaths: skyTilePaths,
                background: snapshot.skyBackground,
                color: snapshot.skyColor,
                viewProjNoTranslation0: svp0,
                viewProjNoTranslation1: skyViewProj1 ?? matrix_identity_float4x4,
                colorFormat: params.colorFormat,
                depthFormat: params.depthFormat,
                stencilFormat: params.stencilFormat,
                ampCount: params.ampCount,
                useStencil: params.useStencil,
                invertStencil: params.invertStencil,
                reverseZ: params.reverseZ
            )
        }

        guard let vbuf = snapshotRenderer.uploadVertices(snapshot.vertices, slot: slot), !snapshot.batches.isEmpty else {
            beforeRoomMario?()
            return result
        }

        let cam = SM64WorldMath.matrixFromBridge(snapshot.camera)
        let camInv = cam.inverse

        encoder.setVertexBuffer(vbuf, offset: 0, index: 0)
        encoder.setCullMode(.none)
        if params.useStencil {
            encoder.setStencilReferenceValue(1)
        }

        var frameCountFloat = Float(frameCounter)
        var roomMarioBatchIndices: [Int] = []

        // Classify 2D (ortho) batches. Those emitted BEFORE the first perspective batch are backdrop
        // layers (e.g. the title screen's tiled background, intro fills) and must be drawn behind the
        // 3D world; those after it are HUD overlays drawn on top. Drawing backdrops last (as before)
        // hid the title-screen head behind its own background.
        var backdropBatchIndices: [Int] = []
        var hudBatchIndices: [Int] = []
        do {
            var seenPerspective = false
            for (i, batch) in snapshot.batches.enumerated() {
                guard batch.triangle_count > 0, batch.float_count > 0 else { continue }
                let proj = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)
                if SM64WorldMath.isOrtho(proj) {
                    if !seenPerspective {
                        if snapshot.skyBackground >= 0 &&
                           batch.depth_test == 0 && batch.depth_write == 0 && batch.triangle_count == 2 {
                            continue
                        }
                        backdropBatchIndices.append(i)
                    } else {
                        hudBatchIndices.append(i)
                    }
                } else if SM64WorldMath.isPerspective(proj) {
                    seenPerspective = true
                }
            }
        }

        // 1b. Backdrop 2D layers on the window plane, behind everything (far, non-zero depth).
        if drawHUD && !backdropBatchIndices.isEmpty && !params.invertStencil {
            result.droppedBatches += encodeHUDBatches(
                encoder: encoder, snapshot: snapshot, indices: backdropBatchIndices, params: params,
                convertSRGB: convertSRGB, frameCount: &frameCountFloat,
                forcedDepth: params.reverseZ ? 1.0e-5 : 0.99999, result: &result
            )
            encoder.setVertexBuffer(vbuf, offset: 0, index: 0)
        }

        // 2. 3D world-space batches
        for (i, batch) in snapshot.batches.enumerated() {
            guard batch.triangle_count > 0, batch.float_count > 0 else { continue }
            let proj = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)

            guard SM64WorldMath.isPerspective(proj) else { continue }

            let tag = i < snapshot.tags.count ? snapshot.tags[i] : 0
            if params.renderMarioInRoom && (tag == 1 || tag == 2) {
                roomMarioBatchIndices.append(i)
                continue
            }

            guard let shader = worldShader(
                shaderId: batch.shader_id,
                blend: batch.blend != 0,
                colorFormat: params.colorFormat,
                depthFormat: params.depthFormat,
                stencilFormat: params.stencilFormat,
                ampCount: params.ampCount,
                isHUD: false,
                convertSRGB: convertSRGB
            ) else {
                result.droppedBatches += 1
                continue
            }

            let expectedFloats = Int(batch.triangle_count) * 3 * shader.numFloats
            if expectedFloats != Int(batch.float_count) {
                result.droppedBatches += 1
                if loggedDroppedShaders.insert(batch.shader_id).inserted {
                    NSLog(
                        "[world-render] Dropped batch for shader_id=0x%08X: float_count=%d != expected %d",
                        batch.shader_id, batch.float_count, expectedFloats
                    )
                }
                continue
            }

            let unproj = camInv * proj.inverse
            // Mario (tag 1) and his shadow (tag 2) may poke out of the window (like the Quest version's
            // pop-out) instead of vanishing when he gets closer to the game camera than the window plane.
            let isMarioBatch = (tag == 1 || tag == 2)
            let clipMode: Int32 = params.clipCylinder ? 2 : ((params.clipFrontOfWindow && !isMarioBatch) ? 1 : 0)
            var uniforms = WorldBatchUniforms(
                unproj: unproj,
                worldToClip0: params.worldToClip0,
                worldToClip1: params.worldToClip1,
                windowFromGameWorld: params.windowFromGameWorld,
                aspectXScale: SM64WorldMath.aspectXScale,
                clipMode: clipMode,
                cylinderRadius: clipMode == 1 ? params.frontClipZ : params.cylinderRadius,
                cylinderHeight: params.cylinderHeight
            )

            encoder.setRenderPipelineState(shader.pipeline)
            encoder.setDepthStencilState(depthStencilState(
                depthTest: batch.depth_test != 0,
                depthWrite: batch.depth_write != 0,
                reverseZ: params.reverseZ,
                useStencil: params.useStencil,
                invertStencil: params.invertStencil
            ))

            if batch.decal != 0 {
                let bias: Float = params.reverseZ ? 2.0 : -2.0
                encoder.setDepthBias(bias, slopeScale: bias, clamp: 0.0)
            } else {
                encoder.setDepthBias(0.0, slopeScale: 0.0, clamp: 0.0)
            }

            if shader.usedTex0 {
                encoder.setFragmentTexture(snapshotRenderer.gpuTexture(for: batch.texture0), index: 0)
                encoder.setFragmentSamplerState(
                    snapshotRenderer.samplerState(linear: batch.filter0 != 0, wrapS: batch.wraps0, wrapT: batch.wrapt0),
                    index: 0
                )
            }
            if shader.usedTex1 {
                encoder.setFragmentTexture(snapshotRenderer.gpuTexture(for: batch.texture1), index: 1)
                encoder.setFragmentSamplerState(
                    snapshotRenderer.samplerState(linear: batch.filter1 != 0, wrapS: batch.wraps1, wrapT: batch.wrapt1),
                    index: 1
                )
            }
            if shader.usedNoise {
                encoder.setFragmentBytes(&frameCountFloat, length: MemoryLayout<Float>.stride, index: 0)
            }

            let byteOffset = Int(batch.first_float) * MemoryLayout<Float>.stride
            encoder.setVertexBufferOffset(byteOffset, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<WorldBatchUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Int(batch.triangle_count) * 3)
            result.drawnBatches += 1
        }

        // 3. 2D HUD overlays on a plane 1 mm in front of the window, clipped to the window stencil (A5).
        // They write their plane depth: the visionOS compositor shows passthrough wherever depth == 0.
        if drawHUD && !hudBatchIndices.isEmpty && !params.invertStencil {
            result.droppedBatches += encodeHUDBatches(
                encoder: encoder, snapshot: snapshot, indices: hudBatchIndices, params: params,
                convertSRGB: convertSRGB, frameCount: &frameCountFloat,
                forcedDepth: 0, result: &result
            )
        }

        if params.flat && params.useStencil { encodeWindowPlaneDepth(encoder: encoder, params: params) }

        // Things in the room that Mario's shadow falls on (it is blended over them).
        beforeRoomMario?()

        // 4. Stage 3 (B5): Room-space Mario (tag==1) & shadow (tag==2) when carryMode >= 2.
        // Rendered outside portal stencil & without front-of-window clipping, writing depth for hand occlusion.
        if params.renderMarioInRoom, !roomMarioBatchIndices.isEmpty, let roomClip0 = params.roomToClip0 {
            let roomClip1 = params.roomToClip1 ?? matrix_identity_float4x4
            encoder.setVertexBuffer(vbuf, offset: 0, index: 0)
            encoder.setCullMode(.none)
            for i in roomMarioBatchIndices {
                let batch = snapshot.batches[i]
                let proj = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)
                guard let shader = worldShader(
                    shaderId: batch.shader_id,
                    blend: batch.blend != 0,
                    colorFormat: params.colorFormat,
                    depthFormat: params.depthFormat,
                    stencilFormat: params.stencilFormat,
                    ampCount: params.ampCount,
                    isHUD: false,
                    convertSRGB: convertSRGB
                ) else {
                    result.droppedBatches += 1
                    continue
                }
                let expectedFloats = Int(batch.triangle_count) * 3 * shader.numFloats
                if expectedFloats != Int(batch.float_count) {
                    result.droppedBatches += 1
                    continue
                }

                let unproj = camInv * proj.inverse
                var uniforms = WorldBatchUniforms(
                    unproj: unproj,
                    worldToClip0: roomClip0,
                    worldToClip1: roomClip1,
                    windowFromGameWorld: matrix_identity_float4x4,
                    aspectXScale: SM64WorldMath.aspectXScale,
                    clipMode: 0,
                    cylinderRadius: 0,
                    cylinderHeight: 0
                )

                encoder.setRenderPipelineState(shader.pipeline)
                encoder.setDepthStencilState(depthStencilState(
                    depthTest: batch.depth_test != 0,
                    // The shadow too: without depth the compositor shows it only in coarse tiles next to Mario
                    // (a ragged dark square on the floor).
                    depthWrite: batch.depth_write != 0 || (i < snapshot.tags.count && snapshot.tags[i] == 2),
                    reverseZ: params.reverseZ,
                    useStencil: false,
                    invertStencil: false
                ))

                if batch.decal != 0 {
                    let bias: Float = params.reverseZ ? 2.0 : -2.0
                    encoder.setDepthBias(bias, slopeScale: bias, clamp: 0.0)
                } else {
                    encoder.setDepthBias(0.0, slopeScale: 0.0, clamp: 0.0)
                }

                if shader.usedTex0 {
                    encoder.setFragmentTexture(snapshotRenderer.gpuTexture(for: batch.texture0), index: 0)
                    encoder.setFragmentSamplerState(
                        snapshotRenderer.samplerState(linear: batch.filter0 != 0, wrapS: batch.wraps0, wrapT: batch.wrapt0),
                        index: 0
                    )
                }
                if shader.usedTex1 {
                    encoder.setFragmentTexture(snapshotRenderer.gpuTexture(for: batch.texture1), index: 1)
                    encoder.setFragmentSamplerState(
                        snapshotRenderer.samplerState(linear: batch.filter1 != 0, wrapS: batch.wraps1, wrapT: batch.wrapt1),
                        index: 1
                    )
                }
                if shader.usedNoise {
                    encoder.setFragmentBytes(&frameCountFloat, length: MemoryLayout<Float>.stride, index: 0)
                }

                let byteOffset = Int(batch.first_float) * MemoryLayout<Float>.stride
                encoder.setVertexBufferOffset(byteOffset, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<WorldBatchUniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Int(batch.triangle_count) * 3)
                result.drawnBatches += 1
            }
        }

        return result
    }

    /// Draws 2D (ortho) batches mapped onto the window plane. `forcedDepth > 0` pushes them to a
    /// fixed far depth (backdrop); otherwise they sit 1 mm in front of the window. Both write depth.
    /// Returns the number of dropped batches.
    private func encodeHUDBatches(
        encoder: MTLRenderCommandEncoder,
        snapshot: FrameSnapshot,
        indices: [Int],
        params: ViewParams,
        convertSRGB: Bool,
        frameCount: inout Float,
        forcedDepth: Float,
        result: inout SnapshotRenderer.EncodeResult
    ) -> Int {
        var dropped = 0
        var hudU = HUDUniforms(
            windowToClip0: params.windowToClip0,
            windowToClip1: params.windowToClip1,
            halfWidth: params.windowWidth * 0.5,
            halfHeight: params.windowHeight * 0.5,
            zOffset: 0.001,
            forcedDepth: forcedDepth
        )
        encoder.setDepthBias(0.0, slopeScale: 0.0, clamp: 0.0)
        encoder.setDepthStencilState(depthStencilState(
            depthTest: false,
            depthWrite: true,
            reverseZ: params.reverseZ,
            useStencil: params.useStencil,
            invertStencil: false
        ))
        if params.useStencil {
            encoder.setStencilReferenceValue(1)
        }

        for i in indices {
            let batch = snapshot.batches[i]
            guard let shader = worldShader(
                shaderId: batch.shader_id,
                blend: batch.blend != 0,
                colorFormat: params.colorFormat,
                depthFormat: params.depthFormat,
                stencilFormat: params.stencilFormat,
                ampCount: params.ampCount,
                isHUD: true,
                convertSRGB: convertSRGB
            ) else {
                dropped += 1
                continue
            }

            let expectedFloats = Int(batch.triangle_count) * 3 * shader.numFloats
            if expectedFloats != Int(batch.float_count) {
                dropped += 1
                continue
            }

            encoder.setRenderPipelineState(shader.pipeline)
            if shader.usedTex0 {
                encoder.setFragmentTexture(snapshotRenderer.gpuTexture(for: batch.texture0), index: 0)
                encoder.setFragmentSamplerState(
                    snapshotRenderer.samplerState(linear: batch.filter0 != 0, wrapS: batch.wraps0, wrapT: batch.wrapt0),
                    index: 0
                )
            }
            if shader.usedTex1 {
                encoder.setFragmentTexture(snapshotRenderer.gpuTexture(for: batch.texture1), index: 1)
                encoder.setFragmentSamplerState(
                    snapshotRenderer.samplerState(linear: batch.filter1 != 0, wrapS: batch.wraps1, wrapT: batch.wrapt1),
                    index: 1
                )
            }
            if shader.usedNoise {
                encoder.setFragmentBytes(&frameCount, length: MemoryLayout<Float>.stride, index: 0)
            }

            let byteOffset = Int(batch.first_float) * MemoryLayout<Float>.stride
            encoder.setVertexBufferOffset(byteOffset, index: 0)
            encoder.setVertexBytes(&hudU, length: MemoryLayout<HUDUniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: Int(batch.triangle_count) * 3)
            result.drawnBatches += 1
        }
        return dropped
    }

    /// Encodes a solid-color debug triangle mesh (e.g., synthetic room table/floor in MacHost --world-debug).
    public func encodeDebugTriangles(
        encoder: MTLRenderCommandEncoder,
        vertices: [SIMD3<Float>],
        color: SIMD4<Float>,
        transformToClip0: simd_float4x4,
        transformToClip1: simd_float4x4 = matrix_identity_float4x4,
        params: ViewParams
    ) {
        guard !vertices.isEmpty else { return }
        let convertSRGB = (params.colorFormat == .bgra8Unorm_srgb || params.colorFormat == .rgba8Unorm_srgb)
        guard let pipe = auxPipeline(
            colorFormat: params.colorFormat,
            depthFormat: params.depthFormat,
            stencilFormat: params.stencilFormat,
            ampCount: params.ampCount,
            stencilOnly: false,
            convertSRGB: convertSRGB
        ) else { return }

        var u = QuadUniforms(
            windowToClip0: transformToClip0,
            windowToClip1: transformToClip1,
            color: color
        )
        encoder.setRenderPipelineState(pipe)
        encoder.setDepthStencilState(depthStencilState(
            depthTest: true,
            depthWrite: true,
            reverseZ: params.reverseZ,
            useStencil: false,
            invertStencil: false
        ))
        encoder.setCullMode(.none)
        encoder.setVertexBytes(vertices, length: vertices.count * MemoryLayout<SIMD3<Float>>.stride, index: 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
    }

    // MARK: - Depth Stencil & Pipeline Caches

    private func depthStencilState(
        depthTest: Bool,
        depthWrite: Bool,
        reverseZ: Bool,
        useStencil: Bool,
        invertStencil: Bool
    ) -> MTLDepthStencilState {
        let key = DepthStencilKey(
            depthTest: depthTest,
            depthWrite: depthWrite,
            reverseZ: reverseZ,
            useStencil: useStencil,
            invertStencil: invertStencil
        )
        os_unfair_lock_lock(&lock)
        if let cached = depthStates[key] {
            os_unfair_lock_unlock(&lock)
            return cached
        }
        os_unfair_lock_unlock(&lock)

        let ds = MTLDepthStencilDescriptor()
        if depthTest {
            ds.depthCompareFunction = reverseZ ? .greaterEqual : .lessEqual
        } else {
            ds.depthCompareFunction = .always
        }
        ds.isDepthWriteEnabled = depthWrite
        if useStencil {
            let st = MTLStencilDescriptor()
            st.stencilCompareFunction = invertStencil ? .notEqual : .equal
            st.readMask = 0xFF
            st.writeMask = 0x00
            ds.frontFaceStencil = st
            ds.backFaceStencil = st
        }
        let state = snapshotRenderer.device.makeDepthStencilState(descriptor: ds)!
        os_unfair_lock_lock(&lock)
        depthStates[key] = state
        os_unfair_lock_unlock(&lock)
        return state
    }

    private func auxPipeline(
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        stencilFormat: MTLPixelFormat,
        ampCount: Int,
        stencilOnly: Bool,
        convertSRGB: Bool
    ) -> MTLRenderPipelineState? {
        let key = AuxPipelineKey(
            colorFormat: colorFormat,
            depthFormat: depthFormat,
            stencilFormat: stencilFormat,
            ampCount: ampCount,
            stencilOnly: stencilOnly,
            convertSRGB: convertSRGB
        )
        os_unfair_lock_lock(&lock)
        if let cached = auxPipelines[key] {
            os_unfair_lock_unlock(&lock)
            return cached
        }
        os_unfair_lock_unlock(&lock)

        let ampParam = ampCount > 1 ? ", ushort ampId [[amplification_id]]" : ""
        let vpExpr = ampCount > 1 ? "(ampId == 0 ? u.windowToClip0 : u.windowToClip1)" : "u.windowToClip0"
        let src = """
        #include <metal_stdlib>
        using namespace metal;

        constant bool kConvertSRGBToLinear [[function_constant(0)]];

        static float3 srgbToLinear(float3 c) {
            float3 lo = c / 12.92;
            float3 hi = pow(max((c + 0.055) / 1.055, float3(0.0)), float3(2.4));
            return select(hi, lo, c <= 0.04045);
        }

        struct QuadUniforms {
            float4x4 windowToClip0;
            float4x4 windowToClip1;
            float4 color;
        };

        struct QuadOut {
            float4 position [[position]];
            float4 color;
        };

        vertex QuadOut quad_vs(uint vid [[vertex_id]],
                               device const float3 *verts [[buffer(0)]],
                               constant QuadUniforms &u [[buffer(1)]]\(ampParam)) {
            QuadOut out;
            float3 p = verts[vid];
            out.position = \(vpExpr) * float4(p, 1.0);
            out.color = u.color;
            return out;
        }

        fragment float4 quad_fs(QuadOut in [[stage_in]]) {
            float3 rgb = in.color.rgb;
            if (kConvertSRGBToLinear) {
                rgb = srgbToLinear(rgb);
            }
            return float4(rgb, 1.0);
        }
        """
        do {
            let lib = try snapshotRenderer.device.makeLibrary(source: src, options: nil)
            let constants = MTLFunctionConstantValues()
            var flag = convertSRGB
            constants.setConstantValue(&flag, type: .bool, index: 0)

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "quad_vs")
            desc.fragmentFunction = try lib.makeFunction(name: "quad_fs", constantValues: constants)
            desc.colorAttachments[0].pixelFormat = colorFormat
            if stencilOnly {
                desc.colorAttachments[0].writeMask = []
            }
            desc.depthAttachmentPixelFormat = depthFormat
            if stencilFormat != .invalid {
                desc.stencilAttachmentPixelFormat = stencilFormat
            }
            if ampCount > 1 {
                desc.maxVertexAmplificationCount = ampCount
            }
            let state = try snapshotRenderer.device.makeRenderPipelineState(descriptor: desc)
            os_unfair_lock_lock(&lock)
            auxPipelines[key] = state
            os_unfair_lock_unlock(&lock)
            return state
        } catch {
            NSLog("[world-render] Failed to compile aux pipeline: \(error)")
            return nil
        }
    }

    private func worldShader(
        shaderId: UInt32,
        blend: Bool,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        stencilFormat: MTLPixelFormat,
        ampCount: Int,
        isHUD: Bool,
        convertSRGB: Bool
    ) -> SnapshotRenderer.CompiledShader? {
        let key = WorldPipelineKey(
            shaderId: shaderId,
            blend: blend,
            colorFormat: colorFormat,
            depthFormat: depthFormat,
            stencilFormat: stencilFormat,
            ampCount: ampCount,
            isHUD: isHUD,
            convertSRGB: convertSRGB
        )
        os_unfair_lock_lock(&lock)
        if let cached = worldPipelines[key] {
            os_unfair_lock_unlock(&lock)
            return cached
        }
        os_unfair_lock_unlock(&lock)

        let generated = Self.generateWorldMSL(shaderId: shaderId, ampCount: ampCount, isHUD: isHUD)
        do {
            let lib = try snapshotRenderer.device.makeLibrary(source: generated.source, options: nil)
            let constants = MTLFunctionConstantValues()
            var srgbFlag = convertSRGB
            var forceOpaqueFlag = !blend
            constants.setConstantValue(&srgbFlag, type: .bool, index: 0)
            constants.setConstantValue(&forceOpaqueFlag, type: .bool, index: 1)

            let pDesc = MTLRenderPipelineDescriptor()
            pDesc.vertexFunction = lib.makeFunction(name: "sm64_world_vs")
            pDesc.fragmentFunction = try lib.makeFunction(name: "sm64_world_fs", constantValues: constants)
            pDesc.colorAttachments[0].pixelFormat = colorFormat
            pDesc.depthAttachmentPixelFormat = depthFormat
            if stencilFormat != .invalid {
                pDesc.stencilAttachmentPixelFormat = stencilFormat
            }
            if ampCount > 1 {
                pDesc.maxVertexAmplificationCount = ampCount
            }
            if blend {
                pDesc.colorAttachments[0].isBlendingEnabled = true
                pDesc.colorAttachments[0].rgbBlendOperation = .add
                pDesc.colorAttachments[0].alphaBlendOperation = .add
                pDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                pDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                // A3: Keep destination alpha at 1.0 when compositing blended batches in .mixed mode
                pDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
                pDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            let pipeline = try snapshotRenderer.device.makeRenderPipelineState(descriptor: pDesc)
            let compiled = SnapshotRenderer.CompiledShader(
                pipeline: pipeline,
                numFloats: generated.numFloats,
                usedTex0: generated.usedTex0,
                usedTex1: generated.usedTex1,
                usedNoise: generated.usedNoise
            )
            os_unfair_lock_lock(&lock)
            worldPipelines[key] = compiled
            os_unfair_lock_unlock(&lock)
            return compiled
        } catch {
            NSLog("[world-render] Failed to compile world MSL for shader_id=0x%08X: \(error)\n%@", shaderId, generated.source)
            return nil
        }
    }

    private static func generateWorldMSL(
        shaderId: UInt32,
        ampCount: Int,
        isHUD: Bool
    ) -> (source: String, numFloats: Int, usedTex0: Bool, usedTex1: Bool, usedNoise: Bool) {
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
                if item >= 1 && item <= 4 && Int(item) > numInputs { numInputs = Int(item) }
                if item == 5 || item == 6 { usedTex0 = true }
                if item == 7 { usedTex1 = true }
            }
        }

        let doSingle = [c[0][2] == 0, c[1][2] == 0]
        let doMultiply = [c[0][1] == 0 && c[0][3] == 0, c[1][1] == 0 && c[1][3] == 0]
        let doMix = [c[0][1] == c[0][3], c[1][1] == c[1][3]]
        let colorAlphaSame = (shaderId & 0xFFF) == ((shaderId >> 12) & 0xFFF)
        let usedNoise = optAlpha && optNoise

        let ampParam = ampCount > 1 ? ", ushort ampId [[amplification_id]]" : ""
        let worldVPExpr = ampCount > 1 ? "(ampId == 0 ? u.worldToClip0 : u.worldToClip1)" : "u.worldToClip0"
        let hudVPExpr = ampCount > 1 ? "(ampId == 0 ? u.windowToClip0 : u.windowToClip1)" : "u.windowToClip0"

        var offset = 4
        var vOutFields = "    float4 position [[position]];\n"
        if !isHUD {
            vOutFields += "    float3 localPos;\n"
            vOutFields += "    float3 clipParams;\n" // (clipMode, cylRadius, cylHeight)
        }

        var vBody: String
        if isHUD {
            vBody = """
                float invW = (abs(v[3]) > 1e-6) ? (1.0 / v[3]) : 1.0;
                float ndcX = v[0] * invW;
                float ndcY = v[1] * invW;
                float4 winPos = float4(ndcX * u.halfWidth, ndcY * u.halfHeight, u.zOffset, 1.0);
                out.position = \(hudVPExpr) * winPos;
                if (u.forcedDepth > 0.0) { out.position.z = u.forcedDepth * out.position.w; }\n
            """
        } else {
            vBody = """
                float4 clip = float4(v[0] / u.aspectXScale, v[1], v[2], v[3]);
                float4 gw = u.unproj * clip;
                float invW = (abs(gw.w) > 1e-6) ? (1.0 / gw.w) : 1.0;
                gw *= invW;
                out.position = \(worldVPExpr) * gw;
                out.localPos = (u.clipMode != 0) ? (u.windowFromGameWorld * gw).xyz : float3(0.0, 0.0, -1.0);
                out.clipParams = float3(float(u.clipMode), u.cylinderRadius, u.cylinderHeight);\n
            """
        }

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
        if !isHUD {
            fBody += """
                int cmode = int(in.clipParams.x + 0.5);
                if (cmode == 1 && in.localPos.z > in.clipParams.y) { discard_fragment(); }
                if (cmode == 2 && (length(in.localPos.xz) > in.clipParams.y || in.localPos.y < -0.005 || in.localPos.y > in.clipParams.z)) { discard_fragment(); }\n
            """
        }
        if usedTex0 {
            fBody += "    float4 texVal0 = uTex0.sample(uSamp0, in.vTexCoord);\n"
        }
        if usedTex1 {
            fBody += "    float4 texVal1 = uTex1.sample(uSamp1, in.vTexCoord);\n"
        }
        if !colorAlphaSame && optAlpha {
            let rgbExpr = SnapshotRenderer.formulaExpr(c: c, onlyAlpha: false, doSingle: doSingle[0], doMultiply: doMultiply[0], doMix: doMix[0], withAlpha: false, optAlpha: true)
            let aExpr = SnapshotRenderer.formulaExpr(c: c, onlyAlpha: true, doSingle: doSingle[1], doMultiply: doMultiply[1], doMix: doMix[1], withAlpha: true, optAlpha: true)
            fBody += "    float4 texel = float4(\(rgbExpr), \(aExpr));\n"
        } else {
            let expr = SnapshotRenderer.formulaExpr(c: c, onlyAlpha: false, doSingle: doSingle[0], doMultiply: doMultiply[0], doMix: doMix[0], withAlpha: optAlpha, optAlpha: optAlpha)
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

        if optAlpha {
            fBody += """
                float3 outRGB = kConvertSRGBToLinear ? srgbToLinear(texel.rgb) : texel.rgb;
                float outA = kForceOpaqueAlpha ? 1.0 : texel.a;
                return float4(outRGB, outA);\n
            """
        } else {
            fBody += """
                float3 outRGB = kConvertSRGBToLinear ? srgbToLinear(texel) : texel;
                return float4(outRGB, 1.0);\n
            """
        }

        let noiseHelper = usedNoise ? """
        static float sm64_random(float3 value) {
            float r = dot(sin(value), float3(12.9898, 78.233, 37.719));
            return fract(sin(r) * 143758.5453);
        }
        """ : ""

        let uniformStruct = isHUD ? """
        struct Uniforms {
            float4x4 windowToClip0;
            float4x4 windowToClip1;
            float halfWidth;
            float halfHeight;
            float zOffset;
            float forcedDepth;
        };
        """ : """
        struct Uniforms {
            float4x4 unproj;
            float4x4 worldToClip0;
            float4x4 worldToClip1;
            float4x4 windowFromGameWorld;
            float aspectXScale;
            int clipMode;
            float cylinderRadius;
            float cylinderHeight;
        };
        """

        let source = """
        #include <metal_stdlib>
        using namespace metal;

        constant bool kConvertSRGBToLinear [[function_constant(0)]];
        constant bool kForceOpaqueAlpha [[function_constant(1)]];

        static float3 srgbToLinear(float3 c) {
            float3 lo = c / 12.92;
            float3 hi = pow(max((c + 0.055) / 1.055, float3(0.0)), float3(2.4));
            return select(hi, lo, c <= 0.04045);
        }

        \(uniformStruct)

        struct VOut {
        \(vOutFields)};

        \(noiseHelper)

        vertex VOut sm64_world_vs(uint vid [[vertex_id]],
                                  device const float *verts [[buffer(0)]],
                                  constant Uniforms &u [[buffer(1)]]\(ampParam)) {
            device const float *v = verts + vid * \(numFloats);
            VOut out;
        \(vBody)    return out;
        }

        fragment float4 sm64_world_fs(\(fParams)) {
        \(fBody)}
        """
        return (source, numFloats, usedTex0, usedTex1, usedNoise)
    }
}
