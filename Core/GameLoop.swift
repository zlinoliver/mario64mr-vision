import Darwin
import Foundation
import os

/// Immutable copy of a texture uploaded by sm64ex. Only allocated when `version` changes.
public final class SM64TextureData: Sendable {
    public let id: UInt32
    public let width: Int
    public let height: Int
    public let version: Int32
    public let rgba: Data

    public init(id: UInt32, width: Int, height: Int, version: Int32, rgba: Data) {
        self.id = id
        self.width = width
        self.height = height
        self.version = version
        self.rgba = rgba
    }
}

/// Thread-safe store holding the latest copied RGBA data per texture ID.
/// Ensures that even if a snapshot is skipped, the renderer always sees the latest texture pixels.
public final class SM64TextureStore: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var textures: [UInt32: SM64TextureData] = [:]

    public init() {}

    public func store(_ texture: SM64TextureData) {
        os_unfair_lock_lock(&lock)
        textures[texture.id] = texture
        os_unfair_lock_unlock(&lock)
    }

    public func get(id: UInt32) -> SM64TextureData? {
        os_unfair_lock_lock(&lock)
        let tex = textures[id]
        os_unfair_lock_unlock(&lock)
        return tex
    }
}

/// Immutable snapshot of one rendered game frame plus post-tick Mario & room state.
public final class FrameSnapshot: @unchecked Sendable {
    public let sequence: UInt64
    public let timestamp: Double
    public let stage: Int32
    public let bridgeError: Int32
    public let skyBackground: Int32
    public let skyColor: Int32
    public let marioStatus: Int32
    public let marioPosition: SIMD3<Float>
    public let marioVelocity: SIMD3<Float>
    public let marioFaceYaw: Float
    public let marioHealth: Float
    public let carryMode: Int32
    public let marioOnHand: Int32
    public let roomSurfaceCount: Int32
    public let batches: [SM64UnityBatch]
    public let vertices: [Float]
    public let projections: [Float]
    public let camera: [Float]
    public let tags: [Int32]
    /// (textureID, version) pairs referenced by batches in this snapshot.
    public let usedTextures: [(id: UInt32, version: Int32)]

    public init(
        sequence: UInt64,
        timestamp: Double,
        stage: Int32,
        bridgeError: Int32 = 0,
        skyBackground: Int32,
        skyColor: Int32,
        marioStatus: Int32 = 0,
        marioPosition: SIMD3<Float> = .zero,
        marioVelocity: SIMD3<Float> = .zero,
        marioFaceYaw: Float = 0,
        marioHealth: Float = 0,
        carryMode: Int32 = 0,
        marioOnHand: Int32 = 0,
        roomSurfaceCount: Int32 = 0,
        batches: [SM64UnityBatch],
        vertices: [Float],
        projections: [Float],
        camera: [Float],
        tags: [Int32],
        usedTextures: [(id: UInt32, version: Int32)]
    ) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.stage = stage
        self.bridgeError = bridgeError
        self.skyBackground = skyBackground
        self.skyColor = skyColor
        self.marioStatus = marioStatus
        self.marioPosition = marioPosition
        self.marioVelocity = marioVelocity
        self.marioFaceYaw = marioFaceYaw
        self.marioHealth = marioHealth
        self.carryMode = carryMode
        self.marioOnHand = marioOnHand
        self.roomSurfaceCount = roomSurfaceCount
        self.batches = batches
        self.vertices = vertices
        self.projections = projections
        self.camera = camera
        self.tags = tags
        self.usedTextures = usedTextures
    }
}

/// Configurable snapshot ring buffer (capacity >= 2*N). The lock is only held for pointer swaps
/// (nanoseconds), so the render thread never waits on logic thread simulation or copying.
public final class SnapshotRingBuffer: @unchecked Sendable {
    public let capacity: Int
    private var lock = os_unfair_lock_s()
    private var slots: [FrameSnapshot?]
    private var writeIndex: Int = 0

    public init(capacity: Int = 8) {
        self.capacity = max(3, capacity)
        self.slots = Array(repeating: nil, count: self.capacity)
    }

    public func push(_ snapshot: FrameSnapshot) {
        os_unfair_lock_lock(&lock)
        slots[writeIndex] = snapshot
        writeIndex = (writeIndex + 1) % capacity
        os_unfair_lock_unlock(&lock)
    }

