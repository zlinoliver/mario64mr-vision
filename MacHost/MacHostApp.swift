import AppKit
import Foundation
import Metal
import MetalKit
import simd

final class GameMTKView: MTKView {
    weak var inputManager: InputManager?
    weak var worldDebugRenderer: WorldDebugRenderer?

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if let wd = worldDebugRenderer {
            switch event.keyCode {
            case 48: // Tab toggles side-by-side stereo
                wd.stereoSideBySide.toggle()
                NSLog("[world-debug] stereoSideBySide=%d", wd.stereoSideBySide ? 1 : 0)
                return
            case 34: wd.moveCamera(forward: 120, right: 0, up: 0); return   // I
            case 40: wd.moveCamera(forward: -120, right: 0, up: 0); return  // K
            case 38: wd.moveCamera(forward: 0, right: -120, up: 0); return  // J
            case 37: wd.moveCamera(forward: 0, right: 120, up: 0); return   // L
            case 32: wd.moveCamera(forward: 0, right: 0, up: 120); return   // U
            case 31: wd.moveCamera(forward: 0, right: 0, up: -120); return  // O
            default: break
            }
        }
        inputManager?.setKey(keyCode: event.keyCode, down: true)
    }

    override func keyUp(with event: NSEvent) {
        inputManager?.setKey(keyCode: event.keyCode, down: false)
    }

    override func flagsChanged(with event: NSEvent) {
        inputManager?.setShift(down: event.modifierFlags.contains(.shift))
    }

    override func mouseDragged(with event: NSEvent) {
        if let wd = worldDebugRenderer {
            wd.rotateCamera(deltaYaw: Float(-event.deltaX) * 0.005, deltaPitch: Float(-event.deltaY) * 0.005)
        }
    }
}

struct MacCLIOptions {
    var dataPath: String = "build/base.zip"
    var headlessCaptureDir: String?
    var autoExitSeconds: Double?
    var worldDebug: Bool = false
    var stereo: Bool = false
    var verifyPartA: Bool = false
    var verifyCarryHost: Bool = false
    var verifyOptions: Bool = false
    var verifyImport: Bool = false
    var verifyLifecycle: Bool = false
    var verifyTitleDepth: Bool = false
    var verifyCartridge: Bool = false
    var verifyGamepad: Bool = false
    var verifyParkour: Bool = false

    static func parse(_ args: [String]) -> MacCLIOptions {
        var opts = MacCLIOptions()
        var i = 1
        while i < args.count {
            let arg = args[i]
            if arg == "--data", i + 1 < args.count {
                opts.dataPath = args[i + 1]
                i += 2
            } else if arg == "--headless-capture", i + 1 < args.count {
                opts.headlessCaptureDir = args[i + 1]
                i += 2
            } else if arg == "--auto-exit", i + 1 < args.count {
                opts.autoExitSeconds = Double(args[i + 1])
                i += 2
            } else if arg == "--world-debug" {
                opts.worldDebug = true
                i += 1
            } else if arg == "--stereo" {
                opts.stereo = true
                i += 1
            } else if arg == "--verify-part-a" {
                opts.verifyPartA = true
                i += 1
            } else if arg == "--verify-carry-host" {
                opts.verifyCarryHost = true
                i += 1
            } else if arg == "--verify-options" {
                opts.verifyOptions = true
                i += 1
            } else if arg == "--verify-import" {
                opts.verifyImport = true
                i += 1
            } else if arg == "--check-parkour-models", i + 1 < args.count {
                exit(ParkourVerifier.checkModels(folder: URL(fileURLWithPath: args[i + 1]), expectTestSet: args.contains("--expect-test-set"),
                                                dataURL: args.contains("--in-game") ? URL(fileURLWithPath: opts.dataPath) : nil))
            } else if arg == "--verify-parkour" {
                opts.verifyParkour = true
                i += 1
            } else if arg == "--verify-gamepad" {
                opts.verifyGamepad = true
                i += 1
            } else if arg == "--verify-cartridge" {
                opts.verifyCartridge = true
                i += 1
            } else if arg == "--verify-title-depth" {
                opts.verifyTitleDepth = true
                i += 1
            } else if arg == "--verify-lifecycle" {
                opts.verifyLifecycle = true
                i += 1
            } else {
                i += 1
            }
        }
        return opts
    }
}

