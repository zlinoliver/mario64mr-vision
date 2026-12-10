import Foundation
import simd

public struct ParkourHand: Sendable {
    public var isPinching: Bool
    public var position: SIMD3<Float>
    /// Horizontal heading of the hand (radians), to turn a held piece; nil when the hand points up or down.
    public var yaw: Float?
    public var isTracked: Bool
    /// May pick up pieces out of reach, in line with the pinch (off near the game window's border).
    public var canReachFar = true
    public init(isPinching: Bool = false, position: SIMD3<Float> = .zero, yaw: Float? = nil, isTracked: Bool = true) {
        self.isPinching = isPinching; self.position = position; self.yaw = yaw; self.isTracked = isTracked
    }
}

public struct ParkourMario: Sendable {
    public var feet: SIMD3<Float>          // host space
    public var isFalling: Bool             // not moving up
    public var isInAir = false
    public var height: Float = 0.14
    public var facing = SIMD3<Float>(0, 0, 1)
    public var attack = false              // B held
    public var crouch = false              // Z held
    public init(feet: SIMD3<Float>, isFalling: Bool) { self.feet = feet; self.isFalling = isFalling }
}

public enum ParkourEvent: Equatable, Sendable {
    case bounce(height: Float)
    case brickBroken
    case pipeEntered
    /// Put Mario's feet here (on top of the other pipe).
    case pipeTravel(SIMD3<Float>)
    case collected(Int, of: Int)
    case runStarted
    case crystalsMissing(Int)
    case finished(Double, isBest: Bool)
    case runCancelled
    /// The whole level was put down somewhere else.
    case levelPlaced

    public var sound: SM64Effect? {
        switch self {
        case .levelPlaced: return nil
        case .bounce: return .boing
        case .brickBroken: return .breakBox
        case .pipeEntered: return .enterPipe
        case .pipeTravel: return .exitPipe
        case .collected: return .coin
        case .runStarted: return .raceStart
        case .crystalsMissing, .runCancelled: return .buzz
        case .finished: return .star
        }
    }
}

/// Build and run a small course in the real room. Building: a tray of pieces floats in front of the user;
/// pinch one to take a copy, let go to put it down, drop it on the tray to remove it. Running: Mario leaves the
/// start flag, collects every crystal and reaches the finish flag. Pure logic (no ARKit, Metal or game).
public final class ParkourController {
    public static let maxPieces = 60
    public static let traySpacing: Float = 0.095
    public static let trayScale: Float = 0.45
    /// Flags always drop onto what is below: Mario cannot stand on a flag in the air.
    /// A hand lost for less than this keeps its piece.
    public static let lostHandSeconds = 0.5

    public private(set) var pieces: [ParkourPiece] = []
    public private(set) var isBuilding = false
    public private(set) var trayTransform = matrix_identity_float4x4
    public private(set) var heldID: Int?
    public private(set) var bestTime: Double?
    public private(set) var lastTime: Double?
    public private(set) var runStart: Double?
    /// Solid geometry changed since the last call to `takeSolidTriangles`.
    public private(set) var solidsChanged = false

    /// Where the held piece will land if let go now (nil: it would stay in the air).
    public private(set) var landing: simd_float4x4?
    public private(set) var lastReleaseY: Float = 0
    public private(set) var lastReleaseSettled = false
    public var heldByLeft: Bool { grip?.isLeft == true }

    private struct Grip {
        var isLeft: Bool
        var offset: SIMD3<Float>
        var handYaw: Float?
        var filter = OneEuroFilter3(minCutoff: 3, beta: 12)
        var lastStep: Double
        var lastSeen: Double
    }
    private var grip: Grip?
    private var nextID = 1
    private var prevPinch = (left: false, right: false)
    private var onStart = false
    private var onStartSince = 0.0
    private var guidedID: Int?
    private var pounding = false
    private var prevButtons = (attack: false, crouch: false)
    private var attackUntil = -1.0
    private var lastRising = -1.0

    /// Pieces of bricks flying apart (for drawing).
    public struct Debris: Sendable { public var transform: simd_float4x4; public var start: Double }
    public static let debrisSeconds = 0.8
    public private(set) var debris: [Debris] = []