    /// Returns the latest snapshot with `timestamp <= targetTime`.
    /// If all available snapshots are newer than `targetTime`, falls back to the oldest available snapshot.
    public func select(for targetTime: Double) -> FrameSnapshot? {
        os_unfair_lock_lock(&lock)
        let copy = slots
        os_unfair_lock_unlock(&lock)

        var best: FrameSnapshot?
        var oldest: FrameSnapshot?
        for cand in copy {
            guard let snap = cand else { continue }
            if oldest == nil || snap.timestamp < oldest!.timestamp {
                oldest = snap
            }
            if snap.timestamp <= targetTime {
                if best == nil || snap.timestamp > best!.timestamp {
                    best = snap
                }
            }
        }
        return best ?? oldest
    }
}

/// High-precision mach_absolute_time clock helper.
public enum MachClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    public static func nowTicks() -> UInt64 {
        mach_absolute_time()
    }

    public static func ticksToSeconds(_ ticks: UInt64) -> Double {
        let nanos = (Double(ticks) * Double(timebase.numer)) / Double(timebase.denom)
        return nanos * 1e-9
    }

    public static func secondsToTicks(_ seconds: Double) -> UInt64 {
        let nanos = seconds * 1e9
        return UInt64((nanos * Double(timebase.denom)) / Double(timebase.numer))
    }

    public static func nowSeconds() -> Double {
        ticksToSeconds(nowTicks())
    }
}

/// Execution counters for queued bridge commands (used for diagnostics and `--verify-carry-host`).
public struct CommandExecutionStats: Sendable {
    public var carry0: Int = 0
    public var carry1: Int = 0
    public var carry2: Int = 0
    public var carry3: Int = 0
    public var carry3RejectedFallback: Int = 0
    public var displace: Int = 0
    public var holdCamera: Int = 0
    public var roomHands: Int = 0
    public var gameHands: Int = 0
    public var roomMesh: Int = 0
}

/// Dedicated 30 Hz logic loop thread driving `SM64Bridge`, audio output, and snapshot production.
public final class GameLoop: @unchecked Sendable {
    public let bridge: SM64Bridge
    public let audio: AudioOutput?
    public let input: InputManager
    public let optionsManager: SM64OptionsManager?
    public let ringBuffer: SnapshotRingBuffer
    public let textureStore = SM64TextureStore()
    /// Pre-resolved static skybox tile paths (10 backgrounds x 80 tiles) so render threads never call the C bridge.
    public let skyTilePaths: [[String?]]

    private var thread: Thread?
    private var runningLock = os_unfair_lock_s()
    private var isRunning = false
    private var isPaused = false
    private var hasAppliedInitialOptions = false
    private var _subframesPerTick: Int

    public var subframesPerTick: Int {
        os_unfair_lock_lock(&runningLock)
        let v = _subframesPerTick
        os_unfair_lock_unlock(&runningLock)
        return v
    }

    /// Dynamically updates `N = round(refreshRate / 30)` at runtime without restarting the game or audio.
    public func setSubframesPerTick(_ n: Int) {
        let clamped = max(1, min(6, n))
        os_unfair_lock_lock(&runningLock)
        let old = _subframesPerTick
        _subframesPerTick = clamped
        os_unfair_lock_unlock(&runningLock)
        if old != clamped {
            NSLog("[logic] Updated subframesPerTick N: %d -> %d (ringBuffer capacity=%d)", old, clamped, ringBuffer.capacity)
        }
    }

    private var nextSequence: UInt64 = 1
    private var copiedTextureVersions: [UInt32: Int32] = [:]
    private var loggedBridgeError = false

