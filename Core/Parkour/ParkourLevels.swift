import Foundation
import simd

/// Ready-made courses. Positions are metres on the floor: +X right, +Z toward the user, Y up; yaw in degrees.
/// They are laid out for pieces of the built-in sizes and for Mario at `marioHeight`.
public struct ParkourLevel: Sendable {
    public struct Item: Sendable {
        public var kind: ParkourKind, position: SIMD3<Float>, yaw: Float, launch: Float
    }
    public var id: Int
    public var name: String
    /// Floor it needs: width (X) and depth (Z).
    public var size: SIMD2<Float>
    public var items: [Item]

    public static let marioHeight: Float = 0.14
    public static var metersPerGameUnit: Float { marioHeight / 160 }

    static func at(_ k: ParkourKind, _ x: Float, _ y: Float, _ z: Float, yaw: Float = 0, launch: Float = 0.6) -> Item {
        Item(kind: k, position: SIMD3(x, y, z), yaw: yaw, launch: launch)
    }
    /// Blocks side by side from the first position, `nx` along X and `nz` along Z.
    static func blocks(_ x: Float, _ y: Float, _ z: Float, nx: Int = 1, nz: Int = 1) -> [Item] {
        (0..<nx).flatMap { i in (0..<nz).map { j in at(.block, x + Float(i) * 0.1, y, z + Float(j) * 0.1) } }
    }
    // A ramp at yaw 0 rises toward -Z.
    static let right: Float = -90, left: Float = 90, back: Float = 0, front: Float = 180