    private struct Travel { var from: SIMD3<Float>; var to: SIMD3<Float>; var toID: Int; var start: Double; var sent = false; var arrived: Double? }
    private var travel: Travel?
    private var pipeStand: (id: Int, since: Double)?
    private var arrivedPipe: Int?          // must be left before it works again
    public static let pipeWaitSeconds = 0.35, pipeSinkSeconds = 0.45, pipeRiseSeconds = 0.4
    /// Mario goes through a pipe: ignore the controller.
    public var isTravelling: Bool { travel != nil }
    /// Running across the start keeps the run going; standing on it this long starts over.
    public static let restartSeconds = 1.0
    private var lastBounce = -1.0
    private var finishLatched = false

    // MARK: Levels

    public private(set) var level: ParkourLevel?
    /// Centre of the level on the floor, and its turn.
    public private(set) var levelPosition = SIMD3<Float>.zero
    public private(set) var levelYaw: Float = 0
    /// The level can be moved as a whole: until the first run starts, or when asked for.
    public private(set) var isMovingLevel = false
    public private(set) var isDraggingLevel = false
    /// The floor under the level is free.
    public var levelFits = true
    /// Mario has a fixed size while a level is (or was) the base of the course: its jumps depend on it.
    public private(set) var usesLevelScale = false
    private struct LevelGrip { var isLeft: Bool; var hand: SIMD3<Float>; var from: SIMD3<Float>; var gain: Float; var handYaw: Float?; var yaw: Float; var lastSeen: Double }
    private var levelGrip: LevelGrip?

    public func load(_ l: ParkourLevel, at p: SIMD3<Float>, yaw: Float, best: Double?) {
        isBuilding = false
        clear()
        onStart = false      // of the previous course: leaving it would count as a start
        onStartSince = 0
        for i in l.items { add(i.kind, at: .zero, launchHeight: i.launch) }
        level = l
        usesLevelScale = true
        isMovingLevel = true
        moveLevel(to: p, yaw: yaw)
        bestTime = best
    }

    private func moveLevel(to p: SIMD3<Float>, yaw: Float) {
        guard let level, level.items.count == pieces.count else { return }
        levelPosition = p
        levelYaw = yaw
        let m = ParkourLevel.pose(p, yaw)
        for i in pieces.indices {
            let w = m * SIMD4(level.items[i].position, 1)
            pieces[i].position = SIMD3(w.x, w.y, w.z)
            pieces[i].yaw = yaw + level.items[i].yaw * .pi / 180
        }
        solidsChanged = true
    }

    public func setMovingLevel(_ on: Bool) {
        isMovingLevel = on && level != nil && !isBuilding
        levelGrip = nil
        isDraggingLevel = false
        if isMovingLevel { resetRun() }
    }

    /// Crystals and bricks back, no run under way; a level can be moved again until the next run starts.
    public func restart() {
        if isBuilding { isBuilding = false; dropGrip() }
        resetRun()
        lastTime = nil
        onStart = false
        travel = nil
        setMovingLevel(level != nil)
    }

    public var startPosition: SIMD3<Float>? { piece(.start)?.position }

