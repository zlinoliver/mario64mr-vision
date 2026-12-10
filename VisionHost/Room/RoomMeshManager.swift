import ARKit
import Foundation
import os
import simd

/// B3: Collects ARKit `SceneReconstructionProvider` (`MeshAnchor`) and `PlaneDetectionProvider`
/// (horizontal `PlaneAnchor`), converts triangles to SM64 room coordinates on a background queue
/// (throttled to >= 1.0 s), filters within 4 m of the user and ±8000 units, decimates to <= 30,000
/// triangles prioritizing upward-facing and plane surfaces, and submits via `GameLoop.enqueueRoomMesh`.
final class RoomMeshManager: @unchecked Sendable {
    /// sm64 surface creation for the room runs on the 30 Hz logic thread: ~25k tris measured 18-21 ms
    /// on device (M5), so cap it well below the bridge limit (30,000) to keep each submit ~6-8 ms.
    static let maxTriangles = 8_000  // nearest-first keeps the dense mesh round the user: 10k cost 20-25 ms
    static let maxDistanceFromUserMeters: Float = 4.0
    /// Refresh cadence while Mario is held or in the room. Each submit blocks the 30 Hz logic thread for
    /// 15-25 ms on device, so refresh only every 6 s (a grab still triggers an immediate refresh).
    static let minUpdateIntervalSeconds: Double = 6.0
    /// While Mario is inside the game the room mesh is only needed for the moment he is pulled out,
    /// so ARKit's continuous mesh refinements are folded into a slow cadence there (the first mesh is
    /// still submitted immediately, and grabbing Mario triggers a refresh).
    static let idleUpdateIntervalSeconds: Double = 30.0

    let sceneReconstruction = SceneReconstructionProvider()
    let planeDetection = PlaneDetectionProvider(alignments: [.horizontal])

    private let processQueue = DispatchQueue(label: "SM64RoomMeshProcessor", qos: .utility)
    private var lock = os_unfair_lock_s()
    private var meshAnchors: [UUID: MeshAnchor] = [:]
    private var planeAnchors: [UUID: PlaneAnchor] = [:]
    private var dirty = false
    private var lastSubmitTime: Double = 0
    private var wasInteractionActive = false
    private var lastLoggedScale: Float = 0
    /// Extra collision (parkour pieces; host space, vertices in threes), submitted with the room.
    private var extraTriangles: [SIMD3<Float>] = []
    private var onSubmitted: (() -> Void)?
    /// Upward-facing room surfaces of the last submit (host space), for putting pieces on them.
    private var _walkable: [SIMD3<Float>] = []
    /// Other faces (walls, sides of furniture and bags): where a level cannot stand.
    private var _sides: [SIMD3<Float>] = []

    private var roomSpace = RoomCoordinateSpace()
    private var userPositionHost = SIMD3<Float>(0, 1.4, 0)
    private var marioInRoom = false

    private var meshTask: Task<Void, Never>?
    private var planeTask: Task<Void, Never>?
    private weak var gameLoop: GameLoop?
    private let statusCallback: ((String, Bool) -> Void)?

    private var _isAvailable: Bool = false
    private var _statusDescription: String = "Room scanning unavailable"
    private var _detectedFloorY: Float?

    var isAvailable: Bool {
        os_unfair_lock_lock(&lock)
        let v = _isAvailable
        os_unfair_lock_unlock(&lock)
        return v
    }

    var statusDescription: String {
        os_unfair_lock_lock(&lock)
        let v = _statusDescription
        os_unfair_lock_unlock(&lock)
        return v
    }

    var detectedFloorY: Float? {
        os_unfair_lock_lock(&lock)
        let v = _detectedFloorY
        os_unfair_lock_unlock(&lock)
        return v
    }

    init(gameLoop: GameLoop, onStatusChange: ((String, Bool) -> Void)? = nil) {
        self.gameLoop = gameLoop
        self.statusCallback = onStatusChange
    }

    var supportedProviders: [any DataProvider] {
        var list: [any DataProvider] = []
        if SceneReconstructionProvider.isSupported {
            list.append(sceneReconstruction)
        }
        if PlaneDetectionProvider.isSupported {
            list.append(planeDetection)
        }
        return list
    }

    func markUnavailable(reason: String) {
        os_unfair_lock_lock(&lock)
        _isAvailable = false
        _statusDescription = reason
        os_unfair_lock_unlock(&lock)
        NSLog("[room] %@", reason)
        statusCallback?(reason, false)
    }

