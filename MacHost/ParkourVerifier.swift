import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

/// `--verify-parkour`: editing, run rules and the automatic course (pure logic), then the pieces as collision in
/// the real game (Mario stands on, climbs and bounces off them), and a picture in build/captures/.
enum ParkourVerifier {
    static var modelFolder: URL?
    struct Seeded: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s ^ (s >> 29) }
    }

    static func quad(_ x0: Float, _ z0: Float, _ x1: Float, _ z1: Float, y: Float) -> [SIMD3<Float>] {
        let a = SIMD3(x0, y, z0), b = SIMD3(x0, y, z1), c = SIMD3(x1, y, z1), d = SIMD3(x1, y, z0)
        return [a, b, c, a, c, d]
    }

    static func run(dataURL: URL) -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print("  [\(ok ? "PASS" : "FAIL")] \(msg)"); if !ok { failures += 1 } }
        let floor = quad(-2.5, -2.5, 2.5, 2.5, y: 0), sofa = quad(0.6, -1.6, 1.6, -0.8, y: 0.42)
        let room = floor + sofa
        var head = matrix_identity_float4x4
        head.columns.3 = SIMD4(0, 1.3, 0, 1)

        print("Mesh winding")
        for k in ParkourKind.allCases where k != .crystal {
            let m = ParkourMesh.mesh(k)
            var volume: Float = 0
            for i in stride(from: 0, to: m.count, by: 3) { volume += simd_dot(m[i].position, simd_cross(m[i + 1].position, m[i + 2].position)) / 6 }
            check(volume > 0, "\(k): faces point outward (volume \(String(format: "%.0f", volume * 1e6)) cm3)")
        }

        print("Editing")
        do {
            let c = ParkourController()
            var t = 0.0
            func step(_ p: SIMD3<Float>, _ on: Bool, yaw: Float = 0, mario: SIMD3<Float>? = nil) -> (events: [ParkourEvent], usesLeft: Bool, usesRight: Bool) {
                t += 1.0 / 90
                return c.step(left: ParkourHand(), right: ParkourHand(isPinching: on, position: p, yaw: yaw), mario: nil, marioCenter: mario, room: { room }, now: t)
            }
            func drag(from a: SIMD3<Float>, to b: SIMD3<Float>, yaw: Float = 0) {
                _ = step(a, false); _ = step(a, true); for _ in 0..<60 { _ = step(b, true, yaw: yaw) }; _ = step(b, false, yaw: yaw)
            }
            func trayPoint(_ k: ParkourKind) -> SIMD3<Float> { let m = c.trayItemTransform(k).columns.3; return SIMD3(m.x, m.y + 0.02, m.z) }
            check(!step(SIMD3(0, 0.98, -0.48), true).usesRight, "not building: pinches are left alone")
            c.setBuilding(true, headPose: head)
            _ = step(.zero, false)
            _ = step(trayPoint(.block), true)
            let r = step(SIMD3(0, 0.2, -1), true)
            check(r.usesRight && !r.usesLeft && c.pieces.count == 1, "pinching the tray takes a piece; only that hand is used")
            check(c.takeSolidTriangles().isEmpty, "a piece in the hand is not solid")
            _ = step(SIMD3(0, 0.2, -1), false)
            check(abs(c.pieces[0].position.y) < 1e-4 && c.solidsChanged && c.takeSolidTriangles().count == 36, "let go near the floor: settles on it and becomes solid")
            drag(from: trayPoint(.block), to: SIMD3(0.35, 0.15, -1))
            drag(from: trayPoint(.bridge), to: SIMD3(0.175, 0.22, -1), yaw: .pi / 2)
            check(abs(c.pieces[2].position.y - ParkourKind.block.size.y) < 1e-3, "a bridge turned across two blocks rests on both (y=\(c.pieces[2].position.y))")
            drag(from: trayPoint(.block), to: SIMD3(1.1, 0.6, -1.2))
            check(abs(c.pieces[3].position.y - 0.42) < 1e-3, "settles on the sofa")
            drag(from: trayPoint(.block), to: SIMD3(-1, 0.8, -1))
            check(c.pieces[4].position.y > 0.7, "let go high up: floats there")
            drag(from: c.pieces[4].position + SIMD3(0, 0.03, 0), to: trayPoint(.ramp))
            check(c.pieces.count == 4, "dropping a piece on the tray removes it")
            let onBlock = c.pieces[0].position + SIMD3(0, 0.08, 0)
            _ = step(onBlock, false)
            check(!step(onBlock, true, mario: onBlock).usesRight, "Mario standing on a piece: the pinch is for Mario")
            _ = step(onBlock, false)
            drag(from: trayPoint(.start), to: SIMD3(-0.5, 0.1, -1)); drag(from: trayPoint(.start), to: SIMD3(-0.8, 0.1, -1))
            check(c.pieces.filter { $0.kind == .start }.count == 1, "a second start replaces the first")
        }

        print("Hidden hand and flags")
        do {
            let c = ParkourController()
            var t = 0.0
            func step(_ p: SIMD3<Float>, _ on: Bool, tracked: Bool = true, yaw: Float? = 0, room r: [SIMD3<Float>]? = nil) {
                t += 1.0 / 90
                _ = c.step(left: ParkourHand(), right: ParkourHand(isPinching: on, position: p, yaw: yaw, isTracked: tracked), mario: nil, marioCenter: nil, room: { r ?? room }, floorY: 0, now: t)
            }
            func take(_ k: ParkourKind) {
                let m = c.trayItemTransform(k).columns.3, p = SIMD3(m.x, m.y + 0.02, m.z)
                step(p, false); step(p, true)
            }
            c.setBuilding(true, headPose: head)
            take(.start); for _ in 0..<60 { step(SIMD3(-0.5, 0.75, -1), true) }
            check(c.landing.map { abs($0.columns.3.y) < 1e-3 } == true, "held flag shows where it lands on the floor")
            step(SIMD3(-0.5, 0.75, -1), false)
            check(abs(c.pieces[0].position.y) < 1e-3, "flag let go 65 cm up drops to the floor")
            take(.start); for _ in 0..<60 { step(SIMD3(-1, 0.6, -1), true) }; step(SIMD3(-1, 0.6, -1), false, room: [])
            check(abs(c.pieces[0].position.y) < 1e-3, "flag over an unscanned hole uses the floor height")
            take(.block); for _ in 0..<60 { step(SIMD3(0, 0.7, -1), true) }
            for _ in 0..<20 { step(.zero, false, tracked: false) }
            check(c.heldID != nil, "hand lost for 0.2 s: still held")
            step(SIMD3(0.1, 0.12, -1), false)
            check(c.heldID == nil && abs(c.pieces[1].position.y) < 1e-3 && abs(c.pieces[1].position.x - 0.1) < 0.02, "seen again low down and open: lands there, not where it was last seen")
            take(.block); for _ in 0..<60 { step(SIMD3(0.5, 0.7, -0.6), true) }
            for _ in 0..<60 { step(.zero, false, tracked: false) }
            check(c.heldID == nil, "hand lost for longer: let go")
            take(.block); let y0 = c.pieces.last!.yaw
            for i in 0..<60 { step(SIMD3(-0.5, 0.5, -0.5), true, yaw: i < 5 ? 0 : nil) }
            for _ in 0..<5 { step(SIMD3(-0.5, 0.5, -0.5), true, yaw: 2) }
            check(abs(c.pieces.last!.yaw - y0) < 1e-4, "heading lost while reaching down: the piece does not spin")
            do {
                let f = ParkourController(), eye = SIMD3<Float>(0, 1.2, 0)
                f.setBuilding(true, headPose: head); f.add(.bouncePad, at: SIMD3(0.5, 0, -0.5))
                let aim = eye + simd_normalize(SIMD3(0.5, 0.01, -0.5) - eye) * 0.6
                var u = 0.0
                func s(_ on: Bool, mario: SIMD3<Float>? = nil, at p: SIMD3<Float>) { u += 1.0 / 90; _ = f.step(left: .init(), right: .init(isPinching: on, position: p), mario: nil, marioCenter: mario, room: { room }, head: eye, now: u) }
                s(false, at: aim); s(true, at: aim + SIMD3(0.2, 0, 0.2))
                check(f.heldID == nil, "pinch beside a far piece does nothing")
                s(false, at: aim); s(true, mario: SIMD3(0.5, 0.08, -0.5), at: aim)
                check(f.heldID == nil, "Mario on the far piece: the pinch is for Mario")
                s(false, at: aim); s(true, at: aim); for _ in 0..<60 { s(true, at: aim) }
                check(f.heldID != nil && simd_distance(f.pieces[0].position, aim) < 0.03, "piece on the floor, pinched from above in line with it: flies into the hand")
            }
            let big = (0..<4000).flatMap { i -> [SIMD3<Float>] in let x = Float(i % 60) * 0.08 - 2.4, z = Float(i / 60) * 0.07 - 2.4; return quad(x, z, x + 0.08, z + 0.07, y: 0) }
            let t0 = Date(); for _ in 0..<50 { step(SIMD3(-0.5, 0.5, -0.5), true, room: big) }
            print(String(format: "  landing preview, 8000 triangles: %.2f ms per frame (this build)", Date().timeIntervalSince(t0) * 20))
        }

        print("Run")
        do {
            let c = ParkourController()
            c.add(.start, at: SIMD3(0, 0, 0)); c.add(.crystal, at: SIMD3(0.5, 0, 0)); c.add(.finish, at: SIMD3(1, 0, 0))
            var t = 0.0, log: [ParkourEvent] = []
            func go(_ x: Float, _ z: Float = 0, present: Bool = true) {
                t += 0.1
                log += c.step(left: .init(), right: .init(), mario: present ? ParkourMario(feet: SIMD3(x, 0, z), isFalling: true) : nil, marioCenter: nil, room: { room }, now: t).events
            }
            go(0); go(0.2); go(0.4, 0.4); go(1); go(0.5); go(1)
            check(log.count == 4 && log[0] == .runStarted && log[1] == .crystalsMissing(1) && log[2] == .collected(1, of: 1), "start, finish refused without the crystal, crystal")
            if case .finished(let s, true)? = log.last { check(abs(s - 0.4) < 1e-6, "finished in 0.4 s, first best") } else { check(false, "finished") }
            log = []; go(0); go(0.5); go(0.7); go(0.8); go(0.9, 0.5); go(0.9, 0.5); go(1)
            if case .finished(_, let best)? = log.last { check(!best && abs((c.bestTime ?? 0) - 0.4) < 1e-6, "slower second run keeps the best time") } else { check(false, "second run") }
            log = []; go(0); go(0.2); go(0.5); go(0); go(0.3)
            check(log == [.runStarted, .collected(1, of: 1)], "running back across the start keeps the run and its crystals")
            log = []; for _ in 0..<13 { go(0) }; go(0.3)
            check(log == [.runStarted] && c.collectedCount == 0, "standing on the start for a second starts over")
            go(0, present: false)
            log = []; go(0); go(0.3); go(0, present: false)
            check(log == [.runStarted, .runCancelled], "picking Mario up cancels the run")
        }

        print("Bricks")
        do {
            let c = ParkourController()
            var t = 0.0
            func put() { c.clear(); c.add(.block, at: SIMD3(0, 0.3, 0)); _ = c.takeSolidTriangles() }
            func m(_ p: SIMD3<Float>, up: Bool = false, air: Bool = false, b: Bool = false, z: Bool = false) -> [ParkourEvent] {
                t += 1.0 / 90
                var x = ParkourMario(feet: p, isFalling: !up)
                x.isInAir = air || up; x.attack = b; x.crouch = z; x.facing = SIMD3(1, 0, 0)
                return c.step(left: .init(), right: .init(), mario: x, marioCenter: nil, room: { room }, now: t).events
            }
            let h = ParkourKind.block.size
            put(); _ = m(.zero)
            check(m(SIMD3(0.01, 0.17, 0), up: true) == [.brickBroken] && c.solidsChanged && c.takeSolidTriangles().isEmpty && c.debris.count == 1, "hit from below by his head: breaks and is no longer solid")
            put(); check(m(SIMD3(0.2, 0.17, 0), up: true).isEmpty && { t += 0.2; return m(SIMD3(0, 0.17, 0), air: true).isEmpty }(), "jumping beside it or falling below it: stays")
            put(); check(m(SIMD3(0, 0.3 + h.y, 0)).isEmpty && m(SIMD3(0, 0.3 + h.y, 0), z: true).isEmpty, "standing or crouching on it: stays")
            put(); _ = m(SIMD3(0, 0.6, 0), air: true); _ = m(SIMD3(0, 0.55, 0), air: true, z: true)
            check(m(SIMD3(0, 0.3 + h.y, 0)) == [.brickBroken], "ground pound breaks it")
            put(); let side = SIMD3<Float>(-h.x / 2 - 0.06, 0.28, 0); _ = m(side)
            check(m(side, b: true) == [.brickBroken], "punch breaks it")
            c.setBuilding(true, headPose: head)
            check(c.solidsChanged && !c.takeSolidTriangles().isEmpty, "building again: the brick is back")
        }

        print("Pipes")
        do {
            let c = ParkourController()
            c.add(.pipe, at: SIMD3(0, 0, 0))
            let up = SIMD3<Float>(0, ParkourKind.pipe.size.y, 0), far = SIMD3<Float>(1, 0, 0)
            var t = 0.0, log: [ParkourEvent] = []
            func stand(_ p: SIMD3<Float>, _ seconds: Double) {
                for _ in 0..<Int(seconds * 90) { t += 1.0 / 90; log += c.step(left: .init(), right: .init(), mario: ParkourMario(feet: p, isFalling: true), marioCenter: nil, room: { room }, now: t).events }
            }
            stand(up, 2); check(log.isEmpty, "a single pipe is just something to stand on")
            c.add(.pipe, at: far)
            stand(.zero, 0.1); stand(up, 0.6)
            check(log == [.pipeEntered] && c.isTravelling && c.marioDrawTransform(feet: up, now: t) != nil, "standing on one of two: he sinks in")
            stand(up, 0.3)
            check(log == [.pipeEntered, .pipeTravel(far + up)] && c.marioDrawTransform(feet: up, now: t)?.columns.0.x == 0, "then travels to the other, out of sight meanwhile")
            stand(far + up, 0.6); check(!c.isTravelling && c.marioDrawTransform(feet: far + up, now: t) == nil, "comes out")
            log = []; stand(far + up, 2); check(log.isEmpty, "does not go straight back")
            stand(far + SIMD3(0.3, 0, 0), 0.1); stand(far + up, 0.9); check(log == [.pipeEntered, .pipeTravel(up)], "after stepping off it works again")
        }

        print("Guide")
        do {
            let c = ParkourController()
            c.add(.start, at: .zero); c.add(.finish, at: SIMD3(2, 0, 0)); c.add(.crystal, at: SIMD3(0.6, 0, 0)); c.add(.crystal, at: SIMD3(1.4, 0, 0))
            var t = 0.0
            func at(_ x: Float) -> Float? {
                t += 0.1
                let f = SIMD3<Float>(x, 0, 0)
                _ = c.step(left: .init(), right: .init(), mario: ParkourMario(feet: f, isFalling: true), marioCenter: nil, room: { room }, now: t)
                return c.nextTarget(from: f)?.position.x
            }
            check(at(-0.5) == 0, "before a run: points at the start")
            check(at(0) == 0.6 && at(0.2) == 0.6, "on the start and after it: nearest crystal")
            check(at(0.6) == 1.4, "collected: the next crystal")
            check(at(1.4) == 2, "all collected: the finish")
            let d = ParkourController.arrowTransform(feet: .zero, to: c.pieces[1]).columns.2
            check(-d.x > 0.9, "the arrow's tip faces the target")
            c.setBuilding(true, headPose: head)
            check(c.nextTarget(from: .zero) == nil, "no arrow while building")
        }

        print("Levels")
        do {
            let bag = quad(0.2, -1.2, 0.6, -0.8, y: 0.35)      // an obstacle on the floor
            let map = FloorMap(walkable: floor + bag, around: SIMD3(0, 1.3, 0), floorY: nil)!
            check(abs(map.floorY) < 0.03, "floor height found (\(map.floorY))")
            check(map.fit(SIMD2(0.5, 0.5), centre: SIMD2(0.4, -1), yaw: 0) < 0.7 && map.fit(SIMD2(0.5, 0.5), centre: SIMD2(-1, -1), yaw: 0.5) == 1, "a bag blocks the floor under it")
            let t0 = Date()
            let spots = ParkourLevel.all.map { map.place($0)! }
            check(spots.allSatisfy(\.fits), String(format: "all five find free floor beside it (%.0f ms each in this build)", Date().timeIntervalSince(t0) * 200))
            let narrow = FloorMap(walkable: quad(-0.4, -2.5, 0.4, 0, y: 0), around: SIMD3(0, 1.3, 0), floorY: 0)!.place(ParkourLevel.all[4])
            check(narrow?.fits != true, "a corridor is too narrow for the largest one")
            // A wall across the scanned floor: the plane goes on behind it, so only its side shows it is there.
            let wall = [SIMD3<Float>(-2.5, 0, -0.9), SIMD3(2.5, 0, -0.9), SIMD3(2.5, 2, -0.9), SIMD3(-2.5, 0, -0.9), SIMD3(2.5, 2, -0.9), SIMD3(-2.5, 2, -0.9)]
            let small = (0..<50).flatMap { i -> [SIMD3<Float>] in let x = Float(i) * 0.1 - 2.5; return wall.map { SIMD3($0.x < 0 ? x : x + 0.1, $0.y / 2, $0.z) } }
            let walled = FloorMap(walkable: floor, sides: small, around: SIMD3(0, 1.3, 0.5), floorY: 0)!
            let across = ParkourLevel.all.map { l -> Bool in
                let f = walled.place(l)!, r = ParkourLevel.pose(SIMD3(f.centre.x, 0, f.centre.y), f.yaw)
                let z = l.items.map { (r * SIMD4($0.position, 1)).z }
                return f.fits && (z.min()! > -0.9 || z.max()! < -0.9)
            }
            check(across.allSatisfy { $0 }, "levels do not go through a wall")
            for l in ParkourLevel.all {
                let inside = l.items.allSatisfy { i in
                    let y = i.yaw * .pi / 180, s = i.kind.size, w = abs(cos(y)) * s.x + abs(sin(y)) * s.z, d = abs(sin(y)) * s.x + abs(cos(y)) * s.z
                    return abs(i.position.x) + w / 2 <= l.size.x / 2 + 0.005 && abs(i.position.z) + d / 2 <= l.size.y / 2 + 0.005
                }
                check(inside && l.items.count <= ParkourController.maxPieces, "\(l.id) \(l.name): \(l.items.count) pieces inside its outline")
            }
            let c = ParkourController(), l = ParkourLevel.all[0]
            c.load(l, at: SIMD3(0, 0, -1), yaw: 0, best: 9)
            _ = c.step(left: .init(), right: .init(), mario: ParkourMario(feet: c.startPosition!, isFalling: true), marioCenter: nil, room: { room }, now: 0)
            c.load(l, at: SIMD3(1, 0, -1), yaw: 0, best: 9)
            check(c.step(left: .init(), right: .init(), mario: ParkourMario(feet: SIMD3(-0.76, 0, -1), isFalling: true), marioCenter: nil, room: { room }, now: 0).events.isEmpty && c.isMovingLevel,
                  "changing levels while standing on a start is not a run")
            c.load(l, at: SIMD3(0, 0, -1), yaw: 0, best: 9)
            check(c.isMovingLevel && c.bestTime == 9 && c.pieces.count == l.items.count && c.usesLevelScale, "loaded: can be moved, old best time kept")
            var t = 0.0, ev: [ParkourEvent] = []
            func hand(_ p: SIMD3<Float>, _ on: Bool) -> Bool {
                t += 1.0 / 90
                let r = c.step(left: .init(), right: .init(isPinching: on, position: p), mario: nil, marioCenter: nil, room: { room }, head: SIMD3(0, 1.3, 0.2), now: t)
                ev += r.events
                return r.usesRight
            }
            let grab = c.startPosition! + SIMD3(0, 0.05, 0), before = c.pieces
            _ = hand(grab, false)
            check(hand(grab, true) && c.takeSolidTriangles().isEmpty, "pinching a piece takes the whole level")
            for _ in 0..<60 { _ = hand(grab + SIMD3(0.3, 0.2, 0.1), true) }
            _ = hand(grab + SIMD3(0.3, 0.2, 0.1), false)
            check(ev == [.levelPlaced] && zip(before, c.pieces).allSatisfy { simd_distance($0.position + SIMD3(0.3, 0, 0.1), $1.position) < 1e-3 } && !c.takeSolidTriangles().isEmpty,
                  "all pieces move together and stay on the floor")
            for x in [Float(0), 0.3] { t += 0.1; _ = c.step(left: .init(), right: .init(), mario: ParkourMario(feet: c.startPosition! + SIMD3(0, 0, x), isFalling: true), marioCenter: nil, room: { room }, now: t) }
            check(!c.isMovingLevel && !hand(c.startPosition!, false) && !hand(c.startPosition!, true), "once the run starts, pinches no longer move it")
            _ = hand(c.startPosition!, false)
            c.restart()
            check(c.runStart == nil && c.collectedCount == 0 && c.isMovingLevel && c.bestTime == 9 && hand(c.startPosition!, true), "restart: no run, best time kept, can be moved again")
        }

        failures += game(dataURL: dataURL, room: room)
        print("[parkour] Result: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
        return failures == 0 ? 0 : 1
    }

    /// `--check-parkour-models <folder>`: loads the replacement models like the app does and draws them.
    /// `--expect-test-set` also checks the files from tools/make_test_models.py.
    static func checkModels(folder: URL, expectTestSet: Bool, dataURL: URL? = nil) -> Int32 {
        modelFolder = folder
        guard let dev = MTLCreateSystemDefaultDevice(), let r = ParkourRenderer(device: dev, modelFolder: folder) else { print("no Metal device"); return 1 }
        let present = ParkourKind.allCases.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent(ParkourModels.names[$0]! + ".glb").path) }
        for k in ParkourKind.allCases {
            let s = k.size * 100
            print(String(format: "  %@.glb: %@ (%.1f x %.1f x %.1f cm)", ParkourModels.names[k]!,
                         r.modelKinds.contains(k) ? "used" : present.contains(k) ? "NOT USED, see the message above" : "no file, built-in shape", s.x, s.y, s.z))
        }
        let c = ParkourController()
        for (i, k) in ParkourKind.allCases.enumerated() { c.add(k, at: SIMD3(Float(i % 4) * 0.32 - 0.48, 0, i < 4 ? -0.75 : -0.35), yaw: 0.4) }
        var h = matrix_identity_float4x4
        h.columns.3 = SIMD4(0, 1.2, -0.05, 1)
        c.setBuilding(true, headPose: h)
        picture(c, name: "16_models", renderer: r)
        if let dataURL, game(dataURL: dataURL, room: quad(-2.5, -2.5, 2.5, 2.5, y: 0)) > 0 { return 1 }
        guard expectTestSet else { return r.modelKinds.count == present.count ? 0 : 1 }
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print("  [\(ok ? "PASS" : "FAIL")] \(msg)"); if !ok { failures += 1 } }
        check(r.modelKinds == [.block, .pipe, .crystal, .finish], "good files used, compressed and broken ones refused")
        check(simd_distance(ParkourKind.block.size, SIMD3(0.10, 0.10, 0.10)) < 1e-4, "a model in centimetres is scaled")
        check(abs(ParkourKind.pipe.size.y - 0.10) < 1e-4, "collision takes the model's height")
        check(abs(ParkourKind.crystal.size.y - (0.085 + 0.05)) < 1e-3, "a coin stood up by its node floats at collecting height")
        print("[parkour-models] Result: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
        return failures == 0 ? 0 : 1
    }

    private static func game(dataURL: URL, room: [SIMD3<Float>]) -> Int {
        print("In the game")
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print("  [\(ok ? "PASS" : "FAIL")] \(msg)"); if !ok { failures += 1 } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mario64mr-parkour-\(ProcessInfo.processInfo.processIdentifier)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bridge = SM64Bridge()
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              let save = try? SM64DataManager.prepareData(baseZipURL: dataURL, saveDirectory: dir),
              bridge.initialize(savePath: save), bridge.error == 0 else { check(false, "game start"); return failures }
        bridge.setMRGeometry(enabled: true)
        let loop = GameLoop(bridge: bridge, input: InputManager(), audio: nil)
        func tick(_ b: UInt16 = 0, _ x: Int8 = 0, _ y: Int8 = 0) {
            loop.drainAndApplyCommands()
            bridge.setAudioBuffered(frames: 1100)
            _ = bridge.tick(buttons: b, stickX: x, stickY: y)
            _ = bridge.renderCurrent()
        }
        for _ in 0..<800 where bridge.stage < 1 { tick() }
        for g in 0..<800 where bridge.stage < 2 { tick(g >= 15 && g % 20 < 2 ? N64Button.start.rawValue : 0) }
        for g in 0..<1500 where bridge.stage < 3 { bridge.setCursor(enabled: true, x: 62, y: 77); tick(g >= 15 && g % 20 < 2 ? N64Button.a.rawValue : 0) }
        bridge.setCursor(enabled: false, x: 0, y: 0)
        for g in 0..<2000 where bridge.readMarioState().status != 2 { tick(g % 30 < 2 ? N64Button.a.rawValue : 0) }

        var space = RoomCoordinateSpace()
        space.initialize(fromInitialWindow: matrix_identity_float4x4, floorY: 0, metersPerGameUnit: 0.0009)
        let course = ParkourController()
        course.add(.block, at: SIMD3(0, 0, -1))
        course.add(.ramp, at: SIMD3(-0.6, 0, -1))              // rises toward -Z
        let blockTop = ParkourKind.block.size.y, rampTop = ParkourKind.ramp.size.y      // loaded models change them
        course.add(.block, at: SIMD3(-0.6, 0, -1 - (ParkourKind.ramp.size.z + ParkourKind.block.size.z) / 2))
        course.add(.bouncePad, at: SIMD3(0.9, 0, 0.5), launchHeight: 0.6)
        course.add(.bridge, at: SIMD3(0, blockTop, -1.06 - ParkourKind.bridge.size.z / 2)); course.add(.crystal, at: SIMD3(-0.3, 0, -0.7))
        course.add(.start, at: SIMD3(-1, 0, -0.6)); course.add(.finish, at: SIMD3(0.5, 0, -0.7))
        let pipeA = SIMD3<Float>(-1.5, 0, 0.8), pipeB = SIMD3<Float>(1.6, 0, 1.4), brick = SIMD3<Float>(0, 0.24, 1.6)
        course.add(.pipe, at: pipeA); course.add(.pipe, at: pipeB); course.add(.block, at: brick)
        func submit() {
        let tris = (course.takeSolidTriangles() + room).flatMap { p -> [Int16] in
            let u = space.hostToRoomUnits(p); return [Int16(u.x.rounded()), Int16(u.y.rounded()), Int16(u.z.rounded())]
        }
        loop.enqueueRoomMesh(tris)
        }
        submit(); tick()
        func feet() -> SIMD3<Float> { let s = bridge.readMarioState().state; return space.roomUnitsToHost(SIMD3(s[0], s[1], s[2])) }
        func drop(_ p: SIMD3<Float>) {
            let u = space.hostToRoomUnits(p)
            _ = bridge.carry(mode: 2, pos: u); tick()
            _ = bridge.carry(mode: 3, pos: u)
            for _ in 0..<40 { tick() }
        }
        func jumpTick(toward dir: SIMD3<Float>) { walk(toward: dir, ticks: 1, buttons: N64Button.a.rawValue) }
        func walk(toward dir: SIMD3<Float>, ticks: Int, buttons: UInt16 = 0, speed: Float = 60) {
            for _ in 0..<ticks {
                var pose = matrix_identity_float4x4
                let z = -simd_normalize(dir)
                pose.columns.0 = SIMD4(simd_normalize(simd_cross(SIMD3(0, 1, 0), z)), 0); pose.columns.2 = SIMD4(z, 0)
                let snap = loop.captureSnapshot(timestamp: 0)
                guard let m = RoomStickMapping.matrix(gameView: SM64WorldMath.matrixFromBridge(snap.camera), roomFromHost: space.roomMetersFromHost, headPose: pose) else { return }
                let (x, y) = RoomStickMapping.apply(m, stickX: 0, stickY: Int8(speed))
                tick(buttons, x, y)
            }
        }
        drop(SIMD3(0, 0.25, -0.98))
        check(bridge.carryMode == 3 && abs(feet().y - blockTop) < 0.004, String(format: "stands on a block (%.3f m)", feet().y))
        drop(SIMD3(-0.6, 0.15, -0.75))
        let y0 = feet().y
        var top: Float = 0
        for _ in 0..<45 { walk(toward: SIMD3(0, 0, -1), ticks: 1); top = max(top, feet().y) }
        check(y0 < 0.005 && top > rampTop - 0.01 && bridge.carryMode == 3, String(format: "runs up the ramp from the floor (%.3f -> %.3f m)", y0, top))
        drop(SIMD3(0, 0.12, -0.7))
        for _ in 0..<40 { walk(toward: SIMD3(0, 0, -1), ticks: 1) }
        check(feet().z > -1.0 || feet().y > 0.05, String(format: "a block's side stops him (z=%.2f, y=%.2f)", feet().z, feet().y))

        drop(SIMD3(0, 0.25, -1.3))
        check(abs(feet().y - blockTop - ParkourKind.bridge.size.y) < 0.004, String(format: "stands on the bridge (%.3f m)", feet().y))
        // Pipes and bricks with the rules running, as in the app.
        var now = 100.0, seen: [ParkourEvent] = []
        func ruled(_ buttons: UInt16 = 0, toward dir: SIMD3<Float>? = nil, speed: Float = 60) {
            if let dir, !course.isTravelling { walk(toward: dir, ticks: 1, buttons: buttons, speed: speed) } else { tick(course.isTravelling ? 0 : buttons) }
            now += 1.0 / 30
            let s = bridge.readMarioState().state
            var m = ParkourMario(feet: feet(), isFalling: s[4] <= 0)
            m.isInAir = abs(s[4]) > 0.5; m.height = 160 * space.metersPerGameUnit
            m.attack = buttons & N64Button.b.rawValue != 0; m.crouch = buttons & N64Button.z.rawValue != 0
            for e in course.step(left: .init(), right: .init(), mario: m, marioCenter: nil, room: { room }, now: now).events {
                seen.append(e)
                if case .bounce(let h) = e, speed != 0 { loop.launchMarioInRoom(heightUnits: h / space.metersPerGameUnit) }
                if case .pipeTravel(let to) = e { loop.moveMarioInRoom(to: space.hostToRoomUnits(to + SIMD3(0, 0.003, 0))) }
            }
            if course.solidsChanged { submit() }
        }
        let shots = RoomShots(dataURL: dataURL, loop: loop, space: space, course: course)
        /// How far he goes on after the stick is let go (metres).
        func slide(_ what: String, limit: Float, _ before: () -> Void) {
            drop(SIMD3(-1.9, 0.05, 2.0))
            before()
            let from = feet()
            for _ in 0..<45 { ruled() }
            let d = simd_distance(SIMD2(from.x, from.z), SIMD2(feet().x, feet().z))
            check(d < limit, String(format: "%@: slides %.1f cm after letting go", what, d * 100))
        }
        func stops() {
            let old = space.metersPerGameUnit
            space.metersPerGameUnit = ParkourLevel.metersPerGameUnit; submit(); tick()
            defer { space.metersPerGameUnit = old; submit(); tick() }
            let ahead = SIMD3<Float>(1, 0, 0)
            slide("short tap of the stick", limit: 0.03) { for _ in 0..<4 { ruled(toward: ahead, speed: 60) } }
            slide("walking", limit: 0.035) { for _ in 0..<20 { ruled(toward: ahead, speed: 45) } }
            slide("running", limit: 0.08) { for _ in 0..<40 { ruled(toward: ahead, speed: 80) } }
            slide("landing from a jump", limit: 0.05) {
                for i in 0..<60 {
                    ruled(i > 3 && i < 9 ? N64Button.a.rawValue : 0, toward: ahead, speed: 45)
                    if i > 12 && bridge.readMarioState().state[4] == 0 { break }
                }
            }
        }

        /// Plays every level with the stick and buttons only.
        func playLevels() {
            print("Levels in the game")
            let oldScale = space.metersPerGameUnit
            space.metersPerGameUnit = ParkourLevel.metersPerGameUnit
            defer { space.metersPerGameUnit = oldScale; course.clear(); submit(); tick() }
            enum Move { case go(Float, Float), jump(Float, Float, after: Float), hop, pipe(Float, Float), land(Float, Float) }
            let routes: [Int: [Move]] = [
                1: [.go(-0.62, 0), .go(-0.24, 0), .go(0.06, 0), .go(0.28, 0), .go(0.52, 0.17), .go(0.52, -0.17), .go(0.70, -0.02)],
                2: [.go(-0.20, 0.28), .go(-0.35, -0.10), .hop, .go(-0.15, -0.10), .hop, .go(0.05, -0.10), .hop, .go(0.25, -0.10), .hop, .go(0.45, 0.25), .go(0.66, -0.15)],
                3: [.go(-0.45, 0.36), .jump(-0.28, 0.36, after: 0.02), .pipe(-0.68, -0.45), .go(-0.48, -0.37), .go(-0.36, -0.50), .go(-0.52, -0.45), .jump(-0.68, -0.45, after: 0.01),
                    .pipe(0.68, -0.45), .go(0.48, -0.37), .go(0.36, -0.50), .go(0.52, -0.45), .jump(0.68, -0.45, after: 0.01), .pipe(0.14, 0.12), .go(-0.13, -0.04), .go(0.32, 0.38), .go(0.58, 0.46)],
                4: [.go(-0.74, 0.42), .go(-0.38, 0.42), .go(0.05, 0.42), .go(0.06, 0.13), .go(0.06, -0.11), .go(0.36, -0.12), .go(0.66, -0.12), .jump(0.66, 0.18, after: 0.03), .go(0.50, 0.45), .go(0.74, 0.46)],
                5: [.go(-0.74, 0.50), .go(-0.38, 0.50), .jump(-0.08, 0.50, after: 0.03), .go(0.30, 0.50), .land(0.52, 0.45), .go(0.50, 0.40), .go(0.71, 0.41), .go(0.70, 0.25),
                    .jump(0.70, 0.10, after: 0.01), .pipe(-0.75, -0.15),
                    .go(-0.58, -0.35), .go(-0.40, -0.45), .hop, .go(-0.20, -0.45), .hop, .go(0.00, -0.45), .hop, .go(0.35, -0.45), .go(0.66, -0.58)],
            ]
            for l in ParkourLevel.all {
                course.load(l, at: .zero, yaw: 0, best: nil)
                submit(); tick()
                drop(course.startPosition! + SIMD3(0, 0.03, 0))
                seen = []
                var lost: String?
                func steer(_ x: Float, _ z: Float, _ buttons: UInt16 = 0, slow: Bool = true) -> Float {
                    let d = SIMD3(x - feet().x, 0, z - feet().z), n = simd_length(d)
                    ruled(buttons, toward: n > 0.004 ? d : nil, speed: slow ? min(50, 18 + n * 260) : 60)
                    return n
                }
                func settle(_ n: Int) { for _ in 0..<n { ruled() } }
                for (i, move) in (routes[l.id] ?? []).enumerated() where lost == nil {
                    switch move {
                    case .go(let x, let z):
                        var n: Float = 1, k = 0
                        while n > 0.025 && k < 150 { n = steer(x, z); k += 1 }
                        settle(4)
                        if n > 0.03 { lost = "step \(i): stuck at \(feet()) on the way to \(x), \(z)" }
                    case .jump(let x, let z, let after):
                        let from = feet()
                        var held = 0, k = 0, n: Float = 1
                        while k < 70 {
                            let press = simd_distance(from, feet()) > after && held < 7
                            if press { held += 1 }
                            n = steer(x, z, press ? N64Button.a.rawValue : 0); k += 1
                            if held >= 7 && bridge.readMarioState().state[4] == 0 { break }      // landed
                        }
                        settle(5)
                        k = 0
                        var close: Float = 0.08      // anywhere on a platform; on a pipe, its middle
                        if i + 1 < routes[l.id]!.count, case .pipe = routes[l.id]![i + 1] { close = 0.03 }
                        while !course.isTravelling && n > close && k < 60 { n = steer(x, z); k += 1 }
                        if n > 0.09 || course.isTravelling == false && feet().y < from.y - 0.05 { lost = "step \(i): jump ended at \(feet())" }
                    case .hop:
                        for k in 0..<30 { ruled(k < 8 ? N64Button.a.rawValue : 0) }
                    case .pipe(let x, let z):
                        settle(70)
                        if simd_distance(SIMD2(feet().x, feet().z), SIMD2(x, z)) > 0.04 { lost = "step \(i): pipe left him at \(feet())" }
                    case .land(let x, let z):      // off a bounce pad
                        for _ in 0..<110 { _ = steer(x, z); if feet().y > 0.35 && bridge.readMarioState().state[4] == 0 { break } }
                        if feet().y < 0.35 { lost = "step \(i): bounced to \(feet())" }
                    }
                    if bridge.carryMode != 3 { lost = "step \(i): left the room" }
                }
                var time: Double?
                for e in seen { if case .finished(let t, _) = e { time = t } }
                check(time != nil, "\(l.id) \(l.name): " + (time.map { String(format: "finished in %.1f s with %d of %d coins", $0, course.crystalCount, course.crystalCount) }
                                                          ?? "\(lost ?? "not finished"); \(course.collectedCount) of \(course.crystalCount) coins"))
                course.load(l, at: .zero, yaw: 0, best: nil)
                picture(course, name: "19_level_\(l.id)", renderer: shots?.pieces, eye: SIMD3(0, 1.2, 1.3), target: SIMD3(0, 0.05, 0))
            }
        }

        drop(SIMD3(-1.5, 0.1, 1.25))
        var best: Float = 0
        for i in 0..<60 {
            walk(toward: SIMD3(0, 0, -1), ticks: 1)
            if i == 6 { for _ in 0..<8 { jumpTick(toward: SIMD3(0, 0, -1)) } }
            if bridge.readMarioState().state[4] == 0 { best = max(best, feet().y) }
        }
        check(best > ParkourKind.pipe.size.y - 0.01, String(format: "jumps onto a pipe from the floor (%.3f m)", best))

        func shot(_ name: String, _ at: SIMD3<Float>) { shots?.take(name, at: at, feet: feet(), now: now, failures: &failures) }
        drop(SIMD3(0, 0.12, -0.80)); shot("floor", SIMD3(0, 0.08, -0.9))
        drop(SIMD3(0, 0.25, -0.98)); shot("on_brick", SIMD3(0, 0.12, -1))
        drop(pipeA + SIMD3(0, 0.15, 0))
        for i in 0..<90 {
            ruled()
            if i == 16 { shot("pipe_in", pipeA + SIMD3(0, 0.1, 0)) }
            if i == 30 { shot("pipe_out", pipeB + SIMD3(0, 0.1, 0)) }
        }
        check(seen.contains(.pipeEntered) && simd_distance(feet(), pipeB + SIMD3(0, ParkourKind.pipe.size.y, 0)) < 0.02 && bridge.carryMode == 3,
              String(format: "goes through the pipe (now at %.2f, %.2f, %.2f)", feet().x, feet().y, feet().z))
        seen = []
        drop(brick + SIMD3(0, -brick.y + 0.02, 0))
        var headTop: Float = 0
        for i in 0..<40 { ruled(i > 4 && i < 16 ? N64Button.a.rawValue : 0); headTop = max(headTop, feet().y)
            if let d = course.debris.first, now - d.start > 0.15, now - d.start < 0.19 { shot("brick", brick) }
        }
        check(seen.contains(.brickBroken), String(format: "jumping under a brick %.0f cm up breaks it (jumped %.2f m)", brick.y * 100, headTop))
        drop(brick + SIMD3(0, 0.25, 0))
        check(abs(feet().y) < 0.005, "and he falls through where it was")

        drop(SIMD3(0.9, 0.2, 0.5))
        let r = course.step(left: .init(), right: .init(), mario: ParkourMario(feet: feet(), isFalling: true), marioCenter: nil, room: { room }, now: 10)
        check(r.events == [.bounce(height: 0.6)], "bounce pad triggers under his feet")
        let base = feet().y
        loop.launchMarioInRoom(heightUnits: 0.6 / space.metersPerGameUnit)
        var apex: Float = 0, landed = false
        for _ in 0..<80 { tick(); apex = max(apex, feet().y - base) }
        landed = abs(feet().y - base) < 0.03
        check(apex > 0.5 && apex < 0.72 && landed && bridge.carryMode == 3, String(format: "thrown %.2f m up (wanted 0.60) and lands again", apex))
        check(bridge.readMarioState().status == 2, "still controllable afterwards")

        stops()
        playLevels()

        // The game's own sound effects, recorded from its audio output with the music off.
        for option in [SM64OptionIndex.musicVolume, .envVolume] { bridge.writeOption(index: option.rawValue, value: 0) }
        func record(_ ticks: Int) -> [Int16] {
            var out: [Int16] = []
            for _ in 0..<ticks { tick(); out += bridge.readAudio() }
            return out
        }
        func level(_ x: [Int16]) -> Double { (x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count))).squareRoot() }
        _ = record(60)
        let quiet = level(record(30))
        try? FileManager.default.createDirectory(atPath: "build/captures/sounds", withIntermediateDirectories: true)
        for e in SM64Effect.allCases {
            loop.enqueue { $0.play(e) }
            let x = record(45), loud = level(Array(x.prefix(x.count / 2)))
            check(loud > quiet + 100, String(format: "sound %@: level %.0f (silence %.0f)", String(describing: e), loud, quiet))
            var wav = Data()
            func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
            wav += Data("RIFF".utf8); put(UInt32(36 + x.count * 2)); wav += Data("WAVEfmt ".utf8); put(UInt32(16)); put(UInt16(1)); put(UInt16(2))
            put(UInt32(32000)); put(UInt32(128000)); put(UInt16(4)); put(UInt16(16)); wav += Data("data".utf8); put(UInt32(x.count * 2))
            x.forEach { put($0) }
            try? wav.write(to: URL(fileURLWithPath: "build/captures/sounds/\(e).wav"))
            _ = record(60)
        }
        course.setBuilding(true, headPose: { var h = matrix_identity_float4x4; h.columns.3 = SIMD4(0, 1.0, 0.35, 1); return h }())
        picture(course, name: "13_parkour")
        course.setBuilding(false, headPose: matrix_identity_float4x4)
        picture(course, name: "15_guide", feet: SIMD3(0.15, 0, -0.45))
        return failures
    }

    private static func picture(_ course: ParkourController, name: String, feet: SIMD3<Float>? = nil, renderer: ParkourRenderer? = nil,
                                eye: SIMD3<Float> = SIMD3(0, 1.15, 0.55), target: SIMD3<Float> = SIMD3(0, 0.25, -0.75)) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let r = renderer ?? ParkourRenderer(device: dev) else { return }
        let w = 1200, h = 750
        let f = 1 / tan(Float(62) * .pi / 360)
        let proj = simd_float4x4(SIMD4(f * Float(h) / Float(w), 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, 0, -1), SIMD4(0, 0, 0.05, 0))
        let z = simd_normalize(eye - target), x = simd_normalize(simd_cross(SIMD3(0, 1, 0), z))
        let cam = simd_float4x4(SIMD4(x, 0), SIMD4(simd_cross(z, x), 0), SIMD4(z, 0), SIMD4(eye, 1))
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
        cd.usage = .renderTarget; cd.storageMode = .shared
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: w, height: h, mipmapped: false)
        dd.usage = .renderTarget; dd.storageMode = .private
        guard let ct = dev.makeTexture(descriptor: cd), let dt = dev.makeTexture(descriptor: dd), let cmd = q.makeCommandBuffer() else { return }
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].texture = ct; p.colorAttachments[0].loadAction = .clear; p.colorAttachments[0].storeAction = .store
        p.colorAttachments[0].clearColor = MTLClearColor(red: 0.42, green: 0.36, blue: 0.30, alpha: 1)
        p.depthAttachment.texture = dt; p.depthAttachment.loadAction = .clear; p.depthAttachment.clearDepth = 0
        r.setText(course.statusLine(now: 0))
        var panel = course.trayTransform
        panel.columns.3.y += 0.15
        if let feet { panel.columns.3 = SIMD4(feet + SIMD3(0, 0.36, 0), 1) }
        let e = cmd.makeRenderCommandEncoder(descriptor: p)!
        r.encode(encoder: e, course: course, panel: panel, guideFrom: feet, now: 0.4,
                 target: .init(viewProj0: proj * cam.inverse, ampCount: 1, colorFormat: .bgra8Unorm_srgb, depthFormat: .depth32Float, stencilFormat: .invalid))
        e.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
        var px = [UInt8](repeating: 0, count: w * h * 4)
        ct.getBytes(&px, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        for i in stride(from: 0, to: px.count, by: 4) { px.swapAt(i, i + 2) }
        let url = URL(fileURLWithPath: "build/captures/\(name).png")
        if let prov = CGDataProvider(data: Data(px) as CFData),
           let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
           let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(d, img, nil)
            if CGImageDestinationFinalize(d) { print("  saved \(url.path)") }
        }
    }
}

