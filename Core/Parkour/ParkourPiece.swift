import simd

/// Pieces of a living-room parkour course. All shapes are this project's own (no game assets).
/// Local frame: origin at the centre of the bottom, +Y up, meters.
public enum ParkourKind: Int, CaseIterable, Sendable {
    case block, ramp, bridge, pipe, bouncePad, crystal, start, finish

    /// Solid pieces become room collision that Mario walks on.
    public var isSolid: Bool { self == .block || self == .ramp || self == .bridge || self == .bouncePad || self == .pipe }

    /// Let go within this distance above something, a piece settles on it; higher up it stays in the air.
    /// Shorter for blocks: from where Mario fits under them they hang in the air, to be hit from below.
    public var settleDistance: Float { self == .block ? 0.18 : 0.25 }

    /// Height of a crystal's centre above the ground.
    public static let crystalCentre: Float = 0.085

    /// Width, height and depth, for collision, picking and resting on what is below (a loaded model's own size).
    public var size: SIMD3<Float> { ParkourMesh.shapes.sizes[self] ?? defaultSize }
    public var hasModelSize: Bool { ParkourMesh.shapes.sizes[self] != nil }

    var defaultSize: SIMD3<Float> {
        switch self {
        case .block: return SIMD3(0.10, 0.10, 0.10)
        case .ramp: return SIMD3(0.14, 0.10, 0.24)
        case .bridge: return SIMD3(0.13, 0.01, 0.44)
        case .bouncePad: return SIMD3(0.14, 0.02, 0.14)
        case .pipe: return SIMD3(0.13, 0.10, 0.13)
        case .crystal: return SIMD3(0.06, 0.14, 0.06)
        case .start, .finish: return SIMD3(0.18, 0.20, 0.18)
        }
    }
}

public struct ParkourPiece: Sendable {
    public var id: Int
    public var kind: ParkourKind
    public var position: SIMD3<Float>
    public var yaw: Float
    /// Bounce pads: how high Mario is thrown (meters).
    public var launchHeight: Float = 0.6
    /// Crystals: collected; blocks: broken. Back when the run starts over or building begins.
    public var collected = false

    public var transform: simd_float4x4 {
        let c = cos(yaw), s = sin(yaw)
        return simd_float4x4(SIMD4(c, 0, -s, 0), SIMD4(0, 1, 0, 0), SIMD4(s, 0, c, 0), SIMD4(position, 1))
    }

    func local(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let d = p - position, c = cos(yaw), s = sin(yaw)
        return SIMD3(c * d.x - s * d.z, d.y, s * d.x + c * d.z)
    }

    public func worldTriangles() -> [SIMD3<Float>] {
        let t = transform
        return ParkourMesh.mesh(kind).map { v in
            let w = t * SIMD4(v.position, 1)
            return SIMD3(w.x, w.y, w.z)
        }
    }
}

public struct ParkourVertex: Sendable {
    public var position: SIMD3<Float>
    public var color: SIMD3<Float>
}

/// Triangle lists, counter-clockwise from outside: used both for drawing and as collision.
public enum ParkourMesh {
    struct Shapes { var sizes: [ParkourKind: SIMD3<Float>]; var meshes: [[ParkourVertex]] }
    /// Replaced only while the renderer is being created, before any course exists.
    nonisolated(unsafe) private(set) static var shapes = makeShapes([:])
    static func setSizes(_ sizes: [ParkourKind: SIMD3<Float>]) { shapes = makeShapes(sizes) }
    private static func makeShapes(_ sizes: [ParkourKind: SIMD3<Float>]) -> Shapes {
        Shapes(sizes: sizes, meshes: ParkourKind.allCases.map { build($0, size: sizes[$0] ?? $0.defaultSize) })
    }
    public static func mesh(_ k: ParkourKind) -> [ParkourVertex] { shapes.meshes[k.rawValue] }