enum HeadlessCaptureRunner {
    static func run(dataURL: URL, outputDir: URL) -> Int32 {
        do {
            guard let device = MTLCreateSystemDefaultDevice() else {
                fputs("ERROR: No Metal device available\n", stderr)
                return 1
            }
            let saveDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mario64mr-headless-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: saveDir) }

            let savePath = try SM64DataManager.prepareData(baseZipURL: dataURL, saveDirectory: saveDir)
            let bridge = SM64Bridge()
            guard bridge.initialize(savePath: savePath), bridge.error == 0 else {
                fputs("ERROR: sm64unity_init failed (err=\(bridge.error))\n", stderr)
                return 1
            }

            let input = InputManager()
            let gameLoop = GameLoop(bridge: bridge, input: input, audio: nil)
            guard let renderer = SM64MetalRenderer(device: device, gameLoop: gameLoop),
                  let worldDebug = WorldDebugRenderer(device: device, gameLoop: gameLoop, baseZipURL: dataURL) else {
                fputs("ERROR: Failed to create renderers\n", stderr)
                return 1
            }

            var tickIdx = 0
            func step(buttons: UInt16 = 0, sx: Int8 = 0, sy: Int8 = 0) -> Bool {
                bridge.setAudioBuffered(frames: 1100)
                guard bridge.tick(buttons: buttons, stickX: sx, stickY: sy),
                      bridge.renderCurrent(),
                      bridge.error == 0 else {
                    fputs("ERROR at tick \(tickIdx): bridge.error=\(bridge.error)\n", stderr)
                    return false
                }
                tickIdx += 1
                return true
            }

            func saveCurrent(name: String) throws {
                let snap = gameLoop.captureSnapshot(timestamp: Double(tickIdx) / 30.0)
                let outURL = outputDir.appendingPathComponent(name)
                try renderer.renderOffscreenAndSavePNG(snapshot: snap, textureStore: gameLoop.textureStore, to: outURL)
                print("[capture] Saved \(outURL.path) (tick=\(tickIdx), stage=\(snap.stage), batches=\(snap.batches.count))")
            }

            // 1. Title screen (stage 1)
            for _ in 0..<1000 where bridge.stage < 1 {
                guard step() else { return 1 }
            }
            guard bridge.stage == 1 else {
                fputs("ERROR: did not reach stage 1 (got \(bridge.stage))\n", stderr)
                return 1
            }
            for _ in 0..<30 { guard step() else { return 1 } }
            try saveCurrent(name: "01_title.png")

            // 2. File select (stage 2)
            for guardIdx in 0..<1000 where bridge.stage < 2 {
                let btn: UInt16 = (guardIdx % 20) < 2 ? N64Button.start.rawValue : 0
                guard step(buttons: btn) else { return 1 }
            }
            guard bridge.stage == 2 else {
                fputs("ERROR: did not reach stage 2 (got \(bridge.stage))\n", stderr)
                return 1
            }
            for _ in 0..<35 { guard step() else { return 1 } }
            try saveCurrent(name: "02_file_select.png")

            // 3. Castle Grounds (stage 3)
            for guardIdx in 0..<1500 where bridge.stage < 3 {
                bridge.setCursor(enabled: true, x: 62, y: 77)
                let btn: UInt16 = (guardIdx % 20) < 2 ? N64Button.a.rawValue : 0
                guard step(buttons: btn) else { return 1 }
            }
            bridge.setCursor(enabled: false, x: 0, y: 0)
            guard bridge.stage == 3 else {
                fputs("ERROR: did not reach stage 3 (got \(bridge.stage))\n", stderr)
                return 1
            }

            for guardIdx in 0..<2000 {
                if bridge.readMarioState().status == 2 { break }
                let btn: UInt16 = (guardIdx % 30) < 2 ? N64Button.a.rawValue : 0
                guard step(buttons: btn) else { return 1 }
            }
            for _ in 0..<60 { guard step(buttons: 0, sx: 0, sy: 80) else { return 1 } }
            try saveCurrent(name: "03_castle_grounds.png")