    /// Pinching any piece of the level moves all of it along the floor. Returns the hand in use.
    private func stepLevel(left: ParkourHand, right: ParkourHand, marioCenter: SIMD3<Float>?, head: SIMD3<Float>?, now: Double, events: inout [ParkourEvent]) -> Bool? {
        guard isMovingLevel, level != nil else { return nil }
        if var g = levelGrip {
            let h = g.isLeft ? left : right
            if h.isTracked && h.isPinching {
                g.lastSeen = now
                if let y = h.yaw, let was = g.handYaw { g.yaw += atan2(sin(y - was), cos(y - was)) }
                g.handYaw = h.yaw
                levelGrip = g
                let d = (h.position - g.hand) * g.gain
                let target = SIMD3(g.from.x + d.x, g.from.y, g.from.z + d.z)
                moveLevel(to: levelPosition + (target - levelPosition) * 0.35, yaw: Self.snapped(g.yaw))
            } else if h.isTracked || now - g.lastSeen > Self.lostHandSeconds {
                levelGrip = nil
                isDraggingLevel = false
                solidsChanged = true
                events.append(.levelPlaced)
            }
            return g.isLeft
        }
        for (isLeft, h, was) in [(true, left, prevPinch.left), (false, right, prevPinch.right)] where h.isPinching && !was {
            if let m = marioCenter, simd_distance(m, h.position) < 0.10 { continue }
            let near = pick(h.position)?.piece
            guard near != nil || (h.canReachFar && head.flatMap { pickFar(h.position, head: $0, mario: marioCenter) } != nil) else { continue }
            // Out of reach, the level moves as far as it seems to from the head.
            let gain = near != nil ? 1 : head.map { min(3, max(1, simd_distance($0, levelPosition) / max(0.2, simd_distance($0, h.position)))) } ?? 1
            levelGrip = LevelGrip(isLeft: isLeft, hand: h.position, from: levelPosition, gain: gain, handYaw: h.yaw, yaw: levelYaw, lastSeen: now)
            isDraggingLevel = true
            solidsChanged = true
            return isLeft
        }
        return nil
    }

    public init() {}

    public var crystalCount: Int { pieces.lazy.filter { $0.kind == .crystal }.count }
    public var collectedCount: Int { pieces.lazy.filter { $0.kind == .crystal && $0.collected }.count }
    public var hasCourse: Bool { pieces.contains { $0.kind == .start } && pieces.contains { $0.kind == .finish } }

    // MARK: Editing