    // Command queue: coalesced latest-wins slots + accumulated displace + FIFO discrete commands.
    private var commandLock = os_unfair_lock_s()
    private var latestBillboards: (enabled: Bool, eye: SIMD3<Float>, up: SIMD3<Float>)?
    private var latestRoomHands: [Int16]?
    private var latestGameHands: [Int16]?
    private var latestCursor: (enabled: Bool, x: Float, y: Float)?
    private var latestHandDepth: Float?
    private var menuPinchAButton: Bool = false
    /// Stick remap used only while Mario is in the room (`carryMode == 3`), see `RoomStickMapping`.
    private var roomStickMatrix: RoomStickMapping.Matrix?
    private var roomInputFrozen = false
    private var _currentButtons: UInt16 = 0
    private var _appliedCursorEnabled: Bool = false
    private var transitionEpoch: UInt64 = 0
    private var latestCarryHold: (mode: Int32, pos: SIMD3<Float>, epoch: UInt64)?
    private var accumulatedDisplace: SIMD3<Float> = .zero
    private var hasPendingDisplace: Bool = false
    private var discreteCommands: [(epoch: UInt64, action: (SM64Bridge) -> Void)] = []
    private var _execStats = CommandExecutionStats()
    /// Logic-thread-only cache of Mario's last known position while in game (`carryMode == 0`).
    private var lastInGameMarioPos: SIMD3<Float>?
    private var lastReturnMarioPressed = false
    private var roomCutsceneSince: Double?

    public var isMenuCursorActive: Bool {
        os_unfair_lock_lock(&commandLock)
        let active = _appliedCursorEnabled
        os_unfair_lock_unlock(&commandLock)
        return active
    }

    public var isMenuPinchActive: Bool {
        os_unfair_lock_lock(&commandLock)
        let active = menuPinchAButton
        os_unfair_lock_unlock(&commandLock)
        return active
    }

    public var commandStats: CommandExecutionStats {
        os_unfair_lock_lock(&commandLock)
        let s = _execStats
        os_unfair_lock_unlock(&commandLock)
        return s
    }

    public func resetCommandStats() {
        os_unfair_lock_lock(&commandLock)
        _execStats = CommandExecutionStats()
        os_unfair_lock_unlock(&commandLock)
    }

    private var lastSkyBackground: Int32 = -1
    private var lastSkyColor: Int32 = 1
    private var roomSurfaceCount: Int32 = 0

    public private(set) var totalTicks: UInt64 = 0

    public init(
        bridge: SM64Bridge,
        input: InputManager,
        audio: AudioOutput?,
        refreshRate: Double = 60.0,
        optionsManager: SM64OptionsManager? = nil
    ) {
        self.bridge = bridge
        self.input = input
        self.audio = audio
        self.optionsManager = optionsManager
        let n = max(1, min(6, Int((refreshRate / 30.0).rounded())))
        self._subframesPerTick = n
        self.ringBuffer = SnapshotRingBuffer(capacity: max(12, 2 * n))
        var tiles: [[String?]] = []
        tiles.reserveCapacity(10)
        for bg in Int32(0)..<10 {
            var row: [String?] = []
            row.reserveCapacity(80)
            for idx in Int32(0)..<80 {
                row.append(bridge.skyTilePath(background: bg, index: idx))
            }
            tiles.append(row)
        }
        self.skyTilePaths = tiles
    }

    /// Submits a discrete bridge mutation closure to run on the logic thread before the next tick.
    public func enqueue(_ command: @escaping (SM64Bridge) -> Void) {
        os_unfair_lock_lock(&commandLock)
        discreteCommands.append((transitionEpoch, command))
        os_unfair_lock_unlock(&commandLock)
    }