    private static func build(_ kind: ParkourKind, size s: SIMD3<Float>) -> [ParkourVertex] {
        var out: [ParkourVertex] = []
        func tri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ col: SIMD3<Float>) {
            for p in [a, b, c] { out.append(ParkourVertex(position: p, color: col)) }
        }
        func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, _ col: SIMD3<Float>) {
            tri(a, b, c, col); tri(a, c, d, col)
        }
        func box(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, side: SIMD3<Float>, top: SIMD3<Float>) {
            let (x0, y0, z0, x1, y1, z1) = (lo.x, lo.y, lo.z, hi.x, hi.y, hi.z)
            quad(SIMD3(x0, y1, z0), SIMD3(x0, y1, z1), SIMD3(x1, y1, z1), SIMD3(x1, y1, z0), top)
            quad(SIMD3(x0, y0, z0), SIMD3(x1, y0, z0), SIMD3(x1, y0, z1), SIMD3(x0, y0, z1), side)
            quad(SIMD3(x0, y0, z1), SIMD3(x1, y0, z1), SIMD3(x1, y1, z1), SIMD3(x0, y1, z1), side)
            quad(SIMD3(x1, y0, z0), SIMD3(x0, y0, z0), SIMD3(x0, y1, z0), SIMD3(x1, y1, z0), side)
            quad(SIMD3(x1, y0, z1), SIMD3(x1, y0, z0), SIMD3(x1, y1, z0), SIMD3(x1, y1, z1), side)
            quad(SIMD3(x0, y0, z0), SIMD3(x0, y0, z1), SIMD3(x0, y1, z1), SIMD3(x0, y1, z0), side)
        }
        func disc(radius: Float, height: Float, side: SIMD3<Float>, top: SIMD3<Float>, sides n: Int = 12) {
            func p(_ i: Int, _ y: Float) -> SIMD3<Float> {
                let a = Float(i) / Float(n) * 2 * .pi
                return SIMD3(sin(a) * radius, y, cos(a) * radius)
            }
            for i in 0..<n {
                tri(SIMD3(0, height, 0), p(i, height), p(i + 1, height), top)
                tri(SIMD3(0, 0, 0), p(i + 1, 0), p(i, 0), side)
                quad(p(i, 0), p(i + 1, 0), p(i + 1, height), p(i, height), side)
            }
        }
        func flag(_ col: SIMD3<Float>) {
            disc(radius: 0.09, height: 0.004, side: col * 0.7, top: col)
            box(SIMD3(-0.088, 0, -0.004), SIMD3(-0.080, 0.20, 0.004), side: SIMD3(repeating: 0.85), top: SIMD3(repeating: 0.95))
            box(SIMD3(-0.080, 0.14, -0.002), SIMD3(0.0, 0.195, 0.002), side: col, top: col)
        }
        let h = SIMD3(s.x / 2, s.y, s.z / 2)
        switch kind {
        case .block:
            box(SIMD3(-h.x, 0, -h.z), h, side: SIMD3(0.16, 0.52, 0.55), top: SIMD3(0.36, 0.80, 0.78))
        case .ramp:   // rises toward -Z
            let side = SIMD3<Float>(0.72, 0.36, 0.20), top = SIMD3<Float>(0.96, 0.62, 0.34)
            let a = SIMD3<Float>(-h.x, 0, h.z), b = SIMD3<Float>(h.x, 0, h.z)
            let c = SIMD3<Float>(h.x, h.y, -h.z), d = SIMD3<Float>(-h.x, h.y, -h.z)
            let e = SIMD3<Float>(h.x, 0, -h.z), f = SIMD3<Float>(-h.x, 0, -h.z)
            quad(a, b, c, d, top); quad(f, e, b, a, side); quad(e, f, d, c, side)
            tri(b, e, c, side); tri(f, a, d, side)
        case .bridge:
            box(SIMD3(-h.x, 0, -h.z), h, side: SIMD3(0.42, 0.30, 0.62), top: SIMD3(0.68, 0.54, 0.90))
        case .bouncePad:
            disc(radius: h.x, height: s.y, side: SIMD3(0.20, 0.22, 0.28), top: SIMD3(0.98, 0.42, 0.62), sides: 8)
        case .pipe:
            disc(radius: h.x, height: s.y, side: SIMD3(0.10, 0.50, 0.30), top: SIMD3(0.22, 0.72, 0.42), sides: 16)
        case .crystal:
            let mid: Float = 0.085, r: Float = 0.03
            let ring = [SIMD3<Float>(0, mid, r), SIMD3(r, mid, 0), SIMD3(0, mid, -r), SIMD3(-r, mid, 0)]
            let cols: [SIMD3<Float>] = [SIMD3(0.45, 0.95, 1.0), SIMD3(0.25, 0.75, 0.95), SIMD3(0.55, 1.0, 0.95), SIMD3(0.20, 0.65, 0.90)]
            for i in 0..<4 {
                tri(SIMD3(0, mid + 0.05, 0), ring[i], ring[(i + 1) % 4], cols[i])
                tri(SIMD3(0, mid - 0.05, 0), ring[(i + 1) % 4], ring[i], cols[i] * 0.75)
            }
        case .start: flag(SIMD3(0.30, 0.80, 0.40))
        case .finish: flag(SIMD3(0.98, 0.78, 0.22))
        }
        return out
    }
}

/// Height queries against triangle soups (vertices in threes, host space).
public enum ParkourSurface {
    /// Highest triangle at (x, z) that is not above `maxY`.
    public static func height(_ tris: [SIMD3<Float>], x: Float, z: Float, maxY: Float) -> Float? {
        var best: Float?
        var i = 0
        while i + 2 < tris.count {
            let a = tris[i], b = tris[i + 1], c = tris[i + 2]
            i += 3
            let d = (b.z - c.z) * (a.x - c.x) + (c.x - b.x) * (a.z - c.z)
            if abs(d) < 1e-9 { continue }
            let u = ((b.z - c.z) * (x - c.x) + (c.x - b.x) * (z - c.z)) / d
            let v = ((c.z - a.z) * (x - c.x) + (a.x - c.x) * (z - c.z)) / d
            let w = 1 - u - v
            if u < -1e-4 || v < -1e-4 || w < -1e-4 { continue }
            let y = u * a.y + v * b.y + w * c.y
            if y <= maxY && y > (best ?? -.greatestFiniteMagnitude) { best = y }
        }
        return best
    }
}
