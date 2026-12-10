import CoreGraphics
import Foundation
import ImageIO
import simd

/// Minimal reader for static glTF 2.0 binary (.glb) models: triangles, node transforms, vertex colours and one
/// base-colour texture per material. No skins, animation, transparency, or Draco/meshopt compression.
public struct GLBModel {
    public struct Vertex { public var position: SIMD3<Float>, normal: SIMD3<Float>, color: SIMD3<Float>, uv: SIMD2<Float> }
    /// Triangles (vertices in threes) sharing one texture; colours are linear.
    public struct Part { public var vertices: [Vertex]; public var image: Int? }

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
        init(_ d: String) { description = d }
    }

    public var parts: [Part] = []
    public var images: [CGImage] = []
    /// Collision width, height and depth (meters) from the file's asset.extras.parkourCollision: for models whose
    /// look and solid part differ (a bridge with railings). Such a model is already in place: no fitting.
    public var collision: SIMD3<Float>?
    public var triangleCount: Int { parts.reduce(0) { $0 + $1.vertices.count / 3 } }

    public var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in parts { for v in p.vertices { lo = simd_min(lo, v.position); hi = simd_max(hi, v.position) } }
        return (lo, hi)
    }

    public mutating func transform(scale: Float, offset: SIMD3<Float>) {
        for i in parts.indices { for j in parts[i].vertices.indices {
            parts[i].vertices[j].position = parts[i].vertices[j].position * scale + offset
        } }
    }

    // MARK: File layout

    private struct Root: Decodable {
        struct Scene: Decodable { var nodes: [Int]? }
        struct Node: Decodable {
            var children: [Int]?, mesh: Int?, matrix: [Float]?, translation: [Float]?, rotation: [Float]?, scale: [Float]?
        }
        struct Primitive: Decodable { var attributes: [String: Int], indices: Int?, material: Int?, mode: Int? }
        struct Mesh: Decodable { var primitives: [Primitive] }
        struct TextureRef: Decodable { var index: Int }
        struct PBR: Decodable { var baseColorFactor: [Float]?, baseColorTexture: TextureRef? }
        struct Material: Decodable { var pbrMetallicRoughness: PBR? }
        struct Texture: Decodable { var source: Int? }
        struct Image: Decodable { var bufferView: Int? }
        struct View: Decodable { var buffer: Int, byteOffset: Int?, byteLength: Int, byteStride: Int? }
        struct Accessor: Decodable {
            var bufferView: Int?, byteOffset: Int?, componentType: Int, count: Int, type: String, normalized: Bool?
        }
        struct Extras: Decodable { var parkourCollision: [Float]? }
        struct Asset: Decodable { var extras: Extras? }
        var asset: Asset?
        var scene: Int?, scenes: [Scene]?, nodes: [Node]?, meshes: [Mesh]?, materials: [Material]?
        var textures: [Texture]?, images: [Image]?, bufferViews: [View]?, accessors: [Accessor]?
        var extensionsRequired: [String]?
    }

    public init(data: Data) throws {
        let d = Data(data)      // indices from 0
        func u32(_ at: Int) throws -> Int {
            guard at >= 0, at + 4 <= d.count else { throw Failure("file is cut short") }
            return Int(d[at]) | Int(d[at + 1]) << 8 | Int(d[at + 2]) << 16 | Int(d[at + 3]) << 24
        }
        guard try u32(0) == 0x46546C67, try u32(4) == 2 else { throw Failure("not a glTF 2.0 .glb file") }
        var json: Data?, bin = Data(), at = 12
        while at + 8 <= d.count {
            let n = try u32(at), type = try u32(at + 4)
            guard at + 8 + n <= d.count else { throw Failure("file is cut short") }
            let chunk = d.subdata(in: (at + 8)..<(at + 8 + n))
            if type == 0x4E4F534A { json = chunk } else if type == 0x004E4942 && bin.isEmpty { bin = chunk }
            at += 8 + n
        }
        guard let json else { throw Failure("no JSON chunk") }
        let root = try JSONDecoder().decode(Root.self, from: json)
        let unsupported = (root.extensionsRequired ?? []).filter { $0 != "KHR_materials_unlit" && $0 != "KHR_texture_transform" }
        guard unsupported.isEmpty else { throw Failure("needs unsupported extension \(unsupported.joined(separator: ", ")); export without compression") }

        if let c = root.asset?.extras?.parkourCollision {
            guard c.count == 3, c.allSatisfy({ $0 > 0.001 && $0 < 2 }) else { throw Failure("bad parkourCollision") }
            collision = SIMD3(c[0], c[1], c[2])
        }

        func item<T>(_ a: [T]?, _ i: Int, _ what: String) throws -> T {
            guard let a, a.indices.contains(i) else { throw Failure("missing \(what) \(i)") }
            return a[i]
        }
        /// Accessor as rows of floats; integers stay whole numbers unless marked normalized.
        func read(_ index: Int) throws -> [[Float]] {
            let a = try item(root.accessors, index, "accessor")
            let widths = ["SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4], bytes = [5121: 1, 5123: 2, 5125: 4, 5126: 4]
            guard let w = widths[a.type], let b = bytes[a.componentType], let vi = a.bufferView else { throw Failure("unsupported vertex data") }
            let view = try item(root.bufferViews, vi, "buffer view")
            let start = (view.byteOffset ?? 0) + (a.byteOffset ?? 0), stride = view.byteStride ?? w * b
            guard view.buffer == 0, start >= 0, stride > 0, a.count > 0, a.count < 5_000_000,
                  start + (a.count - 1) * stride + w * b <= bin.count else { throw Failure("vertex data outside the file") }
            return bin.withUnsafeBytes { raw in
                (0..<a.count).map { row in (0..<w).map { c in
                    let p = start + row * stride + c * b
                    switch a.componentType {
                    case 5126: return raw.loadUnaligned(fromByteOffset: p, as: Float.self)
                    case 5125: return Float(raw.loadUnaligned(fromByteOffset: p, as: UInt32.self))
                    case 5123: return Float(raw.loadUnaligned(fromByteOffset: p, as: UInt16.self)) / (a.normalized == true ? 65535 : 1)
                    default: return Float(raw[p]) / (a.normalized == true ? 255 : 1)
                    }
                } }
            }
        }

        var imageSlot: [Int: Int] = [:]
        func image(forTexture t: Int) throws -> Int? {
            guard let source = try item(root.textures, t, "texture").source else { return nil }
            if let s = imageSlot[source] { return s }
            guard let vi = try item(root.images, source, "image").bufferView else { throw Failure("texture is a separate file; embed it in the .glb") }
            let v = try item(root.bufferViews, vi, "buffer view"), o = v.byteOffset ?? 0
            guard v.buffer == 0, o >= 0, v.byteLength > 0, o + v.byteLength <= bin.count,
                  let src = CGImageSourceCreateWithData(bin.subdata(in: o..<(o + v.byteLength)) as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Failure("cannot read an embedded texture (use PNG or JPEG)") }
            images.append(img)
            imageSlot[source] = images.count - 1
            return images.count - 1
        }

        func add(_ meshIndex: Int, _ m: simd_float4x4) throws {
            let linear = simd_float3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z), SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                       SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
            let mirrored = linear.determinant < 0
            let normalMatrix = abs(linear.determinant) > 1e-20 ? linear.inverse.transpose : linear
            for p in try item(root.meshes, meshIndex, "mesh").primitives where (p.mode ?? 4) == 4 {
                guard let pa = p.attributes["POSITION"] else { continue }
                let pos = try read(pa), nor = try p.attributes["NORMAL"].map(read)
                let uv = try p.attributes["TEXCOORD_0"].map(read), col = try p.attributes["COLOR_0"].map(read)
                let order = try p.indices.map { try read($0).map { Int($0[0]) } } ?? Array(0..<pos.count)
                let pbr = try p.material.map { try item(root.materials, $0, "material") }?.pbrMetallicRoughness
                let f = pbr?.baseColorFactor ?? [1, 1, 1, 1]
                let factor = f.count >= 3 ? SIMD3(f[0], f[1], f[2]) : SIMD3<Float>(repeating: 1)
                let tex = uv == nil ? nil : try pbr?.baseColorTexture.flatMap { try image(forTexture: $0.index) }
                func vertex(_ i: Int) throws -> Vertex {
                    guard pos.indices.contains(i), pos[i].count == 3 else { throw Failure("bad vertex index") }
                    let w = m * SIMD4(pos[i][0], pos[i][1], pos[i][2], 1)
                    var v = Vertex(position: SIMD3(w.x, w.y, w.z), normal: .zero, color: factor, uv: .zero)
                    if let n = nor, i < n.count, n[i].count == 3 { v.normal = normalMatrix * SIMD3(n[i][0], n[i][1], n[i][2]) }
                    if let t = uv, i < t.count, t[i].count == 2 { v.uv = SIMD2(t[i][0], t[i][1]) }
                    if let c = col, i < c.count, c[i].count >= 3 { v.color *= SIMD3(c[i][0], c[i][1], c[i][2]) }
                    return v
                }
                var out: [Vertex] = []
                out.reserveCapacity(order.count)
                for k in stride(from: 0, to: order.count - 2, by: 3) {
                    var t = [try vertex(order[k]), try vertex(order[k + 1]), try vertex(order[k + 2])]
                    if mirrored { t.swapAt(1, 2) }
                    let face = simd_cross(t[1].position - t[0].position, t[2].position - t[0].position)
                    guard simd_length(face) > 0 else { continue }
                    for j in 0..<3 {
                        t[j].normal = simd_normalize(simd_length(t[j].normal) > 1e-12 ? t[j].normal : face)
                        out.append(t[j])
                    }
                }
                if !out.isEmpty { parts.append(Part(vertices: out, image: tex)) }
            }
        }
        func visit(_ i: Int, _ parent: simd_float4x4, depth: Int) throws {
            guard depth < 64 else { throw Failure("nodes nested too deeply") }
            let n = try item(root.nodes, i, "node")
            var local = matrix_identity_float4x4
            if let a = n.matrix, a.count == 16 {
                local = simd_float4x4(SIMD4(a[0], a[1], a[2], a[3]), SIMD4(a[4], a[5], a[6], a[7]), SIMD4(a[8], a[9], a[10], a[11]), SIMD4(a[12], a[13], a[14], a[15]))
            } else {
                if let r = n.rotation, r.count == 4 { local = simd_float4x4(simd_quatf(ix: r[0], iy: r[1], iz: r[2], r: r[3])) }
                if let s = n.scale, s.count == 3 { local = local * simd_float4x4(diagonal: SIMD4(s[0], s[1], s[2], 1)) }
                if let t = n.translation, t.count == 3 { local.columns.3 = SIMD4(t[0], t[1], t[2], 1) }
            }
            let world = parent * local
            if let mesh = n.mesh { try add(mesh, world) }
            for c in n.children ?? [] { try visit(c, world, depth: depth + 1) }
        }
        let roots: [Int]
        if let scenes = root.scenes, !scenes.isEmpty { roots = try item(scenes, root.scene ?? 0, "scene").nodes ?? [] }
        else { roots = Array((root.nodes ?? []).indices) }
        for r in roots { try visit(r, matrix_identity_float4x4, depth: 0) }
        guard triangleCount > 0 else { throw Failure("no triangles") }
    }
}

