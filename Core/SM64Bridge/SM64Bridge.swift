import Foundation
import SM64Game

public typealias SM64UnityBatch = UnityBatch

/// Function-pointer table wrapping every exported `sm64unity_*` symbol.
/// All host and core code calls through this table rather than referencing C symbols directly,
/// allowing the static loader to be swapped for a dynamic loader in the future.
public struct SM64BridgeTable: Sendable {
    public let initGame: @convention(c) (UnsafePointer<CChar>?) -> Int32
    public let tick: @convention(c) (UInt16, Int8, Int8) -> Int32
    public let interpolates: @convention(c) () -> Int32
    public let renderAt: @convention(c) (Float) -> Int32
    public let renderCurrent: @convention(c) () -> Int32
    public let stage: @convention(c) () -> Int32
    public let error: @convention(c) () -> Int32
    public let batchSize: @convention(c) () -> Int32

    public let cursor: @convention(c) (Int32, Float, Float) -> Void
    public let mrGeometry: @convention(c) (Int32) -> Void
    public let drawFar: @convention(c) (Int32) -> Void
    public let handDepth: @convention(c) (Float) -> Void
    public let faceJoint: @convention(c) (Int32, UnsafeMutablePointer<Float>?) -> Int32

    public let tags: @convention(c) () -> UnsafePointer<Int32>?
    public let camera: @convention(c) () -> UnsafePointer<Float>?
    public let projections: @convention(c) () -> UnsafePointer<Float>?
    public let batches: @convention(c) (UnsafeMutablePointer<Int32>?) -> UnsafePointer<UnityBatch>?
    public let vertices: @convention(c) (UnsafeMutablePointer<Int32>?) -> UnsafePointer<Float>?
    public let texture: @convention(c) (Int32, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> UnsafePointer<UInt8>?
    public let audio: @convention(c) (UnsafeMutablePointer<Int32>?) -> UnsafePointer<Int16>?
    public let audioBuffered: @convention(c) (Int32) -> Void

    public let options: @convention(c) () -> UnsafeMutablePointer<UInt32>?
    public let optionCount: @convention(c) () -> Int32
    public let billboards: @convention(c) (Int32, Float, Float, Float, Float, Float, Float) -> Void
    public let skyTile: @convention(c) (Int32, Int32) -> UnsafePointer<CChar>?
    public let sky: @convention(c) (UnsafeMutablePointer<Int32>?) -> Int32
    public let holdCamera: @convention(c) (Int32) -> Void
    public let carryMode: @convention(c) () -> Int32
    public let menuActive: @convention(c) () -> Int32
    public let playEffect: @convention(c) (Int32) -> Void
    public let mario: @convention(c) (UnsafeMutablePointer<Float>?) -> Int32
    public let carry: @convention(c) (Int32, Float, Float, Float, Float, Float, Float) -> Int32
    public let roomFloor: @convention(c) (Float, Float, Float) -> Float

    public let roomHands: @convention(c) (UnsafePointer<Int16>?, Int32) -> Int32
    public let gameHands: @convention(c) (UnsafePointer<Int16>?, Int32) -> Int32
    public let marioOnHand: @convention(c) () -> Int32
    public let displace: @convention(c) (Float, Float, Float) -> Void
    public let roomMesh: @convention(c) (UnsafePointer<Int16>?, Int32) -> Int32
}

/// Static-link loader that populates `SM64BridgeTable` from `SM64Game.xcframework`.
public enum SM64StaticBridgeLoader {
    public static func load() -> SM64BridgeTable {
        SM64BridgeTable(
            initGame: sm64unity_init,
            tick: sm64unity_tick,
            interpolates: sm64unity_interpolates,
            renderAt: sm64unity_render_at,
            renderCurrent: sm64unity_render_current,
            stage: sm64unity_stage,
            error: sm64unity_error,
            batchSize: sm64unity_batch_size,
            cursor: sm64unity_cursor,
            mrGeometry: sm64unity_mr_geometry,
            drawFar: sm64unity_draw_far,
            handDepth: sm64unity_hand_depth,
            faceJoint: sm64unity_face_joint,
            tags: sm64unity_tags,
            camera: sm64unity_camera,
            projections: sm64unity_projections,
            batches: sm64unity_batches,
            vertices: sm64unity_vertices,
            texture: sm64unity_texture,
            audio: sm64unity_audio,
            audioBuffered: sm64unity_audio_buffered,
            options: sm64unity_options,
            optionCount: sm64unity_option_count,
            billboards: sm64unity_billboards,
            skyTile: sm64unity_sky_tile,
            sky: sm64unity_sky,
            holdCamera: sm64unity_hold_camera,
            carryMode: sm64unity_carry_mode,
            menuActive: sm64unity_menu_active,
            playEffect: sm64unity_play_effect,
            mario: sm64unity_mario,
            carry: sm64unity_carry,
            roomFloor: sm64unity_room_floor,
            roomHands: sm64unity_room_hands,
            gameHands: sm64unity_game_hands,
            marioOnHand: sm64unity_mario_on_hand,
            displace: sm64unity_displace,
            roomMesh: sm64unity_room_mesh
        )
    }
}

/// The game's own sound effects, played by its audio engine from the user's game data.
public enum SM64Effect: Int32, CaseIterable, Sendable {
    case enterPipe, exitPipe, breakBox, coin, boing, raceStart, buzz, star
}

/// High-level Swift wrapper over `SM64BridgeTable`.
public final class SM64Bridge: @unchecked Sendable {
    public let table: SM64BridgeTable

