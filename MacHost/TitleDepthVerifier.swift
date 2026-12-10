import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

/// `--verify-title-depth`: renders the title screen (Mario head + tiled backdrop + PRESS START) through the
/// portal path exactly like the device does (reverse-Z, depth cleared to 0, stencil window mask) and asserts:
///  - D1: no pixel inside the window keeps depth == 0. The visionOS compositor shows passthrough where
///        depth == 0, which is what made everything except the head's silhouette disappear on device.
///  - D2: the head is drawn in front of the backdrop (the window centre is not the blue backdrop).
/// Also renders castle grounds (sky + world + HUD) for D1. Writes PNGs to build/captures/.
enum TitleDepthVerifier {
    static func run(dataURL: URL) -> Int32 {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            fputs("ERROR: No Metal device\n", stderr)
            return 1
        }
        do {
            let saveDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mario64mr-titledepth-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: saveDir) }

            let savePath = try SM64DataManager.prepareData(baseZipURL: dataURL, saveDirectory: saveDir)
            let bridge = SM64Bridge()
            guard bridge.initialize(savePath: savePath), bridge.error == 0 else {
                fputs("ERROR: sm64unity_init failed\n", stderr)
                return 1
            }
            bridge.setMRGeometry(enabled: true)
            let gameLoop = GameLoop(bridge: bridge, input: InputManager(), audio: nil)
            guard let snapRenderer = SnapshotRenderer(device: device),
                  let worldRenderer = WorldSpaceRenderer(snapshotRenderer: snapRenderer, baseZipURL: dataURL) else {
                fputs("ERROR: Failed to init renderers\n", stderr)
                return 1
            }

            func step(btn: UInt16 = 0) {
                bridge.setAudioBuffered(frames: 1100)
                _ = bridge.tick(buttons: btn, stickX: 0, stickY: 0)
                _ = bridge.renderCurrent()
            }

            let width = 640, height = 360
            // Reverse-Z infinite perspective, right-handed (like Compositor Services): depth = near / -z.
            let near: Float = 0.05
            let f = 1 / tan(Float(60 * Double.pi / 180) / 2)
            let hostProj = simd_float4x4(columns: (
                SIMD4<Float>(f / (Float(width) / Float(height)), 0, 0, 0),
                SIMD4<Float>(0, f, 0, 0),
                SIMD4<Float>(0, 0, 0, -1),
                SIMD4<Float>(0, 0, near, 0)
            ))
            var hostFromWindow = matrix_identity_float4x4
            hostFromWindow.columns.3 = SIMD4<Float>(0, 0, -1.2, 1)
            let winToClip = hostProj * hostFromWindow

            func project(_ x: Float, _ y: Float) -> (Int, Int) {
                let c = winToClip * SIMD4<Float>(x, y, 0, 1)
                return (Int(((c.x / c.w) * 0.5 + 0.5) * Float(width)), Int((0.5 - (c.y / c.w) * 0.5) * Float(height)))
            }

            struct Frame { var color: [UInt8]; var depth: [Float] }

            func render(_ snapshot: FrameSnapshot, flat: Bool = false, eyeX: Float = 0) throws -> Frame {
                var eyeView = matrix_identity_float4x4
                eyeView.columns.3.x = -eyeX
                var gameProj = SM64WorldMath.perspectiveRH(fovyRadians: 45 * .pi / 180, aspect: 4.0 / 3.0, near: 100, far: 20000)
                for i in 0..<snapshot.batches.count {
                    let p = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)
                    if SM64WorldMath.isPerspective(p) { gameProj = p; break }
                }
                let gameCam = SM64WorldMath.matrixFromBridge(snapshot.camera)
                var refDist = SM64WorldMath.defaultReferenceDistance
                if snapshot.stage == 3, let r = SM64WorldMath.marioFocusReferenceDistance(
                    gameCamera: gameCam, marioCenter: snapshot.marioPosition + SIMD3<Float>(0, 80, 0),
                    firstPerspectiveProj: gameProj, windowWidth: 1.0) {
                    refDist = r
                    let v = gameCam * SIMD4<Float>(snapshot.marioPosition.x, snapshot.marioPosition.y + 80, snapshot.marioPosition.z, 1)
                    print(String(format: "  camera->Mario depth=%.0f units -> referenceDistance=%.0f (fixed was 1000)", -v.z, r))
                }
                let mapping = SM64WorldMath.computePortalMapping(
                    hostFromWindow: hostFromWindow, gameCamera: gameCam, firstPerspectiveProj: gameProj, windowWidth: 1.0,
                    referenceDistance: refDist)
                let eye = SM64WorldMath.eyeMatrices(proj: hostProj, view: eyeView, hostFromWindow: hostFromWindow, mapping: mapping, flat: flat)

                let cDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: false)
                cDesc.usage = [.renderTarget, .shaderRead]
                cDesc.storageMode = .shared
                let dsDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float_stencil8, width: width, height: height, mipmapped: false)
                dsDesc.usage = .renderTarget
                dsDesc.storageMode = .private
                guard let cTex = device.makeTexture(descriptor: cDesc),
                      let dsTex = device.makeTexture(descriptor: dsDesc),
                      let depthBuf = device.makeBuffer(length: width * height * 4, options: .storageModeShared),
                      let cmd = queue.makeCommandBuffer() else { throw NSError(domain: "TitleDepth", code: 1) }

                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = cTex
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                pass.depthAttachment.texture = dsTex
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.storeAction = .store
                pass.depthAttachment.clearDepth = 0.0
                pass.stencilAttachment.texture = dsTex
                pass.stencilAttachment.loadAction = .clear
                pass.stencilAttachment.storeAction = .dontCare
                pass.stencilAttachment.clearStencil = 0

                let slot = snapRenderer.beginFrame(commandBuffer: cmd)
                snapRenderer.syncTextures(snapshot: snapshot, textureStore: gameLoop.textureStore, commandBuffer: cmd)   // with mipmaps, as on device
                let enc = cmd.makeRenderCommandEncoder(descriptor: pass)!
                var params = WorldSpaceRenderer.ViewParams(
                    worldToClip0: eye.world,
                    windowToClip0: hostProj * eyeView * hostFromWindow,
                    windowFromGameWorld: mapping.windowFromGameWorld,
                    clipFrontOfWindow: true,
                    reverseZ: true,
                    useStencil: true,
                    colorFormat: .bgra8Unorm_srgb,
                    depthFormat: .depth32Float_stencil8,
                    stencilFormat: .depth32Float_stencil8,
                    ampCount: 1,
                    windowWidth: 1.0,
                    windowHeight: 9.0 / 16.0
                )
                params.frontClipZ = max(0, mapping.virtualEyeDistance - 100 * mapping.metersPerGameUnit)
                params.flat = flat
                worldRenderer.encodePortalStencilMask(encoder: enc, params: params)
                _ = worldRenderer.encodeWorldAndHUD(
                    encoder: enc, snapshot: snapshot, skyTilePaths: gameLoop.skyTilePaths,
                    textureStore: gameLoop.textureStore, slot: slot, params: params,
                    skyViewProj0: eye.sky, drawHUD: true)
                worldRenderer.encodeWindowBorder(encoder: enc, params: params, thickness: 0.03)
                enc.endEncoding()
                if let blit = cmd.makeBlitCommandEncoder() {
                    blit.copy(from: dsTex, sourceSlice: 0, sourceLevel: 0,
                              sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: width, height: height, depth: 1),
                              to: depthBuf, destinationOffset: 0, destinationBytesPerRow: width * 4,
                              destinationBytesPerImage: width * height * 4, options: .depthFromDepthStencil)
                    blit.endEncoding()
                }
                cmd.commit()
                cmd.waitUntilCompleted()

                var color = [UInt8](repeating: 0, count: width * height * 4)
                cTex.getBytes(&color, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                let dp = depthBuf.contents().bindMemory(to: Float.self, capacity: width * height)
                return Frame(color: color, depth: Array(UnsafeBufferPointer(start: dp, count: width * height)))
            }

            /// Counts pixels inside the window (2 px inset) whose depth is still exactly 0.
            func zeroDepthInside(_ fr: Frame) -> (Int, Int) {
                let (x0, y0) = project(-0.5, 9.0 / 32.0)
                let (x1, y1) = project(0.5, -9.0 / 32.0)
                var inside = 0, zero = 0
                for y in (y0 + 2)...(y1 - 2) {
                    for x in (x0 + 2)...(x1 - 2) {
                        inside += 1
                        if fr.depth[y * width + x] == 0 { zero += 1 }
                    }
                }
                return (inside, zero)
            }

            func savePNG(_ fr: Frame, _ name: String) {
                // BGRA -> RGBA, alpha 0 shown as magenta so passthrough holes are obvious.
                var px = [UInt8](repeating: 0, count: width * height * 4)
                for i in stride(from: 0, to: px.count, by: 4) {
                    if fr.color[i + 3] == 0 || fr.depth[i / 4] == 0 {
                        px[i] = 255; px[i + 1] = 0; px[i + 2] = 255
                    } else {
                        px[i] = fr.color[i + 2]; px[i + 1] = fr.color[i + 1]; px[i + 2] = fr.color[i]
                    }
                    px[i + 3] = 255
                }
                let url = URL(fileURLWithPath: "build/captures/\(name)")
                guard let provider = CGDataProvider(data: Data(px) as CFData),
                      let img = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                      let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
                CGImageDestinationAddImage(dest, img, nil)
                _ = CGImageDestinationFinalize(dest)
                print("  saved \(url.path) (magenta = depth 0 / alpha 0 = passthrough on device)")
            }

            var failures = 0

            // Title screen with the head fully zoomed in.
            for _ in 0..<1000 where bridge.stage < 1 { step() }
            for _ in 0..<150 { step() }
            let titleSnap = gameLoop.captureSnapshot(timestamp: 1.0)
            let title = try render(titleSnap)
            let (tIn, tZero) = zeroDepthInside(title)
            let d1 = tZero == 0
            print(String(format: "[D1-title] stage=%d inside=%d depth0=%d -> %@", titleSnap.stage, tIn, tZero, d1 ? "PASS" : "FAIL"))
            if !d1 { failures += 1 }

            // D2: centre of the window should be the head (warm colours), not the blue backdrop.
            let (wx0, wy0) = project(-0.5, 9.0 / 32.0)
            let (wx1, wy1) = project(0.5, -9.0 / 32.0)
            var warm = 0, total = 0
            for y in (wy0 + 2)...(wy1 - 2) {
                for x in (wx0 + 2)...(wx1 - 2) {
                    let i = (y * width + x) * 4
                    let b = Int(title.color[i]), r = Int(title.color[i + 2])
                    total += 1
                    if r > b + 40 { warm += 1 }
                }
            }
            let d2 = warm * 10 > total  // head covers >10% of the window
            print(String(format: "[D2-title] warm(head) pixels in window=%d/%d -> %@", warm, total, d2 ? "PASS" : "FAIL"))
            if !d2 { failures += 1 }
            savePNG(title, "10_title_portal_device_depth.png")

            // Castle grounds: sky + world + HUD.
            for g in 0..<1000 where bridge.stage < 2 { step(btn: (g >= 15 && g % 20 < 2) ? N64Button.start.rawValue : 0) }
            for g in 0..<1500 where bridge.stage < 3 {
                bridge.setCursor(enabled: true, x: 62, y: 77)
                step(btn: (g >= 20 && g % 20 < 2) ? N64Button.a.rawValue : 0)
            }
            bridge.setCursor(enabled: false, x: 0, y: 0)
            for g in 0..<2000 {
                if bridge.readMarioState().status == 2 { break }
                step(btn: (g % 30) < 2 ? N64Button.a.rawValue : 0)
            }
            for _ in 0..<30 { step() }
            let castleSnap = gameLoop.captureSnapshot(timestamp: 2.0)
            do {
                var seenP = false
                for (i, b) in castleSnap.batches.enumerated() where b.triangle_count > 0 {
                    let p = SM64WorldMath.matrixFromBridge(castleSnap.projections, offset: i * 16)
                    if SM64WorldMath.isPerspective(p) { seenP = true; break }
                    print(String(format: "  [castle pre-persp ortho] #%d tris=%d dt=%d dw=%d shader=0x%08X tex0=%d sky=%d",
                                 i, b.triangle_count, b.depth_test, b.depth_write, b.shader_id, Int(b.texture0), castleSnap.skyBackground))
                }
                _ = seenP
            }
            let castle = try render(castleSnap)
            let (cIn, cZero) = zeroDepthInside(castle)
            let d1c = cZero == 0
            print(String(format: "[D1-castle] stage=%d inside=%d depth0=%d -> %@", castleSnap.stage, cIn, cZero, d1c ? "PASS" : "FAIL"))
            if !d1c { failures += 1 }
            savePNG(castle, "11_castle_portal_device_depth.png")
            if let flat = SM64MetalRenderer(device: device, gameLoop: gameLoop) {
                let url = URL(fileURLWithPath: "build/captures/11_castle_flat_same_frame.png")
                try? flat.renderOffscreenAndSavePNG(snapshot: castleSnap, textureStore: gameLoop.textureStore, to: url)
                print("  saved \(url.path) (original flat game view of the same frame)")
            }

            // Flat window: moving the eye sideways only shifts the picture as a whole (no parallax, so no stereo
            // depth either); through the portal the same move changes it. 40 px on the window plane.
            let eyeX = 40 * 1.2 / (f * Float(height) / 2)
            func changed(_ snap: FrameSnapshot, flat: Bool) throws -> (Float, Frame, Frame) {
                let a = try render(snap, flat: flat), b = try render(snap, flat: flat, eyeX: eyeX)
                var diff = 0, n = 0
                for y in (wy0 + 3)...(wy1 - 3) {
                    for x in max(wx0 + 3, 43)...(wx1 - 3) {
                        let i = (y * width + x) * 4, j = i - 160
                        n += 1
                        if (0..<3).contains(where: { abs(Int(a.color[i + $0]) - Int(b.color[j + $0])) > 24 }) { diff += 1 }
                    }
                }
                return (100 * Float(diff) / Float(n), a, b)
            }
            for (name, snap) in [("title", titleSnap), ("castle", castleSnap)] {
                let (p, _, _) = try changed(snap, flat: false)
                let (q, centre, side) = try changed(snap, flat: true)
                var off = 0
                for y in (wy0 + 2)...(wy1 - 2) { for x in (wx0 + 2)...(wx1 - 2) where abs(centre.depth[y * width + x] - near / 1.2) > 1e-4 { off += 1 } }
                let ok = q < 1 && q < p && off == 0
                print(String(format: "[flat-%@] pixels changed by moving the eye: portal %.1f%%, flat %.2f%%; off-plane depth %d -> %@", name, p, q, off, ok ? "PASS" : "FAIL"))
                if !ok { failures += 1 }
                savePNG(centre, "14_flat_\(name).png")
                savePNG(side, "14_flat_\(name)_side.png")
            }

            print("[title-depth] Result: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
            return failures == 0 ? 0 : 1
        } catch {
            fputs("ERROR: \(error)\n", stderr)
            return 1
        }
    }
}
