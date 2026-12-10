import Foundation
import simd

/// Pure-Swift (no ARKit, no Metal) hand state consumed by `CarryController`.
public struct CarryHandState: Sendable {
    public var isTracked: Bool
    public var isPinching: Bool
    public var pinchPosition: SIMD3<Float>
    public var palmCenter: SIMD3<Float>
    public var palmPerimeter: [SIMD3<Float>]

    public init(
        isTracked: Bool = false,
        isPinching: Bool = false,
        pinchPosition: SIMD3<Float> = .zero,
        palmCenter: SIMD3<Float> = .zero,
        palmPerimeter: [SIMD3<Float>] = []
    ) {
        self.isTracked = isTracked
        self.isPinching = isPinching
        self.pinchPosition = pinchPosition
        self.palmCenter = palmCenter
        self.palmPerimeter = palmPerimeter
    }
}

/// Pure-Swift palm polygon fan triangulator (<= 32 upward-facing Int16 triangles).
public enum CarryPalmTriangulator {
    public static let maxTriangles = 32

    public static func appendTriangles(
        center: SIMD3<Float>,
        perimeter: [SIMD3<Float>],
        toUnits: (SIMD3<Float>) -> SIMD3<Float>,
        into out: inout [Int16]
    ) {
        guard perimeter.count >= 3 else { return }
        let cU = toUnits(center)
        let limit: Float = 8000.0
        guard abs(cU.x) <= limit && abs(cU.y) <= limit && abs(cU.z) <= limit else { return }

        let n = min(perimeter.count, maxTriangles)
        for i in 0..<n {
            let aU = toUnits(perimeter[i])
            let bU = toUnits(perimeter[(i + 1) % n])
            if abs(aU.x) > limit || abs(aU.y) > limit || abs(aU.z) > limit ||
               abs(bU.x) > limit || abs(bU.y) > limit || abs(bU.z) > limit {
                continue
            }
            let cross = simd_cross(aU - cU, bU - cU)
            if simd_length_squared(cross) < 1e-4 { continue }
            var v1 = aU
            var v2 = bU
            if cross.y < 0 {
                swap(&v1, &v2)
            }
            out.append(Int16(cU.x.rounded())); out.append(Int16(cU.y.rounded())); out.append(Int16(cU.z.rounded()))
            out.append(Int16(v1.x.rounded())); out.append(Int16(v1.y.rounded())); out.append(Int16(v1.z.rounded()))
            out.append(Int16(v2.x.rounded())); out.append(Int16(v2.y.rounded())); out.append(Int16(v2.z.rounded()))
        }
    }
}

/// Rolling 100 ms position history for estimating smooth hand release velocity (meters/sec).
public struct HandVelocityEstimator: Sendable {
    private var samples: [(time: Double, pos: SIMD3<Float>)] = []
    private let windowSeconds: Double = 0.100

    public init() {}

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    public mutating func push(pos: SIMD3<Float>, time: Double) {
        samples.append((time, pos))
        let cutoff = time - windowSeconds
        while samples.count > 2 && samples[0].time < cutoff {
            samples.removeFirst()
        }
    }

    public var velocityMetersPerSecond: SIMD3<Float> {
        guard let first = samples.first, let last = samples.last else { return .zero }
        let dt = last.time - first.time
        guard dt > 1e-4 else { return .zero }
        return (last.pos - first.pos) / Float(dt)
    }
}

/// Bridge commands emitted by `CarryController` to be dispatched to `GameLoop`.
public enum CarryCommand: Sendable {
    /// Coalesced latest-wins per tick.
    case setRoomHands([Int16])
    /// Coalesced latest-wins per tick.
    case setGameHands([Int16])
    /// Discrete camera hold mode (0, 1, or 2).
    case holdCamera(Int32)
    /// Accumulated across display frames within a tick (never dropped).
    case displace(SIMD3<Float>)
    /// Coalesced latest-wins per tick (mode 1 = held in game, mode 2 = held in room).
    case carryHold(mode: Int32, pos: SIMD3<Float>)
    /// Discrete mode transition (mode 0 = return to game, mode 3 = release in room with fallback).
    case carryTransition(mode: Int32, pos: SIMD3<Float>, vel: SIMD3<Float>, fallbackGamePos: SIMD3<Float>?)
    /// Full interaction state reset (returns Mario to game if carryMode != 0, clears hands, camera hold, cursor & pinch-A).
    case resetInteraction(reason: String, returnGamePos: SIMD3<Float>?)
}