            // 4. Enable MR geometry and capture 3D world-debug + side-by-side stereo views
            bridge.setMRGeometry(enabled: true)
            guard step(buttons: 0, sx: 0, sy: 0) else { return 1 }
            let mrSnap = gameLoop.captureSnapshot(timestamp: Double(tickIdx) / 30.0)
            let mState = bridge.readMarioState().state
            let marioPos = SIMD3<Float>(mState[0], mState[1], mState[2])
            let sideAboveEye = marioPos + SIMD3<Float>(1300, 950, 1400)
            let lookTarget = marioPos + SIMD3<Float>(0, 220, -400)

            let worldDebugURL = outputDir.appendingPathComponent("04_world_debug.png")
            try worldDebug.renderOffscreenDebugPNG(
                snapshot: mrSnap,
                skyTilePaths: gameLoop.skyTilePaths,
                textureStore: gameLoop.textureStore,
                eye: sideAboveEye,
                target: lookTarget,
                stereoSideBySide: false,
                to: worldDebugURL
            )
            print("[capture] Saved \(worldDebugURL.path) (MR batches=\(mrSnap.batches.count), sky=\(mrSnap.skyBackground))")

            let stereoURL = outputDir.appendingPathComponent("05_world_stereo.png")
            try worldDebug.renderOffscreenDebugPNG(
                snapshot: mrSnap,
                skyTilePaths: gameLoop.skyTilePaths,
                textureStore: gameLoop.textureStore,
                eye: sideAboveEye,
                target: lookTarget,
                stereoSideBySide: true,
                to: stereoURL
            )
            print("[capture] Saved \(stereoURL.path) (side-by-side stereo 6.4 cm IPD)")

            // 4b. Stage 4 Part A: draw_far=0 vs draw_far=1 batch/float peak stats + 09_diorama.png
            let df0Batches = mrSnap.batches.count
            let df0Floats = mrSnap.vertices.count
            bridge.setDrawFar(enabled: true)
            guard step(buttons: 0, sx: 0, sy: 0) else { return 1 }
            let dioramaSnap = gameLoop.captureSnapshot(timestamp: Double(tickIdx) / 30.0)
            let df1Batches = dioramaSnap.batches.count
            let df1Floats = dioramaSnap.vertices.count
            print(String(format: "[diorama-stats] Castle Grounds draw_far=0: batches=%d/8192 (%.1f%%), floats=%d/2097152 (%.1f%%)",
                         df0Batches, 100.0 * Double(df0Batches) / 8192.0, df0Floats, 100.0 * Double(df0Floats) / 2097152.0))
            print(String(format: "[diorama-stats] Castle Grounds draw_far=1: batches=%d/8192 (%.1f%%), floats=%d/2097152 (%.1f%%)",
                         df1Batches, 100.0 * Double(df1Batches) / 8192.0, df1Floats, 100.0 * Double(df1Floats) / 2097152.0))

            let dioramaCtrl = DioramaController()
            dioramaCtrl.place(at: SIMD3<Float>(0, 0.8, -0.6), facingHead: SIMD3<Float>(0, 1.4, 0))
            dioramaCtrl.initializeFocusIfNeeded(from: dioramaSnap)
            let dioramaURL = outputDir.appendingPathComponent("09_diorama.png")
            try worldDebug.renderDioramaDebugPNG(
                snapshot: dioramaSnap,
                skyTilePaths: gameLoop.skyTilePaths,
                textureStore: gameLoop.textureStore,
                diorama: dioramaCtrl,
                to: dioramaURL
            )
            print("[capture] Saved \(dioramaURL.path) (s_d=\(String(format: "%.6f", dioramaCtrl.metersPerGameUnit)), focus=\(dioramaCtrl.focusGameWorld))")
            bridge.setDrawFar(enabled: false)