    func startListening(sceneSupported: Bool, planeSupported: Bool) {
        guard sceneSupported || planeSupported else {
            markUnavailable(reason: "Room mesh unavailable on this device (Mario returns to game on release)")
            return
        }
        let desc = "Room mesh active (scene=\(sceneSupported ? 1 : 0), planes=\(planeSupported ? 1 : 0))"
        os_unfair_lock_lock(&lock)
        _isAvailable = true
        _statusDescription = desc
        os_unfair_lock_unlock(&lock)
        statusCallback?(desc, true)

        if sceneSupported {
            meshTask = Task { [weak self] in
                guard let self else { return }
                for await update in self.sceneReconstruction.anchorUpdates {
                    self.handleMeshUpdate(update)
                }
            }
        }
        if planeSupported {
            planeTask = Task { [weak self] in
                guard let self else { return }
                for await update in self.planeDetection.anchorUpdates {
                    self.handlePlaneUpdate(update)
                }
            }
        }
    }

    func stop() {
        meshTask?.cancel()
        planeTask?.cancel()
        meshTask = nil
        planeTask = nil
    }

    /// Stage 4 Part A: Finds a horizontal plane within 1.5 m of the user at height 0.4..1.2 m
    /// (preferring `.table`) intersecting the user's gaze ray.
    func findTabletopPlacement(headPose: simd_float4x4) -> SIMD3<Float>? {
        os_unfair_lock_lock(&lock)
        let planesCopy = Array(planeAnchors.values)
        os_unfair_lock_unlock(&lock)

        let headPos = SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        let gazeDir = simd_normalize(SIMD3<Float>(-headPose.columns.2.x, -headPose.columns.2.y, -headPose.columns.2.z))

        var bestPoint: SIMD3<Float>?
        var bestScore: Float = .greatestFiniteMagnitude

        for plane in planesCopy where plane.alignment == .horizontal {
            let py = plane.originFromAnchorTransform.columns.3.y
            guard py >= 0.4 && py <= 1.2 else { continue }
            let isTable = (plane.classification == .table)

            // Intersect gaze ray with plane y = py
            let hit: SIMD3<Float>
            if abs(gazeDir.y) > 1e-3 {
                let t = (py - headPos.y) / gazeDir.y
                if t > 0.25 && t <= 1.5 {
                    hit = headPos + gazeDir * t
                } else {
                    let c = plane.originFromAnchorTransform.columns.3
                    hit = SIMD3<Float>(c.x, py, c.z)
                }
            } else {
                let c = plane.originFromAnchorTransform.columns.3
                hit = SIMD3<Float>(c.x, py, c.z)
            }

            let dist = simd_length(hit - headPos)
            guard dist <= 1.5 else { continue }
            // Check horizontal proximity to plane center/extent
            let local = plane.originFromAnchorTransform.inverse * SIMD4<Float>(hit.x, hit.y, hit.z, 1)
            let ext = plane.geometry.extent
            guard abs(local.x) <= ext.width * 0.5 + 0.15 && abs(local.z) <= ext.height * 0.5 + 0.15 else { continue }

            let score = dist - (isTable ? 1.0 : 0.0)
            if score < bestScore {
                bestScore = score
                bestPoint = hit
            }
        }
        return bestPoint
    }

    /// - Parameter submitted: called once the game has a mesh with these triangles (logic thread).
    func setExtraTriangles(_ tris: [SIMD3<Float>], submitted: (() -> Void)? = nil) {
        os_unfair_lock_lock(&lock)
        extraTriangles = tris
        if let submitted { onSubmitted = submitted }
        dirty = true
        lastSubmitTime = 0
        os_unfair_lock_unlock(&lock)
    }

    var walkableTriangles: [SIMD3<Float>] {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _walkable
    }

    var sideTriangles: [SIMD3<Float>] {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _sides
    }