/// Optional replacement models for the parkour pieces: `<name>.glb` files in the app's ParkourModels folder.
/// A missing or unreadable file leaves the built-in shape.
public enum ParkourModels {
    public static let names: [ParkourKind: String] = [.block: "block", .ramp: "ramp", .bridge: "bridge", .pipe: "pipe", .bouncePad: "bounce",
                                                      .crystal: "coin", .start: "start", .finish: "finish"]
    public static let maxTriangles = 20_000

    /// Centres the model, puts its bottom on the ground and, when its size is far off (modelled in cm, say),
    /// scales it to the built-in piece.
    static func fit(_ model: inout GLBModel, _ kind: ParkourKind) -> (size: SIMD3<Float>, scale: Float) {
        let b = model.bounds, e = b.max - b.min
        if let c = model.collision {
            if kind == .crystal { model.transform(scale: 1, offset: SIMD3(0, max(0.01, ParkourKind.crystalCentre - c.y / 2), 0)) }
            return (c, 1)
        }
        let builtIn: Float = kind == .crystal ? 0.10 : kind == .finish ? 0.25 : kind.defaultSize.max()
        let ratio = e.max() / builtIn
        let scale: Float = ratio > 2 || ratio < 0.5 ? 1 / ratio : 1
        let size = e * scale
        // Coins float like the crystals: centred where Mario collects them.
        let bottom = kind == .crystal ? max(0.01, ParkourKind.crystalCentre - size.y / 2) : 0
        model.transform(scale: scale, offset: SIMD3(-(b.min.x + b.max.x) / 2 * scale, bottom - b.min.y * scale, -(b.min.z + b.max.z) / 2 * scale))
        return (size, scale)
    }