    /// Dispatches structured `CarryController` commands using coalescing (latest-wins for hold/hands,
    /// additive accumulation for displace, FIFO for discrete transitions with epoch ordering).
    public func dispatch(_ commands: [CarryCommand]) {
        guard !commands.isEmpty else { return }
        os_unfair_lock_lock(&commandLock)
        for cmd in commands {
            switch cmd {
            case .setRoomHands(let tris):
                latestRoomHands = tris
            case .setGameHands(let tris):
                latestGameHands = tris
            case .holdCamera(let mode):
                discreteCommands.append((transitionEpoch, { [weak self] bridge in
                    bridge.holdCamera(mode)
                    self?.incrementStat { $0.holdCamera += 1 }
                }))
            case .displace(let delta):
                accumulatedDisplace += delta
                hasPendingDisplace = true
            case .carryHold(let mode, let pos):
                latestCarryHold = (mode, pos, transitionEpoch)
            case .carryTransition(let mode, let pos, let vel, let fallback):
                // Advance epoch and supersede any earlier hold so a subsequent re-grab executes AFTER this transition
                transitionEpoch &+= 1
                let epoch = transitionEpoch
                latestCarryHold = nil
                discreteCommands.append((epoch, { [weak self] bridge in
                    let ok = bridge.carry(mode: mode, pos: pos, vel: vel)
                    self?.incrementStat {
                        switch mode {
                        case 0: $0.carry0 += 1
                        case 1: $0.carry1 += 1
                        case 2: $0.carry2 += 1
                        case 3: $0.carry3 += 1
                        default: break
                        }
                    }
                    if mode == 3 && !ok, let fb = fallback {
                        NSLog("[carry] carry(3) rejected (no room floor); returning Mario to grab origin (%.1f, %.1f, %.1f)",
                              fb.x, fb.y, fb.z)
                        _ = bridge.carry(mode: 0, pos: fb, vel: .zero)
                        self?.incrementStat {
                            $0.carry3RejectedFallback += 1
                            $0.carry0 += 1
                        }
                    }
                }))
            case .resetInteraction(let reason, let returnGamePos):
                transitionEpoch &+= 1
                let epoch = transitionEpoch
                latestCarryHold = nil
                latestRoomHands = nil
                latestGameHands = nil
                latestCursor = nil
                latestHandDepth = nil
                menuPinchAButton = false
                accumulatedDisplace = .zero
                hasPendingDisplace = false
                discreteCommands.append((epoch, { [weak self] bridge in
                    let prevMode = bridge.carryMode
                    if prevMode != 0 {
                        let targetPos = returnGamePos ?? ((self?.lastInGameMarioPos ?? .zero) + SIMD3<Float>(0, 100, 0))
                        _ = bridge.carry(mode: 0, pos: targetPos, vel: .zero)
                        self?.incrementStat { $0.carry0 += 1 }
                    }
                    bridge.holdCamera(0)
                    self?.incrementStat { $0.holdCamera += 1 }
                    bridge.setRoomHands([])
                    self?.incrementStat { $0.roomHands += 1 }
                    bridge.setGameHands([])
                    self?.incrementStat { $0.gameHands += 1 }
                    bridge.setCursor(enabled: false, x: 0, y: 0)
                    bridge.setHandDepth(0)
                    if let self {
                        os_unfair_lock_lock(&self.commandLock)
                        self._appliedCursorEnabled = false
                        self.menuPinchAButton = false
                        os_unfair_lock_unlock(&self.commandLock)
                    }
                    NSLog("[carry] Reset interaction state (reason=%@, prevCarryMode=%d)", reason, prevMode)
                }))
            }
        }
        os_unfair_lock_unlock(&commandLock)
    }

    /// Convenience helper to enqueue a full interaction reset (mode switch, immersive dismiss, app background).
    public func enqueueInteractionReset(reason: String, returnGamePos: SIMD3<Float>? = nil) {
        dispatch([.resetInteraction(reason: reason, returnGamePos: returnGamePos)])
    }

    private func incrementStat(_ update: (inout CommandExecutionStats) -> Void) {
        os_unfair_lock_lock(&commandLock)
        update(&_execStats)
        os_unfair_lock_unlock(&commandLock)
    }

    /// Thread-safe room mesh submission executed on the logic thread.
    public func enqueueRoomMesh(_ triangles: [Int16], completion: ((Int32) -> Void)? = nil) {
        enqueue { [weak self] bridge in
            let t0 = MachClock.nowSeconds()
            let count = bridge.setRoomMesh(triangles)
            let ms = (MachClock.nowSeconds() - t0) * 1000.0
            if ms > 4.0 {
                // Runs on the 30 Hz logic thread (33 ms budget); log costly submissions.
                NSLog("[room] room_mesh took %.1f ms on the logic thread (%d tris)", ms, triangles.count / 9)
            }
            if count >= 0 {
                self?.roomSurfaceCount = count
            }
            self?.incrementStat { $0.roomMesh += 1 }
            completion?(count)
        }
    }

