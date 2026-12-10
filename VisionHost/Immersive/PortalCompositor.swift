import ARKit
import CompositorServices
import Foundation
import Metal
import SwiftUI
import simd

enum PortalRuntimeFlags {
    /// Parsed ONCE at startup from launch arguments, environment, and Documents/mario-env.txt.
    /// Never performs file I/O inside the render loop (Fix #1).
    private static let cachedTokens: Set<String> = {
        var tokens: Set<String> = []
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return tokens
        }
        let envURL = docs.appendingPathComponent("mario-env.txt")
        guard let text = try? String(contentsOf: envURL, encoding: .utf8) else { return tokens }
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            tokens.insert(line)
        }
        return tokens
    }()

    static let forceDepthCopyFallback: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--force-depth-copy") { return true }
        if ProcessInfo.processInfo.environment["MARIO_FORCE_DEPTH_COPY"] == "1" { return true }
        return cachedTokens.contains("MARIO_FORCE_DEPTH_COPY=1") || cachedTokens.contains("force-depth-copy")
    }()

    /// Skip the cartridge and open the game window directly (as before the cartridge existed).
    static let skipCartridge: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--skip-cartridge") { return true }
        if ProcessInfo.processInfo.environment["MARIO_SKIP_CARTRIDGE"] == "1" { return true }
        return cachedTokens.contains("MARIO_SKIP_CARTRIDGE=1") || cachedTokens.contains("skip-cartridge")
    }()

    static let disableFoveation: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--disable-foveation") { return true }
        if ProcessInfo.processInfo.environment["MARIO_DISABLE_FOVEATION"] == "1" { return true }
        return cachedTokens.contains("MARIO_DISABLE_FOVEATION=1") || cachedTokens.contains("disable-foveation")
    }()

    static let useWallClockForSnapshot: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--snapshot-by-now") { return true }
        if ProcessInfo.processInfo.environment["MARIO_SNAPSHOT_BY_NOW"] == "1" { return true }
        return cachedTokens.contains("MARIO_SNAPSHOT_BY_NOW=1")
    }()

    static let disableRoomCarry: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--disable-room-carry") { return true }
        if ProcessInfo.processInfo.environment["MARIO_DISABLE_ROOM_CARRY"] == "1" { return true }
        return cachedTokens.contains("MARIO_DISABLE_ROOM_CARRY=1") || cachedTokens.contains("disable-room-carry")
    }()

    static let disableDiorama: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--disable-diorama") { return true }
        if ProcessInfo.processInfo.environment["MARIO_DISABLE_DIORAMA"] == "1" { return true }
        return cachedTokens.contains("MARIO_DISABLE_DIORAMA=1") || cachedTokens.contains("disable-diorama")
    }()

    static let disableMenuHands: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--disable-menu-hands") { return true }
        if ProcessInfo.processInfo.environment["MARIO_DISABLE_MENU_HANDS"] == "1" { return true }
        return cachedTokens.contains("MARIO_DISABLE_MENU_HANDS=1") || cachedTokens.contains("disable-menu-hands")
    }()

    static let disableOptions: Bool = {
        if ProcessInfo.processInfo.arguments.contains("--disable-options") { return true }
        if ProcessInfo.processInfo.environment["MARIO_DISABLE_OPTIONS"] == "1" { return true }
        return cachedTokens.contains("MARIO_DISABLE_OPTIONS=1") || cachedTokens.contains("disable-options")
    }()
}

struct PortalLayerConfiguration: CompositorLayerConfiguration {
    nonisolated(unsafe) static var directDepthStencil = false
    let optionsManager: SM64OptionsManager?

    init(optionsManager: SM64OptionsManager? = nil) {
        self.optionsManager = optionsManager
    }

    static var canAmplify: Bool {
        MTLCreateSystemDefaultDevice()?.supportsVertexAmplificationCount(2) ?? false
    }

    func makeConfiguration(
        capabilities: LayerRenderer.Capabilities,
        configuration: inout LayerRenderer.Configuration
    ) {
        configuration.colorFormat = .bgra8Unorm_srgb

        let forcedFallback = PortalRuntimeFlags.forceDepthCopyFallback
        let supportedDepths = capabilities.supportedDepthFormats
        let supportsCombinedDS = !forcedFallback && supportedDepths.contains(.depth32Float_stencil8)
        Self.directDepthStencil = supportsCombinedDS
        configuration.depthFormat = supportsCombinedDS ? .depth32Float_stencil8 : .depth32Float

        let wantFoveate = PortalRuntimeFlags.disableOptions ? true : (optionsManager?.foveationEnabled ?? true)
        let foveate = wantFoveate && !PortalRuntimeFlags.disableFoveation && capabilities.supportsFoveation && Self.canAmplify
        configuration.isFoveationEnabled = foveate
        if foveate {
            configuration.maxRenderQuality = .init(1.0)
        }
        optionsManager?.noteAppliedFoveation(foveate)

        let layouts = capabilities.supportedLayouts(options: foveate ? [.foveationEnabled] : [])
        configuration.layout = layouts.contains(.layered) ? .layered : .dedicated

        let depthModeDesc = supportsCombinedDS
            ? "direct depth32Float_stencil8"
            : (forcedFallback ? "FORCED depth-copy fallback -> depth32Float" : "depth-copy fallback -> depth32Float")
        NSLog(
            "[cp] Configured CompositorLayer: color=%lu depth=%lu (%@) foveation=%d layout=%@",
            configuration.colorFormat.rawValue,
            configuration.depthFormat.rawValue,
            depthModeDesc,
            foveate ? 1 : 0,
            configuration.layout == .layered ? "layered" : "dedicated"
        )
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let c = components
        return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) * 1e-18
    }
}