            // 5. Stage 3 (B6): Synthetic room (floor + 80 cm table) with Mario standing on table -> 08_room_debug.png
            func makeQuad(x0: Float, z0: Float, x1: Float, z1: Float, y: Float) -> ([SIMD3<Float>], [Int16]) {
                let v: [SIMD3<Float>] = [
                    SIMD3(x0, y, z0), SIMD3(x0, y, z1), SIMD3(x1, y, z1),
                    SIMD3(x0, y, z0), SIMD3(x1, y, z1), SIMD3(x1, y, z0)
                ]
                let i16 = v.flatMap { [Int16($0.x), Int16($0.y), Int16($0.z)] }
                return (v, i16)
            }
            func makeBoxLeg(cx: Float, cz: Float, half: Float, h: Float) -> [SIMD3<Float>] {
                let x0 = cx - half, x1 = cx + half, z0 = cz - half, z1 = cz + half
                return [
                    SIMD3(x0, 0, z1), SIMD3(x1, 0, z1), SIMD3(x1, h, z1), SIMD3(x0, 0, z1), SIMD3(x1, h, z1), SIMD3(x0, h, z1),
                    SIMD3(x1, 0, z0), SIMD3(x0, 0, z0), SIMD3(x0, h, z0), SIMD3(x1, 0, z0), SIMD3(x0, h, z0), SIMD3(x1, h, z0),
                    SIMD3(x0, 0, z0), SIMD3(x0, 0, z1), SIMD3(x0, h, z1), SIMD3(x0, 0, z0), SIMD3(x0, h, z1), SIMD3(x0, h, z0),
                    SIMD3(x1, 0, z1), SIMD3(x1, 0, z0), SIMD3(x1, h, z0), SIMD3(x1, 0, z1), SIMD3(x1, h, z0), SIMD3(x1, h, z1)
                ]
            }
            let (floorV, floorI) = makeQuad(x0: -3000, z0: -3000, x1: 3000, z1: 3000, y: 0)
            let (tableV, tableI) = makeQuad(x0: -600, z0: -450, x1: 600, z1: 450, y: 1600)
            let legV = makeBoxLeg(cx: -520, cz: -370, half: 40, h: 1600)
                + makeBoxLeg(cx: 520, cz: -370, half: 40, h: 1600)
                + makeBoxLeg(cx: -520, cz: 370, half: 40, h: 1600)
                + makeBoxLeg(cx: 520, cz: 370, half: 40, h: 1600)

            let surfCount = bridge.setRoomMesh(floorI + tableI)
            _ = bridge.carry(mode: 1, pos: marioPos + SIMD3(0, 120, 0))
            guard step(buttons: 0, sx: 0, sy: 0) else { return 1 }
            _ = bridge.carry(mode: 2, pos: SIMD3(0, 2000, 0))
            guard step(buttons: 0, sx: 0, sy: 0) else { return 1 }
            _ = bridge.carry(mode: 3, pos: SIMD3(0, 2000, 0))
            for _ in 0..<45 { guard step(buttons: 0, sx: 0, sy: 0) else { return 1 } }
            let roomSnap = gameLoop.captureSnapshot(timestamp: Double(tickIdx) / 30.0)
            let roomDebugURL = outputDir.appendingPathComponent("08_room_debug.png")
            try worldDebug.renderRoomDebugPNG(
                snapshot: roomSnap,
                skyTilePaths: gameLoop.skyTilePaths,
                textureStore: gameLoop.textureStore,
                floorVerts: floorV,
                tableVerts: tableV,
                tableLegVerts: legV,
                eye: SIMD3<Float>(850, 2100, 1150),
                target: SIMD3<Float>(0, 1680, 0),
                to: roomDebugURL
            )
            print("[capture] Saved \(roomDebugURL.path) (room_surfaces=\(surfCount), carry_mode=\(roomSnap.carryMode), mario_y=\(roomSnap.marioPosition.y))")

            print("[capture] Done (total ticks=\(tickIdx), err=\(bridge.error))")
            return 0
        } catch {
            fputs("ERROR: \(error)\n", stderr)
            return 1
        }
    }
}