    public init(table: SM64BridgeTable = SM64StaticBridgeLoader.load()) {
        self.table = table
        precondition(
            Int(table.batchSize()) == MemoryLayout<UnityBatch>.stride,
            "UnityBatch size mismatch: C=\(table.batchSize()) Swift=\(MemoryLayout<UnityBatch>.stride)"
        )
    }

    @discardableResult
    public func initialize(savePath: String) -> Bool {
        savePath.withCString { cstr in
            table.initGame(cstr) != 0
        }
    }

    @discardableResult
    public func tick(buttons: UInt16, stickX: Int8, stickY: Int8) -> Bool {
        table.tick(buttons, stickX, stickY) != 0
    }

    public var interpolates: Bool { table.interpolates() != 0 }

    @discardableResult
    public func renderAt(_ t: Float) -> Bool {
        table.renderAt(t) != 0
    }

    @discardableResult
    public func renderCurrent() -> Bool {
        table.renderCurrent() != 0
    }

    public var stage: Int32 { table.stage() }
    public var error: Int32 { table.error() }

    public func setCursor(enabled: Bool, x: Float, y: Float) {
        table.cursor(enabled ? 1 : 0, x, y)
    }

    public func setHandDepth(_ depth: Float) {
        table.handDepth(depth)
    }

    public func setMRGeometry(enabled: Bool) {
        table.mrGeometry(enabled ? 1 : 0)
    }

    public func setDrawFar(enabled: Bool) {
        table.drawFar(enabled ? 1 : 0)
    }

    public func setBillboards(enabled: Bool, eye: SIMD3<Float>, up: SIMD3<Float>) {
        table.billboards(enabled ? 1 : 0, eye.x, eye.y, eye.z, up.x, up.y, up.z)
    }

    public func readSky() -> (background: Int32, color: Int32) {
        var color: Int32 = 1
        let bg = table.sky(&color)
        return (bg, color)
    }

    public func skyTilePath(background: Int32, index: Int32) -> String? {
        guard let cstr = table.skyTile(background, index) else { return nil }
        return String(cString: cstr)
    }

    public func setAudioBuffered(frames: Int32) {
        table.audioBuffered(frames)
    }

    public var optionCount: Int {
        Int(table.optionCount())
    }

