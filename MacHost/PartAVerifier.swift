import Foundation
import Metal
import simd

/// Headless macOS verifier for Stage 2a Part A fixes:
/// - A1: sRGB vs linear-sRGB pixel diff <= 2/255
/// - A3: Mixed-mode portal alpha == 255 inside window, alpha == 0 outside window
/// - A4: Swift SM64WorldMath vs reference unprojection cross-check
enum PartAVerifier {
    static func run(dataURL: URL) -> Int32 {
        do {
            guard let device = MTLCreateSystemDefaultDevice(),
                  let queue = device.makeCommandQueue() else {
                fputs("ERROR: No Metal device\n", stderr)
                return 1
            }

            let saveDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mario64mr-verifyA-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: saveDir) }

            let savePath = try SM64DataManager.prepareData(baseZipURL: dataURL, saveDirectory: saveDir)
            let bridge = SM64Bridge()
            guard bridge.initialize(savePath: savePath), bridge.error == 0 else {
                fputs("ERROR: sm64unity_init failed\n", stderr)
                return 1
            }
            bridge.setMRGeometry(enabled: true)

            let input = InputManager()
            let gameLoop = GameLoop(bridge: bridge, input: input, audio: nil)
            guard let snapRenderer = SnapshotRenderer(device: device),
                  let worldRenderer = WorldSpaceRenderer(snapshotRenderer: snapRenderer, baseZipURL: dataURL) else {
                fputs("ERROR: Failed to init renderers\n", stderr)
                return 1
            }

            func step(btn: UInt16 = 0, sx: Int8 = 0, sy: Int8 = 0) {
                bridge.setAudioBuffered(frames: 1100)
                _ = bridge.tick(buttons: btn, stickX: sx, stickY: sy)
                _ = bridge.renderCurrent()
            }

            // Advance to Castle Grounds (stage 3)
            for _ in 0..<1000 where bridge.stage < 1 { step() }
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
            for _ in 0..<30 { step(sx: 0, sy: 80) }

            let snapshot = gameLoop.captureSnapshot(timestamp: 1.0)
            let width = 640
            let height = 360