    func updateContext(roomSpace: RoomCoordinateSpace, userHostPos: SIMD3<Float>, marioInRoom: Bool,
                       interactionActive: Bool = false, forceResubmit: Bool = false) {
        os_unfair_lock_lock(&lock)
        let prevS = max(1e-6, self.roomSpace.metersPerGameUnit)
        let scaleChanged = abs(roomSpace.metersPerGameUnit - self.roomSpace.metersPerGameUnit) / prevS > 0.001
        let oldOrigin = SIMD3<Float>(self.roomSpace.hostFromRoomMeters.columns.3.x, self.roomSpace.hostFromRoomMeters.columns.3.y, self.roomSpace.hostFromRoomMeters.columns.3.z)
        let newOrigin = SIMD3<Float>(roomSpace.hostFromRoomMeters.columns.3.x, roomSpace.hostFromRoomMeters.columns.3.y, roomSpace.hostFromRoomMeters.columns.3.z)
        let originChanged = simd_distance(oldOrigin, newOrigin) > 0.005

        self.roomSpace = roomSpace
        self.userPositionHost = userHostPos
        self.marioInRoom = marioInRoom
        if forceResubmit || scaleChanged || originChanged {
            dirty = true
            // The mesh is stored in game units at the room scale, so it must match the scale Mario uses.
            // While he is held or out in the room (scale is locked there, it only changes at the moment
            // of locking) resubmit immediately; while he is in the game just mark it dirty (the scale
            // drifts with the game camera and a grab triggers a refresh anyway).
            if interactionActive || marioInRoom { lastSubmitTime = 0 }
        }
        if interactionActive && !wasInteractionActive {
            // Grab just started: make sure the room mesh is fresh for the upcoming release.
            dirty = true
            lastSubmitTime = 0
        }
        wasInteractionActive = interactionActive
        let shouldProcess = dirty && roomSpace.isInitialized && _isAvailable
        let now = MachClock.nowSeconds()
        let elapsed = now - lastSubmitTime
        let interval = (marioInRoom || interactionActive) ? Self.minUpdateIntervalSeconds : Self.idleUpdateIntervalSeconds
        if shouldProcess && elapsed >= interval {
            dirty = false
            lastSubmitTime = now
            let meshesCopy = Array(meshAnchors.values)
            let planesCopy = Array(planeAnchors.values)
            let spaceCopy = roomSpace
            let userCopy = userHostPos
            os_unfair_lock_unlock(&lock)
            processQueue.async { [weak self] in
                self?.rebuildAndSubmit(meshes: meshesCopy, planes: planesCopy, roomSpace: spaceCopy, userPos: userCopy)
            }
            return
        }
        os_unfair_lock_unlock(&lock)
    }

    private func handleMeshUpdate(_ update: AnchorUpdate<MeshAnchor>) {
        os_unfair_lock_lock(&lock)
        switch update.event {
        case .added, .updated:
            meshAnchors[update.anchor.id] = update.anchor
            dirty = true
        case .removed:
            meshAnchors.removeValue(forKey: update.anchor.id)
            dirty = true
        }
        os_unfair_lock_unlock(&lock)
    }

    private func handlePlaneUpdate(_ update: AnchorUpdate<PlaneAnchor>) {
        os_unfair_lock_lock(&lock)
        switch update.event {
        case .added, .updated:
            planeAnchors[update.anchor.id] = update.anchor
            if update.anchor.classification == .floor {
                let y = update.anchor.originFromAnchorTransform.columns.3.y
                if _detectedFloorY == nil || y < _detectedFloorY! {
                    _detectedFloorY = y
                }
            }
            dirty = true
        case .removed:
            planeAnchors.removeValue(forKey: update.anchor.id)
            dirty = true
        }
        os_unfair_lock_unlock(&lock)
    }

    private struct CandidateTri {
        var v0: SIMD3<Int16>
        var v1: SIMD3<Int16>
        var v2: SIMD3<Int16>
        var priority: Int // 2 = horizontal plane, 1 = upward mesh face, 0 = other mesh face
        var dist2: Float  // squared distance (m) from the user, for nearest-first selection
    }

