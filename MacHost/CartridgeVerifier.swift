import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

/// `--verify-cartridge`: renders the cartridge (label from base.zip) to build/captures/12_cartridge.png and
/// checks the cartridge state machine: stretch open, spring back, one-hand move.
enum CartridgeVerifier {
    static func run(dataURL: URL) -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) {
            print("  [\(ok ? "PASS" : "FAIL")] \(msg)")
            if !ok { failures += 1 }
        }

        // ---- State machine ----
        print("Cartridge state machine")
        let head = SIMD3<Float>(0, 1.2, 0)
        let table = SIMD3<Float>(0, 0.75, -0.45)
        var clock = 0.0
        func T() -> Double { clock += 1.0 / 90.0; return clock }
        func pinch(_ p: SIMD3<Float>, _ on: Bool = true) -> CartridgeHand { CartridgeHand(isTracked: true, isPinching: on, pinchPosition: p) }
        let none = CartridgeHand()

        do {
            let c = CartridgeController()
            c.place(onSurface: table, facing: head)
            let center = c.cartridgeCenter
            check(c.phase == .closed && abs(center.y - (0.75 + CartridgeController.size.y / 2)) < 1e-4,
                  String(format: "placed on the table, bottom on the surface (centre y=%.3f)", center.y))
            let halfW = CartridgeController.size.x / 2
            var out = c.step(left: pinch(center - SIMD3(halfW, 0, 0)), right: pinch(center + SIMD3(halfW, 0, 0)), headPos: head, now: T())
            check(out.startedOpening && out.phase == .opening, "pinching both ends starts opening")
            for i in 1...20 {
                let spread = halfW + Float(i) * 0.012     // pull apart to ~0.36 m
                out = c.step(left: pinch(center - SIMD3(spread, 0, 0)), right: pinch(center + SIMD3(spread, 0, 0)), headPos: head, now: T())
            }
            check(out.phase == .opening && abs((out.windowWidth ?? 0) - 2 * (halfW + 0.24)) < 1e-3,
                  String(format: "window follows the hands (width %.3f m)", out.windowWidth ?? 0))
            if let t = out.windowTransform {
                check(t.columns.2.z > 0.99, "window faces the user")
            }
            // A one-frame pinch flicker must not end the stretch.
            out = c.step(left: pinch(center - SIMD3(0.3, 0, 0), false), right: pinch(center + SIMD3(0.3, 0, 0)), headPos: head, now: T())
            check(out.phase == .opening, "a one-frame pinch drop keeps stretching (debounced)")
            out = c.step(left: pinch(center - SIMD3(0.3, 0, 0)), right: pinch(center + SIMD3(0.3, 0, 0)), headPos: head, now: T())
            // Hands drift back to 0.2 m while letting go: the widest point (0.6 m) decides.
            for _ in 0..<30 where out.phase == .opening {
                out = c.step(left: pinch(center - SIMD3(0.1, 0, 0), false), right: pinch(center + SIMD3(0.1, 0, 0), false), headPos: head, now: T())
            }
            check(out.didOpen && out.phase == .open && (out.windowWidth ?? 0) >= CartridgeController.minOpenWidth,
                  String(format: "released wider than %.2f m: opens (width %.2f m)", CartridgeController.openWidthThreshold, out.windowWidth ?? 0))
        }
        do {
            let c = CartridgeController()
            c.place(onSurface: table, facing: head)
            let center = c.cartridgeCenter
            let halfW = CartridgeController.size.x / 2
            _ = c.step(left: pinch(center - SIMD3(halfW, 0, 0)), right: pinch(center + SIMD3(halfW, 0, 0)), headPos: head, now: T())
            _ = c.step(left: pinch(center - SIMD3(0.1, 0, 0)), right: pinch(center + SIMD3(0.1, 0, 0)), headPos: head, now: T())
            var out = c.step(left: none, right: none, headPos: head, now: T())
            for _ in 0..<30 where out.phase == .opening { out = c.step(left: none, right: none, headPos: head, now: T()) }
            check(out.didCollapse && out.phase == .closed, "released at 0.20 m: springs back into the cartridge")
            let again = c.step(left: pinch(center - SIMD3(halfW, 0, 0)), right: pinch(center + SIMD3(halfW, 0, 0)), headPos: head, now: T())
            check(again.startedOpening, "can stretch again after letting go")
        }
        do {
            let c = CartridgeController()
            c.place(onSurface: table, facing: head)
            let start = c.cartridgeCenter
            _ = c.step(left: none, right: pinch(start + SIMD3(0.03, 0, 0)), headPos: head, now: T())
            for i in 1...10 {
                _ = c.step(left: none, right: pinch(start + SIMD3(0.03 + Float(i) * 0.02, 0.01 * Float(i), 0)), headPos: head, now: T())
            }
            _ = c.step(left: none, right: pinch(.zero, false), headPos: head, now: T())
            let moved = c.cartridgeCenter - start
            check(c.phase == .closed && abs(moved.x - 0.2) < 1e-3 && abs(moved.y - 0.1) < 1e-3,
                  String(format: "one hand moves it (moved %.2f, %.2f m)", moved.x, moved.y))
            let far = c.step(left: pinch(c.cartridgeCenter + SIMD3(0.5, 0, 0)), right: pinch(c.cartridgeCenter - SIMD3(0.5, 0, 0)), headPos: head, now: T())
            check(far.phase == .closed, "two pinches away from the cartridge do nothing")
        }
        do {
            let c = CartridgeController(skip: true)
            check(c.phase == .open, "skip-cartridge starts open")
        }

        // ---- Render ----
        print("Cartridge render")
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let renderer = CartridgeRenderer(device: device, baseZipURL: dataURL) else {
            print("  [FAIL] renderer init"); return 1
        }
        check(renderer.hasGameLabel, "label built from base.zip title tiles")
        let w = 640, h = 480
        let near: Float = 0.05
        let f = 1 / tan(Float(40 * Double.pi / 180) / 2)
        let proj = simd_float4x4(columns: (SIMD4<Float>(f * Float(h) / Float(w), 0, 0, 0), SIMD4<Float>(0, f, 0, 0),
                                           SIMD4<Float>(0, 0, 0, -1), SIMD4<Float>(0, 0, near, 0)))
        // Eye 0.3 m in front of and 0.12 m above the cartridge, looking at it, slightly from the right.
        let eye = SIMD3<Float>(0.08, 0.12, 0.30), target = SIMD3<Float>(0, 0, 0)
        let zAxis = simd_normalize(eye - target)
        let xAxis = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), zAxis))
        let yAxis = simd_cross(zAxis, xAxis)
        let cam = simd_float4x4(SIMD4<Float>(xAxis, 0), SIMD4<Float>(yAxis, 0), SIMD4<Float>(zAxis, 0), SIMD4<Float>(eye, 1))
        let viewProj = proj * cam.inverse

        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
        cd.usage = .renderTarget; cd.storageMode = .shared
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: w, height: h, mipmapped: false)
        dd.usage = .renderTarget; dd.storageMode = .private
        guard let ct = device.makeTexture(descriptor: cd), let dt = device.makeTexture(descriptor: dd),
              let cmd = queue.makeCommandBuffer() else { return 1 }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = ct
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.85, green: 0.82, blue: 0.76, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = dt
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 0
        let enc = cmd.makeRenderCommandEncoder(descriptor: pass)!
        renderer.encode(encoder: enc, hostFromCartridge: matrix_identity_float4x4, viewProj0: viewProj, ampCount: 1,
                        reverseZ: true, colorFormat: .bgra8Unorm_srgb, depthFormat: .depth32Float, stencilFormat: .invalid)
        enc.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        var px = [UInt8](repeating: 0, count: w * h * 4)
        ct.getBytes(&px, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        var covered = 0
        for i in stride(from: 0, to: px.count, by: 4) where !(px[i] == px[0] && px[i + 1] == px[1] && px[i + 2] == px[2]) { covered += 1 }
        check(covered > w * h / 10, "cartridge covers \(covered) px")
        var rgba = px
        for i in stride(from: 0, to: rgba.count, by: 4) { rgba.swapAt(i, i + 2) }
        let url = URL(fileURLWithPath: "build/captures/12_cartridge.png")
        if let prov = CGDataProvider(data: Data(rgba) as CFData),
           let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil,
                             shouldInterpolate: false, intent: .defaultIntent),
           let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, nil)
            _ = CGImageDestinationFinalize(dest)
            print("  saved \(url.path)")
        }
        print("[cartridge] Result: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
        return failures == 0 ? 0 : 1
    }
}