/// Pictures of Mario among the pieces as the headset shows them: passthrough wherever nothing wrote depth.
private final class RoomShots {
    let dev: MTLDevice, q: MTLCommandQueue, snaps: SnapshotRenderer, world: WorldSpaceRenderer, pieces: ParkourRenderer
    let loop: GameLoop, space: RoomCoordinateSpace, course: ParkourController

    init?(dataURL: URL, loop: GameLoop, space: RoomCoordinateSpace, course: ParkourController) {
        // The sizes in use belong to the models already loaded (if any): load the same ones.
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let s = SnapshotRenderer(device: dev),
              let w = WorldSpaceRenderer(snapshotRenderer: s, baseZipURL: dataURL), let p = ParkourRenderer(device: dev, modelFolder: ParkourVerifier.modelFolder) else { return nil }
        (self.dev, self.q, snaps, world, pieces, self.loop, self.space, self.course) = (dev, q, s, w, p, loop, space, course)
    }

    func take(_ name: String, at target: SIMD3<Float>, feet: SIMD3<Float>, now: Double, failures: inout Int) {
        let w = 640, h = 480, f = 1 / tan(Float(40) * .pi / 360)
        let proj = simd_float4x4(SIMD4(f * Float(h) / Float(w), 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, 0, -1), SIMD4(0, 0, 0.05, 0))
        let view = SM64WorldMath.lookAtRH(eye: target + SIMD3(0.25, 0.45, 0.55), target: target, up: SIMD3(0, 1, 0))
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
        cd.usage = .renderTarget; cd.storageMode = .shared
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: w, height: h, mipmapped: false)
        dd.usage = .renderTarget; dd.storageMode = .private
        guard let ct = dev.makeTexture(descriptor: cd), let dt = dev.makeTexture(descriptor: dd), let cmd = q.makeCommandBuffer(),
              let db = dev.makeBuffer(length: w * h * 4, options: .storageModeShared) else { return }
        let snap = loop.captureSnapshot(timestamp: 0)
        snaps.syncTextures(snapshot: snap, textureStore: loop.textureStore, commandBuffer: cmd)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = ct; pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.depthAttachment.texture = dt; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.clearDepth = 0; pass.depthAttachment.storeAction = .store
        let slot = snaps.beginFrame(commandBuffer: cmd), e = cmd.makeRenderCommandEncoder(descriptor: pass)!
        let draw = course.marioDrawTransform(feet: feet, now: now) ?? matrix_identity_float4x4
        var params = WorldSpaceRenderer.ViewParams(worldToClip0: simd_float4x4(0), reverseZ: true, colorFormat: .bgra8Unorm_srgb, depthFormat: .depth32Float,
                                                   roomToClip0: proj * view * draw * space.hostFromRoomUnits, renderMarioInRoom: true)
        params.useStencil = false
        world.encodeWorldAndHUD(encoder: e, snapshot: snap, skyTilePaths: [], textureStore: loop.textureStore, slot: slot, params: params, skyViewProj0: nil, drawHUD: false) { [self] in
            pieces.encode(encoder: e, course: course, panel: nil, now: now, target: .init(viewProj0: proj * view, ampCount: 1, colorFormat: .bgra8Unorm_srgb,
                                                                                         depthFormat: .depth32Float, stencilFormat: .invalid))
        }
        e.endEncoding()
        let b = cmd.makeBlitCommandEncoder()!
        b.copy(from: dt, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: w, height: h, depth: 1), to: db, destinationOffset: 0,
               destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
        b.endEncoding(); cmd.commit(); cmd.waitUntilCompleted()
        var px = [UInt8](repeating: 0, count: w * h * 4)
        ct.getBytes(&px, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let depth = db.contents().bindMemory(to: Float.self, capacity: w * h)
        var cut = 0
        for i in 0..<(w * h) {
            let a = depth[i] == 0 ? 0 : Int(px[i * 4 + 3])
            if depth[i] == 0 && px[i * 4 + 3] > 12 { cut += 1 }
            let c = depth[i] == 0 ? [0, 0, 0] : [Int(px[i * 4 + 2]), Int(px[i * 4 + 1]), Int(px[i * 4])]
            for k in 0..<3 { px[i * 4 + k] = UInt8(min(255, c[k] + [168, 156, 140][k] * (255 - a) / 255)) }
            px[i * 4 + 3] = 255
        }
        if cut > 0 { failures += 1 }
        print("  [\(cut == 0 ? "PASS" : "FAIL")] picture \(name): nothing drawn without depth (\(cut) px)")
        if let prov = CGDataProvider(data: Data(px) as CFData),
           let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
           let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "build/captures/18_room_\(name).png") as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(d, img, nil)
            _ = CGImageDestinationFinalize(d)
        }
    }
}