/// Per-frame inputs for `CarryController.step(input:)`.
public struct CarryInput: Sendable {
    public var windowTransform: simd_float4x4
    public var windowWidth: Float
    public var windowHeight: Float
    public var mapping: SM64WorldMath.PortalMapping
    public var roomSpace: RoomCoordinateSpace
    public var leftHand: CarryHandState
    public var rightHand: CarryHandState
    public var snapshot: FrameSnapshot
    public var isDraggingWindow: Bool
    public var roomAvailable: Bool
    public var now: Double
    /// User's head position (host space). Enables line-of-sight grabbing of Mario deep inside the window.
    public var headPosition: SIMD3<Float>?
    /// Room scale to use when Mario leaves the window instead of the window's own (parkour levels).
    public var roomScale: Float?

    public init(
        windowTransform: simd_float4x4,
        windowWidth: Float,
        windowHeight: Float,
        mapping: SM64WorldMath.PortalMapping,
        roomSpace: RoomCoordinateSpace,
        leftHand: CarryHandState,
        rightHand: CarryHandState,
        snapshot: FrameSnapshot,
        isDraggingWindow: Bool,
        roomAvailable: Bool,
        now: Double,
        headPosition: SIMD3<Float>? = nil
    ) {
        self.windowTransform = windowTransform
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.mapping = mapping
        self.roomSpace = roomSpace
        self.leftHand = leftHand
        self.rightHand = rightHand
        self.snapshot = snapshot
        self.isDraggingWindow = isDraggingWindow
        self.roomAvailable = roomAvailable
        self.now = now
        self.headPosition = headPosition
    }
}

public struct CarryOutput: Sendable {
    public var commands: [CarryCommand]
    public var updatedRoomSpace: RoomCoordinateSpace
    public var isGrabbingMario: Bool
    /// True if `s_room` was just locked for a 1->2 crossing.
    public var didLockRoomScale: Bool
}

/// Pure-Swift state machine for Stage 3 Mario carry, window crossing, release, walk-back,
/// palm standing/displace, and `hold_camera`. Tested directly on Mac via `--verify-carry-host`.
public final class CarryController: @unchecked Sendable {
    public static let planeHysteresisMeters: Float = 0.015
    /// Line-of-sight grab: Mario usually stands ~1 m behind the window plane, out of arm's reach.
    /// A pinch whose eye->pinch ray passes within this angular tolerance (tan) of Mario grabs him;
    /// he is then pulled to the hand (and out into the room if the hand is in front of the window).
    public static let lineOfSightGrabTan: Float = 0.20   // ~11 degrees; device logs showed many misses at 0.14-0.18
    public static let directGrabRadiusMeters: Float = 0.12
    public static let lineOfSightMinReachMeters: Float = 0.2

    /// tan(angle) between the eye->pinch and eye->Mario directions, or nil when line-of-sight grabbing does
    /// not apply (pinch too close to the eye, or not between the eye and Mario). For diagnostics.
    public static func lineOfSightTan(head: SIMD3<Float>?, pinch: SIMD3<Float>, mario: SIMD3<Float>) -> Float? {
        guard let head else { return nil }
        let toPinch = pinch - head, toMario = mario - head
        let pd = simd_length(toPinch), md = simd_length(toMario)
        guard pd >= lineOfSightMinReachMeters, md > pd else { return nil }
        let a = toPinch / pd, b = toMario / md
        let c = simd_dot(a, b)
        guard c > 0 else { return nil }
        return simd_length(simd_cross(a, b)) / c
    }

    static func isLineOfSightGrab(head: SIMD3<Float>?, pinch: SIMD3<Float>, mario: SIMD3<Float>) -> Bool {
        guard let head else { return false }
        let toPinch = pinch - head
        let toMario = mario - head
        let pinchDist = simd_length(toPinch)
        let marioDist = simd_length(toMario)
        guard pinchDist >= lineOfSightMinReachMeters, marioDist > pinchDist else { return false }
        let a = toPinch / pinchDist
        let b = toMario / marioDist
        let cosAngle = simd_dot(a, b)
        guard cosAngle > 0 else { return false }
        let sinAngle = simd_length(simd_cross(a, b))
        return sinAngle / cosAngle < lineOfSightGrabTan
    }
    public static let windowReturnMarginMeters: Float = 0.02
    public static let pendingTimeoutSeconds: Double = 0.50