            // Find first perspective projection
            var gameProj = SM64WorldMath.perspectiveRH(fovyRadians: 45 * .pi / 180, aspect: 4.0 / 3.0, near: 100, far: 20000)
            for i in 0..<snapshot.batches.count {
                let p = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)
                if SM64WorldMath.isPerspective(p) { gameProj = p; break }
            }
            let gameCam = SM64WorldMath.matrixFromBridge(snapshot.camera)

            // Portal window 1.0 m x 0.5625 m at z = -1.2 m in front of eye at origin
            var hostFromWindow = matrix_identity_float4x4
            hostFromWindow.columns.3 = SIMD4<Float>(0, 0, -1.2, 1)
            let mapping = SM64WorldMath.computePortalMapping(
                hostFromWindow: hostFromWindow,
                gameCamera: gameCam,
                firstPerspectiveProj: gameProj,
                windowWidth: 1.0
            )
            let hostProj = SM64WorldMath.perspectiveRH(fovyRadians: 60 * .pi / 180, aspect: Float(width) / Float(height), near: 0.05, far: 100.0)
            let hostView = matrix_identity_float4x4
            var skyView = hostView * mapping.hostFromGameWorld
            skyView.columns.3 = SIMD4<Float>(0, 0, 0, 1)

            func renderPortal(colorFormat: MTLPixelFormat) throws -> [UInt8] {
                let cDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: colorFormat, width: width, height: height, mipmapped: false)
                cDesc.usage = [.renderTarget, .shaderRead]
                cDesc.storageMode = .shared
                let dsDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float_stencil8, width: width, height: height, mipmapped: false)
                dsDesc.usage = .renderTarget
                dsDesc.storageMode = .private

                guard let cTex = device.makeTexture(descriptor: cDesc),
                      let dsTex = device.makeTexture(descriptor: dsDesc),
                      let cmd = queue.makeCommandBuffer() else {
                    throw NSError(domain: "PartAVerifier", code: 1)
                }

                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = cTex
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                pass.depthAttachment.texture = dsTex
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.storeAction = .dontCare
                pass.depthAttachment.clearDepth = 1.0
                pass.stencilAttachment.texture = dsTex
                pass.stencilAttachment.loadAction = .clear
                pass.stencilAttachment.storeAction = .dontCare
                pass.stencilAttachment.clearStencil = 0

                let slot = snapRenderer.beginFrame(commandBuffer: cmd)
                let enc = cmd.makeRenderCommandEncoder(descriptor: pass)!
                enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1))
                enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: height))

                let params = WorldSpaceRenderer.ViewParams(
                    worldToClip0: hostProj * hostView * mapping.hostFromGameWorld,
                    windowToClip0: hostProj * hostView * hostFromWindow,
                    windowFromGameWorld: mapping.windowFromGameWorld,
                    clipFrontOfWindow: true,
                    reverseZ: false,
                    useStencil: true,
                    colorFormat: colorFormat,
                    depthFormat: .depth32Float_stencil8,
                    stencilFormat: .depth32Float_stencil8,
                    ampCount: 1,
                    windowWidth: 1.0,
                    windowHeight: 9.0 / 16.0
                )

                worldRenderer.encodePortalStencilMask(encoder: enc, params: params)
                worldRenderer.encodeWorldAndHUD(
                    encoder: enc,
                    snapshot: snapshot,
                    skyTilePaths: gameLoop.skyTilePaths,
                    textureStore: gameLoop.textureStore,
                    slot: slot,
                    params: params,
                    skyViewProj0: hostProj * skyView,
                    drawHUD: true
                )
                worldRenderer.encodeWindowBorder(encoder: enc, params: params, thickness: 0.03)
                enc.endEncoding()

                cmd.commit()
                cmd.waitUntilCompleted()

                var bytes = [UInt8](repeating: 0, count: width * height * 4)
                cTex.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                return bytes
            }

            // A1: Compare bgra8Unorm vs bgra8Unorm_srgb
            let unormBytes = try renderPortal(colorFormat: .bgra8Unorm)
            let srgbBytes = try renderPortal(colorFormat: .bgra8Unorm_srgb)

            var rgbDiffSum: Double = 0
            var rgbSamples: Int = 0
            var maxDiff: Int = 0
            for i in stride(from: 0, to: unormBytes.count, by: 4) {
                for ch in 0..<3 {
                    let d = abs(Int(unormBytes[i + ch]) - Int(srgbBytes[i + ch]))
                    rgbDiffSum += Double(d)
                    rgbSamples += 1
                    if d > maxDiff { maxDiff = d }
                }
            }
            let meanDiff = rgbDiffSum / Double(rgbSamples)
            print(String(format: "[A1] bgra8Unorm vs bgra8Unorm_srgb: mean_abs_diff = %.4f / 255 (max = %d / 255) -> %@",
                         meanDiff, maxDiff, meanDiff <= 2.0 ? "PASS" : "FAIL"))

            // A3: Check alpha inside window rect == 255 and outside window rect == 0
            // Project the 4 inner window corners (with 2 px inset to avoid border raster edge)
            let winToClip = hostProj * hostView * hostFromWindow
            func projectWin(_ x: Float, _ y: Float) -> (Int, Int) {
                let c = winToClip * SIMD4<Float>(x, y, 0, 1)
                let nx = c.x / c.w
                let ny = c.y / c.w
                let px = Int(((nx * 0.5 + 0.5) * Float(width)).rounded())
                let py = Int(((0.5 - ny * 0.5) * Float(height)).rounded())
                return (px, py)
            }
            let (inX0, inY0) = projectWin(-0.5, 9.0 / 32.0)
            let (inX1, inY1) = projectWin(0.5, -9.0 / 32.0)
            let (outX0, outY0) = projectWin(-0.53, 9.0 / 32.0 + 0.03)
            let (outX1, outY1) = projectWin(0.53, -(9.0 / 32.0 + 0.03))

            var insideCount = 0
            var insideNon255 = 0
            var outsideCount = 0
            var outsideZero = 0

            for y in 0..<height {
                for x in 0..<width {
                    let a = srgbBytes[(y * width + x) * 4 + 3]
                    if x >= inX0 + 2 && x <= inX1 - 2 && y >= inY0 + 2 && y <= inY1 - 2 {
                        insideCount += 1
                        if a != 255 { insideNon255 += 1 }
                    } else if x < outX0 - 2 || x > outX1 + 2 || y < outY0 - 2 || y > outY1 + 2 {
                        outsideCount += 1
                        if a == 0 { outsideZero += 1 }
                    }
                }
            }
            let outsideZeroPct = 100.0 * Double(outsideZero) / Double(max(1, outsideCount))
            print(String(format: "[A3] Portal alpha: inside=%d pixels (non-255=%d), outside=%d pixels (alpha==0: %.2f%%) -> %@",
                         insideCount, insideNon255, outsideCount, outsideZeroPct,
                         (insideNon255 == 0 && outsideZeroPct > 99.9) ? "PASS" : "FAIL"))

            // A4: Swift SM64WorldMath vs GPU combined-matrix cross-check
            var comparedVerts = 0
            var maxSwiftVsRef: Double = 0
            var sumSwiftVsRef: Double = 0
            let camInv = gameCam.inverse
            for (i, batch) in snapshot.batches.enumerated() {
                guard batch.triangle_count > 0 else { continue }
                let p = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)
                guard SM64WorldMath.isPerspective(p) else { continue }
                let pInv = p.inverse
                let vcount = Int(batch.triangle_count) * 3
                let strideF = Int(batch.float_count) / vcount
                for v in 0..<vcount {
                    let base = Int(batch.first_float) + v * strideF
                    let clip = SIMD4<Float>(
                        snapshot.vertices[base + 0],
                        snapshot.vertices[base + 1],
                        snapshot.vertices[base + 2],
                        snapshot.vertices[base + 3]
                    )
                    let swiftW = SM64WorldMath.unprojectClipToWorld(clip: clip, projection: p, camera: gameCam)
                    // GPU-style combined matrix unproj = camInv * pInv
                    let unscaled = SIMD4<Float>(clip.x / SM64WorldMath.aspectXScale, clip.y, clip.z, clip.w)
                    let gpu4 = (camInv * pInv) * unscaled
                    let gpuW = SIMD3<Float>(gpu4.x / gpu4.w, gpu4.y / gpu4.w, gpu4.z / gpu4.w)
                    let diff = Double(simd_length(swiftW - gpuW))
                    if diff > maxSwiftVsRef { maxSwiftVsRef = diff }
                    sumSwiftVsRef += diff
                    comparedVerts += 1
                }
            }
            let meanSwiftVsRef = sumSwiftVsRef / Double(max(1, comparedVerts))
            print(String(format: "[A4] Swift SM64WorldMath vs GPU combined-matrix cross-check (%d verts): mean_diff = %.6f, max_diff = %.6f game units -> %@",
                         comparedVerts, meanSwiftVsRef, maxSwiftVsRef, maxSwiftVsRef < 0.1 ? "PASS" : "FAIL"))

            let allPass = (meanDiff <= 2.0) && (insideNon255 == 0) && (outsideZeroPct > 99.9) && (maxSwiftVsRef < 0.1)
            return allPass ? 0 : 1
        } catch {
            fputs("ERROR: \(error)\n", stderr)
            return 1
        }
    }
}