    public static let all: [ParkourLevel] = [
        // Up a ramp, over a bridge, down to the castle.
        ParkourLevel(id: 1, name: "First Steps", size: SIMD2(1.8, 0.7), items: [
            at(.start, -0.76, 0, 0), at(.ramp, -0.46, 0, 0, yaw: right), at(.bridge, 0.06, 0.10, 0, yaw: 90), at(.finish, 0.76, 0, 0, yaw: -90),
            at(.crystal, -0.46, 0.05, 0), at(.crystal, -0.24, 0.10, 0), at(.crystal, 0.06, 0.11, 0), at(.crystal, 0.28, 0.10, 0),
            at(.crystal, 0.52, 0, 0.18), at(.crystal, 0.52, 0, -0.18),
        ] + blocks(-0.29, 0, -0.05, nx: 2, nz: 2) + blocks(0.23, 0, -0.05, nx: 2, nz: 2)),

        // Bricks in the air with coins on top: hit them from below.
        ParkourLevel(id: 2, name: "Brick Row", size: SIMD2(1.7, 0.9), items: [
            at(.start, -0.70, 0, 0.22), at(.finish, 0.66, 0, -0.22),
            at(.crystal, -0.35, 0.34, -0.10), at(.crystal, -0.15, 0.34, -0.10), at(.crystal, 0.05, 0.34, -0.10), at(.crystal, 0.25, 0.34, -0.10),
            at(.crystal, -0.20, 0, 0.28), at(.crystal, 0.45, 0, 0.25),
        ] + blocks(-0.35, 0.24, -0.10, nx: 7)),

        // Two islands too high to jump to; each pipe leads to the next one.
        ParkourLevel(id: 3, name: "Pipe Islands", size: SIMD2(1.7, 1.3), items: [
            at(.start, -0.66, 0, 0.48), at(.finish, 0.62, 0, 0.48),
            at(.pipe, -0.28, 0, 0.36), at(.pipe, -0.68, 0.45, -0.45), at(.pipe, 0.68, 0.45, -0.45), at(.pipe, 0.14, 0, 0.12),
            at(.crystal, -0.48, 0.45, -0.36), at(.crystal, -0.34, 0.45, -0.52), at(.crystal, 0.48, 0.45, -0.36), at(.crystal, 0.34, 0.45, -0.52),
            at(.crystal, 0.32, 0, 0.38), at(.crystal, -0.15, 0, -0.05),
        ] + blocks(-0.73, 0.35, -0.55, nx: 5, nz: 3) + blocks(0.33, 0.35, -0.55, nx: 5, nz: 3)),

        // Two ramps up, two bridges high above the floor and a jump; whoever falls climbs again.
        ParkourLevel(id: 4, name: "Sky Bridges", size: SIMD2(2.0, 1.2), items: [
            at(.start, -0.88, 0, 0.42), at(.ramp, -0.60, 0, 0.42, yaw: right), at(.ramp, -0.16, 0.10, 0.42, yaw: right),
            at(.bridge, 0.06, 0.20, 0.13), at(.bridge, 0.36, 0.20, -0.12, yaw: 90), at(.finish, 0.80, 0, 0.48),
            at(.crystal, -0.38, 0.10, 0.42), at(.crystal, 0.06, 0.21, 0.13), at(.crystal, 0.36, 0.21, -0.12), at(.crystal, 0.66, 0.20, 0.18),
            at(.crystal, 0.50, 0, 0.45),
        ] + blocks(-0.43, 0, 0.37, nx: 2, nz: 2) + blocks(0.01, 0.10, 0.37, nx: 2, nz: 2) + blocks(0.01, 0.10, -0.17, nx: 2, nz: 2)
          + blocks(0.61, 0.10, -0.17, nx: 2, nz: 2) + blocks(0.61, 0.10, 0.13, nx: 2, nz: 2)),

        // Everything: ramp, gap, bounce pad, high island, pipe, bricks, castle.
        ParkourLevel(id: 5, name: "Castle Dash", size: SIMD2(2.0, 1.5), items: [
            at(.start, -0.88, 0, 0.50), at(.ramp, -0.60, 0, 0.50, yaw: right), at(.bouncePad, 0.30, 0, 0.50, launch: 0.55),
            at(.pipe, 0.70, 0.40, 0.10), at(.pipe, -0.75, 0, -0.15), at(.finish, 0.72, 0, -0.60),
            at(.crystal, -0.38, 0.10, 0.50), at(.crystal, -0.08, 0.10, 0.50), at(.crystal, 0.50, 0.40, 0.40), at(.crystal, 0.72, 0.40, 0.42),
            at(.crystal, -0.40, 0.34, -0.45), at(.crystal, -0.20, 0.34, -0.45), at(.crystal, 0.00, 0.34, -0.45), at(.crystal, 0.35, 0, -0.45),
        ] + blocks(-0.43, 0, 0.45, nx: 2, nz: 2) + blocks(-0.13, 0, 0.45, nx: 2, nz: 2)
          + blocks(0.45, 0.30, 0.35, nx: 4, nz: 3) + blocks(0.65, 0.30, 0.05, nx: 2, nz: 3)
          + blocks(-0.40, 0.24, -0.45, nx: 5)),
    ]

    public static func pose(_ p: SIMD3<Float>, _ yaw: Float) -> simd_float4x4 {
        ParkourPiece(id: 0, kind: .block, position: p, yaw: yaw).transform
    }
}

/// Free floor, as a grid of 5 cm cells round the user.
public struct FloorMap {
    public static let cell: Float = 0.05, half = 60          // 6 x 6 m
    public private(set) var floorY: Float
    private let origin: SIMD2<Float>
    private var free: [Bool]

