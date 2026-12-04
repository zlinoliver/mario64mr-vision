import Foundation
import simd

/// Fix #6: Headless Mac verification of `CarryController` + `GameLoop` coalescing/pending state
/// against the REAL SM64 game library at simulated 90 Hz display cadence (N=3, delayed ring buffer).
enum CarryHostVerifier {
    static func run(baseZipURL: URL) -> Int32 {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("mario64mr-carry-host-\(ProcessInfo.processInfo.processIdentifier)")
        try? fm.removeItem(at: tempDir)
        defer { try? fm.removeItem(at: tempDir) }

        do {
            let savePath = try SM64DataManager.prepareData(baseZipURL: baseZipURL, saveDirectory: tempDir)
            let bridge = SM64Bridge()
            guard bridge.initialize(savePath: savePath), bridge.error == 0 else {
                fputs("ERROR: sm64unity_init failed (err=\(bridge.error))\n", stderr)
                return 1
            }
            bridge.setMRGeometry(enabled: true)

            let input = InputManager()
            let gameLoop = GameLoop(bridge: bridge, input: input, audio: nil, refreshRate: 90.0)
            let controller = CarryController()

            // Simulated clocks: 90 Hz display (dt = 1/90), 30 Hz logic (every 3 display frames)
            let displayDt = 1.0 / 90.0
            let leadSec = 0.033
            let selectDelay = leadSec + (1.0 / 90.0) + 0.002 // Matches Fix #7 formula
            var simTime: Double = 1.0
            var tickCount = 0

            func runOneLogicTick(buttons: UInt16 = 0, sx: Int8 = 0, sy: Int8 = 0) {
                gameLoop.drainAndApplyCommands()
                bridge.setAudioBuffered(frames: 1100)
                _ = bridge.tick(buttons: buttons, stickX: sx, stickY: sy)
                let sky = bridge.readSky()
                for k in 1...3 {
                    _ = bridge.renderAt(Float(k) / 3.0)
                    let snap = gameLoop.captureSnapshot(
                        timestamp: simTime + Double(k - 1) * displayDt,
                        skyBackground: sky.background,
                        skyColor: sky.color
                    )
                    gameLoop.ringBuffer.push(snap)
                }
                tickCount += 1
            }

            // Boot to controllable Mario in Castle Grounds (stage 3)
            for _ in 0..<800 where bridge.stage < 1 { runOneLogicTick(); simTime += 1.0 / 30.0 }
            for g in 0..<800 where bridge.stage < 2 {
                runOneLogicTick(buttons: (g >= 15 && g % 20 < 2) ? N64Button.start.rawValue : 0)
                simTime += 1.0 / 30.0
            }
            for g in 0..<1500 where bridge.stage < 3 {
                bridge.setCursor(enabled: true, x: 62, y: 77)
                runOneLogicTick(buttons: (g >= 15 && g % 20 < 2) ? N64Button.a.rawValue : 0)
                simTime += 1.0 / 30.0
            }
            bridge.setCursor(enabled: false, x: 0, y: 0)
            for g in 0..<2000 {
                if bridge.readMarioState().status == 2 { break }
                runOneLogicTick(buttons: (g % 30 < 2) ? N64Button.a.rawValue : 0)
                simTime += 1.0 / 30.0
            }
            // Prime ring buffer with 3 ticks so delayed selection always has snapshots
            for _ in 0..<3 { runOneLogicTick(); simTime += 1.0 / 30.0 }

            guard let initSnap = gameLoop.ringBuffer.select(for: simTime + leadSec - selectDelay),
                  initSnap.marioStatus == 2 else {
                fputs("ERROR: Mario not controllable in stage 3\n", stderr)
                return 1
            }

            // Window placed at (0, 1.4, -1.2) facing +Z (toward head at (0, 1.4, 0))
            var windowTransform = matrix_identity_float4x4
            windowTransform.columns.3 = SIMD4<Float>(0, 1.4, -1.2, 1)
            let windowWidth: Float = 1.0
            let windowHeight: Float = 9.0 / 16.0

            func firstProj(in snap: FrameSnapshot) -> simd_float4x4 {
                for i in 0..<snap.batches.count {
                    let p = SM64WorldMath.matrixFromBridge(snap.projections, offset: i * 16)
                    if SM64WorldMath.isPerspective(p) { return p }
                }
                return SM64WorldMath.perspectiveRH(fovyRadians: 45 * .pi / 180, aspect: 4.0 / 3.0, near: 100, far: 20000)
            }

            func makeMapping(for snap: FrameSnapshot) -> SM64WorldMath.PortalMapping {
                SM64WorldMath.computePortalMapping(
                    hostFromWindow: windowTransform,
                    gameCamera: SM64WorldMath.matrixFromBridge(snap.camera),
                    firstPerspectiveProj: firstProj(in: snap),
                    windowWidth: windowWidth
                )
            }

            let initMapping = makeMapping(for: initSnap)
            let sRoom = initMapping.metersPerGameUnit
            var roomSpace = RoomCoordinateSpace()
            roomSpace.initialize(fromInitialWindow: windowTransform, floorY: 0.0, metersPerGameUnit: sRoom)

            // Synthetic room mesh: floor 3m x 3m at y=0 (x,z in [-1.5m, +1.5m]) + 80 cm table (x in [-0.4m, +0.4m], z in [0.2m, 0.9m])
            func appendQuad(_ out: inout [Int16], x0: Float, z0: Float, x1: Float, z1: Float, y: Float) {
                let p0 = roomSpace.hostToRoomUnits(SIMD3(x0, y, -1.2 + z0))
                let p1 = roomSpace.hostToRoomUnits(SIMD3(x0, y, -1.2 + z1))
                let p2 = roomSpace.hostToRoomUnits(SIMD3(x1, y, -1.2 + z1))
                let p3 = roomSpace.hostToRoomUnits(SIMD3(x1, y, -1.2 + z0))
                let verts = [p0, p1, p2, p0, p2, p3]
                for v in verts {
                    out.append(Int16(v.x.rounded())); out.append(Int16(v.y.rounded())); out.append(Int16(v.z.rounded()))
                }
            }
            var roomTris: [Int16] = []
            appendQuad(&roomTris, x0: -1.5, z0: -0.2, x1: 1.5, z1: 2.0, y: 0.0)   // Floor (3m x 2.2m)
            appendQuad(&roomTris, x0: -0.4, z0: 0.2, x1: 0.4, z1: 0.9, y: 0.80)   // 80 cm Table
            let tableHeightUnits = 0.80 / sRoom
            gameLoop.enqueueRoomMesh(roomTris)
            runOneLogicTick()
            simTime += 1.0 / 30.0

            print(String(format: "[carry-host] Setup: s_room=%.6f m/unit, table_h=%.1f units (0.80 m), coverage=±%.2f m",
                         sRoom, tableHeightUnits, roomSpace.coverageHalfExtentMeters))

            var failures = 0
            func check(_ cond: Bool, _ msg: String) {
                if cond {
                    print("  [PASS] \(msg)")
                } else {
                    print("  [FAIL] \(msg)")
                    failures += 1
                }
            }

            var displayFrameIdx = 0
            func step90Hz(
                left: CarryHandState = CarryHandState(),
                right: CarryHandState = CarryHandState(),
                roomAvailable: Bool = true,
                stickX: Int8 = 0,
                stickY: Int8 = 0,
                head: SIMD3<Float>? = nil
            ) -> FrameSnapshot {
                let presentationTime = simTime + leadSec
                let snap = gameLoop.ringBuffer.select(for: presentationTime - selectDelay)!
                let mapping = makeMapping(for: snap)
                let out = controller.step(input: CarryInput(
                    windowTransform: windowTransform,
                    windowWidth: windowWidth,
                    windowHeight: windowHeight,
                    mapping: mapping,
                    roomSpace: roomSpace,
                    leftHand: left,
                    rightHand: right,
                    snapshot: snap,
                    isDraggingWindow: false,
                    roomAvailable: roomAvailable,
                    now: simTime,
                    headPosition: head
                ))
                if out.didLockRoomScale {
                    roomSpace = out.updatedRoomSpace
                }
                gameLoop.dispatch(out.commands)

                displayFrameIdx += 1
                simTime += displayDt
                if displayFrameIdx % 3 == 0 {
                    runOneLogicTick(sx: stickX, sy: stickY)
                }
                return snap
            }

            func marioCenterHost(from snap: FrameSnapshot) -> SIMD3<Float> {
                if snap.carryMode >= 2 {
                    return roomSpace.roomUnitsToHost(snap.marioPosition + SIMD3(0, 80, 0))
                } else {
                    let m = makeMapping(for: snap)
                    let p4 = m.hostFromGameWorld * SIMD4<Float>(snap.marioPosition.x, snap.marioPosition.y + 80, snap.marioPosition.z, 1)
                    return SIMD3<Float>(p4.x, p4.y, p4.z)
                }
            }

            func makePalmHand(center: SIMD3<Float>, pinching: Bool = false) -> CarryHandState {
                let r: Float = 0.08
                let perim: [SIMD3<Float>] = [
                    center + SIMD3(-r, 0, -r),
                    center + SIMD3(-r, 0,  r),
                    center + SIMD3( r, 0,  r),
                    center + SIMD3( r, 0, -r)
                ]
                return CarryHandState(
                    isTracked: true,
                    isPinching: pinching,
                    pinchPosition: center,
                    palmCenter: center,
                    palmPerimeter: perim
                )
            }

            gameLoop.resetCommandStats()

            // =========================================================================
            // Trajectory 1: Pinch Mario in window, pull out front, release 20 cm above 80 cm table
            // =========================================================================
            print("\nTrajectory 1: Grab in window -> pull out front -> release 20 cm above 80 cm table")
            var snap = step90Hz()
            let startHost = marioCenterHost(from: snap)
            let tableDropHost = SIMD3<Float>(0.0, 0.80 + 0.20 + 80.0 * sRoom, -1.2 + 0.55)
            // Pinch at Mario, move smoothly over 30 display frames (0.33s) to 20 cm above table
            for i in 0..<30 {
                let frac = Float(i) / 29.0
                let pos = startHost + (tableDropHost - startHost) * frac
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            // Hold briefly so release velocity is near zero, then release
            for _ in 0..<12 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: tableDropHost))
            }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: tableDropHost))
            // Wait 120 display frames (1.33s) for Mario to fall & settle on the 80 cm table
            for _ in 0..<120 { snap = step90Hz() }
            check(snap.carryMode == 3 && abs(snap.marioPosition.y - tableHeightUnits) < 5.0,
                  String(format: "Mario landed on 80 cm table (carryMode=%d, y=%.1f vs table=%.1f)",
                         snap.carryMode, snap.marioPosition.y, tableHeightUnits))

            // =========================================================================
            // Trajectory 2 (Fix #3): Carry Mario around the SIDE of the window to behind plane -> stays mode 2
            // =========================================================================
            print("\nTrajectory 2: Carry around window side to behind plane (Fix #3)")
            let statsBeforeT2 = gameLoop.commandStats
            let grabTableHost = marioCenterHost(from: snap)
            // Pinch on table -> move out to side (x = +1.0 m, well outside hw = 0.5 m) -> move behind plane (z = -1.50 m, local.z = -0.30 m)
            let sideFront = SIMD3<Float>(1.0, 1.2, -1.2 + 0.30)
            let sideBehind = SIMD3<Float>(1.0, 1.2, -1.2 - 0.30)
            var stayedMode2 = true
            for i in 0..<24 {
                let pos = grabTableHost + (sideFront - grabTableHost) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            for i in 0..<36 {
                let pos = sideFront + (sideBehind - sideFront) * (Float(i) / 35.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
                if controller.activeHoldMode != 2 { stayedMode2 = false }
            }
            // Let snapshots catch up while still holding behind plane outside rectangle
            for _ in 0..<15 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: sideBehind))
                if controller.activeHoldMode != 2 || snap.carryMode != 2 { stayedMode2 = false }
            }
            let statsAfterT2 = gameLoop.commandStats
            check(stayedMode2 && statsAfterT2.carry1 == statsBeforeT2.carry1,
                  "Stayed mode 2 behind window plane outside rect (activeHold=\(controller.activeHoldMode), snapMode=\(snap.carryMode), carry1_delta=\(statsAfterT2.carry1 - statsBeforeT2.carry1))")

            // Bring Mario back over the table and release, then return to game for Trajectory 3
            for i in 0..<18 {
                let pos = sideBehind + (tableDropHost - sideBehind) * (Float(i) / 17.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            // Push him back through the window front to mode 1 and release into game
            let insideWindowHost = SIMD3<Float>(0.0, 1.4, -1.2 - 0.15)
            for i in 0..<18 {
                let pos = tableDropHost + (insideWindowHost - tableDropHost) * (Float(i) / 17.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: insideWindowHost))
            for _ in 0..<60 { snap = step90Hz() }

            // =========================================================================
            // Trajectory 3 (Fix #4): Release over no-floor area -> returns to frozen grab-start game position
            // =========================================================================
            print("\nTrajectory 3: Release where room has no floor -> fallback to frozen grab origin (Fix #4)")
            let origGamePos = snap.marioPosition
            let grabStart3 = marioCenterHost(from: snap)
            // First drag 25 cm sideways INSIDE mode 1 (would pollute buggy lastGamePosBeforeCarry!)
            let draggedInsideGame = grabStart3 + SIMD3<Float>(0.25, 0.15, 0.0)
            for i in 0..<18 {
                let pos = grabStart3 + (draggedInsideGame - grabStart3) * (Float(i) / 17.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            // Now pull out into room to x = +3.0 m (outside the ±1.5 m room floor) and release
            let noFloorHost = SIMD3<Float>(3.0, 1.2, -1.2 + 0.50)
            for i in 0..<24 {
                let pos = draggedInsideGame + (noFloorHost - draggedInsideGame) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            let rejBefore = gameLoop.commandStats.carry3RejectedFallback
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: noFloorHost))
            for _ in 0..<45 { snap = step90Hz() }
            let rejAfter = gameLoop.commandStats.carry3RejectedFallback
            let horizDistFromOrig = hypot(snap.marioPosition.x - origGamePos.x, snap.marioPosition.z - origGamePos.z)
            check(rejAfter == rejBefore + 1 && snap.carryMode == 0 && horizDistFromOrig < 25.0,
                  String(format: "carry(3) rejected & returned to frozen grab origin (mode=%d, horiz_err=%.1f units, fallbacks=%d)",
                         snap.carryMode, horizDistFromOrig, rejAfter - rejBefore))

            // =========================================================================
            // Trajectory 4 (Fix #2): Walk back through portal window -> carry(0) executed ONCE
            // =========================================================================
            print("\nTrajectory 4: Walk back through portal window -> carry(0) sent exactly once (Fix #2)")
            // Place Mario in room just in front of window at height 1.4 m on an elevated floor / or drop on floor and walk toward -Z
            // Actually, our table is at y=0.80, window bottom is at y = 1.4 - 0.28125 = 1.11875 m!
            // Let's lower window temporarily or place Mario right in front of the window on a palm/floor at y=1.35 m so walking -Z enters window rect!
            var walkRoomTris = roomTris
            appendQuad(&walkRoomTris, x0: -0.45, z0: -0.25, x1: 0.45, z1: 0.40, y: 1.30) // Runway at y=1.30 m leading into window!
            gameLoop.enqueueRoomMesh(walkRoomTris)
            for _ in 0..<9 { snap = step90Hz() }

            let grabStart4 = marioCenterHost(from: snap)
            let runwayDrop = SIMD3<Float>(0.0, 1.30 + 0.08 + 80.0 * sRoom, -1.2 + 0.15)
            for i in 0..<24 {
                let pos = grabStart4 + (runwayDrop - grabStart4) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            for _ in 0..<9 { snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: runwayDrop)) }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: runwayDrop))
            for _ in 0..<45 { snap = step90Hz() }

            let carry0BeforeWalk = gameLoop.commandStats.carry0
            // Walk Mario straight toward -Z (into the portal window) by pushing stick up (sy = +80)
            var walkedBack = false
            for _ in 0..<240 {
                snap = step90Hz(stickX: 0, stickY: 80)
                if snap.carryMode == 0 {
                    walkedBack = true
                    break
                }
            }
            // Keep stepping 15 more display frames to make sure no duplicate carry(0) fires
            for _ in 0..<15 { snap = step90Hz() }
            let carry0DeltaWalk = gameLoop.commandStats.carry0 - carry0BeforeWalk
            check(walkedBack && carry0DeltaWalk == 1,
                  "Walked back through portal window (mode=\(snap.carryMode), carry0_count=\(carry0DeltaWalk), expected=1)")

            // Restore original room mesh (floor + 80 cm table)
            gameLoop.enqueueRoomMesh(roomTris)
            for _ in 0..<9 { snap = step90Hz() }

            // =========================================================================
            // Trajectory 5 (Fix #2 displace accumulation): Move palm 10 cm at 90 Hz -> Mario moves 10 cm / s_room (±5%)
            // =========================================================================
            print("\nTrajectory 5: Palm moves 10 cm at 90 Hz -> Mario moves 10 cm / s_room via coalesced displace")
            let palmStart = SIMD3<Float>(0.0, 1.05, -1.2 + 0.55)
            let grabStart5 = marioCenterHost(from: snap)
            let abovePalm = palmStart + SIMD3<Float>(0, 0.05 + 80.0 * sRoom, 0)
            for i in 0..<24 {
                let pos = grabStart5 + (abovePalm - grabStart5) * (Float(i) / 23.0)
                snap = step90Hz(
                    left: makePalmHand(center: palmStart),
                    right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos)
                )
            }
            for _ in 0..<9 {
                snap = step90Hz(
                    left: makePalmHand(center: palmStart),
                    right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: abovePalm)
                )
            }
            // Release Mario onto the left palm
            snap = step90Hz(
                left: makePalmHand(center: palmStart),
                right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: abovePalm)
            )
            var onHandConfirmed = false
            for _ in 0..<90 {
                snap = step90Hz(left: makePalmHand(center: palmStart))
                if snap.marioOnHand == 1 { onHandConfirmed = true; break }
            }
            let marioBeforePalmMove = snap.marioPosition
            let dispBefore = gameLoop.commandStats.displace
            // Move left palm smoothly by +0.10 m along X over 30 display frames (10 game ticks)
            let moveMeters: Float = 0.10
            let moveFrames = 30
            for i in 1...moveFrames {
                let curPalm = palmStart + SIMD3<Float>(moveMeters * Float(i) / Float(moveFrames), 0, 0)
                snap = step90Hz(left: makePalmHand(center: curPalm))
            }
            // Wait 12 frames for delayed snapshot to reflect final position
            let palmEnd = palmStart + SIMD3<Float>(moveMeters, 0, 0)
            for _ in 0..<12 {
                snap = step90Hz(left: makePalmHand(center: palmEnd))
            }
            let actualDx = snap.marioPosition.x - marioBeforePalmMove.x
            let expectedDx = moveMeters / sRoom
            let relErrPct = abs(actualDx - expectedDx) / expectedDx * 100.0
            let dispCalls = gameLoop.commandStats.displace - dispBefore
            check(onHandConfirmed && relErrPct <= 5.0 && dispCalls > 0 && dispCalls <= 12,
                  String(format: "Palm moved 10 cm: actual_dx=%.1f vs expected=%.1f units (err=%.2f%%, displace_calls=%d over 30 display frames)",
                         actualDx, expectedDx, relErrPct, dispCalls))

            // =========================================================================
            // Trajectory 7 (Stage 4E): Release and re-grab within 20 ms (same 33 ms logic tick)
            // Verifies transitionEpoch ordering: carryTransition(3) executes BEFORE the subsequent carryHold(2).
            // =========================================================================
            print("\nTrajectory 7: Release and re-grab within 20 ms (same logic tick) preserves causal order")
            let palmGrab7 = marioCenterHost(from: snap)
            for _ in 0..<15 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: palmGrab7))
            }
            check(snap.carryMode == 2, "Pre-condition: Mario held in room (carryMode=\(snap.carryMode))")

            let regrabPos = roomSpace.hostToRoomUnits(palmGrab7 + SIMD3<Float>(0.02, 0.05, 0.0))
            let c3Before = gameLoop.commandStats.carry3
            let c2Before = gameLoop.commandStats.carry2
            // Dispatch release (t=0 ms) followed 11 ms later by re-grab hold (t=11 ms) BEFORE the next logic tick!
            gameLoop.dispatch([
                .carryTransition(mode: 3, pos: roomSpace.hostToRoomUnits(palmGrab7), vel: .zero, fallbackGamePos: controller.grabOriginGamePos)
            ])
            gameLoop.dispatch([
                .carryHold(mode: 2, pos: regrabPos)
            ])
            gameLoop.drainAndApplyCommands()
            _ = bridge.tick(buttons: 0, stickX: 0, stickY: 0)
            _ = bridge.renderCurrent()
            let modeAfterFastRegrab = bridge.carryMode
            let c3Delta = gameLoop.commandStats.carry3 - c3Before
            let c2Delta = gameLoop.commandStats.carry2 - c2Before
            check(modeAfterFastRegrab == 2 && c3Delta == 1 && c2Delta == 1,
                  "Fast release+re-grab (<20 ms): carryMode=\(modeAfterFastRegrab) (expected 2), carry3=\(c3Delta), carry2=\(c2Delta)")

            // Return Mario to game for Trajectory 6
            let returnGrab = marioCenterHost(from: snap)
            for i in 0..<18 {
                let pos = returnGrab + (insideWindowHost - returnGrab) * (Float(i) / 17.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: insideWindowHost))
            for _ in 0..<60 { snap = step90Hz() }

            // =========================================================================
            // Trajectory 6: Room unavailable (permission denied) -> releasing on room side returns Mario to game
            // =========================================================================
            print("\nTrajectory 6: Room unavailable -> release on room side returns Mario to game")
            let grabStart6 = marioCenterHost(from: snap)
            for i in 0..<24 {
                let pos = grabStart6 + (tableDropHost - grabStart6) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos), roomAvailable: false)
            }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: tableDropHost), roomAvailable: false)
            for _ in 0..<45 { snap = step90Hz(roomAvailable: false) }
            check(snap.carryMode == 0 && bridge.error == 0,
                  "Room unavailable release returned Mario to game (carryMode=\(snap.carryMode), err=\(bridge.error))")

            // =========================================================================
            // Trajectory 8 (Stage 4 Patch): Grabbing Mario -> switch to tabletop diorama mode
            // =========================================================================
            print("\nTrajectory 8: Grabbing Mario -> switch to tabletop mode resets carry, hands & cursor")
            let grabStart8 = marioCenterHost(from: snap)
            for i in 0..<24 {
                let pos = grabStart8 + (tableDropHost - grabStart8) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            for _ in 0..<9 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: tableDropHost))
            }
            // Simulate an active cursor & pinch-A before switching mode
            gameLoop.updateMenuCursor(enabled: true, x: 160, y: 120, depth: 50, pinchA: true)
            gameLoop.drainAndApplyCommands()
            check(snap.carryMode == 2 && gameLoop.isMenuCursorActive && gameLoop.isMenuPinchActive,
                  "Pre-condition: Mario held (mode=\(snap.carryMode)), cursor=\(gameLoop.isMenuCursorActive), pinchA=\(gameLoop.isMenuPinchActive)")

            // Switch to tabletop mode -> calls CarryController.reset(reason: "switch_to_diorama")
            let resetCmds8 = controller.reset(reason: "switch_to_diorama")
            gameLoop.dispatch(resetCmds8)
            for _ in 0..<18 { snap = step90Hz() }
            let marioState8 = bridge.readMarioState()
            check(bridge.carryMode == 0 && marioState8.status == 2 && !gameLoop.isMenuCursorActive && !gameLoop.isMenuPinchActive,
                  "After switch to tabletop: carryMode=\(bridge.carryMode), marioStatus=\(marioState8.status), cursor=\(gameLoop.isMenuCursorActive), pinchA=\(gameLoop.isMenuPinchActive)")

            // =========================================================================
            // Trajectory 9 (Stage 4 Patch): Mario standing on 80 cm table (mode 3) -> switch to tabletop mode
            // =========================================================================
            print("\nTrajectory 9: Mario standing on table (mode 3) -> switch to tabletop mode resets to game")
            let grabStart9 = marioCenterHost(from: snap)
            for i in 0..<24 {
                let pos = grabStart9 + (tableDropHost - grabStart9) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            for _ in 0..<12 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: tableDropHost))
            }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: tableDropHost))
            for _ in 0..<120 { snap = step90Hz() }
            gameLoop.updateMenuCursor(enabled: true, x: 100, y: 90, depth: 20, pinchA: true)
            gameLoop.drainAndApplyCommands()
            check(snap.carryMode == 3 && abs(snap.marioPosition.y - tableHeightUnits) < 5.0,
                  String(format: "Pre-condition: Mario standing on table (mode=%d, y=%.1f)", snap.carryMode, snap.marioPosition.y))

            let resetCmds9 = controller.reset(reason: "switch_to_diorama")
            gameLoop.dispatch(resetCmds9)
            for _ in 0..<18 { snap = step90Hz() }
            let marioState9 = bridge.readMarioState()
            check(bridge.carryMode == 0 && marioState9.status == 2 && !gameLoop.isMenuCursorActive && !gameLoop.isMenuPinchActive,
                  "After table->tabletop reset: carryMode=\(bridge.carryMode), marioStatus=\(marioState9.status), cursor=\(gameLoop.isMenuCursorActive), pinchA=\(gameLoop.isMenuPinchActive)")

            // =========================================================================
            // Trajectory 10 (Stage 4 Patch): Grabbing Mario -> immersive space dismiss & re-enter
            // Also verifies a brand-new CarryController auto-resets if its first snapshot has carryMode != 0.
            // =========================================================================
            print("\nTrajectory 10: Grabbing Mario -> dismiss immersive space & re-enter with fresh CarryController")
            let grabStart10 = marioCenterHost(from: snap)
            for i in 0..<24 {
                let pos = grabStart10 + (tableDropHost - grabStart10) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos))
            }
            for _ in 0..<9 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: tableDropHost))
            }
            gameLoop.updateMenuCursor(enabled: true, x: 62, y: 77, depth: 10, pinchA: true)
            gameLoop.drainAndApplyCommands()
            check(snap.carryMode == 2, "Pre-condition: Mario held in room (mode=\(snap.carryMode))")

            // 10a. Simulate dismiss -> reset + pause; re-enter -> fresh CarryController
            let dismissCmds = controller.reset(reason: "immersive_dismissed")
            gameLoop.dispatch(dismissCmds)
            for _ in 0..<18 { snap = step90Hz() }
            let marioState10a = bridge.readMarioState()
            check(bridge.carryMode == 0 && marioState10a.status == 2 && !gameLoop.isMenuCursorActive && !gameLoop.isMenuPinchActive,
                  "After dismiss reset: carryMode=\(bridge.carryMode), marioStatus=\(marioState10a.status), cursor=\(gameLoop.isMenuCursorActive), pinchA=\(gameLoop.isMenuPinchActive)")

            // 10b. Also verify defensive path: brand-new CarryController receives a first snapshot with carryMode == 2
            let forcedRoomPos = roomSpace.hostToRoomUnits(tableDropHost)
            _ = bridge.carry(mode: 2, pos: forcedRoomPos, vel: .zero)
            _ = bridge.tick(buttons: 0, stickX: 0, stickY: 0)
            _ = bridge.renderCurrent()
            let stuckSnap = gameLoop.captureSnapshot(timestamp: simTime)
            let freshController = CarryController()
            let freshOut = freshController.step(input: CarryInput(
                windowTransform: windowTransform,
                windowWidth: windowWidth,
                windowHeight: windowHeight,
                mapping: makeMapping(for: stuckSnap),
                roomSpace: roomSpace,
                leftHand: CarryHandState(),
                rightHand: CarryHandState(),
                snapshot: stuckSnap,
                isDraggingWindow: false,
                roomAvailable: true,
                now: simTime
            ))
            gameLoop.dispatch(freshOut.commands)
            for _ in 0..<18 { snap = step90Hz() }
            let marioState10b = bridge.readMarioState()
            check(bridge.carryMode == 0 && marioState10b.status == 2 && !gameLoop.isMenuCursorActive && !gameLoop.isMenuPinchActive,
                  "Fresh CarryController auto-reset from initial carryMode=2 -> carryMode=\(bridge.carryMode), marioStatus=\(marioState10b.status), cursor=\(gameLoop.isMenuCursorActive), pinchA=\(gameLoop.isMenuPinchActive)")

            // =========================================================================
            // Trajectory 11 (device fix): line-of-sight grab. Mario stands ~1 m behind the window, out of
            // reach; pinching where he appears from the user's eye grabs him and pulls him into the room.
            // =========================================================================
            print("\nTrajectory 11: Line-of-sight pinch grabs Mario deep in the window and pulls him out")
            for _ in 0..<30 { snap = step90Hz() }
            let winC = SIMD3<Float>(windowTransform.columns.3.x, windowTransform.columns.3.y, windowTransform.columns.3.z)
            let head11 = winC + SIMD3<Float>(0, 0, 1.2)
            let mario11 = marioCenterHost(from: snap)
            let toMario = simd_normalize(mario11 - head11)
            // The on-axis pinch below is 0.5 m from the eye, i.e. far outside the 4 cm direct-grab radius.
            check(snap.carryMode == 0 && simd_distance(head11, mario11) - 0.5 > 0.3,
                  String(format: "Pre-condition: Mario in game, %.2f m from the eye; pinch point %.2f m from Mario (direct grab impossible)",
                         simd_distance(head11, mario11), simd_distance(head11, mario11) - 0.5))
            // 11a. Pinch 15 degrees off Mario's line of sight -> no grab.
            let offDir = simd_normalize(toMario + SIMD3<Float>(0.27, 0, 0))
            for _ in 0..<12 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: head11 + offDir * 0.5), head: head11)
            }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: head11 + offDir * 0.5), head: head11)
            for _ in 0..<6 { snap = step90Hz(head: head11) }
            check(snap.carryMode == 0, "Off-axis pinch does not grab (carryMode=\(snap.carryMode))")
            // 11b. Pinch on the line of sight, 0.5 m from the eye (in front of the window) -> held in room.
            let onAxis = head11 + toMario * 0.5
            for _ in 0..<12 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: onAxis), head: head11)
            }
            check(snap.carryMode == 2, "Line-of-sight pinch pulled Mario out into the room (carryMode=\(snap.carryMode))")
            // 11c. Carry to the table and release -> lands on the table.
            for i in 0..<24 {
                let pos = onAxis + (tableDropHost - onAxis) * (Float(i) / 23.0)
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: pos), head: head11)
            }
            for _ in 0..<12 {
                snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: true, pinchPosition: tableDropHost), head: head11)
            }
            snap = step90Hz(right: CarryHandState(isTracked: true, isPinching: false, pinchPosition: tableDropHost), head: head11)
            for _ in 0..<120 { snap = step90Hz(head: head11) }
            check(snap.carryMode == 3 && abs(snap.marioPosition.y - tableHeightUnits) < 5.0,
                  String(format: "Released on the table (carryMode=%d, y=%.1f vs table=%.1f)",
                         snap.carryMode, snap.marioPosition.y, tableHeightUnits))

            // =========================================================================
            // Trajectory 12 (device fix): in the room the stick follows the user's view, not the frozen game camera
            // =========================================================================
            print("\nTrajectory 12: Stick 'up' moves Mario along the user's view direction in the room")
            check(snap.carryMode == 3, "Pre-condition: Mario in the room (carryMode=\(snap.carryMode))")
            func headPose(forward f: SIMD3<Float>) -> simd_float4x4 {
                let z = -simd_normalize(f)
                let x = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), z))
                let y = simd_cross(z, x)
                return simd_float4x4(SIMD4<Float>(x, 0), SIMD4<Float>(y, 0), SIMD4<Float>(z, 0), SIMD4<Float>(head11, 1))
            }
            for (label, fwd) in [("facing the window (-Z)", SIMD3<Float>(0, 0, -1)), ("facing right (+X)", SIMD3<Float>(1, 0, 0)),
                                 ("facing away (+Z)", SIMD3<Float>(0, 0, 1))] {
                for _ in 0..<30 { snap = step90Hz(head: head11) }
                let pose = headPose(forward: fwd)
                let start = roomSpace.roomUnitsToHost(snap.marioPosition)
                var moved = SIMD3<Float>.zero
                for _ in 0..<36 {
                    guard let m = RoomStickMapping.matrix(gameView: SM64WorldMath.matrixFromBridge(snap.camera),
                                                          roomFromHost: roomSpace.roomMetersFromHost, headPose: pose) else { break }
                    let (sx, sy) = RoomStickMapping.apply(m, stickX: 0, stickY: 64)
                    snap = step90Hz(stickX: sx, stickY: sy, head: head11)
                    if snap.carryMode != 3 { break }
                    moved = roomSpace.roomUnitsToHost(snap.marioPosition) - start
                }
                let horiz = SIMD3<Float>(moved.x, 0, moved.z)
                let len = simd_length(horiz)
                let align = len > 1e-4 ? simd_dot(horiz / len, simd_normalize(fwd)) : 0
                check(snap.carryMode == 3 && len > 0.02 && align > 0.85,
                      String(format: "%@: moved %.2f m, alignment with view %.2f (carryMode=%d)", label, len, align, snap.carryMode))
            }

            // Trajectory 13: the pause menu is reported, so the host stops remapping the stick for it.
            print("\nTrajectory 13: menu_active is false while playing and true in the pause menu")
            check(!bridge.menuActive, "playing: menu_active=false")
            for i in 0..<20 { runOneLogicTick(buttons: i < 2 ? N64Button.start.rawValue : 0) }
            check(bridge.menuActive, "after Start: menu_active=true (pause menu)")
            for i in 0..<20 { runOneLogicTick(buttons: i < 2 ? N64Button.start.rawValue : 0) }
            check(!bridge.menuActive, "after Start again: menu_active=false")

            let finalStats = gameLoop.commandStats
            print("\n[carry-host] Command Execution Counts (across \(displayFrameIdx) display frames / \(tickCount) logic ticks):")
            print("  carry(0)=\(finalStats.carry0)  carry(1)=\(finalStats.carry1)  carry(2)=\(finalStats.carry2)  carry(3)=\(finalStats.carry3)  carry3_fallback=\(finalStats.carry3RejectedFallback)")
            print("  displace=\(finalStats.displace)  hold_camera=\(finalStats.holdCamera)  room_hands=\(finalStats.roomHands)  game_hands=\(finalStats.gameHands)  room_mesh=\(finalStats.roomMesh)")
            print("[carry-host] Result: \(failures == 0 ? "PASSED (0 failures)" : "FAILED (\(failures) failures)")")
            return failures == 0 ? 0 : 1
        } catch {
            fputs("ERROR: \(error)\n", stderr)
            return 1
        }
    }
}