    /// Throws Mario, running in the room, `height` game units up (parkour bounce pads), keeping his run.
    /// Going through "held" makes the game start a fall with the given velocity (sm64unity_carry).
    public func launchMarioInRoom(heightUnits height: Float) {
        enqueue { bridge in
            guard bridge.carryMode == 3 else { return }
            let s = bridge.readMarioState().state
            let pos = SIMD3<Float>(s[0], s[1], s[2])
            // Free fall loses 4 units/tick per tick: v = sqrt(2 * 4 * h).
            let up = min(140, (8 * max(0, height)).squareRoot())
            _ = bridge.carry(mode: 2, pos: pos, vel: .zero)
            if !bridge.carry(mode: 3, pos: pos, vel: SIMD3(s[3], up, s[5])) {
                NSLog("[parkour] bounce: no room floor under Mario")
            }
        }
    }

    /// Moves Mario, running in the room, to another place there (parkour pipes).
    public func moveMarioInRoom(to pos: SIMD3<Float>) {
        enqueue { bridge in
            guard bridge.carryMode == 3 else { return }
            _ = bridge.carry(mode: 2, pos: pos, vel: .zero)
            if !bridge.carry(mode: 3, pos: pos, vel: .zero) { NSLog("[parkour] pipe: no room floor at the other end") }
        }
    }

    /// While set, the controller does nothing as long as Mario is in the room.
    public func setRoomInputFrozen(_ frozen: Bool) {
        os_unfair_lock_lock(&commandLock)
        roomInputFrozen = frozen
        os_unfair_lock_unlock(&commandLock)
    }

    /// N64 buttons of the latest tick.
    public var currentButtons: UInt16 {
        os_unfair_lock_lock(&commandLock)
        defer { os_unfair_lock_unlock(&commandLock) }
        return _currentButtons
    }

    /// Sets (or clears) the stick remap applied while Mario runs in the real room.
    public func setRoomStickMatrix(_ m: RoomStickMapping.Matrix?) {
        os_unfair_lock_lock(&commandLock)
        roomStickMatrix = m
        os_unfair_lock_unlock(&commandLock)
    }

    /// Thread-safe update of billboard orientation (coalesced latest-wins per tick).
    public func updateBillboards(enabled: Bool, eyeInGameView: SIMD3<Float>, upInGameView: SIMD3<Float>) {
        os_unfair_lock_lock(&commandLock)
        latestBillboards = (enabled, eyeInGameView, upInGameView)
        os_unfair_lock_unlock(&commandLock)
    }

    /// Stage 4 Part B: Thread-safe update of menu/Goddard cursor, hand depth, and pinch-as-A (coalesced latest-wins).
    public func updateMenuCursor(enabled: Bool, x: Float, y: Float, depth: Float, pinchA: Bool) {
        os_unfair_lock_lock(&commandLock)
        latestCursor = (enabled, x, y)
        latestHandDepth = depth
        menuPinchAButton = pinchA
        os_unfair_lock_unlock(&commandLock)
    }

    /// Drains all coalesced slots, accumulated displace, and FIFO discrete commands on the logic thread.
    /// Also callable synchronously in headless Mac tests (`--verify-carry-host`).
    public func drainAndApplyCommands() {
        os_unfair_lock_lock(&commandLock)
        let bb = latestBillboards; latestBillboards = nil
        let rHands = latestRoomHands; latestRoomHands = nil
        let gHands = latestGameHands; latestGameHands = nil
        let cursor = latestCursor; latestCursor = nil
        let hDepth = latestHandDepth; latestHandDepth = nil
        let hold = latestCarryHold; latestCarryHold = nil
        let disp = hasPendingDisplace ? accumulatedDisplace : nil
        accumulatedDisplace = .zero
        hasPendingDisplace = false
        let discrete = discreteCommands
        discreteCommands.removeAll(keepingCapacity: true)
        os_unfair_lock_unlock(&commandLock)

        if let bb {
            bridge.setBillboards(enabled: bb.enabled, eye: bb.eye, up: bb.up)
        }
        if let cursor {
            bridge.setCursor(enabled: cursor.enabled, x: cursor.x, y: cursor.y)
            os_unfair_lock_lock(&commandLock)
            _appliedCursorEnabled = cursor.enabled
            os_unfair_lock_unlock(&commandLock)
        }
        if let hDepth {
            bridge.setHandDepth(hDepth)
        }
        if let rHands {
            bridge.setRoomHands(rHands)
            incrementStat { $0.roomHands += 1 }
        }
        if let gHands {
            bridge.setGameHands(gHands)
            incrementStat { $0.gameHands += 1 }
        }
        if let disp {
            bridge.displace(disp)
            incrementStat { $0.displace += 1 }
        }
        if let hold {
            // Run all discrete commands from epochs <= hold.epoch BEFORE applying the hold,
            // preserving exact causal order when a release (transition) and re-grab (hold) share one tick.
            var splitIdx = 0
            while splitIdx < discrete.count && discrete[splitIdx].epoch <= hold.epoch {
                discrete[splitIdx].action(bridge)
                splitIdx += 1
            }
            _ = bridge.carry(mode: hold.mode, pos: hold.pos, vel: .zero)
            incrementStat {
                if hold.mode == 1 { $0.carry1 += 1 }
                else if hold.mode == 2 { $0.carry2 += 1 }
            }
            while splitIdx < discrete.count {
                discrete[splitIdx].action(bridge)
                splitIdx += 1
            }
        } else {
            for cmd in discrete {
                cmd.action(bridge)
            }
        }
    }