    private func rebuildAndSubmit(
        meshes: [MeshAnchor],
        planes: [PlaneAnchor],
        roomSpace: RoomCoordinateSpace,
        userPos: SIMD3<Float>
    ) {
        guard let gameLoop else { return }
        let maxDistSq = Self.maxDistanceFromUserMeters * Self.maxDistanceFromUserMeters
        var priorityTris: [CandidateTri] = []
        var otherTris: [CandidateTri] = []
        priorityTris.reserveCapacity(8192)
        otherTris.reserveCapacity(8192)

        func tryAppend(h0: SIMD3<Float>, h1: SIMD3<Float>, h2: SIMD3<Float>, isPlane: Bool) {
            let mid = (h0 + h1 + h2) * (1.0 / 3.0)
            if simd_length_squared(mid - userPos) > maxDistSq { return }

            let r0 = roomSpace.hostToRoomUnits(h0)
            let r1 = roomSpace.hostToRoomUnits(h1)
            let r2 = roomSpace.hostToRoomUnits(h2)

            let limit = RoomCoordinateSpace.maxCoordUnits
            if abs(r0.x) > limit || abs(r0.y) > limit || abs(r0.z) > limit ||
               abs(r1.x) > limit || abs(r1.y) > limit || abs(r1.z) > limit ||
               abs(r2.x) > limit || abs(r2.y) > limit || abs(r2.z) > limit {
                return
            }

            let e1 = r1 - r0
            let e2 = r2 - r0
            let n = simd_cross(e1, e2)
            let nLen = simd_length(n)
            if nLen < 1e-3 { return }
            let ny = n.y / nLen

            // Ensure horizontal plane triangles are wound upward (+Y normal) for SM64 floor detection
            var p0 = r0, p1 = r1, p2 = r2
            if isPlane && ny < 0 {
                swap(&p1, &p2)
            }

            let tri = CandidateTri(
                v0: SIMD3<Int16>(Int16(p0.x.rounded()), Int16(p0.y.rounded()), Int16(p0.z.rounded())),
                v1: SIMD3<Int16>(Int16(p1.x.rounded()), Int16(p1.y.rounded()), Int16(p1.z.rounded())),
                v2: SIMD3<Int16>(Int16(p2.x.rounded()), Int16(p2.y.rounded()), Int16(p2.z.rounded())),
                priority: isPlane ? 2 : (abs(ny) > 0.5 && ny > 0 ? 1 : 0),
                dist2: simd_length_squared(mid - userPos)
            )
            if tri.priority > 0 {
                priorityTris.append(tri)
            } else {
                otherTris.append(tri)
            }
        }

        // 1. Triangulate horizontal PlaneAnchors (smooth table tops & floors without mesh holes)
        for plane in planes {
            let geom = plane.geometry
            let verts = geom.meshVertices
            let faces = geom.meshFaces
            let xform = plane.originFromAnchorTransform
            guard faces.primitive == .triangle else { continue }

            let vBuf = verts.buffer.contents()
            let iBuf = faces.buffer.contents()
            for f in 0..<faces.count {
                let idxBase = f * 3
                let i0 = readIndex(iBuf, index: idxBase + 0, bytesPerIndex: faces.bytesPerIndex)
                let i1 = readIndex(iBuf, index: idxBase + 1, bytesPerIndex: faces.bytesPerIndex)
                let i2 = readIndex(iBuf, index: idxBase + 2, bytesPerIndex: faces.bytesPerIndex)
                let h0 = transformVertex(vBuf, index: i0, stride: verts.stride, offset: verts.offset, xform: xform)
                let h1 = transformVertex(vBuf, index: i1, stride: verts.stride, offset: verts.offset, xform: xform)
                let h2 = transformVertex(vBuf, index: i2, stride: verts.stride, offset: verts.offset, xform: xform)
                tryAppend(h0: h0, h1: h1, h2: h2, isPlane: true)
            }
        }

        // 2. Extract SceneReconstruction MeshAnchors
        for mesh in meshes {
            let geom = mesh.geometry
            let verts = geom.vertices
            let faces = geom.faces
            let xform = mesh.originFromAnchorTransform
            guard faces.primitive == .triangle else { continue }

            let vBuf = verts.buffer.contents()
            let iBuf = faces.buffer.contents()
            for f in 0..<faces.count {
                let idxBase = f * 3
                let i0 = readIndex(iBuf, index: idxBase + 0, bytesPerIndex: faces.bytesPerIndex)
                let i1 = readIndex(iBuf, index: idxBase + 1, bytesPerIndex: faces.bytesPerIndex)
                let i2 = readIndex(iBuf, index: idxBase + 2, bytesPerIndex: faces.bytesPerIndex)
                let h0 = transformVertex(vBuf, index: i0, stride: verts.stride, offset: verts.offset, xform: xform)
                let h1 = transformVertex(vBuf, index: i1, stride: verts.stride, offset: verts.offset, xform: xform)
                let h2 = transformVertex(vBuf, index: i2, stride: verts.stride, offset: verts.offset, xform: xform)
                tryAppend(h0: h0, h1: h1, h2: h2, isPlane: false)
            }
        }

        // 3. Select <= maxTriangles. Floors/tables decide whether Mario can be put down and whether the
        //    game sends him back (no floor under him), so keep horizontal planes first, then upward-facing
        //    mesh faces, then the rest, each nearest-first. (Uniform striding used to punch holes into the
        //    floor once the cap dropped to 10k, sending Mario back into the game while he ran around.)
        priorityTris.sort { a, b in a.priority != b.priority ? a.priority > b.priority : a.dist2 < b.dist2 }
        var selected: [CandidateTri] = Array(priorityTris.prefix(Self.maxTriangles))
        if selected.count < Self.maxTriangles {
            otherTris.sort { $0.dist2 < $1.dist2 }
            selected.append(contentsOf: otherTris.prefix(Self.maxTriangles - selected.count))
        }
        let droppedFloor = max(0, priorityTris.count - Self.maxTriangles)
        if droppedFloor > 0 {
            NSLog("[room] %d floor/table triangles beyond the %d cap dropped (farthest first)", droppedFloor, Self.maxTriangles)
        }

        func host(_ t: CandidateTri) -> [SIMD3<Float>] {
            [t.v0, t.v1, t.v2].map { roomSpace.roomUnitsToHost(SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z))) }
        }
        let walkable = selected.filter { $0.priority > 0 }.flatMap(host)
        // All of them near the user, also those beyond the collision's cap.
        let sides = otherTris.filter { $0.dist2 < 12 }.flatMap(host)
        os_unfair_lock_lock(&lock)
        _walkable = walkable
        _sides = sides
        let extra = extraTriangles
        let submitted = onSubmitted
        onSubmitted = nil
        os_unfair_lock_unlock(&lock)

        var flat = [Int16]()
        flat.reserveCapacity(selected.count * 9 + extra.count * 3)
        for i in stride(from: 0, to: extra.count - 2, by: 3) {
            let r = (0..<3).map { roomSpace.hostToRoomUnits(extra[i + $0]) }
            guard r.allSatisfy({ max(abs($0.x), max(abs($0.y), abs($0.z))) < RoomCoordinateSpace.maxCoordUnits }) else { continue }
            for p in r { flat.append(Int16(p.x.rounded())); flat.append(Int16(p.y.rounded())); flat.append(Int16(p.z.rounded())) }
        }
        for t in selected {
            flat.append(t.v0.x); flat.append(t.v0.y); flat.append(t.v0.z)
            flat.append(t.v1.x); flat.append(t.v1.y); flat.append(t.v1.z)
            flat.append(t.v2.x); flat.append(t.v2.y); flat.append(t.v2.z)
        }

        let coverage = roomSpace.coverageHalfExtentMeters
        let logScale = abs(roomSpace.metersPerGameUnit - lastLoggedScale) > 1e-6
        if logScale { lastLoggedScale = roomSpace.metersPerGameUnit }

        gameLoop.enqueueRoomMesh(flat) { surfaceCount in
            submitted?()
            if logScale || surfaceCount >= 0 {
                NSLog("[room] Submitted %d triangles -> %d SM64 surfaces (s_room=%.6f m/unit, coverage=±%.2f m)",
                      selected.count, surfaceCount, roomSpace.metersPerGameUnit, coverage)
            }
        }
    }

    private func readIndex(_ ptr: UnsafeRawPointer, index: Int, bytesPerIndex: Int) -> Int {
        if bytesPerIndex == 2 {
            return Int(ptr.load(fromByteOffset: index * 2, as: UInt16.self))
        } else {
            return Int(ptr.load(fromByteOffset: index * 4, as: UInt32.self))
        }
    }

    private func transformVertex(_ ptr: UnsafeRawPointer, index: Int, stride: Int, offset: Int, xform: simd_float4x4) -> SIMD3<Float> {
        let base = index * stride + offset
        let vx = ptr.load(fromByteOffset: base + 0, as: Float.self)
        let vy = ptr.load(fromByteOffset: base + 4, as: Float.self)
        let vz = ptr.load(fromByteOffset: base + 8, as: Float.self)
        let w = xform * SIMD4<Float>(vx, vy, vz, 1)
        return SIMD3<Float>(w.x, w.y, w.z)
    }
}