    public func readOptions() -> [UInt32] {
        let count = Int(table.optionCount())
        guard count > 0, let ptr = table.options() else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: count))
    }

    public func writeOption(index: Int, value: UInt32) {
        let count = Int(table.optionCount())
        guard index >= 0, index < count, let ptr = table.options() else { return }
        ptr[index] = value
    }

    public func readBatches() -> UnsafeBufferPointer<UnityBatch> {
        var count: Int32 = 0
        guard let ptr = table.batches(&count), count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: ptr, count: Int(count))
    }

    public func readVertices() -> UnsafeBufferPointer<Float> {
        var count: Int32 = 0
        guard let ptr = table.vertices(&count), count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: ptr, count: Int(count))
    }

    public func readProjections(batchCount: Int) -> UnsafeBufferPointer<Float> {
        guard batchCount > 0, let ptr = table.projections() else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: ptr, count: batchCount * 16)
    }

    public func readCamera() -> [Float] {
        guard let ptr = table.camera() else { return Array(repeating: 0, count: 16) }
        return Array(UnsafeBufferPointer(start: ptr, count: 16))
    }

    public func readTags(batchCount: Int) -> UnsafeBufferPointer<Int32> {
        guard batchCount > 0, let ptr = table.tags() else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: ptr, count: batchCount)
    }

    public func readTexture(id: UInt32) -> (pixels: UnsafePointer<UInt8>, width: Int, height: Int, version: Int32)? {
        var w: Int32 = 0
        var h: Int32 = 0
        var v: Int32 = 0
        guard let ptr = table.texture(Int32(id), &w, &h, &v), w > 0, h > 0 else {
            return nil
        }
        return (ptr, Int(w), Int(h), v)
    }

    public func readAudio() -> UnsafeBufferPointer<Int16> {
        var count: Int32 = 0
        guard let ptr = table.audio(&count), count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: ptr, count: Int(count))
    }

    public func readMarioState() -> (status: Int32, state: [Float]) {
        var state = Array<Float>(repeating: 0, count: 8)
        let status = state.withUnsafeMutableBufferPointer { buf in
            table.mario(buf.baseAddress)
        }
        return (status, state)
    }

    public var carryMode: Int32 { table.carryMode() }
    /// A pause/course menu, dialog or the options menu is open (the game wants raw stick and C input).
    public var menuActive: Bool { table.menuActive() != 0 }
    /// Logic thread only.
    public func play(_ effect: SM64Effect) { table.playEffect(effect.rawValue) }

    @discardableResult
    public func carry(mode: Int32, pos: SIMD3<Float>, vel: SIMD3<Float> = .zero) -> Bool {
        table.carry(mode, pos.x, pos.y, pos.z, vel.x, vel.y, vel.z) != 0
    }

    public func holdCamera(_ hold: Int32) {
        table.holdCamera(hold)
    }

    public var marioOnHand: Int32 { table.marioOnHand() }

    public func displace(_ delta: SIMD3<Float>) {
        table.displace(delta.x, delta.y, delta.z)
    }

    public func roomFloor(at pos: SIMD3<Float>) -> Float {
        table.roomFloor(pos.x, pos.y, pos.z)
    }

    @discardableResult
    public func setRoomMesh(_ triangles: [Int16]) -> Int32 {
        let triCount = Int32(triangles.count / 9)
        if triCount == 0 {
            return table.roomMesh(nil, 0)
        }
        return triangles.withUnsafeBufferPointer { ptr in
            table.roomMesh(ptr.baseAddress, triCount)
        }
    }

    @discardableResult
    public func setRoomHands(_ triangles: [Int16]) -> Int32 {
        let triCount = Int32(triangles.count / 9)
        if triCount == 0 {
            return table.roomHands(nil, 0)
        }
        return triangles.withUnsafeBufferPointer { ptr in
            table.roomHands(ptr.baseAddress, triCount)
        }
    }

    @discardableResult
    public func setGameHands(_ triangles: [Int16]) -> Int32 {
        let triCount = Int32(triangles.count / 9)
        if triCount == 0 {
            return table.gameHands(nil, 0)
        }
        return triangles.withUnsafeBufferPointer { ptr in
            table.gameHands(ptr.baseAddress, triCount)
        }
    }
}