    public func start() {
        os_unfair_lock_lock(&runningLock)
        if isRunning {
            os_unfair_lock_unlock(&runningLock)
            return
        }
        isRunning = true
        os_unfair_lock_unlock(&runningLock)

        audio?.start()

        let t = Thread { [weak self] in
            self?.runLoop()
        }
        t.name = "SM64LogicThread"
        t.qualityOfService = .userInteractive
        self.thread = t
        t.start()
    }

    public func stop() {
        os_unfair_lock_lock(&runningLock)
        isRunning = false
        isPaused = false
        os_unfair_lock_unlock(&runningLock)
        audio?.stop()
    }

    public func pause() {
        os_unfair_lock_lock(&runningLock)
        let changed = !isPaused
        isPaused = true
        os_unfair_lock_unlock(&runningLock)
        if changed {
            audio?.stop()
            NSLog("[logic] GameLoop paused")
        }
    }

    public func resume() {
        os_unfair_lock_lock(&runningLock)
        let changed = isPaused
        isPaused = false
        os_unfair_lock_unlock(&runningLock)
        if changed {
            audio?.start()
            NSLog("[logic] GameLoop resumed")
        }
    }

    private func shouldContinue() -> Bool {
        os_unfair_lock_lock(&runningLock)
        let v = isRunning
        os_unfair_lock_unlock(&runningLock)
        return v
    }

    private func checkPaused() -> Bool {
        os_unfair_lock_lock(&runningLock)
        let v = isPaused
        os_unfair_lock_unlock(&runningLock)
        return v
    }