final class MacAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let options: MacCLIOptions
    private var window: NSWindow?
    private var mtkView: GameMTKView?
    private var gameLoop: GameLoop?
    private var flatRenderer: SM64MetalRenderer?
    private var worldDebugRenderer: WorldDebugRenderer?
    private let inputManager = InputManager()
    private let audioOutput = AudioOutput()

    init(options: MacCLIOptions) {
        self.options = options
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let dataURL = URL(fileURLWithPath: options.dataPath)
            let saveDir = try SM64DataManager.defaultSaveDirectory()
            let savePath = try SM64DataManager.prepareData(baseZipURL: dataURL, saveDirectory: saveDir)

            let bridge = SM64Bridge()
            guard bridge.initialize(savePath: savePath), bridge.error == 0 else {
                fatalError("sm64unity_init failed (err=\(bridge.error))")
            }
            if options.worldDebug {
                bridge.setMRGeometry(enabled: true)
            }

            guard let device = MTLCreateSystemDefaultDevice() else {
                fatalError("No Metal device available")
            }

            let loop = GameLoop(bridge: bridge, input: inputManager, audio: audioOutput)
            self.gameLoop = loop

            let rect = NSRect(x: 0, y: 0, width: 1280, height: 720)
            let win = NSWindow(
                contentRect: rect,
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = options.worldDebug ? "Mario 64 MR (World Debug)" : "Mario 64 MR (macOS Host)"
            win.delegate = self
            win.center()

            let view = GameMTKView(frame: rect, device: device)
            view.inputManager = inputManager
            view.colorPixelFormat = .bgra8Unorm
            view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            view.preferredFramesPerSecond = NSScreen.main?.maximumFramesPerSecond ?? 60
            view.autoresizingMask = [.width, .height]

            if options.worldDebug {
                guard let wd = WorldDebugRenderer(device: device, gameLoop: loop, baseZipURL: dataURL) else {
                    fatalError("Failed to create WorldDebugRenderer")
                }
                wd.stereoSideBySide = options.stereo
                view.depthStencilPixelFormat = .depth32Float
                view.worldDebugRenderer = wd
                view.delegate = wd
                self.worldDebugRenderer = wd
            } else {
                guard let renderer = SM64MetalRenderer(device: device, gameLoop: loop) else {
                    fatalError("Failed to create SM64MetalRenderer")
                }
                view.delegate = renderer
                self.flatRenderer = renderer
            }

            win.contentView = view
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(view)
            self.window = win
            self.mtkView = view

            NSApp.activate(ignoringOtherApps: true)
            loop.start()
            NSLog("[mac] Started (saveDir=%@, worldDebug=%d, preferredFPS=%d)", savePath, options.worldDebug ? 1 : 0, view.preferredFramesPerSecond)

            if let seconds = options.autoExitSeconds {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                    guard let self, let loop = self.gameLoop else { return }
                    if let renderer = self.flatRenderer {
                        NSLog(
                            "[mac-summary] duration=%.1fs total_frames=%llu repeated=%llu skipped=%llu dropped_batches=%llu logic_ticks=%llu audio_underruns=%llu err=%d",
                            seconds,
                            renderer.totalRenderedFrames,
                            renderer.totalRepeatedSnapshots,
                            renderer.totalSkippedSnapshots,
                            renderer.totalDroppedBatches,
                            loop.totalTicks,
                            self.audioOutput.underrunCount,
                            loop.bridge.error
                        )
                    }
                    loop.stop()
                    NSApp.terminate(nil)
                }
            }
        } catch {
            NSLog("[mac] Launch failed: \(error)")
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        gameLoop?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
enum MacHostMain {
    static func main() {
        let opts = MacCLIOptions.parse(CommandLine.arguments)
        if opts.verifyPartA {
            let code = PartAVerifier.run(dataURL: URL(fileURLWithPath: opts.dataPath))
            exit(code)
        }
        if opts.verifyCarryHost {
            let code = CarryHostVerifier.run(baseZipURL: URL(fileURLWithPath: opts.dataPath))
            exit(code)
        }
        if opts.verifyOptions {
            let code = OptionsVerifier.run(baseZipURL: URL(fileURLWithPath: opts.dataPath))
            exit(code)
        }
        if opts.verifyImport {
            let code = ImportVerifier.run(baseZipURL: URL(fileURLWithPath: opts.dataPath))
            exit(code)
        }
        if opts.verifyParkour { exit(ParkourVerifier.run(dataURL: URL(fileURLWithPath: opts.dataPath))) }
        if opts.verifyGamepad { exit(GamepadVerifier.run()) }
        if opts.verifyCartridge {
            exit(CartridgeVerifier.run(dataURL: URL(fileURLWithPath: opts.dataPath)))
        }
        if opts.verifyTitleDepth {
            exit(TitleDepthVerifier.run(dataURL: URL(fileURLWithPath: opts.dataPath)))
        }
        if opts.verifyLifecycle {
            let code = LifecycleVerifier.run()
            exit(code)
        }
        if let captureDir = opts.headlessCaptureDir {
            let code = HeadlessCaptureRunner.run(
                dataURL: URL(fileURLWithPath: opts.dataPath),
                outputDir: URL(fileURLWithPath: captureDir)
            )
            exit(code)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = MacAppDelegate(options: opts)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