    private struct PendingTransition {
        let fromMode: Int32
        let targetMode: Int32
        let deadline: Double
    }

    public private(set) var grabbingLeft: Bool? = nil
    /// Mario's centre in host space as of the last `step` (nil before the first one). Used by the host to
    /// give a pinch near Mario priority over starting a window drag.
    public private(set) var lastMarioHostPos: SIMD3<Float>?
    /// Active hold mode while grabbing (1 = game space, 2 = room space).
    public private(set) var activeHoldMode: Int32 = 0
    /// Frozen at the exact moment a grab starts while Mario is in game (Fix #4).
    public private(set) var grabOriginGamePos: SIMD3<Float> = .zero
    public private(set) var hasGrabOrigin: Bool = false
    /// Last known Mario position while in game (`carryMode == 0`), used as fallback (+100 Y) if no grab origin exists.
    public private(set) var lastInGameMarioPos: SIMD3<Float>? = nil

    private var carryVelocity = HandVelocityEstimator()
    private var pendingTransition: PendingTransition?
    private var lastHoldCamera: Int32 = 0
    private var lastLeftPalmPos: SIMD3<Float>?
    private var lastRightPalmPos: SIMD3<Float>?
    private var hasSeenFirstSnapshot: Bool = false
    private var requestLock = os_unfair_lock_s()
    private var returnToGameRequested: Bool = false

    public init() {}

    /// Thread-safe trigger (e.g. from `UNITY_OPT_BRING_BACK` on the logic thread) to return Mario
    /// to the frozen grab origin in the game world on the next `step(input:)`.
    public func requestReturnToGame() {
        os_unfair_lock_lock(&requestLock)
        returnToGameRequested = true
        os_unfair_lock_unlock(&requestLock)
    }

    /// Resets all hand/carry interaction state and returns logic-thread commands to cleanly
    /// return Mario to the game (if `carryMode != 0`), clear hands, camera hold, cursor, and pinch-A.
    @discardableResult
    public func reset(reason: String, fallbackInGamePos: SIMD3<Float>? = nil) -> [CarryCommand] {
        let returnPos: SIMD3<Float>?
        if hasGrabOrigin {
            returnPos = grabOriginGamePos
        } else if let lastPos = lastInGameMarioPos ?? fallbackInGamePos {
            returnPos = lastPos + SIMD3<Float>(0, 100, 0)
        } else {
            returnPos = nil
        }

        grabbingLeft = nil
        activeHoldMode = 0
        hasGrabOrigin = false
        grabOriginGamePos = .zero
        carryVelocity.reset()
        pendingTransition = nil
        lastHoldCamera = 0
        lastLeftPalmPos = nil
        lastRightPalmPos = nil
        os_unfair_lock_lock(&requestLock)
        returnToGameRequested = false
        os_unfair_lock_unlock(&requestLock)

        return [.resetInteraction(reason: reason, returnGamePos: returnPos)]
    }

    public func reset() {
        _ = reset(reason: "manual")
    }