    private func runLoop() {
        let tickIntervalTicks = MachClock.secondsToTicks(1.0 / 30.0)
        var nextDeadline = MachClock.nowTicks()
        let interpolates = bridge.interpolates

        // Restore persisted options on the logic thread before the very first tick.
        if !hasAppliedInitialOptions {
            hasAppliedInitialOptions = true
            optionsManager?.applyInitialOptions(to: bridge)
        }

        while shouldContinue() {
            if checkPaused() {
                // Still drain any pending reset commands while paused so Mario & hands reset immediately.
                drainAndApplyCommands()
                Thread.sleep(forTimeInterval: 0.016)
                nextDeadline = MachClock.nowTicks()
                continue
            }
            let t0Ticks = MachClock.nowTicks()
            let t0Sec = MachClock.ticksToSeconds(t0Ticks)

            let inputState = input.poll()
            if let audio {
                bridge.setAudioBuffered(frames: audio.bufferedFrames)
            } else {
                bridge.setAudioBuffered(frames: 1100)
            }

            // Drain all coalesced slots, accumulated displace, and FIFO discrete commands before ticking.
            drainAndApplyCommands()

            os_unfair_lock_lock(&commandLock)
            let pinchA = menuPinchAButton
            let stickMatrix = roomStickMatrix
            let frozen = roomInputFrozen
            _currentButtons = inputState.buttons
            os_unfair_lock_unlock(&commandLock)
            let currentStage = bridge.stage
            let effectiveButtons: UInt16 = (pinchA && (currentStage == 1 || currentStage == 2))
                ? (inputState.buttons | N64Button.a.rawValue)
                : inputState.buttons

            // Fallback only (the Lakitu intro no longer starts while he is out): stuck in a cutscene for 1 s.
            if let since = roomCutsceneSince, MachClock.nowSeconds() - since > 1.0, bridge.carryMode == 3 {
                let pos = lastInGameMarioPos ?? .zero   // on the ground he was taken from (a cutscene action has no gravity)
                _ = bridge.carry(mode: 0, pos: pos, vel: .zero)
                incrementStat { $0.carry0 += 1 }
                roomCutsceneSince = nil
                NSLog("[carry] Cutscene/dialog started while Mario was in the room: sent him back into the game")
            }
            // Y / Triangle: Mario running in the room jumps back into the game, where he was taken from.
            if inputState.returnMario && !lastReturnMarioPressed && bridge.carryMode == 3 && !bridge.menuActive {
                let pos = (lastInGameMarioPos ?? .zero) + SIMD3<Float>(0, 100, 0)
                _ = bridge.carry(mode: 0, pos: pos, vel: .zero)
                incrementStat { $0.carry0 += 1 }
                NSLog("[carry] Return button: Mario back into the game at (%.0f, %.0f, %.0f)", pos.x, pos.y, pos.z)
            }
            lastReturnMarioPressed = inputState.returnMario
            var stickX = inputState.stickX, stickY = inputState.stickY
            var buttons = effectiveButtons
            // Only while Mario actually runs in the room: a pause menu or dialog needs the raw stick (the remap
            // made the pause menu cursor unmovable) and the C buttons.
            if bridge.carryMode == 3 && !bridge.menuActive {
                if let m = stickMatrix {
                    (stickX, stickY) = RoomStickMapping.apply(m, stickX: stickX, stickY: stickY)
                }
                // The game camera is frozen while Mario is in the room, so the C buttons do nothing useful there;
                // C-up even traps him in the first-person look (staring at the sky, stick no longer moves him).
                let cMask = N64Button.cUp.rawValue | N64Button.cDown.rawValue | N64Button.cLeft.rawValue | N64Button.cRight.rawValue
                buttons &= ~cMask
                if frozen { (buttons, stickX, stickY) = (0, 0, 0) }
            }
            let ok = bridge.tick(buttons: buttons, stickX: stickX, stickY: stickY)
            if !ok || bridge.error != 0 {
                if !loggedBridgeError {
                    loggedBridgeError = true
                    NSLog("[logic] sm64unity_tick failed (ok=%d err=%d); stopping GameLoop", ok ? 1 : 0, bridge.error)
                }
                stop()
                break
            }

            optionsManager?.syncFromBridge(bridge)

            if let audio {
                let pcm = bridge.readAudio()
                if let base = pcm.baseAddress, pcm.count > 0 {
                    audio.ringBuffer.push(interleavedInt16: base, sampleCount: pcm.count)
                }
            }

            let sky = bridge.readSky()
            lastSkyBackground = sky.background
            lastSkyColor = sky.color

            if !interpolates || subframesPerTick <= 1 {
                let snap = captureSnapshot(timestamp: t0Sec, skyBackground: lastSkyBackground, skyColor: lastSkyColor)
                ringBuffer.push(snap)
            } else if subframesPerTick == 2 {
                let snapInterp = captureSnapshot(timestamp: t0Sec, skyBackground: lastSkyBackground, skyColor: lastSkyColor)
                ringBuffer.push(snapInterp)

                let rok = bridge.renderCurrent()
                if !rok || bridge.error != 0 {
                    if !loggedBridgeError {
                        loggedBridgeError = true
                        NSLog("[logic] sm64unity_render_current failed (ok=%d err=%d); stopping GameLoop", rok ? 1 : 0, bridge.error)
                    }
                    stop()
                    break
                }
                let snapCurrent = captureSnapshot(timestamp: t0Sec + (1.0 / 60.0), skyBackground: lastSkyBackground, skyColor: lastSkyColor)
                ringBuffer.push(snapCurrent)
            } else {
                let n = subframesPerTick
                let subInterval = 1.0 / (30.0 * Double(n))
                var failed = false
                for k in 1...n {
                    let t = Float(k) / Float(n)
                    let rok = bridge.renderAt(t)
                    if !rok || bridge.error != 0 {
                        if !loggedBridgeError {
                            loggedBridgeError = true
                            NSLog("[logic] sm64unity_render_at(%.3f) failed (ok=%d err=%d); stopping GameLoop", t, rok ? 1 : 0, bridge.error)
                        }
                        stop()
                        failed = true
                        break
                    }
                    let snap = captureSnapshot(
                        timestamp: t0Sec + Double(k - 1) * subInterval,
                        skyBackground: lastSkyBackground,
                        skyColor: lastSkyColor
                    )
                    ringBuffer.push(snap)
                }
                if failed { break }
            }

            totalTicks += 1

            nextDeadline &+= tickIntervalTicks
            let now = MachClock.nowTicks()
            if nextDeadline > now {
                mach_wait_until(nextDeadline)
            } else if now &- nextDeadline > tickIntervalTicks * 3 {
                // Fell far behind (e.g. debugger pause); resync deadline.
                nextDeadline = now
            }
        }
    }