    public func setBuilding(_ on: Bool, headPose: simd_float4x4) {
        isBuilding = on
        setMovingLevel(false)
        dropGrip()
        resetRun()
        guard on else { return }
        var f = SIMD3<Float>(-headPose.columns.2.x, 0, -headPose.columns.2.z)
        f = simd_length(f) < 1e-3 ? SIMD3(0, 0, -1) : simd_normalize(f)
        let head = SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        let z = -f, y = SIMD3<Float>(0, 1, 0), x = simd_cross(y, z)
        trayTransform = simd_float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(head + f * 0.48 + SIMD3(0, -0.32, 0), 1))
    }

    public func clear() {
        dropGrip()
        pieces.removeAll()
        level = nil
        usesLevelScale = false
        setMovingLevel(false)
        bestTime = nil; lastTime = nil
        resetRun()
        solidsChanged = true
    }

    @discardableResult
    public func add(_ kind: ParkourKind, at p: SIMD3<Float>, yaw: Float = 0, launchHeight: Float = 0.6) -> Int? {
        // One start and one finish: placing another moves it.
        if kind == .start || kind == .finish { pieces.removeAll { $0.kind == kind } }
        guard pieces.count < Self.maxPieces else { return nil }
        let id = nextID
        nextID += 1
        pieces.append(ParkourPiece(id: id, kind: kind, position: p, yaw: yaw, launchHeight: launchHeight))
        courseChanged(solid: kind.isSolid)
        return id
    }

    public func trayItemTransform(_ k: ParkourKind) -> simd_float4x4 {
        let i = Float(k.rawValue) - Float(ParkourKind.allCases.count - 1) / 2
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4(i * Self.traySpacing, 0.008, 0, 1)
        let turn: Float = k == .bridge ? 0.9 : 0.5
        let r = simd_float4x4(simd_quatf(angle: turn, axis: SIMD3(0, 1, 0)))
        var s: Float = k == .bridge ? 0.22 : Self.trayScale * (k == .ramp ? 0.8 : 1)
        if k.hasModelSize { s = min(s, 0.085 / max(k.size.x, k.size.z), 0.12 / k.size.y) }
        return trayTransform * t * r * simd_float4x4(diagonal: SIMD4(s, s, s, 1))
    }

    private func isOverTray(_ p: SIMD3<Float>) -> Bool {
        let l = trayTransform.inverse * SIMD4(p, 1)
        let half = Self.traySpacing * Float(ParkourKind.allCases.count) / 2
        return abs(l.x) < half + 0.04 && l.y > -0.08 && l.y < 0.12 && abs(l.z) < 0.09
    }

    private func pick(_ p: SIMD3<Float>) -> (piece: Int?, tray: ParkourKind?, distance: Float)? {
        if isOverTray(p) {
            let l = trayTransform.inverse * SIMD4(p, 1)
            let i = Int((l.x / Self.traySpacing + Float(ParkourKind.allCases.count - 1) / 2).rounded())
            if let k = ParkourKind(rawValue: i) { return (nil, k, 0) }
        }
        var best: (piece: Int?, tray: ParkourKind?, distance: Float)?
        for piece in pieces {
            let l = piece.local(p), s = piece.kind.size
            let d = SIMD3(max(0, abs(l.x) - s.x / 2), max(0, max(-l.y, l.y - s.y)), max(0, abs(l.z) - s.z / 2))
            let dist = simd_length(d)
            if dist < 0.035 && dist < (best?.distance ?? .greatestFiniteMagnitude) { best = (piece.id, nil, dist) }
        }
        return best
    }

    private static func offAxis(_ c: SIMD3<Float>, head: SIMD3<Float>, pinch: SIMD3<Float>) -> (along: Float, off: Float) {
        let d = simd_normalize(pinch - head), t = simd_dot(c - head, d)
        return (t, simd_length(c - head - d * t))
    }

    /// A piece out of reach (on the floor while the user sits) that the pinch covers as seen from the head.
    private func pickFar(_ p: SIMD3<Float>, head: SIMD3<Float>, mario: SIMD3<Float>?) -> Int? {
        let reach = simd_distance(p, head)
        guard reach > 0.15 else { return nil }
        var best: (id: Int, score: Float)?
        for piece in pieces {
            let s = piece.kind.size
            let (t, off) = Self.offAxis(piece.position + SIMD3(0, min(s.y, 0.1) / 2, 0), head: head, pinch: p)
            guard t > reach - 0.05, t < reach + 1.2, off < max(s.x, s.z) / 2 + 0.03 else { continue }
            if off / t < (best?.score ?? .greatestFiniteMagnitude) { best = (piece.id, off / t) }
        }
        if let b = best, let mario {
            let (t, off) = Self.offAxis(mario, head: head, pinch: p)
            if t > 0, off / t < max(b.score, 0.06) { return nil }      // the pinch is for Mario
        }
        return best?.id
    }

    private func dropGrip() { grip = nil; heldID = nil; landing = nil }

    private func courseChanged(solid: Bool) {
        if solid { solidsChanged = true }
        level = nil
        bestTime = nil      // a different course: old times do not compare
        lastTime = nil
        resetRun()
    }

    /// Surface height the piece would come to rest on, or nil if it stays in the air.
    private func landingHeight(_ p: ParkourPiece, room: [SIMD3<Float>], floorY: Float?) -> Float? {
        let s = p.kind.size, isFlag = p.kind == .start || p.kind == .finish
        let solids = pieces.filter { $0.id != p.id && $0.kind.isSolid && !$0.collected }.flatMap { $0.worldTriangles() }
        func height(_ x: Float, _ z: Float, maxY: Float) -> Float? {
            let a = ParkourSurface.height(room, x: x, z: z, maxY: maxY), b = ParkourSurface.height(solids, x: x, z: z, maxY: maxY)
            return a.map { max($0, b ?? $0) } ?? b
        }
        // Rest on the highest thing under the centre, the corners or the middle of the ends (a bridge lies
        // across two blocks narrower than it).
        // Flags and crystals use the centre only, so a bag next to them does not lift them.
        let points: [(Float, Float)] = p.kind.isSolid ? [(0, 0), (-1, -1), (1, -1), (-1, 1), (1, 1), (0, -1), (0, 1)] : [(0, 0)]
        var top: Float?
        for (fx, fz) in points {
            let w = p.transform * SIMD4(fx * s.x * 0.42, 0, fz * s.z * 0.46, 1)
            if let h = height(w.x, w.z, maxY: p.position.y + 0.06) { top = max(top ?? h, h) }
        }
        // Pushed into the floor: bring it back up.
        if top == nil { top = height(p.position.x, p.position.z, maxY: p.position.y + 0.3) }
        if isFlag { return top ?? floorY }
        return top.flatMap { p.position.y - $0 < p.kind.settleDistance ? $0 : nil }
    }

    private static func snapped(_ yaw: Float) -> Float { (yaw / (.pi / 12)).rounded() * (.pi / 12) }

    private func settle(_ id: Int, room: [SIMD3<Float>], floorY: Float?) {
        guard let i = pieces.firstIndex(where: { $0.id == id }) else { return }
        pieces[i].yaw = Self.snapped(pieces[i].yaw)
        lastReleaseY = pieces[i].position.y
        let h = landingHeight(pieces[i], room: room, floorY: floorY)
        lastReleaseSettled = h != nil
        if let h { pieces[i].position.y = h }
    }

    private func follow(_ i: Int, _ hand: ParkourHand, now: Double) {
        guard var g = grip else { return }
        pieces[i].position = g.filter.filter(hand.position + g.offset, dt: Float(min(0.05, max(0.001, now - g.lastStep))))
        g.lastStep = now
        g.lastSeen = now
        if let yaw = hand.yaw, let was = g.handYaw {
            pieces[i].yaw += atan2(sin(yaw - was), cos(yaw - was))
        }
        g.handYaw = hand.yaw
        grip = g
    }

    // MARK: Step

    /// - Returns: events, and which hands the editor is using (hide their pinches from other gestures).
    public func step(left: ParkourHand, right: ParkourHand, mario: ParkourMario?, marioCenter: SIMD3<Float>?,
                     room: () -> [SIMD3<Float>], floorY: Float? = nil, head: SIMD3<Float>? = nil, now: Double) -> (events: [ParkourEvent], usesLeft: Bool, usesRight: Bool) {
        var events: [ParkourEvent] = []
        if isBuilding {
            if let g = grip, let id = heldID {
                let hand = g.isLeft ? left : right
                if let i = pieces.firstIndex(where: { $0.id == id }) {
                    let overTray = { [self] in isOverTray(pieces[i].position + SIMD3(0, pieces[i].kind.size.y / 2, 0)) }
                    if hand.isTracked && hand.isPinching {
                        follow(i, hand, now: now)
                        var p = pieces[i]
                        p.yaw = Self.snapped(p.yaw)
                        landing = nil
                        if !overTray(), let h = landingHeight(p, room: room(), floorY: floorY) {
                            p.position.y = h
                            landing = p.transform
                        }
                    } else if hand.isTracked || now - g.lastSeen > Self.lostHandSeconds {
                        // The hand may have moved on unseen: put the piece where it let go, not where it was last seen.
                        let target = hand.position + g.offset
                        if hand.isTracked && simd_distance(target, pieces[i].position) > 0.04 { pieces[i].position = target }
                        let solid = pieces[i].kind.isSolid
                        if overTray() {
                            pieces.remove(at: i)
                        } else {
                            settle(id, room: room(), floorY: floorY)
                        }
                        dropGrip()
                        courseChanged(solid: solid)
                    }
                } else {
                    dropGrip()
                }
            } else {
                for (isLeft, hand, was) in [(true, left, prevPinch.left), (false, right, prevPinch.right)] where hand.isPinching && !was {
                    let near = pick(hand.position)
                    let far = near == nil && hand.canReachFar ? head.flatMap { pickFar(hand.position, head: $0, mario: marioCenter) } : nil
                    guard let hit = near ?? far.map({ (piece: $0, tray: nil, distance: 0) }) else { continue }
                    // Mario standing on a piece: the nearer of the two is meant.
                    if far == nil, hit.tray == nil, let m = marioCenter, simd_distance(m, hand.position) < max(0.07, hit.distance) { continue }
                    var id = hit.piece
                    if let k = hit.tray {
                        let yaw = atan2(trayTransform.columns.2.x, trayTransform.columns.2.z)
                        id = add(k, at: hand.position - SIMD3(0, k.size.y / 2, 0), yaw: yaw)
                    }
                    guard let id, let piece = pieces.first(where: { $0.id == id }) else { continue }
                    heldID = id
                    // From afar the piece flies into the hand.
                    grip = Grip(isLeft: isLeft, offset: far == nil ? piece.position - hand.position : SIMD3(0, -piece.kind.size.y / 2, 0),
                                handYaw: hand.yaw, lastStep: now, lastSeen: now)
                    _ = grip?.filter.filter(piece.position, dt: 0)
                    if piece.kind.isSolid { solidsChanged = true }   // not solid while it is being moved
                    break
                }
            }
        }
        let levelHand = isBuilding ? nil : stepLevel(left: left, right: right, marioCenter: marioCenter, head: head, now: now, events: &events)
        prevPinch = (left.isPinching, right.isPinching)

        if let mario, !isDraggingLevel { stepRun(mario, now: now, events: &events) } else {
            // Picked up or back in the game: carrying Mario round the course is not a run.
            if runStart != nil { resetRun(); events.append(.runCancelled) }
            onStart = false
            travel = nil
            pounding = false
        }
        return (events, grip?.isLeft == true || levelHand == true, grip?.isLeft == false || levelHand == false)
    }

    private func stepRun(_ m: ParkourMario, now: Double, events: inout [ParkourEvent]) {
        func touches(_ p: ParkourPiece, radius: Float, down: Float = -0.05, up: Float) -> Bool {
            let d = m.feet - p.position
            return d.x * d.x + d.z * d.z < radius * radius && d.y > down && d.y < up
        }
        for p in pieces where p.kind == .bouncePad && p.id != heldID {
            if m.isFalling && now - lastBounce > 0.35 && touches(p, radius: p.kind.size.x / 2 + 0.01, down: p.kind.size.y - 0.05, up: p.kind.size.y + 0.03) {
                lastBounce = now
                events.append(.bounce(height: p.launchHeight))
                break
            }
        }
        guard !isBuilding else { travel = nil; return }
        stepBricks(m, now: now, events: &events)
        stepPipes(m, now: now, events: &events)
        if travel != nil { return }
        for i in pieces.indices where pieces[i].kind == .crystal && !pieces[i].collected {
            // Crystal centre is 8.5 cm up, Mario's body ~7 cm above his feet.
            let c = pieces[i].position + SIMD3(0, ParkourKind.crystalCentre, 0)
            if simd_distance(m.feet + SIMD3(0, 0.07, 0), c) < 0.11 {
                pieces[i].collected = true
                events.append(.collected(collectedCount, of: crystalCount))
            }
        }
        if let s = pieces.first(where: { $0.kind == .start }) {
            let on = touches(s, radius: max(0.09, s.kind.size.x / 2), up: 0.06)
            if on && !onStart { onStartSince = now }
            if on && (runStart == nil ? !onStart : now - onStartSince > Self.restartSeconds) { resetRun() }
            if !on && onStart && runStart == nil { runStart = now; setMovingLevel(false); events.append(.runStarted) }
            onStart = on
        }
        if let f = pieces.first(where: { $0.kind == .finish }), let t0 = runStart {
            let on = touches(f, radius: max(f.kind.size.x, f.kind.size.z) / 2 + 0.01, up: 0.10)
            if on && !finishLatched {
                let missing = crystalCount - collectedCount
                if missing > 0 {
                    events.append(.crystalsMissing(missing))
                } else {
                    let t = now - t0
                    let best = t < (bestTime ?? .greatestFiniteMagnitude)
                    if best { bestTime = t }
                    lastTime = t
                    runStart = nil
                    events.append(.finished(t, isBest: best))
                }
            }
            finishLatched = on
        }
    }

    /// Bricks break when hit from below by his head, by a punch or kick, or by a ground pound.
    private func stepBricks(_ m: ParkourMario, now: Double, events: inout [ParkourEvent]) {
        debris.removeAll { now - $0.start > Self.debrisSeconds }
        if m.attack && !prevButtons.attack { attackUntil = now + 0.25 }
        if m.crouch && !prevButtons.crouch && m.isInAir { pounding = true }
        prevButtons = (m.attack, m.crouch)
        if !m.isFalling { lastRising = now }
        // Hitting the brick stops him, so by the time it is seen he may no longer be moving up.
        let rising = now - lastRising < 0.07

        let head = m.feet + SIMD3(0, m.height, 0)
        let fist = m.feet + m.facing * (m.height * 0.55) + SIMD3(0, m.height * 0.4, 0)
        var hit: (index: Int, distance: Float)?
        for i in pieces.indices where pieces[i].kind == .block && !pieces[i].collected {
            let s = pieces[i].kind.size
            func inside(_ p: SIMD3<Float>, _ margin: Float, _ y: ClosedRange<Float>) -> Bool {
                let l = pieces[i].local(p)
                return abs(l.x) < s.x / 2 + margin && abs(l.z) < s.z / 2 + margin && y.contains(l.y)
            }
            let broken = (rising && inside(head, 0.015, -0.02...0.04))
                || (now < attackUntil && inside(fist, 0.015, -0.01...(s.y + 0.01)))
                || (pounding && inside(m.feet, 0.02, (s.y - 0.03)...(s.y + 0.025)))
            let l = pieces[i].local(m.feet), d = l.x * l.x + l.z * l.z
            if broken && d < (hit?.distance ?? .greatestFiniteMagnitude) { hit = (i, d) }
        }
        if let hit {
            pieces[hit.index].collected = true
            solidsChanged = true
            attackUntil = -1
            debris.append(Debris(transform: pieces[hit.index].transform, start: now))
            events.append(.brickBroken)
            // A coin on top of a brick hit from below is his.
            let brick = pieces[hit.index], size = brick.kind.size
            for i in pieces.indices where pieces[i].kind == .crystal && !pieces[i].collected {
                let l = brick.local(pieces[i].position)
                if abs(l.x) < size.x / 2 && abs(l.z) < size.z / 2 && abs(l.y - size.y) < 0.03 {
                    pieces[i].collected = true
                    events.append(.collected(collectedCount, of: crystalCount))
                }
            }
        }
        if !m.isInAir { pounding = false }
    }

    /// Standing on a pipe takes Mario to the next one (there must be two).
    private func stepPipes(_ m: ParkourMario, now: Double, events: inout [ParkourEvent]) {
        if var t = travel {
            if !t.sent && now - t.start >= Self.pipeSinkSeconds {
                t.sent = true
                events.append(.pipeTravel(t.to))
            }
            // The game answers a few frames later.
            if t.sent && t.arrived == nil && (simd_distance(m.feet, t.to) < 0.04 || now - t.start > Self.pipeSinkSeconds + 0.4) { t.arrived = now }
            travel = t
            if let a = t.arrived, now - a >= Self.pipeRiseSeconds { travel = nil; arrivedPipe = t.toID }
            return
        }
        let pipes = pieces.filter { $0.kind == .pipe }
        func top(_ p: ParkourPiece) -> SIMD3<Float> { p.position + SIMD3(0, p.kind.size.y, 0) }
        let on = pipes.firstIndex { p in
            let d = m.feet - top(p)
            return d.x * d.x + d.z * d.z < pow(p.kind.size.x * 0.4, 2) && abs(d.y) < 0.015
        }
        guard let on, !m.isInAir else {
            pipeStand = nil
            if let id = arrivedPipe, let p = pipes.first(where: { $0.id == id }) {
                let d = m.feet - top(p)
                if simd_length(SIMD2(d.x, d.z)) > p.kind.size.x / 2 || abs(d.y) > 0.03 { arrivedPipe = nil }
            } else { arrivedPipe = nil }
            return
        }
        let p = pipes[on]
        guard pipes.count > 1, p.id != arrivedPipe else { return }
        if pipeStand?.id != p.id { pipeStand = (p.id, now) }
        if let s = pipeStand, now - s.since >= Self.pipeWaitSeconds {
            let next = pipes[(on + 1) % pipes.count]
            travel = Travel(from: m.feet, to: top(next), toID: next.id, start: now)
            pipeStand = nil
            events.append(.pipeEntered)
        }
    }

    /// How to draw Mario while he goes through a pipe (host space): shrinking down into one, out of sight, and
    /// growing out of the other. Nil: as he is.
    public func marioDrawTransform(feet: SIMD3<Float>, now: Double) -> simd_float4x4? {
        guard let t = travel else { return nil }
        let inside: Float
        if let a = t.arrived { inside = 1 - Float(min(1, (now - a) / Self.pipeRiseSeconds)) }
        else { inside = Float(min(1, (now - t.start) / Self.pipeSinkSeconds)) }
        let hidden = t.arrived == nil && inside >= 1
        let k: Float = hidden ? 0 : 1 - 0.65 * inside
        var m = simd_float4x4(diagonal: SIMD4(k, k, k, 1))
        m.columns.3 = SIMD4(feet * (1 - k) - SIMD3(0, inside * ParkourKind.pipe.size.y * 0.8, 0), 1)
        return m
    }

    /// Where to go next from `feet`: the start, then the nearest crystal left, then the finish.
    /// Keeps its crystal until another is clearly nearer, so the arrow does not flicker between two.
    public func nextTarget(from feet: SIMD3<Float>) -> ParkourPiece? {
        guard !isBuilding, hasCourse else { return nil }
        if runStart == nil { return onStart ? nearestCrystal(feet) ?? piece(.finish) : piece(.start) }
        return nearestCrystal(feet) ?? piece(.finish)
    }

    private func piece(_ k: ParkourKind) -> ParkourPiece? { pieces.first { $0.kind == k } }

    private func nearestCrystal(_ p: SIMD3<Float>) -> ParkourPiece? {
        let left = pieces.filter { $0.kind == .crystal && !$0.collected }
        guard let near = left.min(by: { simd_distance($0.position, p) < simd_distance($1.position, p) }) else { return nil }
        if let old = left.first(where: { $0.id == guidedID }),
           simd_distance(near.position, p) > 0.75 * simd_distance(old.position, p) { return old }
        guidedID = near.id
        return near
    }

    /// Arrow over Mario's head, pointing at the target.
    public static func arrowTransform(feet: SIMD3<Float>, to target: ParkourPiece) -> simd_float4x4 {
        let at = feet + SIMD3(0, 0.25, 0)
        var d = target.position + SIMD3(0, 0.08, 0) - at
        if simd_length(SIMD2(d.x, d.z)) < 0.02 { d = SIMD3(0.001, -1, 0) }
        let z = -simd_normalize(d), x = simd_normalize(simd_cross(SIMD3(0, 1, 0), z))
        return simd_float4x4(SIMD4(x, 0), SIMD4(simd_cross(z, x), 0), SIMD4(z, 0), SIMD4(at, 1))
    }

    private func resetRun() {
        runStart = nil
        finishLatched = false
        for i in pieces.indices where pieces[i].collected {
            pieces[i].collected = false
            if pieces[i].kind.isSolid { solidsChanged = true }
        }
    }

    /// Collision for the room mesh (host space, vertices in threes); leaves out a piece being moved.
    public func takeSolidTriangles() -> [SIMD3<Float>] {
        solidsChanged = false
        if isDraggingLevel { return [] }
        return pieces.filter { $0.kind.isSolid && $0.id != heldID && !$0.collected }.flatMap { $0.worldTriangles() }
    }

    public func statusLine(now: Double) -> String {
        func f(_ t: Double) -> String { String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }
        let best = bestTime.map { "   best \(f($0))" } ?? ""
        let gems = crystalCount > 0 ? "   \(collectedCount)/\(crystalCount)" : ""
        if isBuilding { return hasCourse ? "Building  (\(pieces.count) pieces)" : "Place a start and a finish" }
        if let t0 = runStart { return f(now - t0) + gems + best }
        if isMovingLevel, let level { return levelFits ? "\(level.name)\(best)" : "\(level.name): needs more free floor" }
        if let t = lastTime { return "Finished \(f(t))" + best }
        return hasCourse ? "Put Mario on the start" + best : "No course yet"
    }
}