    public func step(input: CarryInput) -> CarryOutput {
        var commands: [CarryCommand] = []
        var roomSpace = input.roomSpace
        var didLockRoomScale = false

        let snapshot = input.snapshot
        let windowFromHost = input.windowTransform.inverse
        let gameWorldFromHost = input.mapping.hostFromGameWorld.inverse

        if snapshot.carryMode == 0 {
            lastInGameMarioPos = snapshot.marioPosition
        }

        // If a brand-new CarryController starts while Mario is still carried/in room from a previous session,
        // immediately reset back into the game cleanly.
        if !hasSeenFirstSnapshot {
            hasSeenFirstSnapshot = true
            if snapshot.carryMode != 0 {
                let resetCmds = reset(reason: "initial_nonzero_carry")
                pendingTransition = PendingTransition(
                    fromMode: snapshot.carryMode,
                    targetMode: 0,
                    deadline: input.now + Self.pendingTimeoutSeconds
                )
                return CarryOutput(
                    commands: resetCmds,
                    updatedRoomSpace: roomSpace,
                    isGrabbingMario: false,
                    didLockRoomScale: false
                )
            }
        }

        os_unfair_lock_lock(&requestLock)
        let bringBackNow = returnToGameRequested
        returnToGameRequested = false
        os_unfair_lock_unlock(&requestLock)

        if bringBackNow && (snapshot.carryMode != 0 || grabbingLeft != nil) {
            grabbingLeft = nil
            activeHoldMode = 0
            carryVelocity.reset()
            commands.append(.carryTransition(mode: 0, pos: grabOriginGamePos, vel: .zero, fallbackGamePos: nil))
            if lastHoldCamera != 0 {
                commands.append(.holdCamera(0))
                lastHoldCamera = 0
            }
            pendingTransition = PendingTransition(
                fromMode: snapshot.carryMode,
                targetMode: 0,
                deadline: input.now + Self.pendingTimeoutSeconds
            )
            return CarryOutput(
                commands: commands,
                updatedRoomSpace: roomSpace,
                isGrabbingMario: false,
                didLockRoomScale: false
            )
        }

        func hostToGameWorld(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let v = gameWorldFromHost * SIMD4<Float>(p.x, p.y, p.z, 1)
            return SIMD3<Float>(v.x, v.y, v.z)
        }
        func hostVecToGameWorld(_ v: SIMD3<Float>) -> SIMD3<Float> {
            let r = gameWorldFromHost * SIMD4<Float>(v.x, v.y, v.z, 0)
            return SIMD3<Float>(r.x, r.y, r.z)
        }
        func hostToWindowLocal(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let l = windowFromHost * SIMD4<Float>(p.x, p.y, p.z, 1)
            return SIMD3<Float>(l.x, l.y, l.z)
        }

        // Resolve pending discrete transition (Fix #2)
        if let pending = pendingTransition {
            let confirmed: Bool
            if pending.targetMode == 3 {
                // Release from mode 2 -> confirmed when snapshot leaves mode 2 (either 3 accepted or 0 rejected fallback)
                confirmed = (snapshot.carryMode == 3) || (snapshot.carryMode == 0 && pending.fromMode != 0)
            } else {
                confirmed = (snapshot.carryMode == pending.targetMode)
            }
            if confirmed {
                pendingTransition = nil
            } else if input.now >= pending.deadline {
                NSLog("[carry] Pending transition %d -> %d timed out after %.2fs (snapshot carryMode=%d)",
                      pending.fromMode, pending.targetMode, Self.pendingTimeoutSeconds, snapshot.carryMode)
                pendingTransition = nil
            }
        }

        // 1. Palm triangles for room hands & hands reaching into the game window
        var roomHandTris: [Int16] = []
        var gameHandTris: [Int16] = []
        var anyHandInWindow = false

        for hand in [input.leftHand, input.rightHand] where hand.isTracked && !hand.palmPerimeter.isEmpty {
            CarryPalmTriangulator.appendTriangles(
                center: hand.palmCenter,
                perimeter: hand.palmPerimeter,
                toUnits: { roomSpace.hostToRoomUnits($0) },
                into: &roomHandTris
            )
            let local = hostToWindowLocal(hand.palmCenter)
            if local.z < 0.08 && abs(local.x) <= input.windowWidth * 0.55 && abs(local.y) <= input.windowHeight * 0.55 {
                anyHandInWindow = true
                CarryPalmTriangulator.appendTriangles(
                    center: hand.palmCenter,
                    perimeter: hand.palmPerimeter,
                    toUnits: { hostToGameWorld($0) },
                    into: &gameHandTris
                )
            }
        }
        commands.append(.setRoomHands(roomHandTris))
        commands.append(.setGameHands(gameHandTris))

        // 2. Mario center position in ARKit host space (meters)
        let marioCenterOffset = SIMD3<Float>(0, 80, 0)
        let marioInRoom = (snapshot.carryMode >= 2)
        let marioHostPos: SIMD3<Float>
        if marioInRoom {
            marioHostPos = roomSpace.roomUnitsToHost(snapshot.marioPosition + marioCenterOffset)
        } else {
            let p4 = input.mapping.hostFromGameWorld * SIMD4<Float>(
                snapshot.marioPosition.x,
                snapshot.marioPosition.y + 80,
                snapshot.marioPosition.z,
                1
            )
            marioHostPos = SIMD3<Float>(p4.x, p4.y, p4.z)
        }
        lastMarioHostPos = marioHostPos

        // 3. Standing on hand: hold_camera(2) + displace (accumulated in GameLoop)
        let curLeftPalm: SIMD3<Float>? = input.leftHand.isTracked ? input.leftHand.palmCenter : nil
        let curRightPalm: SIMD3<Float>? = input.rightHand.isTracked ? input.rightHand.palmCenter : nil

        let desiredHoldCamera: Int32
        if snapshot.marioOnHand != 0 {
            desiredHoldCamera = 2
            var deltaHost = SIMD3<Float>.zero
            var bestDist = Float.greatestFiniteMagnitude
            if let cur = curLeftPalm, let prev = lastLeftPalmPos {
                let d = simd_distance(cur, marioHostPos)
                if d < bestDist { bestDist = d; deltaHost = cur - prev }
            }
            if let cur = curRightPalm, let prev = lastRightPalmPos {
                let d = simd_distance(cur, marioHostPos)
                if d < bestDist { bestDist = d; deltaHost = cur - prev }
            }
            if simd_length_squared(deltaHost) > 1e-12 {
                let dispUnits = (snapshot.marioOnHand == 1)
                    ? roomSpace.hostVectorToRoomUnits(deltaHost)
                    : hostVecToGameWorld(deltaHost)
                commands.append(.displace(dispUnits))
            }
        } else if anyHandInWindow {
            desiredHoldCamera = 1
        } else {
            desiredHoldCamera = 0
        }
        if desiredHoldCamera != lastHoldCamera {
            lastHoldCamera = desiredHoldCamera
            commands.append(.holdCamera(desiredHoldCamera))
        }
        lastLeftPalmPos = curLeftPalm
        lastRightPalmPos = curRightPalm

        // 4. Active grab state machine (Fix #3: hysteresis + rectangle check for 2->1)
        if let grabLeft = grabbingLeft {
            let hand = grabLeft ? input.leftHand : input.rightHand
            if hand.isTracked && hand.isPinching {
                carryVelocity.push(pos: hand.pinchPosition, time: input.now)
                let local = hostToWindowLocal(hand.pinchPosition)
                let hw = input.windowWidth * 0.5 + Self.windowReturnMarginMeters
                let hh = input.windowHeight * 0.5 + Self.windowReturnMarginMeters

                if activeHoldMode == 1 {
                    // 1 -> 2: crossed in front of window plane (+hysteresis)
                    if local.z >= Self.planeHysteresisMeters {
                        activeHoldMode = 2
                        roomSpace.metersPerGameUnit = input.roomScale ?? input.mapping.metersPerGameUnit
                        didLockRoomScale = true
                    }
                } else if activeHoldMode == 2 {
                    // 2 -> 1: MUST be behind window plane (-hysteresis) AND inside window rectangle + 2 cm
                    if local.z <= -Self.planeHysteresisMeters && abs(local.x) <= hw && abs(local.y) <= hh {
                        activeHoldMode = 1
                    }
                }

                if activeHoldMode == 2 {
                    let rPos = roomSpace.hostToRoomUnits(hand.pinchPosition) - marioCenterOffset
                    commands.append(.carryHold(mode: 2, pos: rPos))
                } else {
                    let gPos = hostToGameWorld(hand.pinchPosition) - marioCenterOffset
                    commands.append(.carryHold(mode: 1, pos: gPos))
                }
            } else {
                // Released! Emit a single discrete transition and enter pending state (Fix #2)
                let velMPS = carryVelocity.velocityMetersPerSecond
                let releaseHost = hand.isTracked ? hand.pinchPosition : marioHostPos
                let fallbackGamePos = grabOriginGamePos
                let fromMode = activeHoldMode

                if activeHoldMode == 2 && input.roomAvailable {
                    let rPos = roomSpace.hostToRoomUnits(releaseHost) - marioCenterOffset
                    let rVel = roomSpace.hostVectorToRoomUnits(velMPS) / 30.0
                    commands.append(.carryTransition(
                        mode: 3,
                        pos: rPos,
                        vel: rVel,
                        fallbackGamePos: fallbackGamePos
                    ))
                    pendingTransition = PendingTransition(
                        fromMode: fromMode,
                        targetMode: 3,
                        deadline: input.now + Self.pendingTimeoutSeconds
                    )
                } else {
                    let gPos = (activeHoldMode == 2)
                        ? fallbackGamePos
                        : (hostToGameWorld(releaseHost) - marioCenterOffset)
                    let gVel = (activeHoldMode == 2)
                        ? SIMD3<Float>.zero
                        : (hostVecToGameWorld(velMPS) / 30.0)
                    commands.append(.carryTransition(
                        mode: 0,
                        pos: gPos,
                        vel: gVel,
                        fallbackGamePos: nil
                    ))
                    pendingTransition = PendingTransition(
                        fromMode: fromMode,
                        targetMode: 0,
                        deadline: input.now + Self.pendingTimeoutSeconds
                    )
                }
                grabbingLeft = nil
                activeHoldMode = 0
                carryVelocity.reset()
            }

            return CarryOutput(
                commands: commands,
                updatedRoomSpace: roomSpace,
                isGrabbingMario: grabbingLeft != nil,
                didLockRoomScale: didLockRoomScale
            )
        }

        // Do not start new transitions from stale snapshots while a transition is pending (Fix #2)
        if pendingTransition != nil {
            return CarryOutput(
                commands: commands,
                updatedRoomSpace: roomSpace,
                isGrabbingMario: false,
                didLockRoomScale: false
            )
        }

        // 5. Start grabbing Mario (Fix #4: freeze grabOriginGamePos at grab start only)
        // Status 1 = a cutscene-group action or hidden. In the room that can only be a stuck action (e.g. the
        // C-up first-person look, Mario staring at the sky): let a grab pull him out of it.
        let grabbable = snapshot.marioStatus == 2 || (snapshot.marioStatus == 1 && snapshot.carryMode == 3)
        if !input.isDraggingWindow && grabbable {
            // Fixed radius: scaling it with the window shrank it to 6 cm for a small (cartridge-opened) window.
            let grabRadius = Self.directGrabRadiusMeters
            for (isLeft, hand) in [(true, input.leftHand), (false, input.rightHand)] {
                if hand.isTracked && hand.isPinching &&
                   (simd_distance(hand.pinchPosition, marioHostPos) < grabRadius ||
                    Self.isLineOfSightGrab(head: input.headPosition, pinch: hand.pinchPosition, mario: marioHostPos)) {
                    grabbingLeft = isLeft
                    if snapshot.carryMode == 0 {
                        grabOriginGamePos = snapshot.marioPosition
                        hasGrabOrigin = true
                        activeHoldMode = 1
                        let gPos = hostToGameWorld(hand.pinchPosition) - marioCenterOffset
                        commands.append(.carryHold(mode: 1, pos: gPos))
                    } else {
                        activeHoldMode = 2
                        let rPos = roomSpace.hostToRoomUnits(hand.pinchPosition) - marioCenterOffset
                        commands.append(.carryHold(mode: 2, pos: rPos))
                    }
                    carryVelocity.reset()
                    carryVelocity.push(pos: hand.pinchPosition, time: input.now)
                    return CarryOutput(
                        commands: commands,
                        updatedRoomSpace: roomSpace,
                        isGrabbingMario: true,
                        didLockRoomScale: false
                    )
                }
            }
        }

        // 6. Walk back through portal window (Fix #2: pending state guarantees carry(0) is sent ONCE)
        if snapshot.carryMode == 3 {
            let marioFeetHost = roomSpace.roomUnitsToHost(snapshot.marioPosition)
            let local = hostToWindowLocal(marioFeetHost)
            if local.z < -0.02 && abs(local.x) <= input.windowWidth * 0.5 && abs(local.y) <= input.windowHeight * 0.5 {
                let gPos = hostToGameWorld(marioFeetHost)
                let velHost4 = roomSpace.hostFromRoomMeters * SIMD4<Float>(
                    snapshot.marioVelocity.x * roomSpace.metersPerGameUnit,
                    snapshot.marioVelocity.y * roomSpace.metersPerGameUnit,
                    snapshot.marioVelocity.z * roomSpace.metersPerGameUnit,
                    0
                )
                let gVel = hostVecToGameWorld(SIMD3<Float>(velHost4.x, velHost4.y, velHost4.z))
                commands.append(.carryTransition(mode: 0, pos: gPos, vel: gVel, fallbackGamePos: nil))
                pendingTransition = PendingTransition(
                    fromMode: 3,
                    targetMode: 0,
                    deadline: input.now + Self.pendingTimeoutSeconds
                )
            }
        }

        return CarryOutput(
            commands: commands,
            updatedRoomSpace: roomSpace,
            isGrabbingMario: false,
            didLockRoomScale: false
        )
    }
}