    /// `walkable`: upward-facing triangles of the room; `sides`: its other triangles.
    public init?(walkable: [SIMD3<Float>], sides: [SIMD3<Float>] = [], around head: SIMD3<Float>, floorY known: Float?) {
        origin = SIMD2(head.x, head.z)
        let n = Self.half * 2
        // Floor height: the detected floor, else the lowest level with a fair amount of area.
        if let known { floorY = known } else {
            var area: [Int: Float] = [:]
            for i in stride(from: 0, to: walkable.count - 2, by: 3) where walkable[i].y < head.y - 0.4 {
                area[Int((walkable[i].y / 0.04).rounded()), default: 0] += simd_length(simd_cross(walkable[i + 1] - walkable[i], walkable[i + 2] - walkable[i])) / 2
            }
            guard let low = area.filter({ $0.value > 0.4 }).keys.min() else { return nil }
            floorY = Float(low) * 0.04
        }
        var floor = [Bool](repeating: false, count: n * n), blocked = floor
        for i in stride(from: 0, to: walkable.count - 2, by: 3) {
            let t = (walkable[i], walkable[i + 1], walkable[i + 2])
            let lo = simd_min(simd_min(t.0, t.1), t.2), hi = simd_max(simd_max(t.0, t.1), t.2)
            let isFloor = abs(lo.y - floorY) < 0.04 && abs(hi.y - floorY) < 0.04
            let isObstacle = hi.y > floorY + 0.06 && lo.y < floorY + 1.3
            guard isFloor || isObstacle else { continue }
            func index(_ v: Float, _ o: Float, up: Bool) -> Int { let c = (v - o) / Self.cell + Float(Self.half); return min(n - 1, max(0, Int(up ? c.rounded(.down) : c.rounded(.down)))) }
            let x0 = index(lo.x, origin.x, up: false), x1 = index(hi.x, origin.x, up: true), z0 = index(lo.z, origin.y, up: false), z1 = index(hi.z, origin.y, up: true)
            let d = (t.1.z - t.2.z) * (t.0.x - t.2.x) + (t.2.x - t.1.x) * (t.0.z - t.2.z)
            guard abs(d) > 1e-9 else { continue }
            for z in z0...z1 { for x in x0...x1 {
                if isObstacle && !isFloor { blocked[z * n + x] = true; continue }
                let px = origin.x + (Float(x - Self.half) + 0.5) * Self.cell, pz = origin.y + (Float(z - Self.half) + 0.5) * Self.cell
                let u = ((t.1.z - t.2.z) * (px - t.2.x) + (t.2.x - t.1.x) * (pz - t.2.z)) / d
                let v = ((t.2.z - t.0.z) * (px - t.2.x) + (t.0.x - t.2.x) * (pz - t.2.z)) / d
                if u >= -0.001 && v >= -0.001 && u + v <= 1.001 { floor[z * n + x] = true }
            } }
        }
        // Walls and the sides of things standing on the floor. Sampled along the triangle: its bounding box would
        // also close the floor beside a slanting wall.
        for i in stride(from: 0, to: sides.count - 2, by: 3) {
            let a = sides[i], b = sides[i + 1], c = sides[i + 2]
            let lo = min(a.y, b.y, c.y), hi = max(a.y, b.y, c.y)
            guard hi > floorY + 0.06, lo < floorY + 0.5 else { continue }
            let long = max(simd_distance(a, b), simd_distance(b, c), simd_distance(a, c))
            let k = min(40, max(1, Int((long / 0.04).rounded(.up))))
            for u in 0...k { for v in 0...(k - u) {
                let p = a + (b - a) * (Float(u) / Float(k)) + (c - a) * (Float(v) / Float(k))
                guard p.y > floorY + 0.06, p.y < floorY + 0.5 else { continue }
                let x = Int(((p.x - origin.x) / Self.cell + Float(Self.half)).rounded(.down)), z = Int(((p.z - origin.y) / Self.cell + Float(Self.half)).rounded(.down))
                if x >= 0 && z >= 0 && x < n && z < n { blocked[z * n + x] = true }
            } }
        }
        free = zip(floor, blocked).map { $0 && !$1 }
    }

    private func isFree(_ x: Float, _ z: Float) -> Bool {
        let n = Self.half * 2
        let i = Int(((x - origin.x) / Self.cell + Float(Self.half)).rounded(.down)), j = Int(((z - origin.y) / Self.cell + Float(Self.half)).rounded(.down))
        return i >= 0 && j >= 0 && i < n && j < n && free[j * n + i]
    }