    /// Captures a snapshot from the current bridge output. Also usable synchronously in headless mode.
    public func captureSnapshot(timestamp: Double, skyBackground: Int32? = nil, skyColor: Int32? = nil) -> FrameSnapshot {
        let skyBg: Int32
        let skyCol: Int32
        if let sb = skyBackground, let sc = skyColor {
            skyBg = sb
            skyCol = sc
        } else {
            let s = bridge.readSky()
            skyBg = s.background
            skyCol = s.color
        }

        let batchBuf = bridge.readBatches()
        let batches = Array(batchBuf)
        let vertices = Array(bridge.readVertices())
        let projections = Array(bridge.readProjections(batchCount: batches.count))
        let camera = bridge.readCamera()
        let tags = Array(bridge.readTags(batchCount: batches.count))

        var usedMap: [UInt32: Int32] = [:]
        usedMap.reserveCapacity(32)

        for b in batches {
            for texId in [b.texture0, b.texture1] where texId != 0 {
                if usedMap[texId] != nil { continue }
                if let info = bridge.readTexture(id: texId) {
                    usedMap[texId] = info.version
                    if copiedTextureVersions[texId] != info.version {
                        let byteCount = info.width * info.height * 4
                        let data = Data(bytes: info.pixels, count: byteCount)
                        textureStore.store(SM64TextureData(
                            id: texId,
                            width: info.width,
                            height: info.height,
                            version: info.version,
                            rgba: data
                        ))
                        copiedTextureVersions[texId] = info.version
                    }
                }
            }
        }

        let usedTextures = usedMap.map { (id: $0.key, version: $0.value) }
        let seq = nextSequence
        nextSequence += 1

        let mario = bridge.readMarioState()
        let mPos = SIMD3<Float>(mario.state[0], mario.state[1], mario.state[2])
        let mVel = SIMD3<Float>(mario.state[3], mario.state[4], mario.state[5])
        let curCarryMode = bridge.carryMode
        if curCarryMode == 0 && mario.status >= 1 {
            lastInGameMarioPos = mPos
        }
        // A cutscene or dialog the game starts while Mario is out in the room (e.g. the Lakitu intro on the
        // castle grounds) waits on the game camera, which is frozen while he is out: Mario froze, staring
        // up, until sent back by hand. Note it; the next tick sends him back so the scene plays in the window.
        // (Status 1 only: the pause menu also counts as "menu active" and must not send him back.)
        if curCarryMode == 3 && mario.status == 1 {
            if roomCutsceneSince == nil { roomCutsceneSince = MachClock.nowSeconds() }
        } else {
            roomCutsceneSince = nil
        }

        return FrameSnapshot(
            sequence: seq,
            timestamp: timestamp,
            stage: bridge.stage,
            bridgeError: bridge.error,
            skyBackground: skyBg,
            skyColor: skyCol,
            marioStatus: mario.status,
            marioPosition: mPos,
            marioVelocity: mVel,
            marioFaceYaw: mario.state[6],
            marioHealth: mario.state[7],
            carryMode: curCarryMode,
            marioOnHand: bridge.marioOnHand,
            roomSurfaceCount: roomSurfaceCount,
            batches: batches,
            vertices: vertices,
            projections: projections,
            camera: camera,
            tags: tags,
            usedTextures: usedTextures
        )
    }
}