    public static func load(from folder: URL?) -> [ParkourKind: GLBModel] {
        var models: [ParkourKind: GLBModel] = [:], sizes: [ParkourKind: SIMD3<Float>] = [:]
        for kind in ParkourKind.allCases {
            guard let name = names[kind], let url = folder?.appendingPathComponent(name + ".glb"),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                var m = try GLBModel(data: Data(contentsOf: url))
                guard m.triangleCount <= maxTriangles else { throw GLBModel.Failure("\(m.triangleCount) triangles, at most \(maxTriangles)") }
                let (size, scale) = fit(&m, kind)
                models[kind] = m
                // Thin things stay easy to pinch.
                sizes[kind] = kind == .crystal ? SIMD3(max(size.x, 0.06), ParkourKind.crystalCentre + size.y / 2, max(size.z, 0.06)) : simd_max(size, SIMD3(repeating: 0.01))
                NSLog("[parkour] model %@.glb: %d triangles, %d textures, %.1f x %.1f x %.1f cm%@", name, m.triangleCount, m.images.count,
                      size.x * 100, size.y * 100, size.z * 100, scale == 1 ? "" : String(format: " (scaled by %.4g)", scale))
            } catch {
                NSLog("[parkour] model %@.glb not used: %@", name, String(describing: error))
            }
        }
        ParkourMesh.setSizes(sizes)
        return models
    }
}