    /// Share of the rectangle that is free floor (0...1).
    public func fit(_ size: SIMD2<Float>, centre: SIMD2<Float>, yaw: Float, step: Float = 0.1) -> Float {
        let c = cos(yaw), s = sin(yaw)
        let nx = max(2, Int((size.x / step).rounded(.up)) + 1), nz = max(2, Int((size.y / step).rounded(.up)) + 1)
        var ok = 0
        for i in 0..<nx { for j in 0..<nz {
            let x = (Float(i) / Float(nx - 1) - 0.5) * size.x, z = (Float(j) / Float(nz - 1) - 0.5) * size.y
            if isFree(centre.x + c * x + s * z, centre.y - s * x + c * z) { ok += 1 }
        } }
        return Float(ok) / Float(nx * nz)
    }

    public struct Fit: Sendable {
        public var centre: SIMD2<Float>, yaw: Float
        /// Free share of the floor under the pieces, and of the whole outline.
        public var pieces: Float, outline: Float
        /// The pieces must stand free; the space round them may touch a wall or a bag here and there.
        public var fits: Bool { pieces >= 0.97 && outline >= 0.85 }
    }

    public func fit(_ level: ParkourLevel, centre: SIMD2<Float>, yaw: Float) -> Fit {
        Fit(centre: centre, yaw: yaw, pieces: freeShare(Self.footprint(level), centre: centre, yaw: yaw), outline: fit(level.size, centre: centre, yaw: yaw))
    }

    /// Points under the pieces, in the level's own frame.
    private static func footprint(_ level: ParkourLevel) -> [SIMD2<Float>] {
        level.items.filter { $0.kind != .crystal }.flatMap { i -> [SIMD2<Float>] in
            let s = i.kind.size, m = ParkourLevel.pose(i.position, i.yaw * .pi / 180)
            let nx = max(1, Int((s.x / 0.1).rounded())), nz = max(1, Int((s.z / 0.1).rounded()))
            return (0..<nx).flatMap { a in (0..<nz).map { b in
                let w = m * SIMD4((Float(a) + 0.5) / Float(nx) * s.x - s.x / 2, 0, (Float(b) + 0.5) / Float(nz) * s.z - s.z / 2, 1)
                return SIMD2(w.x, w.z)
            } }
        }
    }

    private func freeShare(_ points: [SIMD2<Float>], centre: SIMD2<Float>, yaw: Float) -> Float {
        let c = cos(yaw), s = sin(yaw)
        var ok = 0
        for p in points where isFree(centre.x + c * p.x + s * p.y, centre.y - s * p.x + c * p.y) { ok += 1 }
        return Float(ok) / Float(max(1, points.count))
    }

    /// The best free place for a level: near the user, its front toward them.
    public func place(_ level: ParkourLevel) -> Fit? {
        var best: (fit: Fit, score: Float)?
        let reach = 24, points = Self.footprint(level)
        for i in -reach...reach { for j in -reach...reach {
            let o = SIMD2(Float(i), Float(j)) * 0.1, c = origin + o, d = simd_length(o)
            guard d > 0.45, d < 2.4, isFree(c.x, c.y) else { continue }
            let facing = atan2(-o.x, -o.y)
            for k in 0..<24 {
                let yaw = Float(k) * .pi / 12
                let turned = abs(atan2(sin(yaw - facing), cos(yaw - facing)))
                // Standing on the level is worse than having it a little farther away.
                let close = max(0, level.size.y / 2 + 0.25 - d)
                let minus = d * 0.25 + turned * 0.25 + close, toBeat = best?.score ?? -.greatestFiniteMagnitude
                guard 0.99 * 14 + 0.97 * 5 - minus > toBeat else { continue }
                let free = freeShare(points, centre: c, yaw: yaw)
                guard min(free, 0.99) * 14 + 0.97 * 5 - minus > toBeat else { continue }
                let f = Fit(centre: c, yaw: yaw, pieces: free, outline: fit(level.size, centre: c, yaw: yaw))
                let score = min(f.pieces, 0.99) * 14 + min(f.outline, 0.97) * 5 - minus
                if score > toBeat { best = (f, score) }
            }
        } }
        return best?.fit
    }
}
