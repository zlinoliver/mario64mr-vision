import simd

/// Mario 64 MR (device fix): when Mario runs around the real room (`carryMode == 3`), the game still reads the
/// stick relative to its own camera, which froze when he was taken out of the window. From where the user stands
/// that direction is arbitrary (often reversed). This builds a 2x2 stick remap so that "stick up" moves Mario
/// along the user's horizontal view direction and "stick right" to the user's right, in room space.
///
/// The game moves Mario along `sy * G + sx * R` (G/R: the frozen game camera's horizontal forward/right, which
/// are also room-space directions because room positions are fed to the game as world coordinates). We want
/// `sy * U + sx * V` (U/V: the user's forward/right in room space), so the stick sent to the game is
/// `sx' = dot(move, R)`, `sy' = dot(move, G)`.
public enum RoomStickMapping {
    /// Row-major 2x2: `(sx', sy') = (m.0 * sx + m.1 * sy, m.2 * sx + m.3 * sy)`.
    public typealias Matrix = (Float, Float, Float, Float)

    /// - Parameters:
    ///   - gameView: game camera view matrix (world -> camera), as from `sm64unity_camera`.
    ///   - roomFromHost: inverse of `RoomCoordinateSpace.hostFromRoomMeters` (only its rotation is used).
    ///   - headPose: device anchor transform in host space.
    public static func matrix(gameView: simd_float4x4, roomFromHost: simd_float4x4, headPose: simd_float4x4) -> Matrix? {
        // View matrix rows: row0 = camera right, row2 = camera back, expressed in world axes.
        let rightW = SIMD2<Float>(gameView.columns.0.x, gameView.columns.2.x)
        let backW = SIMD2<Float>(gameView.columns.0.z, gameView.columns.2.z)
        guard let r = normalized(rightW), let g = normalized(-backW) else { return nil }

        func roomXZ(_ v: SIMD4<Float>) -> SIMD2<Float>? {
            let w = roomFromHost * v
            return normalized(SIMD2<Float>(w.x, w.z))
        }
        // Device: +X right, -Z forward.
        guard let u = roomXZ(-headPose.columns.2), let v = roomXZ(headPose.columns.0) else { return nil }
        return (simd_dot(v, r), simd_dot(u, r), simd_dot(v, g), simd_dot(u, g))
    }

    public static func apply(_ m: Matrix, stickX: Int8, stickY: Int8) -> (Int8, Int8) {
        let sx = Float(stickX), sy = Float(stickY)
        let nx = m.0 * sx + m.1 * sy
        let ny = m.2 * sx + m.3 * sy
        func clamp(_ f: Float) -> Int8 { Int8(max(-128, min(127, f.rounded()))) }
        return (clamp(nx), clamp(ny))
    }

    private static func normalized(_ v: SIMD2<Float>) -> SIMD2<Float>? {
        let l = simd_length(v)
        return l > 1e-4 ? v / l : nil
    }
}