/// Drives the visionOS Compositor Services render loop for the mixed-reality stereo portal window.
final class PortalCompositor: @unchecked Sendable {
    private let layerRenderer: LayerRenderer
    private let gameLoop: GameLoop
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let snapshotRenderer: SnapshotRenderer
    private let worldRenderer: WorldSpaceRenderer
    // The game starts as a cartridge on the table; stretching it open with both hands makes the window.
    private let cartridge = CartridgeController(skip: PortalRuntimeFlags.skipCartridge)
    private var cartridgeRenderer: CartridgeRenderer?
    private var cartridgeHoldsGame = false
    // Living-room parkour: pieces the user builds in the room for Mario to run on.
    enum ParkourAction { case toggleBuilding, clear, level(Int), restart }
    private let parkour = ParkourController()
    private var parkourRenderer: ParkourRenderer?
    private var parkourActions: [ParkourAction] = []      // modeLock
    private var parkourSnapshot: FrameSnapshot?
    private var parkourStatus = ""
    private var parkourNotice: (text: String, until: Double)?
    private var parkourPanel: simd_float4x4?
    private var parkourMarioDraw: simd_float4x4?      // going through a pipe
    private var parkourMarioFeet: SIMD3<Float>?      // only while he runs in the room
    /// Mario on his way to the start of a level: held there until the game has the level's collision.
    private final class StartPlacement: @unchecked Sendable {
        let at: SIMD3<Float>, since: Double
        private var lock = os_unfair_lock_s(), _meshReady = false
        init(at: SIMD3<Float>, since: Double) { self.at = at; self.since = since }
        var meshReady: Bool {
            get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _meshReady }
            set { os_unfair_lock_lock(&lock); _meshReady = newValue; os_unfair_lock_unlock(&lock) }
        }
    }
    private var startPlacement: StartPlacement?
    private var wantsMarioOnStart = false
    private var levelMap: FloorMap?
    private static let bestTimesKey = "MarioLevelBest2"      // count up when the levels change: old times do not compare
    private var parkourGripFrames = (total: 0, hidden: 0)
    /// Called on the render thread.
    var onParkour: ((_ status: String, _ building: Bool, _ events: [ParkourEvent]) -> Void)?

    func perform(_ a: ParkourAction) {
        os_unfair_lock_lock(&modeLock)
        parkourActions.append(a)
        os_unfair_lock_unlock(&modeLock)
    }
    private var cartridgePlacementStart: Double?
    /// True while the cartridge is closed: the host should not resume the game when attaching.
    var holdsGamePaused: Bool { cartridge.phase != .open }

    private let arSession = ARKitSession()
    private let worldTracking = WorldTrackingProvider()
    private let handTracker = HandTracker()
    private let roomMeshManager: RoomMeshManager
    private var roomSpace = RoomCoordinateSpace()
    private var renderThread: Thread?

    // Used only when capabilities.supportedDepthFormats does not include .depth32Float_stencil8
    private var privateDepthStencilTexture: MTLTexture?
    private var depthCopyPipeline2D: MTLRenderPipelineState?
    private var depthCopyPipelineArray: MTLRenderPipelineState?
    private let depthCopyDepthState: MTLDepthStencilState

    private var hostFromWindow: simd_float4x4?
    /// Preserved from initial window placement so floor height updates never shift the room origin to a dragged window (Fix #5).
    private var initialWindowTransform: simd_float4x4?
    private var windowWidth: Float = 1.0
    private var windowHeight: Float { windowWidth * 9.0 / 16.0 }
    private let minWindowWidth: Float = 0.5
    private let maxWindowWidth: Float = 4.0
    private let wallClockDelaySeconds: Double = 0.012

    // Fix #7: Measured display frame interval & adaptive snapshot selection delay
    private var prevPresentationTime: TimeInterval?
    private var recentFrameIntervals: [Double] = []
    private var measuredMedianFrameDt: Double = 1.0 / 90.0
    private var smoothedLeadSeconds: Double = 0.033
    private var hasSmoothedLead: Bool = false
    private var lastComputedDelayMs: Double = 45.0

    // B2: Hand gesture state for moving & scaling the portal window
    private enum WindowGesture {
        case none
        case singleHand(isLeft: Bool, grabOffset: SIMD3<Float>)
        case twoHand(startSpan: Float, startWidth: Float, startCenterOffset: SIMD3<Float>)
    }
    private var windowGesture: WindowGesture = .none
    private var isBorderHighlighted = false
    /// A hand is near the window edge (where a pinch drags the window): show a thin border as a hint.
    /// Otherwise the window has no frame, just the game.
    private var isBorderHovered = false
    private var lastWindowSmoothTime: Double = 0
    private var leftGestureFilter = OneEuroFilter3()
    private var rightGestureFilter = OneEuroFilter3()
    private var lastGestureFilterTime: Double = 0
    private var prevLeftGesturePinch = false
    private var prevRightGesturePinch = false
    private var leftPinchStartTime: Double?
    private var rightPinchStartTime: Double?

    // B3: Head-inside-window traversal state with hysteresis
    private var isHeadInsideWindow = false
    private var prevHeadLocalZ: Float?
    private var headEnterCount: Int = 0
    private var headExitCount: Int = 0

    // B4 / Fix #6: Pure-Swift CarryController state machine
    private let roomCarryEnabled: Bool
    private let carryController = CarryController()
    private var lifecycleTracker = LayerLifecycleTracker()

    // Stage 4 Part A: Tabletop Diorama mode (can be disabled via --disable-diorama)
    private var modeLock = os_unfair_lock_s()
    private var _displayMode: PortalDisplayMode = .portal
    private var appliedDrawFar: Bool = false
    private let dioramaController = DioramaController()
    private let pedestalTriangles: [SIMD3<Float>] = DioramaController.buildPedestalTriangles()

    var displayMode: PortalDisplayMode {
        os_unfair_lock_lock(&modeLock)
        let m = _displayMode
        os_unfair_lock_unlock(&modeLock)
        return m
    }

    /// Off (default): the game is a flat picture on the window. On: the window looks into a 3D world.
    private var _window3D = false
    private var flatWindow = true      // this frame's value (render thread)
    func setWindow3D(_ on: Bool) {
        os_unfair_lock_lock(&modeLock)
        _window3D = on
        os_unfair_lock_unlock(&modeLock)
        NSLog("[cp] Window picture -> %@", on ? "3D" : "flat")
    }

    func setDisplayMode(_ mode: PortalDisplayMode) {
        let target: PortalDisplayMode = PortalRuntimeFlags.disableDiorama ? .portal : mode
        os_unfair_lock_lock(&modeLock)
        let changed = (_displayMode != target)
        _displayMode = target
        os_unfair_lock_unlock(&modeLock)
        if changed {
            NSLog("[cp] Switching display mode -> %@", target.rawValue)
            if target == .diorama {
                dioramaController.resetPlacement()
                let resetCmds = carryController.reset(reason: "switch_to_diorama")
                gameLoop.dispatch(resetCmds)
                let wantDrawFar = PortalRuntimeFlags.disableOptions ? true : (gameLoop.optionsManager?.dioramaDrawFar ?? true)
                gameLoop.enqueue { bridge in
                    bridge.setDrawFar(enabled: wantDrawFar)
                }
                appliedDrawFar = wantDrawFar
            } else {
                gameLoop.enqueue { bridge in
                    bridge.setDrawFar(enabled: false)
                }
                appliedDrawFar = false
            }
        }
    }

    // Telemetry
    private var lastGameSequence: UInt64 = 0
    private var statsStart = MachClock.nowSeconds()
    private var windowDisplayFrames: UInt64 = 0
    private var windowNewGameFrames: UInt64 = 0
    private var windowRepeatedGameFrames: UInt64 = 0
    private var windowSkippedGameFrames: UInt64 = 0
    private var windowDroppedBatches: UInt64 = 0
    private var totalDisplayFrames: UInt64 = 0
    private var lastPresentationLeadMs: Double = 0

    private let onInvalidated: (() -> Void)?

    init?(
        layerRenderer: LayerRenderer,
        gameLoop: GameLoop,
        baseZipURL: URL?,
        onRoomStatus: ((String) -> Void)? = nil,
        onInvalidated: (() -> Void)? = nil
    ) {
        self.layerRenderer = layerRenderer
        self.gameLoop = gameLoop
        self.onInvalidated = onInvalidated
        self.roomCarryEnabled = !PortalRuntimeFlags.disableRoomCarry
        self.roomMeshManager = RoomMeshManager(gameLoop: gameLoop) { msg, _ in
            onRoomStatus?(msg)
        }
        let dev = layerRenderer.device
        self.device = dev
        guard let queue = dev.makeCommandQueue(),
              let snap = SnapshotRenderer(device: dev, precompileColorFormat: layerRenderer.configuration.colorFormat),
              let world = WorldSpaceRenderer(snapshotRenderer: snap, baseZipURL: baseZipURL) else {
            return nil
        }
        self.commandQueue = queue
        self.snapshotRenderer = snap
        self.worldRenderer = world
        self.cartridgeRenderer = CartridgeRenderer(device: dev, baseZipURL: baseZipURL)
        self.parkourRenderer = ParkourRenderer(device: dev)

        let dcDS = MTLDepthStencilDescriptor()
        dcDS.depthCompareFunction = .always
        dcDS.isDepthWriteEnabled = true
        guard let dsState = dev.makeDepthStencilState(descriptor: dcDS) else { return nil }
        self.depthCopyDepthState = dsState

        if !PortalRuntimeFlags.disableOptions, let opts = gameLoop.optionsManager {
            opts.onBringBackRequested = { [weak self] in
                self?.carryController.requestReturnToGame()
            }
        }
    }

    func start() {
        Task {
            var providers: [any DataProvider] = []
            if WorldTrackingProvider.isSupported {
                providers.append(worldTracking)
            }
            if handTracker.isSupported {
                providers.append(handTracker.provider)
            }
            let roomProviders = roomCarryEnabled ? roomMeshManager.supportedProviders : []
            providers.append(contentsOf: roomProviders)

            if !providers.isEmpty {
                do {
                    try await arSession.run(providers)
                    if handTracker.isSupported {
                        handTracker.startListening()
                    }
                    if roomCarryEnabled {
                        let sceneOK = SceneReconstructionProvider.isSupported
                        let planeOK = PlaneDetectionProvider.isSupported
                        roomMeshManager.startListening(sceneSupported: sceneOK, planeSupported: planeOK)
                    } else {
                        roomMeshManager.markUnavailable(reason: "Room carry disabled (--disable-room-carry)")
                    }
                    NSLog("[cp] ARKit session started (world=%d, hands=%d, scene=%d, planes=%d)",
                          WorldTrackingProvider.isSupported ? 1 : 0,
                          handTracker.isSupported ? 1 : 0,
                          (roomCarryEnabled && SceneReconstructionProvider.isSupported) ? 1 : 0,
                          (roomCarryEnabled && PlaneDetectionProvider.isSupported) ? 1 : 0)
                } catch {
                    // Fallback: run without room providers if world sensing permission was denied
                    NSLog("[cp] Full ARKit session failed (\(error)); retrying without room scanning")
                    roomMeshManager.markUnavailable(reason: "World sensing denied or unavailable (Mario returns to game on release)")
                    var fallback: [any DataProvider] = []
                    if WorldTrackingProvider.isSupported { fallback.append(worldTracking) }
                    if handTracker.isSupported { fallback.append(handTracker.provider) }
                    if !fallback.isEmpty {
                        do {
                            try await arSession.run(fallback)
                            if handTracker.isSupported { handTracker.startListening() }
                        } catch {
                            NSLog("[cp] Fallback ARKit session failed: \(error)")
                        }
                    }
                }
            } else {
                roomMeshManager.markUnavailable(reason: "ARKit providers not supported on this device")
                NSLog("[cp] ARKit providers not supported; using default head pose")
            }
        }

        let thread = Thread { [weak self] in
            self?.renderLoop()
        }
        thread.name = "SM64CompositorRenderThread"
        thread.qualityOfService = .userInteractive
        self.renderThread = thread
        thread.start()
    }

    private func ensurePrivateDepthStencilTexture(matching depthTex: MTLTexture) -> MTLTexture? {
        if let ds = privateDepthStencilTexture,
           ds.width == depthTex.width,
           ds.height == depthTex.height,
           ds.arrayLength == depthTex.arrayLength,
           ds.textureType == depthTex.textureType {
            return ds
        }
        let desc = MTLTextureDescriptor()
        desc.textureType = depthTex.textureType
        desc.pixelFormat = .depth32Float_stencil8
        desc.width = depthTex.width
        desc.height = depthTex.height
        desc.arrayLength = depthTex.arrayLength
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        privateDepthStencilTexture = device.makeTexture(descriptor: desc)
        return privateDepthStencilTexture
    }

    private func getDepthCopyPipeline(isArray: Bool, depthFormat: MTLPixelFormat, colorFormat: MTLPixelFormat, ampCount: Int) -> MTLRenderPipelineState? {
        if isArray, let p = depthCopyPipelineArray { return p }
        if !isArray, let p = depthCopyPipeline2D { return p }

        let texDecl = isArray ? "depth2d_array<float> srcDepth [[texture(0)]]" : "depth2d<float> srcDepth [[texture(0)]]"
        let ampParam = isArray ? ", ushort ampId [[amplification_id]]" : ""
        let sliceField = isArray ? "    uint slice;\n" : ""
        let sliceAssign = isArray ? "    out.slice = ampId;\n" : ""
        let sampleExpr = isArray ? "srcDepth.read(uint2(in.position.xy), in.slice)" : "srcDepth.read(uint2(in.position.xy))"

        let src = """
        #include <metal_stdlib>
        using namespace metal;

        struct DCOut {
            float4 position [[position]];
        \(sliceField)};

        struct DCFragOut {
            float depth [[depth(any)]];
        };

        vertex DCOut dc_vs(uint vid [[vertex_id]]\(ampParam)) {
            const float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
            DCOut out;
            out.position = float4(pos[vid], 0.0, 1.0);
        \(sliceAssign)    return out;
        }

        fragment DCFragOut dc_fs(DCOut in [[stage_in]], \(texDecl)) {
            DCFragOut o;
            o.depth = \(sampleExpr);
            return o;
        }
        """
        do {
            let lib = try device.makeLibrary(source: src, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "dc_vs")
            desc.fragmentFunction = lib.makeFunction(name: "dc_fs")
            desc.colorAttachments[0].pixelFormat = colorFormat
            desc.colorAttachments[0].writeMask = []
            desc.depthAttachmentPixelFormat = depthFormat
            if isArray && ampCount > 1 {
                desc.maxVertexAmplificationCount = ampCount
            }
            let pipe = try device.makeRenderPipelineState(descriptor: desc)
            if isArray { depthCopyPipelineArray = pipe } else { depthCopyPipeline2D = pipe }
            return pipe
        } catch {
            NSLog("[cp] Failed to compile depth copy pipeline: \(error)")
            return nil
        }
    }

    private func encodeDepthCopyPass(
        commandBuffer: MTLCommandBuffer,
        srcDepthStencil: MTLTexture,
        dstColor: MTLTexture,
        dstDepth: MTLTexture,
        views: [LayerRenderer.Drawable.View],
        rasterizationRateMap: MTLRasterizationRateMap?,
        isLayered: Bool,
        sliceIndex: Int = 0
    ) {
        let isArray = isLayered && views.count > 1
        guard let pipe = getDepthCopyPipeline(
            isArray: isArray,
            depthFormat: dstDepth.pixelFormat,
            colorFormat: dstColor.pixelFormat,
            ampCount: isArray ? views.count : 1
        ) else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dstColor
        pass.colorAttachments[0].loadAction = .load
        pass.colorAttachments[0].storeAction = .store
        if !isArray { pass.colorAttachments[0].slice = sliceIndex }

        pass.depthAttachment.texture = dstDepth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 0.0
        if !isArray { pass.depthAttachment.slice = sliceIndex }

        if isArray {
            pass.renderTargetArrayLength = views.count
            pass.rasterizationRateMap = rasterizationRateMap
        }

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { enc.endEncoding() }

        if isArray {
            enc.setViewports(views.map { $0.textureMap.viewport })
            var mappings = (0..<views.count).map { idx in
                MTLVertexAmplificationViewMapping(
                    viewportArrayIndexOffset: UInt32(idx),
                    renderTargetArrayIndexOffset: UInt32(views[idx].textureMap.sliceIndex)
                )
            }
            enc.setVertexAmplificationCount(views.count, viewMappings: &mappings)
        } else {
            enc.setViewport(views[0].textureMap.viewport)
        }

        enc.setRenderPipelineState(pipe)
        enc.setDepthStencilState(depthCopyDepthState)
        enc.setFragmentTexture(srcDepthStencil, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private func placeWindowInFrontOf(head: simd_float4x4) -> simd_float4x4 {
        let headPos = SIMD3<Float>(head.columns.3.x, head.columns.3.y, head.columns.3.z)
        var forward = SIMD3<Float>(-head.columns.2.x, 0, -head.columns.2.z)
        let len = simd_length(forward)
        if len < 1e-4 {
            forward = SIMD3<Float>(0, 0, -1)
        } else {
            forward /= len
        }
        let windowCenter = headPos + forward * 1.2
        let zAxis = -forward
        let yAxis = SIMD3<Float>(0, 1, 0)
        let xAxis = simd_normalize(simd_cross(yAxis, zAxis))
        return simd_float4x4(
            SIMD4<Float>(xAxis.x, xAxis.y, xAxis.z, 0),
            SIMD4<Float>(yAxis.x, yAxis.y, yAxis.z, 0),
            SIMD4<Float>(zAxis.x, zAxis.y, zAxis.z, 0),
            SIMD4<Float>(windowCenter.x, windowCenter.y, windowCenter.z, 1)
        )
    }

    private func defaultHeadPose() -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(0, 1.4, 0, 1)
        return m
    }

    private func makeYawFacingTransform(center: SIMD3<Float>, targetPos: SIMD3<Float>) -> simd_float4x4 {
        var zAxis = SIMD3<Float>(targetPos.x - center.x, 0, targetPos.z - center.z)
        let len = simd_length(zAxis)
        if len < 1e-4 {
            zAxis = SIMD3<Float>(0, 0, 1)
        } else {
            zAxis /= len
        }
        let yAxis = SIMD3<Float>(0, 1, 0)
        let xAxis = simd_normalize(simd_cross(yAxis, zAxis))
        return simd_float4x4(
            SIMD4<Float>(xAxis.x, xAxis.y, xAxis.z, 0),
            SIMD4<Float>(yAxis.x, yAxis.y, yAxis.z, 0),
            SIMD4<Float>(zAxis.x, zAxis.y, zAxis.z, 0),
            SIMD4<Float>(center.x, center.y, center.z, 1)
        )
    }

    private func makeTwoHandYawTransform(center: SIMD3<Float>, leftPos: SIMD3<Float>, rightPos: SIMD3<Float>, headPos: SIMD3<Float>) -> simd_float4x4 {
        var xAxis = SIMD3<Float>(rightPos.x - leftPos.x, 0, rightPos.z - leftPos.z)
        let len = simd_length(xAxis)
        if len < 1e-4 {
            return makeYawFacingTransform(center: center, targetPos: headPos)
        }
        xAxis /= len
        let yAxis = SIMD3<Float>(0, 1, 0)
        var zAxis = simd_normalize(simd_cross(xAxis, yAxis))
        // Keep the front face of the window oriented toward the user
        let toHead = SIMD3<Float>(headPos.x - center.x, 0, headPos.z - center.z)
        if simd_dot(zAxis, toHead) < 0 {
            zAxis = -zAxis
            xAxis = -xAxis
        }
        return simd_float4x4(
            SIMD4<Float>(xAxis.x, xAxis.y, xAxis.z, 0),
            SIMD4<Float>(yAxis.x, yAxis.y, yAxis.z, 0),
            SIMD4<Float>(zAxis.x, zAxis.y, zAxis.z, 0),
            SIMD4<Float>(center.x, center.y, center.z, 1)
        )
    }

    private func isNearWindowBorder(worldPoint: SIMD3<Float>, windowTransform: simd_float4x4) -> Bool {
        let local4 = windowTransform.inverse * SIMD4<Float>(worldPoint.x, worldPoint.y, worldPoint.z, 1)
        let ax = abs(local4.x)
        let ay = abs(local4.y)
        let az = abs(local4.z)
        // 8 cm inside / 12 cm outside / 15 cm deep: wider than the first 6/9/12 cm (hard to hit), narrower
        // than 10/15/20 cm (reaching for Mario near an edge started drags).
        guard az <= 0.15 else { return false }
        let hw = windowWidth * 0.5
        let hh = windowHeight * 0.5
        let inOuter = (ax <= hw + 0.12) && (ay <= hh + 0.12)
        let inInner = (ax < max(0, hw - 0.08)) && (ay < max(0, hh - 0.08))
        return inOuter && !inInner
    }

    /// Diagnostics for "it takes several tries to grab Mario": on every new pinch, logs how far it was from
    /// Mario (3D distance and line-of-sight angle) and whether it grabbed him or was taken by a window drag.
    private func logGrabAttempts(hands: [(Bool, CarryHandState)], snapshot: FrameSnapshot,
                                 headPos: SIMD3<Float>, isDraggingWindow: Bool) {
        for (isLeft, hand) in hands {
            let pinching = hand.isTracked && hand.isPinching
            let was = isLeft ? lastLeftPinchLogged : lastRightPinchLogged
            if pinching && !was, let m = carryController.lastMarioHostPos {
                let d = simd_distance(hand.pinchPosition, m)
                let tan = CarryController.lineOfSightTan(head: headPos, pinch: hand.pinchPosition, mario: m)
                let grabbed = carryController.grabbingLeft == isLeft
                NSLog("[grab] %@ pinch: carry=%d status=%d dist=%.3f m (limit %.3f) losTan=%@ (limit %.2f) windowDrag=%d -> %@",
                      isLeft ? "L" : "R", snapshot.carryMode, snapshot.marioStatus, d,
                      CarryController.directGrabRadiusMeters,
                      tan.map { String(format: "%.3f", $0) } ?? "n/a", CarryController.lineOfSightGrabTan,
                      isDraggingWindow ? 1 : 0, grabbed ? "GRABBED" : "missed")
            }
            if isLeft { lastLeftPinchLogged = pinching } else { lastRightPinchLogged = pinching }
        }
    }

    /// A pinch near Mario (or on his line of sight) is a grab, never a window drag: with Mario standing
    /// low in the window, pinches at him often landed in the border band and moved the window instead.
    private func isPinchAimedAtMario(_ p: SIMD3<Float>, headPos: SIMD3<Float>) -> Bool {
        guard roomCarryEnabled, let m = carryController.lastMarioHostPos else { return false }
        if simd_distance(p, m) < 0.15 { return true }
        if let t = CarryController.lineOfSightTan(head: headPos, pinch: p, mario: m), t < CarryController.lineOfSightGrabTan * 1.5 {
            return true
        }
        return false
    }

    private func updateHandGestures(headPose: simd_float4x4, hands: HandTrackingSnapshot) {
        guard var winTransform = hostFromWindow else { return }
        isBorderHovered = [hands.left, hands.right].contains { $0.isTracked && isNearWindowBorder(worldPoint: $0.pinchPosition, windowTransform: winTransform) }
        if carryController.grabbingLeft != nil {
            windowGesture = .none
            isBorderHighlighted = false
            prevLeftGesturePinch = hands.left.isTracked && hands.left.isPinching
            prevRightGesturePinch = hands.right.isTracked && hands.right.isPinching
            return
        }
        let leftPinch = hands.left.isTracked && hands.left.isPinching
        let rightPinch = hands.right.isTracked && hands.right.isPinching
        // Smoothed pinch points for window gestures (see OneEuroFilter3).
        let filterNow = MachClock.nowSeconds()
        let fdt = Float(min(0.05, max(0.001, filterNow - lastGestureFilterTime)))
        lastGestureFilterTime = filterNow
        let lFiltered = leftPinch ? leftGestureFilter.filter(hands.left.pinchPosition, dt: fdt) : hands.left.pinchPosition
        let rFiltered = rightPinch ? rightGestureFilter.filter(hands.right.pinchPosition, dt: fdt) : hands.right.pinchPosition
        if !leftPinch { leftGestureFilter.reset() }
        if !rightPinch { rightGestureFilter.reset() }
        // Window gestures start only on a FRESH pinch: a hand holding a PS VR2 controller reads as pinching
        // all the time, and a pinch already held (e.g. sweeping toward Mario) must not start a drag when it
        // passes the window edge. Both triggered unwanted drags/resizes while pulling Mario out on device.
        let gestureNow = MachClock.nowSeconds()
        let leftFresh = leftPinch && !prevLeftGesturePinch
        let rightFresh = rightPinch && !prevRightGesturePinch
        if leftFresh { leftPinchStartTime = gestureNow }
        if rightFresh { rightPinchStartTime = gestureNow }
        if !leftPinch { leftPinchStartTime = nil }
        if !rightPinch { rightPinchStartTime = nil }
        prevLeftGesturePinch = leftPinch
        prevRightGesturePinch = rightPinch
        let headPos = SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        let winCenter = SIMD3<Float>(winTransform.columns.3.x, winTransform.columns.3.y, winTransform.columns.3.z)

        if leftPinch && rightPinch {
            let lPos = lFiltered
            let rPos = rFiltered
            let span = max(0.05, simd_length(rPos - lPos))
            let mid = (lPos + rPos) * 0.5

            switch windowGesture {
            case .twoHand(let startSpan, let startWidth, let startCenterOffset):
                let ratio = span / startSpan
                let newWidth = min(maxWindowWidth, max(minWindowWidth, startWidth * ratio))
                let newCenter = mid + startCenterOffset * (newWidth / startWidth)
                winTransform = makeTwoHandYawTransform(center: newCenter, leftPos: lPos, rightPos: rPos, headPos: headPos)
                applySmoothedWindow(target: winTransform, width: newWidth)
                isBorderHighlighted = true
            case .singleHand, .none:
                let nearBorder = isNearWindowBorder(worldPoint: lPos, windowTransform: winTransform)
                    || isNearWindowBorder(worldPoint: rPos, windowTransform: winTransform)
                // Both pinches must have started within 0.6 s of each other (a controller-holding hand that
                // has "pinched" for seconds does not count as the second hand of a resize).
                let startedTogether: Bool = {
                    guard let a = leftPinchStartTime, let b = rightPinchStartTime else { return false }
                    return abs(a - b) < 1.0
                }()
                let bothNearBorder = isNearWindowBorder(worldPoint: lPos, windowTransform: winTransform)
                    && isNearWindowBorder(worldPoint: rPos, windowTransform: winTransform)
                let secondHandJustJoined = (leftFresh || rightFresh)
                if case .singleHand = windowGesture, secondHandJustJoined {
                    windowGesture = .twoHand(startSpan: span, startWidth: windowWidth, startCenterOffset: winCenter - mid)
                    isBorderHighlighted = true
                } else if nearBorder && (startedTogether || bothNearBorder) && !isPinchAimedAtMario(lPos, headPos: headPos)
                            && !isPinchAimedAtMario(rPos, headPos: headPos) {
                    windowGesture = .twoHand(startSpan: span, startWidth: windowWidth, startCenterOffset: winCenter - mid)
                    isBorderHighlighted = true
                }
            }
            return
        }

        if leftPinch || rightPinch {
            let isLeft = leftPinch
            let pPos = isLeft ? lFiltered : rFiltered

            switch windowGesture {
            case .singleHand(let activeLeft, let grabOffset) where activeLeft == isLeft:
                let newCenter = pPos + grabOffset
                applySmoothedWindow(target: makeYawFacingTransform(center: newCenter, targetPos: headPos), width: windowWidth)
                isBorderHighlighted = true
            case .twoHand:
                // Smoothly transition from two-hand back to single-hand drag
                windowGesture = .singleHand(isLeft: isLeft, grabOffset: winCenter - pPos)
                isBorderHighlighted = true
            case .none, .singleHand:
                let fresh = isLeft ? leftFresh : rightFresh
                if fresh && isNearWindowBorder(worldPoint: pPos, windowTransform: winTransform) && !isPinchAimedAtMario(pPos, headPos: headPos) {
                    windowGesture = .singleHand(isLeft: isLeft, grabOffset: winCenter - pPos)
                    isBorderHighlighted = true
                } else {
                    windowGesture = .none
                    isBorderHighlighted = false
                }
            }
            return
        }

        windowGesture = .none
        isBorderHighlighted = false
    }

    /// Hand-tracking samples jitter and arrive at a different rate than the display, so a window glued to
    /// the raw pinch point moved in small jerks. Follow the gesture's target with a short (~25 ms) critically
    /// damped lag instead: position and width lerp, the yaw-only rotation blends its horizontal axis.
    private func applySmoothedWindow(target: simd_float4x4, width: Float) {
        let now = MachClock.nowSeconds()
        let dt = min(0.05, max(0.0, now - lastWindowSmoothTime))
        lastWindowSmoothTime = now
        guard let cur = hostFromWindow, dt > 0 else {
            hostFromWindow = target
            windowWidth = width
            return
        }
        let a = Float(1.0 - exp(-dt / 0.012))   // inputs are One-Euro filtered; keep only a light 12 ms blend
        let p0 = SIMD3<Float>(cur.columns.3.x, cur.columns.3.y, cur.columns.3.z)
        let p1 = SIMD3<Float>(target.columns.3.x, target.columns.3.y, target.columns.3.z)
        let x0 = SIMD3<Float>(cur.columns.0.x, 0, cur.columns.0.z)
        let x1 = SIMD3<Float>(target.columns.0.x, 0, target.columns.0.z)
        var x = x0 + (x1 - x0) * a
        x = simd_length(x) < 1e-4 ? x1 : simd_normalize(x)
        let y = SIMD3<Float>(0, 1, 0)
        let z = simd_normalize(simd_cross(x, y))
        let p = p0 + (p1 - p0) * a
        hostFromWindow = simd_float4x4(SIMD4<Float>(x, 0), SIMD4<Float>(y, 0), SIMD4<Float>(z, 0), SIMD4<Float>(p, 1))
        windowWidth += (width - windowWidth) * a
    }

    private func updateHeadTraversal(headPose: simd_float4x4, windowTransform: simd_float4x4) {
        let headPos4 = headPose.columns.3
        let local4 = windowTransform.inverse * headPos4
        let lx = local4.x
        let ly = local4.y
        let lz = local4.z
        let hw = windowWidth * 0.5 + 0.05
        let hh = windowHeight * 0.5 + 0.05

        if !isHeadInsideWindow {
            let crossedFromFront = (prevHeadLocalZ ?? 1.0) >= -0.02
            if lz < -0.02 && lz > -0.40 && crossedFromFront && abs(lx) <= hw && abs(ly) <= hh {
                isHeadInsideWindow = true
                headEnterCount += 1
                NSLog("[cp] Head ENTERED portal window (enter_count=%d, exit_count=%d, local=(%.2f, %.2f, %.2f))",
                      headEnterCount, headExitCount, lx, ly, lz)
            }
        } else {
            if lz > 0.04 {
                isHeadInsideWindow = false
                headExitCount += 1
                NSLog("[cp] Head EXITED portal window (enter_count=%d, exit_count=%d, local=(%.2f, %.2f, %.2f))",
                      headEnterCount, headExitCount, lx, ly, lz)
            }
        }
        prevHeadLocalZ = lz
    }

    // MARK: - Stage 3 (B2/B3/B4): Room Coordinate Space & CarryController Dispatch

    private func updateRoomAndHands(
        headPose: simd_float4x4,
        windowTransform: simd_float4x4,
        mapping: SM64WorldMath.PortalMapping,
        snapshot: FrameSnapshot,
        hands: HandTrackingSnapshot,
        now: Double
    ) {
        let headPos = SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        let marioInRoom = (snapshot.carryMode >= 2) || startPlacement != nil
        let scale = levelScale ?? mapping.metersPerGameUnit
        let initWin = initialWindowTransform ?? windowTransform
        var forceResubmit = false

        // B2 & Fix #5: Initialize room origin from INITIAL window placement; update floor/scale only while Mario is in game
        if !roomSpace.isInitialized {
            let floorY = roomMeshManager.detectedFloorY ?? (headPos.y - 1.4)
            roomSpace.initialize(fromInitialWindow: initWin, floorY: floorY, metersPerGameUnit: scale)
            forceResubmit = true
            NSLog("[room] Initialized room space: floorY=%.2f m, s_room=%.6f m/unit, coverage=±%.2f m",
                  floorY, roomSpace.metersPerGameUnit, roomSpace.coverageHalfExtentMeters)
        } else if !marioInRoom && carryController.grabbingLeft == nil {
            if let floorY = roomMeshManager.detectedFloorY,
               abs(floorY - roomSpace.hostFromRoomMeters.columns.3.y) > 0.05 {
                // Re-init using initialWindowTransform (Fix #5), not current dragged window, and force resubmit
                roomSpace.initialize(fromInitialWindow: initWin, floorY: floorY, metersPerGameUnit: scale)
                forceResubmit = true
                NSLog("[room] Updated room floorY=%.2f m (origin kept at initial window); forcing mesh resubmit", floorY)
            } else {
                let prevS = max(1e-6, roomSpace.metersPerGameUnit)
                if abs(scale - prevS) / prevS > 0.01 {
                    roomSpace.metersPerGameUnit = scale
                    forceResubmit = true
                    // s_room now follows the camera->Mario depth, so log only larger moves.
                    if abs(roomSpace.metersPerGameUnit - lastLoggedRoomScale) / max(1e-6, lastLoggedRoomScale) > 0.10 {
                        lastLoggedRoomScale = roomSpace.metersPerGameUnit
                        NSLog("[room] Updated s_room=%.6f m/unit (coverage=±%.2f m)",
                              roomSpace.metersPerGameUnit, roomSpace.coverageHalfExtentMeters)
                    }
                }
            }
        }

        if snapshot.carryMode != lastLoggedCarryMode {
            NSLog("[carry] carryMode %d -> %d (mario=(%.0f, %.0f, %.0f), grabbing=%d, room_tris=%d)",
                  lastLoggedCarryMode, snapshot.carryMode,
                  snapshot.marioPosition.x, snapshot.marioPosition.y, snapshot.marioPosition.z,
                  carryController.grabbingLeft != nil ? 1 : 0, snapshot.roomSurfaceCount)
            lastLoggedCarryMode = snapshot.carryMode
        }

        // Stick relative to the user's view while Mario runs in the room (the game's camera is frozen then).
        if snapshot.carryMode == 3 {
            gameLoop.setRoomStickMatrix(RoomStickMapping.matrix(
                gameView: SM64WorldMath.matrixFromBridge(snapshot.camera),
                roomFromHost: roomSpace.roomMetersFromHost,
                headPose: headPose))
        } else {
            gameLoop.setRoomStickMatrix(nil)
        }

        roomMeshManager.updateContext(
            roomSpace: roomSpace,
            userHostPos: headPos,
            marioInRoom: marioInRoom,
            interactionActive: snapshot.carryMode >= 1 || carryController.grabbingLeft != nil,
            forceResubmit: forceResubmit
        )

        guard roomCarryEnabled else { return }

        let isDraggingWindow: Bool
        if case .none = windowGesture { isDraggingWindow = false } else { isDraggingWindow = true }

        let leftInput = CarryHandState(
            isTracked: hands.left.isTracked,
            isPinching: hands.left.isPinching,
            pinchPosition: hands.left.pinchPosition,
            palmCenter: hands.left.palmCenter,
            palmPerimeter: hands.left.palmPerimeter
        )
        let rightInput = CarryHandState(
            isTracked: hands.right.isTracked,
            isPinching: hands.right.isPinching,
            pinchPosition: hands.right.pinchPosition,
            palmCenter: hands.right.palmCenter,
            palmPerimeter: hands.right.palmPerimeter
        )

        var carryInput = CarryInput(
            windowTransform: windowTransform,
            windowWidth: windowWidth,
            windowHeight: windowHeight,
            mapping: mapping,
            roomSpace: roomSpace,
            leftHand: leftInput,
            rightHand: rightInput,
            snapshot: snapshot,
            isDraggingWindow: isDraggingWindow,
            roomAvailable: roomMeshManager.isAvailable,
            now: now,
            headPosition: SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        )
        carryInput.roomScale = levelScale
        let output = carryController.step(input: carryInput)

        logGrabAttempts(hands: [(true, leftInput), (false, rightInput)], snapshot: snapshot,
                        headPos: SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z),
                        isDraggingWindow: isDraggingWindow)

        if output.didLockRoomScale {
            roomSpace = output.updatedRoomSpace
            NSLog("[carry] Locked s_room=%.6f m/unit on 1->2 crossing (coverage=±%.2f m)",
                  roomSpace.metersPerGameUnit, roomSpace.coverageHalfExtentMeters)
        }
        gameLoop.dispatch(output.commands)
    }

    /// Stage 4 Part B: Projects hand pinch/index-tip onto the 16:9 portal window plane during stage 1 (Goddard
    /// title face) and stage 2 (file select), mapping the central 4:3 region (aspectXScale = 0.75) to N64 320x240.
    private func updateMenuHandCursor(
        headPose: simd_float4x4,
        virtualEyeDistance: Float,
        windowTransform: simd_float4x4,
        snapshot: FrameSnapshot,
        hands: HandTrackingSnapshot
    ) {
        let isWindowGestureActive: Bool
        if case .none = windowGesture { isWindowGestureActive = false } else { isWindowGestureActive = true }

        guard !PortalRuntimeFlags.disableMenuHands,
              !isWindowGestureActive,
              (snapshot.stage == 1 || snapshot.stage == 2) else {
            gameLoop.updateMenuCursor(enabled: false, x: 0, y: 0, depth: 0, pinchA: false)
            return
        }

        let windowFromHost = windowTransform.inverse
        let hw = windowWidth * 0.5
        let hh = windowHeight * 0.5
        let handDepthScale: Float = 1200.0 // SM64 Goddard depth units per meter in front of window

        var bestHand: (cx: Float, cy: Float, depth: Float, pinching: Bool, distZ: Float)?
        let headLocal4 = windowFromHost * headPose.columns.3
        let headLocal = SIMD3<Float>(headLocal4.x, headLocal4.y, headLocal4.z)
        for hand in [hands.right, hands.left] where hand.isTracked {
            // Always the thumb-index midpoint: switching from the index tip to the pinch point at the moment
            // of the pinch moved the cursor 1-2 cm exactly when the game samples it (A press), so pinches
            // on the title face often grabbed beside the intended spot.
            let pt = hand.pinchPosition
            let local = windowFromHost * SIMD4<Float>(pt.x, pt.y, pt.z, 1)
            // The title head is drawn INSIDE the window, so people reach into it: accept hands from
            // 30 cm in front of the plane to 60 cm behind it, and map them onto the window along the
            // eye->hand ray so the cursor sits where the finger appears to be from the user's view.
            guard local.z >= -0.60 && local.z <= 0.30 else { continue }
            var px = local.x, py = local.y
            if snapshot.stage == 1 && !flatWindow && virtualEyeDistance > local.z + 0.02 {
                // Title face: a 3D object the game picks from ITS camera, which sits at window-local
                // (0, 0, d). Project the fingertip from there, so the point the finger touches on the
                // face is the point the game grabs (projecting along the user's eye ray, 1.2 m away,
                // picked a different spot of the face and most pinches missed).
                let k = virtualEyeDistance / (virtualEyeDistance - local.z)
                px = local.x * k
                py = local.y * k
            } else {
                // File select (and everything on a flat window): on the window plane, so map along the user's view ray.
                let dz = local.z - headLocal.z
                if headLocal.z > 0.05 && abs(dz) > 1e-4 {
                    let t = -headLocal.z / dz
                    if t > 0 {
                        px = headLocal.x + (local.x - headLocal.x) * t
                        py = headLocal.y + (local.y - headLocal.y) * t
                    }
                }
            }
            guard abs(px) <= hw && abs(py) <= hh else { continue }
            let ndcX = px / hw
            let ndcY = py / hh
            // Undo 16:9 aspect scaling (4/3 / 16/9 = 0.75) to recover N64 4:3 cursor [0..319] x [0..239]
            let x43 = ndcX / SM64WorldMath.aspectXScale
            let cx = min(319.0, max(0.0, 160.0 + x43 * 160.0))
            let cy = min(239.0, max(0.0, 120.0 - ndcY * 120.0))
            let depth = max(0.0, local.z) * handDepthScale
            if bestHand == nil || hand.isPinching || (!bestHand!.pinching && local.z < bestHand!.distZ) {
                bestHand = (cx, cy, depth, hand.isPinching, local.z)
            }
        }

        if let h = bestHand {
            if h.pinching && !lastMenuPinchLogged {
                NSLog("[menu] pinch at cursor (%.0f, %.0f) stage=%d handZ=%.3f m depth=%.0f",
                      h.cx, h.cy, snapshot.stage, h.distZ, h.depth)
            }
            lastMenuPinchLogged = h.pinching
            gameLoop.updateMenuCursor(enabled: true, x: h.cx, y: h.cy, depth: h.depth, pinchA: h.pinching)
        } else {
            gameLoop.updateMenuCursor(enabled: false, x: 0, y: 0, depth: 0, pinchA: false)
        }
    }

    private func firstPerspectiveProjection(in snapshot: FrameSnapshot) -> simd_float4x4 {
        for i in 0..<snapshot.batches.count {
            let p = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)
            if SM64WorldMath.isPerspective(p) {
                return p
            }
        }
        return SM64WorldMath.perspectiveRH(fovyRadians: 45.0 * .pi / 180.0, aspect: 4.0 / 3.0, near: 100, far: 20000)
    }

    private func resetFrameTiming() {
        prevPresentationTime = nil
        hasSmoothedLead = false
        statsStart = MachClock.nowSeconds()
        windowDisplayFrames = 0
        windowNewGameFrames = 0
        windowRepeatedGameFrames = 0
        windowSkippedGameFrames = 0
        windowDroppedBatches = 0
        windowGesture = .none
    }

    private func renderLoop() {
        NSLog("[cp] Render loop started")
        while true {
            switch layerRenderer.state {
            case .paused:
                if lifecycleTracker.transition(to: .paused) == .resetAndPause {
                    let resetCmds = carryController.reset(reason: "layer_paused")
                    gameLoop.dispatch(resetCmds)
                    gameLoop.pause()
                    NSLog("[cp] LayerRenderer paused -> reset + GameLoop paused")
                }
                layerRenderer.waitUntilRunning()
            case .running:
                if lifecycleTracker.transition(to: .running) == .resumeAndResetTiming {
                    resetFrameTiming()
                    if !cartridgeHoldsGame {
                        gameLoop.resume()
                        NSLog("[cp] LayerRenderer running -> GameLoop resumed")
                    }
                }
                renderOneFrame()
            case .invalidated:
                _ = lifecycleTracker.transition(to: .invalidated)
                NSLog("[cp] LayerRenderer invalidated; exiting render loop")
                let resetCmds = carryController.reset(reason: "immersive_invalidated")
                gameLoop.dispatch(resetCmds)
                handTracker.stop()
                roomMeshManager.stop()
                arSession.stop()
                onInvalidated?()
                return
            @unknown default:
                return
            }
        }
    }

    private var lastExtraDrawableCount = 0
    private var lastDeviceAnchor: DeviceAnchor?
    private var nilAnchorFrames = 0
    private var emptyDrawableFrames = 0
    private var loggedDioramaDeferred = false
    private var firstPlacementAttemptTime: Double?
    private var referenceDistance: Float?
    private var smoothedFocusDepth: Float?
    private var lastLoggedRoomScale: Float = 0
    private var lastLoggedCarryMode: Int32 = 0
    private var lastLeftPinchLogged = false
    private var lastMenuPinchLogged = false
    private var lastRightPinchLogged = false
    private var lastReferenceUpdate: Double = 0

    private func renderOneFrame() {
        guard let frame = layerRenderer.queryNextFrame() else { return }

        frame.startUpdate()
        frame.endUpdate()

        guard let timing = frame.predictTiming() else { return }
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)

        frame.startSubmission()

        // visionOS 26+: queryDrawable() is deprecated and aborts on visionOS 27 ("BUG IN CLIENT").
        // Render the full scene into every drawable (extra ones appear e.g. during screen capture).
        let drawables = frame.queryDrawables()
        // visionOS 27 can hand out zero drawables for a frame. Calling endSubmission() on a frame with
        // no drawable presented aborts ("BUG IN CLIENT"), so skip the frame without ending submission
        // (same as Apple's sample). Every path below that presents a drawable ends the submission.
        guard let drawable = drawables.first else {
            emptyDrawableFrames += 1
            if emptyDrawableFrames == 1 || emptyDrawableFrames % 90 == 0 {
                NSLog("[cp] queryDrawables returned 0 drawables (count=%d); skipping frame", emptyDrawableFrames)
            }
            return
        }
        let extraDrawables = drawables.dropFirst()
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            // Must still present + end the submission for drawables we already queried.
            if let cb = commandQueue.makeCommandBufferWithUnretainedReferences() {
                for d in drawables { encodeClearOnly(drawable: d, commandBuffer: cb); d.encodePresent(commandBuffer: cb) }
                cb.commit()
            }
            frame.endSubmission()
            return
        }

        let presentationTime = LayerRenderer.Clock.Instant.epoch
            .duration(to: drawable.frameTiming.presentationTime).timeInterval
        let queriedAnchor: DeviceAnchor? = (worldTracking.state == .running)
            ? worldTracking.queryDeviceAnchor(atTimestamp: presentationTime)
            : nil
        // visionOS 27 aborts in endSubmission ("BUG IN CLIENT") on some frames; a frame without a
        // device anchor is the prime suspect, so fall back to the last valid anchor and log it.
        let deviceAnchor: DeviceAnchor? = queriedAnchor ?? lastDeviceAnchor
        if queriedAnchor == nil {
            nilAnchorFrames += 1
            if nilAnchorFrames == 1 || nilAnchorFrames % 90 == 0 {
                NSLog("[cp] deviceAnchor nil (tracking=%@, frames=%d, reused=%d)",
                      String(describing: worldTracking.state), nilAnchorFrames, lastDeviceAnchor != nil ? 1 : 0)
            }
        } else {
            if nilAnchorFrames > 0 {
                NSLog("[cp] deviceAnchor restored after %d nil frames", nilAnchorFrames)
                nilAnchorFrames = 0
            }
            lastDeviceAnchor = queriedAnchor
        }
        drawable.deviceAnchor = deviceAnchor
        for extra in extraDrawables { extra.deviceAnchor = deviceAnchor }

        let originFromDevice = deviceAnchor?.originFromAnchorTransform ?? defaultHeadPose()
        if cartridge.phase != .open,
           handleCartridgeFrame(drawables: drawables, frame: frame, commandBuffer: commandBuffer,
                                originFromDevice: originFromDevice, hasAnchor: deviceAnchor != nil,
                                presentationTime: presentationTime) {
            return
        }
        if hostFromWindow == nil {
            // The window acts like a real window: the eye's offset from its centre shifts the view into
            // the game (20 cm ~ 290 game units). Placing it from the default 1.40 m pose (no device
            // anchor yet on the first frames) put it above a seated user's eyes, so the view through it
            // sat at ground level. Wait (up to 2 s) for a real head pose before placing it.
            if firstPlacementAttemptTime == nil { firstPlacementAttemptTime = MachClock.nowSeconds() }
            let waited = MachClock.nowSeconds() - (firstPlacementAttemptTime ?? 0)
            if deviceAnchor == nil && waited < 2.0 {
                for d in drawables {
                    encodeClearOnly(drawable: d, commandBuffer: commandBuffer)
                    d.encodePresent(commandBuffer: commandBuffer)
                }
                commandBuffer.commit()
                frame.endSubmission()
                return
            }
            if deviceAnchor == nil {
                NSLog("[cp] No device anchor after %.1f s; placing window from the default head pose", waited)
            }
            let placed = placeWindowInFrontOf(head: originFromDevice)
            hostFromWindow = placed
            initialWindowTransform = placed
            let c = placed.columns.3
            NSLog("[cp] Placed portal window at (%.2f, %.2f, %.2f), size %.2fx%.2f m (head y=%.2f, anchor=%d)",
                  c.x, c.y, c.z, windowWidth, windowHeight, originFromDevice.columns.3.y, deviceAnchor != nil ? 1 : 0)
        }
        var hands = handTracker.snapshot(at: presentationTime)
        let cartridgeOpening = cartridge.phase == .opening
        if !cartridgeOpening && displayMode == .portal {
            updateParkour(headPose: originFromDevice, hands: &hands)
        }
        if !cartridgeOpening {
            updateHandGestures(headPose: originFromDevice, hands: hands)
        }
        let windowTransform = hostFromWindow!
        os_unfair_lock_lock(&modeLock)
        flatWindow = !_window3D
        os_unfair_lock_unlock(&modeLock)
        if flatWindow {
            isHeadInsideWindow = false     // nothing behind a flat picture to step into
            prevHeadLocalZ = nil
        } else {
            updateHeadTraversal(headPose: originFromDevice, windowTransform: windowTransform)
        }

        let now = MachClock.nowSeconds()
        let rawLead = max(0.0, presentationTime - now)
        lastPresentationLeadMs = rawLead * 1000.0
        if !hasSmoothedLead {
            smoothedLeadSeconds = rawLead
            hasSmoothedLead = true
        } else {
            smoothedLeadSeconds = smoothedLeadSeconds * 0.9 + rawLead * 0.1
        }

        // Fix #7: Measure median display frame interval & dynamically tune N = round(refreshRate / 30)
        if let prevPT = prevPresentationTime {
            let dt = presentationTime - prevPT
            if dt > 0.004 && dt < 0.050 {
                recentFrameIntervals.append(dt)
                if recentFrameIntervals.count > 31 {
                    recentFrameIntervals.removeFirst()
                }
                if recentFrameIntervals.count >= 15 {
                    let sorted = recentFrameIntervals.sorted()
                    measuredMedianFrameDt = sorted[sorted.count / 2]
                    let measuredHz = 1.0 / measuredMedianFrameDt
                    let desiredN = max(1, min(6, Int((measuredHz / 30.0).rounded())))
                    if desiredN != gameLoop.subframesPerTick {
                        gameLoop.setSubframesPerTick(desiredN)
                    }
                }
            }
        }
        prevPresentationTime = presentationTime

        let currentN = gameLoop.subframesPerTick
        let adaptiveDelay = smoothedLeadSeconds + (1.0 / (30.0 * Double(currentN))) + 0.002
        lastComputedDelayMs = adaptiveDelay * 1000.0
        let sampleTime = PortalRuntimeFlags.useWallClockForSnapshot
            ? (now - wallClockDelaySeconds)
            : (presentationTime - adaptiveDelay)
        let snapshot = gameLoop.ringBuffer.select(for: sampleTime)

        parkourSnapshot = snapshot
        if let snap = snapshot {
            if snap.sequence == lastGameSequence {
                windowRepeatedGameFrames += 1
            } else {
                if lastGameSequence > 0 && snap.sequence > lastGameSequence + 1 {
                    windowSkippedGameFrames += (snap.sequence - lastGameSequence - 1)
                }
                windowNewGameFrames += 1
                lastGameSequence = snap.sequence
            }
        }
        windowDisplayFrames += 1
        totalDisplayFrames += 1

        let slot = snapshotRenderer.beginFrame(commandBuffer: commandBuffer)
        var droppedThisFrame = 0
        // Tabletop mode only makes sense inside a level (stage 3). On the intro/title/file-select screens
        // there is no level to shrink (the title head would be scaled up to pedestal size), so render
        // the window view until a level is running; the user's tabletop selection is kept.
        let inLevel = (snapshot?.stage ?? 0) == 3
        let activeMode: PortalDisplayMode = (displayMode == .diorama && inLevel) ? .diorama : .portal
        if displayMode == .diorama && !inLevel && !loggedDioramaDeferred {
            loggedDioramaDeferred = true
            NSLog("[diorama] Tabletop selected outside a level (stage=%d); showing window view until stage 3",
                  snapshot?.stage ?? -1)
        } else if inLevel {
            loggedDioramaDeferred = false
        }

        if let snap = snapshot {
            if activeMode == .diorama {
                if !dioramaController.isPlaced {
                    if let tablePt = roomMeshManager.findTabletopPlacement(headPose: originFromDevice) {
                        let headPos = SIMD3<Float>(originFromDevice.columns.3.x, originFromDevice.columns.3.y, originFromDevice.columns.3.z)
                        dioramaController.place(at: tablePt, facingHead: headPos)
                        NSLog("[diorama] Placed pedestal on detected table at (%.2f, %.2f, %.2f)", tablePt.x, tablePt.y, tablePt.z)
                    } else {
                        dioramaController.placeFallback(fromHead: originFromDevice)
                        let p = dioramaController.pedestalPosition
                        NSLog("[diorama] Placed pedestal at fallback (%.2f, %.2f, %.2f)", p.x, p.y, p.z)
                    }
                }
                dioramaController.initializeFocusIfNeeded(from: snap)
                dioramaController.updateVerticalFollow(marioY: snap.marioPosition.y, now: now)
                let leftCarry = CarryHandState(isTracked: hands.left.isTracked, isPinching: hands.left.isPinching, pinchPosition: hands.left.pinchPosition)
                let rightCarry = CarryHandState(isTracked: hands.right.isTracked, isPinching: hands.right.isPinching, pinchPosition: hands.right.pinchPosition)
                dioramaController.updateGestures(left: leftCarry, right: rightCarry)

                // Billboards face user's head in diorama mode
                let gameCam = SM64WorldMath.matrixFromBridge(snap.camera)
                let headPos4 = originFromDevice.columns.3
                let headInGameWorld4 = dioramaController.hostFromGameWorld.inverse * headPos4
                let headInGameView4 = gameCam * headInGameWorld4
                let eyeInGameView = SIMD3<Float>(headInGameView4.x, headInGameView4.y, headInGameView4.z)
                let upInGameView = SIMD3<Float>(gameCam.columns.1.x, gameCam.columns.1.y, gameCam.columns.1.z)
                gameLoop.updateBillboards(enabled: true, eyeInGameView: eyeInGameView, upInGameView: upInGameView)

                if !PortalRuntimeFlags.disableOptions, let opts = gameLoop.optionsManager {
                    snapshotRenderer.textureQuality = opts.textureQuality
                    let wantDrawFar = opts.dioramaDrawFar
                    if wantDrawFar != appliedDrawFar {
                        appliedDrawFar = wantDrawFar
                        gameLoop.enqueue { bridge in bridge.setDrawFar(enabled: wantDrawFar) }
                    }
                }
                snapshotRenderer.syncTextures(snapshot: snap, textureStore: gameLoop.textureStore, commandBuffer: commandBuffer)

                for (i, d) in drawables.enumerated() {
                    let dropped = encodeDioramaDrawable(
                        drawable: d,
                        commandBuffer: commandBuffer,
                        originFromDevice: originFromDevice,
                        snapshot: snap,
                        slot: slot
                    )
                    if i == 0 { droppedThisFrame = dropped }
                }
            } else {
                let gameCam = SM64WorldMath.matrixFromBridge(snap.camera)
                let gameProj = firstPerspectiveProjection(in: snap)
                // Keep Mario just behind the window plane (visible and within reach): the reference
                // distance follows the camera->Mario depth, smoothed (~0.5 s) so camera zooms rescale
                // the world gently. Frozen while Mario is held/out so the room scale stays consistent.
                // Only the camera->Mario depth is smoothed; the reference distance is derived from it with the
                // current window width every frame, so resizing scales the world in step with the window.
                if snap.stage == 3 && snap.marioStatus == 2 && snap.carryMode == 0 && carryController.grabbingLeft == nil,
                   let depth = SM64WorldMath.marioFocusDepth(gameCamera: gameCam,
                                                            marioCenter: snap.marioPosition + SIMD3<Float>(0, 80, 0)) {
                    if smoothedFocusDepth == nil {
                        smoothedFocusDepth = depth
                    } else {
                        let dtFrame = max(0.0, min(0.1, now - lastReferenceUpdate))
                        let alpha = Float(1.0 - exp(-dtFrame / 0.5))
                        smoothedFocusDepth! += (depth - smoothedFocusDepth!) * alpha
                    }
                }
                lastReferenceUpdate = now
                if let depth = smoothedFocusDepth, !(snap.carryMode != 0 || carryController.grabbingLeft != nil) || referenceDistance == nil {
                    referenceDistance = SM64WorldMath.referenceDistance(forFocusDepth: depth, firstPerspectiveProj: gameProj,
                                                                        windowWidth: windowWidth)
                }
                let mapping = SM64WorldMath.computePortalMapping(
                    hostFromWindow: windowTransform,
                    gameCamera: gameCam,
                    firstPerspectiveProj: gameProj,
                    windowWidth: windowWidth,
                    referenceDistance: referenceDistance ?? SM64WorldMath.defaultReferenceDistance
                )

                if !cartridgeOpening { updateRoomAndHands(
                    headPose: originFromDevice,
                    windowTransform: windowTransform,
                    mapping: mapping,
                    snapshot: snap,
                    hands: hands,
                    now: now
                )
                updateMenuHandCursor(
                    headPose: originFromDevice,
                    virtualEyeDistance: mapping.virtualEyeDistance,
                    windowTransform: windowTransform,
                    snapshot: snap,
                    hands: hands
                ) } else {
                    // Stretching the cartridge: the pinches must not press A on the title screen.
                    gameLoop.updateMenuCursor(enabled: false, x: 0, y: 0, depth: 0, pinchA: false)
                }

                let headPos4 = originFromDevice.columns.3
                let headInWindow4 = windowTransform.inverse * headPos4
                // Flat picture: sprites face the game's camera (the origin of its view), not the user.
                let eyeInGameView = flatWindow ? SIMD3<Float>.zero : SIMD3<Float>(
                    headInWindow4.x / mapping.metersPerGameUnit,
                    headInWindow4.y / mapping.metersPerGameUnit,
                    (headInWindow4.z - mapping.virtualEyeDistance) / mapping.metersPerGameUnit
                )
                let upInGameView = SIMD3<Float>(gameCam.columns.1.x, gameCam.columns.1.y, gameCam.columns.1.z)
                gameLoop.updateBillboards(enabled: true, eyeInGameView: eyeInGameView, upInGameView: upInGameView)

                if !PortalRuntimeFlags.disableOptions, let opts = gameLoop.optionsManager {
                    snapshotRenderer.textureQuality = opts.textureQuality
                }
                snapshotRenderer.syncTextures(snapshot: snap, textureStore: gameLoop.textureStore, commandBuffer: commandBuffer)

                for (i, d) in drawables.enumerated() {
                    let dropped = encodeDrawable(
                        drawable: d,
                        commandBuffer: commandBuffer,
                        originFromDevice: originFromDevice,
                        windowTransform: windowTransform,
                        mapping: mapping,
                        snapshot: snap,
                        slot: slot
                    )
                    if i == 0 { droppedThisFrame = dropped }
                }
            }
        } else {
            for d in drawables { encodeClearOnly(drawable: d, commandBuffer: commandBuffer) }
        }

        windowDroppedBatches += UInt64(droppedThisFrame)

        // Every drawable from queryDrawables() must be rendered and presented (visionOS 26+ capture drawables).
        for d in drawables { d.encodePresent(commandBuffer: commandBuffer) }
        if extraDrawables.count != lastExtraDrawableCount {
            lastExtraDrawableCount = extraDrawables.count
            NSLog("[cp] queryDrawables count=%d", drawables.count)
        }
        commandBuffer.commit()
        frame.endSubmission()

        if now - statsStart >= 1.0 {
            let elapsed = now - statsStart
            let fps = Double(windowDisplayFrames) / elapsed
            let audioBuf = gameLoop.audio?.bufferedFrames ?? 0
            let underruns = gameLoop.audio?.underrunCount ?? 0
            NSLog(
                "[cp-stats] display_fps=%.1f frame_dt_ms=%.2f N=%d total_frames=%llu new_game_frames=%llu repeated_game_frames=%llu skipped_game_frames=%llu lead_ms=%.1f delay_ms=%.1f dropped_batches=%llu stage=%d err=%d carry=%d room_tris=%d audio_buf=%d audio_underruns=%llu head_inside=%d enters=%d exits=%d win_w=%.2f",
                fps,
                measuredMedianFrameDt * 1000.0,
                gameLoop.subframesPerTick,
                totalDisplayFrames,
                windowNewGameFrames,
                windowRepeatedGameFrames,
                windowSkippedGameFrames,
                lastPresentationLeadMs,
                lastComputedDelayMs,
                windowDroppedBatches,
                snapshot?.stage ?? -1,
                snapshot?.bridgeError ?? 0,
                snapshot?.carryMode ?? 0,
                snapshot?.roomSurfaceCount ?? 0,
                audioBuf,
                underruns,
                isHeadInsideWindow ? 1 : 0,
                headEnterCount,
                headExitCount,
                windowWidth
            )
            statsStart = now
            windowDisplayFrames = 0
            windowNewGameFrames = 0
            windowRepeatedGameFrames = 0
            windowSkippedGameFrames = 0
            windowDroppedBatches = 0
        }
    }

    /// One line per piece put down: where, how high above the surface, and how often the fingertips were hidden.
    private func logParkourGrip(before: Int?, hands: HandTrackingSnapshot) {
        if let id = parkour.heldID {
            if id != before { parkourGripFrames = (0, 0) }
            parkourGripFrames.total += 1
            let h = parkour.heldByLeft ? hands.left : hands.right
            if !h.isTracked || h.isEstimated { parkourGripFrames.hidden += 1 }
        } else if let id = before {
            let n = parkourGripFrames
            if let p = parkour.pieces.first(where: { $0.id == id }) {
                NSLog("[parkour] put down %@ at (%.2f, %.2f, %.2f), let go at y=%.2f, %@; fingertips hidden %d of %d frames",
                      String(describing: p.kind), p.position.x, p.position.y, p.position.z, parkour.lastReleaseY,
                      parkour.lastReleaseSettled ? "settled" : "floating", n.hidden, n.total)
            } else {
                NSLog("[parkour] removed a piece on the tray; fingertips hidden %d of %d frames", n.hidden, n.total)
            }
        }
    }

    /// Puts a level on the best free floor near the user and Mario on its start.
    private func loadLevel(_ id: Int, headPose: simd_float4x4, now: Double) {
        guard let level = ParkourLevel.all.first(where: { $0.id == id }) else { return }
        let head = SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        guard let map = FloorMap(walkable: roomMeshManager.walkableTriangles, sides: roomMeshManager.sideTriangles, around: head, floorY: roomMeshManager.detectedFloorY),
              let spot = map.place(level) else {
            parkourNotice = ("No free floor found: look around", now + 4)
            NSLog("[parkour] level %d: no floor found", id)
            return
        }
        let best = (UserDefaults.standard.dictionary(forKey: Self.bestTimesKey) as? [String: Double])?[String(id)]
        parkour.load(level, at: SIMD3(spot.centre.x, map.floorY + 0.002, spot.centre.y), yaw: spot.yaw, best: best)
        parkour.levelFits = spot.fits
        wantsMarioOnStart = true
        NSLog("[parkour] level %d (%@) at (%.2f, %.2f, %.2f), yaw %.0f, %.0f%% free under its pieces, %.0f%% of the outline, found in %.0f ms", id, level.name,
              spot.centre.x, map.floorY, spot.centre.y, spot.yaw * 180 / .pi, spot.pieces * 100, spot.outline * 100, (MachClock.nowSeconds() - now) * 1000)
    }

    private func levelFit(head: SIMD3<Float>) -> Bool {
        // One map per drag: building it is too much work for every frame.
        if levelMap == nil {
            levelMap = FloorMap(walkable: roomMeshManager.walkableTriangles, sides: roomMeshManager.sideTriangles, around: head, floorY: roomMeshManager.detectedFloorY)
        }
        guard let level = parkour.level, let map = levelMap else { return false }
        return map.fit(level, centre: SIMD2(parkour.levelPosition.x, parkour.levelPosition.z), yaw: parkour.levelYaw).fits
    }

    private var levelScale: Float? { parkour.usesLevelScale ? ParkourLevel.metersPerGameUnit : nil }

    /// Takes Mario (from the game or from elsewhere in the room) to the level's start at the level's scale. He is
    /// held there until the new collision is in the game, then let go.
    private func stepMarioToStart(now: Double) {
        guard let snap = parkourSnapshot, roomSpace.isInitialized, carryController.grabbingLeft == nil else {
            startPlacement = nil
            return
        }
        if wantsMarioOnStart, !parkour.isDraggingLevel {
            wantsMarioOnStart = false
            guard let start = parkour.startPosition, snap.stage == 3, snap.marioStatus == 2 || snap.carryMode >= 2 else {
                NSLog("[parkour] Mario is not free (stage=%d status=%d): the level waits for him", snap.stage, snap.marioStatus)
                parkourNotice = ("Bring Mario to the start", now + 4)
                return
            }
            if let levelScale { roomSpace.metersPerGameUnit = levelScale }      // a course of one's own: as he is
            let p = StartPlacement(at: roomSpace.hostToRoomUnits(start + SIMD3(0, 0.01, 0)), since: now)
            startPlacement = p
            gameLoop.enqueue { bridge in _ = bridge.carry(mode: 2, pos: p.at, vel: .zero) }
            roomMeshManager.setExtraTriangles(parkour.takeSolidTriangles()) { p.meshReady = true }
        } else if let p = startPlacement, snap.carryMode == 2, p.meshReady || now - p.since > 2 {
            startPlacement = nil
            gameLoop.enqueue { bridge in
                guard bridge.carryMode == 2 else { return }
                if !bridge.carry(mode: 3, pos: p.at, vel: .zero) { NSLog("[parkour] no room floor at the level's start") }
            }
        } else if let p = startPlacement, now - p.since > 3 {
            startPlacement = nil
        }
    }

    /// Runs launcher actions, editing and the run itself. Hands the editor is using lose their pinch for
    /// everything else this frame (no window drag, no grabbing Mario).
    private func updateParkour(headPose: simd_float4x4, hands: inout HandTrackingSnapshot) {
        let now = MachClock.nowSeconds()
        let head = SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        os_unfair_lock_lock(&modeLock)
        let actions = parkourActions
        parkourActions.removeAll()
        os_unfair_lock_unlock(&modeLock)
        for a in actions {
            switch a {
            case .toggleBuilding: parkour.setBuilding(!parkour.isBuilding, headPose: headPose)
            case .clear: parkour.clear()
            case .level(let id): loadLevel(id, headPose: headPose, now: now)
            case .restart:
                parkour.restart()
                wantsMarioOnStart = parkour.startPosition != nil
                NSLog("[parkour] restart")
            }
        }
        parkourMarioFeet = nil
        parkourMarioDraw = nil
        guard parkour.isBuilding || !parkour.pieces.isEmpty || parkour.solidsChanged || parkourNotice != nil || !actions.isEmpty else { return }

        var mario: ParkourMario?, marioCenter: SIMD3<Float>?
        if let snap = parkourSnapshot, snap.carryMode == 3, roomSpace.isInitialized {
            let feet = roomSpace.roomUnitsToHost(snap.marioPosition)
            var m = ParkourMario(feet: feet, isFalling: snap.marioVelocity.y <= 0)
            m.isInAir = abs(snap.marioVelocity.y) > 0.5
            m.height = 160 * roomSpace.metersPerGameUnit
            let yaw = snap.marioFaceYaw * .pi / 32768
            let f = roomSpace.hostFromRoomMeters * SIMD4<Float>(sin(yaw), 0, cos(yaw), 0)
            m.facing = SIMD3(f.x, f.y, f.z)
            let buttons = gameLoop.currentButtons
            m.attack = buttons & N64Button.b.rawValue != 0
            m.crouch = buttons & N64Button.z.rawValue != 0
            mario = m
            parkourMarioFeet = feet
            marioCenter = feet + SIMD3(0, 80 * roomSpace.metersPerGameUnit, 0)
        }
        func hand(_ h: TrackedHandState) -> ParkourHand {
            // Reaching down, the hand's axis is almost vertical and its heading is noise: leave the turn alone.
            let x = h.originFromHand.columns.0
            var out = ParkourHand(isPinching: h.isTracked && h.isPinching, position: h.pinchPosition,
                               yaw: x.x * x.x + x.z * x.z > 0.36 ? atan2(x.x, x.z) : nil, isTracked: h.isTracked)
            if let w = hostFromWindow { out.canReachFar = !isNearWindowBorder(worldPoint: h.pinchPosition, windowTransform: w) }
            return out
        }
        // Mario already in a hand, or a window drag under way: not for the editor.
        let busy = parkour.heldID == nil && (carryController.grabbingLeft != nil || isBorderHighlighted)
        let heldBefore = parkour.heldID
        let r = parkour.step(left: busy ? ParkourHand() : hand(hands.left), right: busy ? ParkourHand() : hand(hands.right),
                             mario: mario, marioCenter: marioCenter, room: { self.roomMeshManager.walkableTriangles }, floorY: roomMeshManager.detectedFloorY, head: head, now: now)
        logParkourGrip(before: heldBefore, hands: hands)
        gameLoop.setRoomInputFrozen(parkour.isTravelling)
        parkourMarioDraw = mario.flatMap { parkour.marioDrawTransform(feet: $0.feet, now: now) }
        if r.usesLeft { hands.left.isPinching = false }
        if r.usesRight { hands.right.isPinching = false }
        if parkour.isDraggingLevel { parkour.levelFits = levelFit(head: head) }
        stepMarioToStart(now: now)
        if parkour.solidsChanged { roomMeshManager.setExtraTriangles(parkour.takeSolidTriangles()) }
        for e in r.events {
            NSLog("[parkour] %@", String(describing: e))
            if let sound = e.sound { gameLoop.enqueue { $0.play(sound) } }
            switch e {
            case .bounce(let h): gameLoop.launchMarioInRoom(heightUnits: h / max(1e-6, roomSpace.metersPerGameUnit))
            case .pipeTravel(let to): gameLoop.moveMarioInRoom(to: roomSpace.hostToRoomUnits(to + SIMD3(0, 0.003, 0)))
            case .crystalsMissing(let n): parkourNotice = ("\(n) crystal\(n == 1 ? "" : "s") left", now + 2)
            case .levelPlaced:
                parkour.levelFits = levelFit(head: head)
                levelMap = nil
                wantsMarioOnStart = true
            case .finished(let t, true):
                if let id = parkour.level?.id {
                    var best = UserDefaults.standard.dictionary(forKey: Self.bestTimesKey) as? [String: Double] ?? [:]
                    best[String(id)] = t
                    UserDefaults.standard.set(best, forKey: Self.bestTimesKey)
                }
            case .runCancelled: parkourNotice = ("Run cancelled", now + 2)
            default: break
            }
        }

        if let n = parkourNotice, n.until < now { parkourNotice = nil }
        let status = parkourNotice?.text ?? parkour.statusLine(now: now)
        if status != parkourStatus || !r.events.isEmpty || !actions.isEmpty {
            parkourStatus = status
            parkourRenderer?.setText(status)
            onParkour?(status, parkour.isBuilding, r.events)
        }
        // Timer panel: over the tray while building, otherwise over Mario (or the start flag), facing the user.
        var at: SIMD3<Float>?
        if parkour.isBuilding {
            let t = parkour.trayTransform.columns.3
            at = SIMD3(t.x, t.y + 0.15, t.z)
        } else if let m = mario {
            at = m.feet + SIMD3(0, 0.36, 0)      // above the guide arrow
        } else if let s = parkour.pieces.first(where: { $0.kind == .start }) {
            at = s.position + SIMD3(0, 0.28, 0)
        }
        if let at {
            var target = makeYawFacingTransform(center: at, targetPos: head)
            if let old = parkourPanel, simd_distance(old.columns.3, target.columns.3) < 0.5 {
                target.columns.3 = old.columns.3 + (target.columns.3 - old.columns.3) * 0.15   // glide with Mario
            }
            parkourPanel = target
        } else {
            parkourPanel = nil
        }
    }

    /// Cartridge phase of a frame. Returns true when it rendered and submitted the frame itself (cartridge
    /// closed, or not placed yet); false to continue with the normal window rendering (stretching / just opened).
    private func handleCartridgeFrame(drawables: [LayerRenderer.Drawable], frame: LayerRenderer.Frame,
                                      commandBuffer: MTLCommandBuffer, originFromDevice: simd_float4x4,
                                      hasAnchor: Bool, presentationTime: TimeInterval) -> Bool {
        let headPos = SIMD3<Float>(originFromDevice.columns.3.x, originFromDevice.columns.3.y, originFromDevice.columns.3.z)
        if !cartridgeHoldsGame && cartridge.phase == .closed {
            gameLoop.pause()
            cartridgeHoldsGame = true
            NSLog("[cartridge] closed: game paused until it is stretched open")
        }

        if !cartridge.isPlaced {
            if cartridgePlacementStart == nil { cartridgePlacementStart = MachClock.nowSeconds() }
            let waited = MachClock.nowSeconds() - (cartridgePlacementStart ?? 0)
            if hasAnchor, let table = roomMeshManager.findTabletopPlacement(headPose: originFromDevice) {
                cartridge.place(onSurface: table, facing: headPos)
                NSLog("[cartridge] placed on the table at (%.2f, %.2f, %.2f)", table.x, table.y, table.z)
            } else if (hasAnchor && waited > 3.0) || waited > 5.0 {
                // No table: in front of the user, below eye level, within reach.
                var fwd = SIMD3<Float>(-originFromDevice.columns.2.x, 0, -originFromDevice.columns.2.z)
                fwd = simd_length(fwd) < 1e-4 ? SIMD3<Float>(0, 0, -1) : simd_normalize(fwd)
                let p = headPos + fwd * 0.45 + SIMD3<Float>(0, -0.30, 0)
                cartridge.place(at: p, facing: headPos)
                NSLog("[cartridge] no table found; floating at (%.2f, %.2f, %.2f)", p.x, p.y, p.z)
            } else {
                submitClear(drawables: drawables, frame: frame, commandBuffer: commandBuffer)
                return true
            }
        }

        let hands = handTracker.snapshot(at: presentationTime)
        let l = CartridgeHand(isTracked: hands.left.isTracked, isPinching: hands.left.isPinching, pinchPosition: hands.left.pinchPosition)
        let r = CartridgeHand(isTracked: hands.right.isTracked, isPinching: hands.right.isPinching, pinchPosition: hands.right.pinchPosition)
        let out = cartridge.step(left: l, right: r, headPos: headPos, now: MachClock.nowSeconds())

        if out.startedOpening {
            gameLoop.resume()
            cartridgeHoldsGame = false
            NSLog("[cartridge] stretching open")
        }
        if out.didCollapse {
            hostFromWindow = nil
            gameLoop.pause()
            cartridgeHoldsGame = true
            NSLog("[cartridge] let go too small: back into the cartridge")
        }
        if let t = out.windowTransform, let w = out.windowWidth {
            hostFromWindow = t
            windowWidth = w
            if out.didOpen {
                initialWindowTransform = t
                let c = t.columns.3
                NSLog("[cartridge] opened: window at (%.2f, %.2f, %.2f), width %.2f m", c.x, c.y, c.z, w)
            }
            return false
        }

        // Closed: draw only the cartridge.
        for d in drawables { encodeCartridgeOnly(drawable: d, commandBuffer: commandBuffer, originFromDevice: originFromDevice) }
        for d in drawables { d.encodePresent(commandBuffer: commandBuffer) }
        commandBuffer.commit()
        frame.endSubmission()
        return true
    }

    private func submitClear(drawables: [LayerRenderer.Drawable], frame: LayerRenderer.Frame, commandBuffer: MTLCommandBuffer) {
        for d in drawables {
            encodeClearOnly(drawable: d, commandBuffer: commandBuffer)
            d.encodePresent(commandBuffer: commandBuffer)
        }
        commandBuffer.commit()
        frame.endSubmission()
    }

    private func encodeCartridgeOnly(drawable: LayerRenderer.Drawable, commandBuffer: MTLCommandBuffer, originFromDevice: simd_float4x4) {
        let views = drawable.views
        guard let renderer = cartridgeRenderer, !views.isEmpty,
              let colorTex = drawable.colorTextures.first,
              let depthTex = drawable.depthTextures.first else {
            encodeClearOnly(drawable: drawable, commandBuffer: commandBuffer)
            return
        }
        let hasStencil = depthTex.pixelFormat == .depth32Float_stencil8
        func makePass(slice: Int?) -> MTLRenderPassDescriptor {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colorTex
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.depthAttachment.texture = depthTex
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = 0.0
            if hasStencil {
                pass.stencilAttachment.texture = depthTex
                pass.stencilAttachment.loadAction = .clear
                pass.stencilAttachment.storeAction = .dontCare
            }
            if let slice {
                pass.colorAttachments[0].slice = slice
                pass.depthAttachment.slice = slice
                if hasStencil { pass.stencilAttachment.slice = slice }
            }
            pass.rasterizationRateMap = drawable.rasterizationRateMaps.first
            return pass
        }
        let stencilFormat: MTLPixelFormat = hasStencil ? depthTex.pixelFormat : .invalid
        let model = cartridge.hostFromCartridge
        let amplified = layerRenderer.configuration.layout == .layered && views.count == 2 && PortalLayerConfiguration.canAmplify
        if amplified {
            let pass = makePass(slice: nil)
            pass.renderTargetArrayLength = views.count
            guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            enc.setViewports(views.map { $0.textureMap.viewport })
            var maps = (0..<views.count).map { MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: UInt32($0),
                                                                                  renderTargetArrayIndexOffset: UInt32(views[$0].textureMap.sliceIndex)) }
            enc.setVertexAmplificationCount(views.count, viewMappings: &maps)
            let vp0 = drawable.computeProjection(viewIndex: 0) * (originFromDevice * views[0].transform).inverse
            let vp1 = drawable.computeProjection(viewIndex: 1) * (originFromDevice * views[1].transform).inverse
            renderer.encode(encoder: enc, hostFromCartridge: model, viewProj0: vp0, viewProj1: vp1, ampCount: 2,
                            reverseZ: true, colorFormat: colorTex.pixelFormat, depthFormat: depthTex.pixelFormat, stencilFormat: stencilFormat)
            enc.endEncoding()
        } else {
            let layered = layerRenderer.configuration.layout == .layered
            for (idx, view) in views.enumerated() {
                let pass = makePass(slice: layered ? view.textureMap.sliceIndex : nil)
                guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { continue }
                enc.setViewport(view.textureMap.viewport)
                let vp = drawable.computeProjection(viewIndex: idx) * (originFromDevice * view.transform).inverse
                renderer.encode(encoder: enc, hostFromCartridge: model, viewProj0: vp, ampCount: 1,
                                reverseZ: true, colorFormat: colorTex.pixelFormat, depthFormat: depthTex.pixelFormat, stencilFormat: stencilFormat)
                enc.endEncoding()
            }
        }
    }

    private func encodeClearOnly(drawable: LayerRenderer.Drawable, commandBuffer: MTLCommandBuffer) {
        guard let colorTex = drawable.colorTextures.first,
              let depthTex = drawable.depthTextures.first else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.depthAttachment.texture = depthTex
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 0.0
        if layerRenderer.configuration.layout == .layered && drawable.views.count > 1 {
            pass.renderTargetArrayLength = drawable.views.count
        }
        if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            enc.endEncoding()
        }
    }

    private func encodeDrawable(
        drawable: LayerRenderer.Drawable,
        commandBuffer: MTLCommandBuffer,
        originFromDevice: simd_float4x4,
        windowTransform: simd_float4x4,
        mapping: SM64WorldMath.PortalMapping,
        snapshot: FrameSnapshot,
        slot: Int
    ) -> Int {
        let views = drawable.views
        guard !views.isEmpty,
              let colorTex = drawable.colorTextures.first,
              let depthTex = drawable.depthTextures.first else {
            return 0
        }

        let directDS = (depthTex.pixelFormat == .depth32Float_stencil8)
        let activeDS: MTLTexture? = directDS ? depthTex : ensurePrivateDepthStencilTexture(matching: depthTex)
        let activeDepthTex = activeDS ?? depthTex
        let dsFormat = activeDepthTex.pixelFormat
        let stencilFormat: MTLPixelFormat = (activeDS != nil) ? dsFormat : .invalid

        let useLayeredAmplified = layerRenderer.configuration.layout == .layered
            && views.count == 2
            && PortalLayerConfiguration.canAmplify

        if useLayeredAmplified {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colorTex
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

            pass.depthAttachment.texture = activeDepthTex
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = 0.0

            if let activeDS {
                pass.stencilAttachment.texture = activeDS
                pass.stencilAttachment.loadAction = .clear
                pass.stencilAttachment.storeAction = .dontCare
                pass.stencilAttachment.clearStencil = 0
            }
            pass.rasterizationRateMap = drawable.rasterizationRateMaps.first
            pass.renderTargetArrayLength = views.count

            guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return 0 }

            let viewports = views.map { $0.textureMap.viewport }
            enc.setViewports(viewports)
            var viewMappings = (0..<views.count).map { idx in
                MTLVertexAmplificationViewMapping(
                    viewportArrayIndexOffset: UInt32(idx),
                    renderTargetArrayIndexOffset: UInt32(views[idx].textureMap.sliceIndex)
                )
            }
            enc.setVertexAmplificationCount(views.count, viewMappings: &viewMappings)

            let eye0View = (originFromDevice * views[0].transform).inverse
            let eye1View = (originFromDevice * views[1].transform).inverse
            let eye0Proj = drawable.computeProjection(viewIndex: 0)
            let eye1Proj = drawable.computeProjection(viewIndex: 1)

            let eye0 = SM64WorldMath.eyeMatrices(proj: eye0Proj, view: eye0View, hostFromWindow: windowTransform, mapping: mapping, flat: flatWindow)
            let eye1 = SM64WorldMath.eyeMatrices(proj: eye1Proj, view: eye1View, hostFromWindow: windowTransform, mapping: mapping, flat: flatWindow)

            let renderMarioInRoom = (snapshot.carryMode >= 2 && roomSpace.isInitialized)
            let roomFromUnits = (parkourMarioDraw ?? matrix_identity_float4x4) * roomSpace.hostFromRoomUnits
            var params = WorldSpaceRenderer.ViewParams(
                worldToClip0: eye0.world,
                worldToClip1: eye1.world,
                windowToClip0: eye0Proj * eye0View * windowTransform,
                windowToClip1: eye1Proj * eye1View * windowTransform,
                windowFromGameWorld: mapping.windowFromGameWorld,
                clipFrontOfWindow: !isHeadInsideWindow,
                reverseZ: true,
                useStencil: activeDS != nil,
                invertStencil: isHeadInsideWindow,
                colorFormat: colorTex.pixelFormat,
                depthFormat: dsFormat,
                stencilFormat: stencilFormat,
                ampCount: 2,
                windowWidth: windowWidth,
                windowHeight: windowHeight,
                roomToClip0: renderMarioInRoom ? (eye0Proj * eye0View * roomFromUnits) : nil,
                roomToClip1: renderMarioInRoom ? (eye1Proj * eye1View * roomFromUnits) : nil,
                renderMarioInRoom: renderMarioInRoom
            )
            // Clip at the game camera's near plane (100 units in front of it), not at the window plane:
            // the ground between them pokes out of the window instead of leaving a hole at its lower edge.
            params.frontClipZ = max(0, mapping.virtualEyeDistance - 100 * mapping.metersPerGameUnit)
            params.flat = flatWindow

            if activeDS != nil {
                worldRenderer.encodePortalStencilMask(encoder: enc, params: params)
            }
            let drawParkour = { [self] in
                if displayMode == .portal {
                    parkourRenderer?.encode(encoder: enc, course: parkour, panel: parkourPanel, guideFrom: parkourMarioFeet, now: MachClock.nowSeconds(),
                                            target: .init(viewProj0: eye0Proj * eye0View, viewProj1: eye1Proj * eye1View, ampCount: 2,
                                                          colorFormat: params.colorFormat, depthFormat: params.depthFormat,
                                                          stencilFormat: params.stencilFormat))
                }
            }
            let res = worldRenderer.encodeWorldAndHUD(
                encoder: enc,
                snapshot: snapshot,
                skyTilePaths: gameLoop.skyTilePaths,
                textureStore: gameLoop.textureStore,
                slot: slot,
                params: params,
                skyViewProj0: eye0.sky,
                skyViewProj1: eye1.sky,
                drawHUD: true,
                beforeRoomMario: drawParkour
            )
            if isBorderHighlighted || isBorderHovered {
                worldRenderer.encodeWindowBorder(encoder: enc, params: params, thickness: isBorderHighlighted ? 0.018 : 0.008,
                                                 highlighted: isBorderHighlighted)
            }
            enc.endEncoding()

            // A2 fallback: copy scene depth from private depth32Float_stencil8 into drawable.depthTextures[0]
            if !directDS, let srcDS = activeDS {
                encodeDepthCopyPass(
                    commandBuffer: commandBuffer,
                    srcDepthStencil: srcDS,
                    dstColor: colorTex,
                    dstDepth: depthTex,
                    views: views,
                    rasterizationRateMap: drawable.rasterizationRateMaps.first,
                    isLayered: true
                )
            }
            return res.droppedBatches
        } else {
            var totalDropped = 0
            for (idx, view) in views.enumerated() {
                let texIdx = view.textureMap.textureIndex
                let sliceIdx = view.textureMap.sliceIndex
                let cTex = drawable.colorTextures[texIdx]
                let dTex = drawable.depthTextures[texIdx]
                let viewDirectDS = (dTex.pixelFormat == .depth32Float_stencil8)
                let viewDS: MTLTexture? = viewDirectDS ? dTex : ensurePrivateDepthStencilTexture(matching: dTex)

                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = cTex
                pass.colorAttachments[0].slice = sliceIdx
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

                pass.depthAttachment.texture = viewDS ?? dTex
                pass.depthAttachment.slice = sliceIdx
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.storeAction = .store
                pass.depthAttachment.clearDepth = 0.0

                if let viewDS {
                    pass.stencilAttachment.texture = viewDS
                    pass.stencilAttachment.slice = sliceIdx
                    pass.stencilAttachment.loadAction = .clear
                    pass.stencilAttachment.storeAction = .dontCare
                    pass.stencilAttachment.clearStencil = 0
                }

                guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { continue }
                enc.setViewport(view.textureMap.viewport)

                let eyeView = (originFromDevice * view.transform).inverse
                let eyeProj = drawable.computeProjection(viewIndex: idx)
                let eye = SM64WorldMath.eyeMatrices(proj: eyeProj, view: eyeView, hostFromWindow: windowTransform, mapping: mapping, flat: flatWindow)

                let renderMarioInRoom = (snapshot.carryMode >= 2 && roomSpace.isInitialized)
                let roomFromUnits = (parkourMarioDraw ?? matrix_identity_float4x4) * roomSpace.hostFromRoomUnits
                var params = WorldSpaceRenderer.ViewParams(
                    worldToClip0: eye.world,
                    windowToClip0: eyeProj * eyeView * windowTransform,
                    windowFromGameWorld: mapping.windowFromGameWorld,
                    clipFrontOfWindow: !isHeadInsideWindow,
                    reverseZ: true,
                    useStencil: viewDS != nil,
                    invertStencil: isHeadInsideWindow,
                    colorFormat: cTex.pixelFormat,
                    depthFormat: (viewDS ?? dTex).pixelFormat,
                    stencilFormat: viewDS != nil ? (viewDS!).pixelFormat : .invalid,
                    ampCount: 1,
                    windowWidth: windowWidth,
                    windowHeight: windowHeight,
                    roomToClip0: renderMarioInRoom ? (eyeProj * eyeView * roomFromUnits) : nil,
                    renderMarioInRoom: renderMarioInRoom
                )
                // Clip at the game camera's near plane (100 units in front of it), not at the window plane:
                // the ground between them pokes out of the window instead of leaving a hole at its lower edge.
                params.frontClipZ = max(0, mapping.virtualEyeDistance - 100 * mapping.metersPerGameUnit)
            params.flat = flatWindow

                if viewDS != nil {
                    worldRenderer.encodePortalStencilMask(encoder: enc, params: params)
                }
                let drawParkour = { [self] in
                if displayMode == .portal {
                    parkourRenderer?.encode(encoder: enc, course: parkour, panel: parkourPanel, guideFrom: parkourMarioFeet, now: MachClock.nowSeconds(),
                                            target: .init(viewProj0: eyeProj * eyeView, ampCount: 1, colorFormat: params.colorFormat,
                                                          depthFormat: params.depthFormat, stencilFormat: params.stencilFormat))
                }
                }
                let res = worldRenderer.encodeWorldAndHUD(
                    encoder: enc,
                    snapshot: snapshot,
                    skyTilePaths: gameLoop.skyTilePaths,
                    textureStore: gameLoop.textureStore,
                    slot: slot,
                    params: params,
                    skyViewProj0: eye.sky,
                    drawHUD: true,
                    beforeRoomMario: drawParkour
                )
                if isBorderHighlighted || isBorderHovered {
                worldRenderer.encodeWindowBorder(encoder: enc, params: params, thickness: isBorderHighlighted ? 0.018 : 0.008,
                                                 highlighted: isBorderHighlighted)
            }
                enc.endEncoding()

                if !viewDirectDS, let srcDS = viewDS {
                    encodeDepthCopyPass(
                        commandBuffer: commandBuffer,
                        srcDepthStencil: srcDS,
                        dstColor: cTex,
                        dstDepth: dTex,
                        views: [view],
                        rasterizationRateMap: nil,
                        isLayered: false,
                        sliceIndex: sliceIdx
                    )
                }
                totalDropped += res.droppedBatches
            }
            return totalDropped
        }
    }

    /// Stage 4 Part A: Renders the tabletop diorama (0.6 m pedestal + cylinder-clipped level + floating HUD panel).
    private func encodeDioramaDrawable(
        drawable: LayerRenderer.Drawable,
        commandBuffer: MTLCommandBuffer,
        originFromDevice: simd_float4x4,
        snapshot: FrameSnapshot,
        slot: Int
    ) -> Int {
        let views = drawable.views
        guard !views.isEmpty,
              let colorTex = drawable.colorTextures.first,
              let depthTex = drawable.depthTextures.first else {
            return 0
        }

        let headPos = SIMD3<Float>(originFromDevice.columns.3.x, originFromDevice.columns.3.y, originFromDevice.columns.3.z)
        let hostFromPedestal = dioramaController.hostFromPedestal
        let hostFromGameWorld = dioramaController.hostFromGameWorld
        let pedestalFromGameWorld = dioramaController.pedestalFromGameWorld
        let hudPanel = dioramaController.hudPanelTransform(facingHead: headPos)

        let directDS = (depthTex.pixelFormat == .depth32Float_stencil8)
        let activeDS: MTLTexture? = directDS ? depthTex : ensurePrivateDepthStencilTexture(matching: depthTex)
        let activeDepthTex = activeDS ?? depthTex
        let dsFormat = activeDepthTex.pixelFormat
        let stencilFormat: MTLPixelFormat = (activeDS != nil) ? dsFormat : .invalid

        let useLayeredAmplified = layerRenderer.configuration.layout == .layered
            && views.count == 2
            && PortalLayerConfiguration.canAmplify

        if useLayeredAmplified {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colorTex
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.depthAttachment.texture = activeDepthTex
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = 0.0
            if let activeDS {
                pass.stencilAttachment.texture = activeDS
                pass.stencilAttachment.loadAction = .clear
                pass.stencilAttachment.storeAction = .dontCare
                pass.stencilAttachment.clearStencil = 0
            }
            pass.rasterizationRateMap = drawable.rasterizationRateMaps.first
            pass.renderTargetArrayLength = views.count

            guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return 0 }
            enc.setViewports(views.map { $0.textureMap.viewport })
            var viewMappings = (0..<views.count).map { idx in
                MTLVertexAmplificationViewMapping(
                    viewportArrayIndexOffset: UInt32(idx),
                    renderTargetArrayIndexOffset: UInt32(views[idx].textureMap.sliceIndex)
                )
            }
            enc.setVertexAmplificationCount(views.count, viewMappings: &viewMappings)

            let eye0View = (originFromDevice * views[0].transform).inverse
            let eye1View = (originFromDevice * views[1].transform).inverse
            let eye0Proj = drawable.computeProjection(viewIndex: 0)
            let eye1Proj = drawable.computeProjection(viewIndex: 1)

            let params = WorldSpaceRenderer.ViewParams(
                worldToClip0: eye0Proj * eye0View * hostFromGameWorld,
                worldToClip1: eye1Proj * eye1View * hostFromGameWorld,
                windowToClip0: eye0Proj * eye0View * hudPanel,
                windowToClip1: eye1Proj * eye1View * hudPanel,
                windowFromGameWorld: pedestalFromGameWorld,
                clipFrontOfWindow: false,
                reverseZ: true,
                useStencil: false,
                invertStencil: false,
                colorFormat: colorTex.pixelFormat,
                depthFormat: dsFormat,
                stencilFormat: stencilFormat,
                ampCount: 2,
                windowWidth: 0.36,
                windowHeight: 0.2025,
                clipCylinder: true,
                cylinderRadius: DioramaController.pedestalRadiusMeters,
                cylinderHeight: dioramaController.cylinderHeightMeters
            )

            worldRenderer.encodeDebugTriangles(
                encoder: enc,
                vertices: pedestalTriangles,
                color: SIMD4<Float>(0.22, 0.24, 0.28, 1.0),
                transformToClip0: eye0Proj * eye0View * hostFromPedestal,
                transformToClip1: eye1Proj * eye1View * hostFromPedestal,
                params: params
            )
            let res = worldRenderer.encodeWorldAndHUD(
                encoder: enc,
                snapshot: snapshot,
                skyTilePaths: gameLoop.skyTilePaths,
                textureStore: gameLoop.textureStore,
                slot: slot,
                params: params,
                skyViewProj0: nil,
                drawHUD: true
            )
            enc.endEncoding()

            if !directDS, let srcDS = activeDS {
                encodeDepthCopyPass(
                    commandBuffer: commandBuffer,
                    srcDepthStencil: srcDS,
                    dstColor: colorTex,
                    dstDepth: depthTex,
                    views: views,
                    rasterizationRateMap: drawable.rasterizationRateMaps.first,
                    isLayered: true
                )
            }
            return res.droppedBatches
        } else {
            var totalDropped = 0
            for (idx, view) in views.enumerated() {
                let texIdx = view.textureMap.textureIndex
                let sliceIdx = view.textureMap.sliceIndex
                let cTex = drawable.colorTextures[texIdx]
                let dTex = drawable.depthTextures[texIdx]
                let viewDirectDS = (dTex.pixelFormat == .depth32Float_stencil8)
                let viewDS: MTLTexture? = viewDirectDS ? dTex : ensurePrivateDepthStencilTexture(matching: dTex)

                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = cTex
                pass.colorAttachments[0].slice = sliceIdx
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                pass.depthAttachment.texture = viewDS ?? dTex
                pass.depthAttachment.slice = sliceIdx
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.storeAction = .store
                pass.depthAttachment.clearDepth = 0.0
                if let viewDS {
                    pass.stencilAttachment.texture = viewDS
                    pass.stencilAttachment.slice = sliceIdx
                    pass.stencilAttachment.loadAction = .clear
                    pass.stencilAttachment.storeAction = .dontCare
                    pass.stencilAttachment.clearStencil = 0
                }

                guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { continue }
                enc.setViewport(view.textureMap.viewport)

                let eyeView = (originFromDevice * view.transform).inverse
                let eyeProj = drawable.computeProjection(viewIndex: idx)

                let params = WorldSpaceRenderer.ViewParams(
                    worldToClip0: eyeProj * eyeView * hostFromGameWorld,
                    windowToClip0: eyeProj * eyeView * hudPanel,
                    windowFromGameWorld: pedestalFromGameWorld,
                    clipFrontOfWindow: false,
                    reverseZ: true,
                    useStencil: false,
                    invertStencil: false,
                    colorFormat: cTex.pixelFormat,
                    depthFormat: (viewDS ?? dTex).pixelFormat,
                    stencilFormat: viewDS != nil ? viewDS!.pixelFormat : .invalid,
                    ampCount: 1,
                    windowWidth: 0.36,
                    windowHeight: 0.2025,
                    clipCylinder: true,
                    cylinderRadius: DioramaController.pedestalRadiusMeters,
                    cylinderHeight: dioramaController.cylinderHeightMeters
                )

                worldRenderer.encodeDebugTriangles(
                    encoder: enc,
                    vertices: pedestalTriangles,
                    color: SIMD4<Float>(0.22, 0.24, 0.28, 1.0),
                    transformToClip0: eyeProj * eyeView * hostFromPedestal,
                    params: params
                )
                let res = worldRenderer.encodeWorldAndHUD(
                    encoder: enc,
                    snapshot: snapshot,
                    skyTilePaths: gameLoop.skyTilePaths,
                    textureStore: gameLoop.textureStore,
                    slot: slot,
                    params: params,
                    skyViewProj0: nil,
                    drawHUD: true
                )
                enc.endEncoding()

                if !viewDirectDS, let srcDS = viewDS {
                    encodeDepthCopyPass(
                        commandBuffer: commandBuffer,
                        srcDepthStencil: srcDS,
                        dstColor: cTex,
                        dstDepth: dTex,
                        views: [view],
                        rasterizationRateMap: nil,
                        isLayered: false,
                        sliceIndex: sliceIdx
                    )
                }
                totalDropped += res.droppedBatches
            }
            return totalDropped
        }
    }
}
