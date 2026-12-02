import Foundation
import simd

/// Defines the room coordinate space (in SM64 game units) used by `sm64unity_room_mesh`
/// and `sm64unity_carry(2/3, ...)`. Zero ARKit/Metal dependencies so MacHost tests share it.
///
/// - Origin: on the floor directly beneath the portal window's initial placement.
/// - +Y axis: straight up (matching SM64 gravity).
/// - Horizontal yaw: matches the portal window's initial orientation.
/// - Scale `metersPerGameUnit` (`s_room`): captured from the window's scale when Mario leaves the window,
///   frozen while Mario is in the room (`carryMode >= 2`).
public struct RoomCoordinateSpace: Sendable {
    public var hostFromRoomMeters: simd_float4x4
    public var roomMetersFromHost: simd_float4x4
    public var metersPerGameUnit: Float
    public var isInitialized: Bool = false

    public static let maxCoordUnits: Float = 8000.0

    public init(metersPerGameUnit: Float = 0.0005) {
        self.hostFromRoomMeters = matrix_identity_float4x4
        self.roomMetersFromHost = matrix_identity_float4x4
        self.metersPerGameUnit = metersPerGameUnit
    }

    public mutating func initialize(fromInitialWindow hostFromWindow: simd_float4x4, floorY: Float, metersPerGameUnit: Float) {
        let winCenter = SIMD3<Float>(hostFromWindow.columns.3.x, floorY, hostFromWindow.columns.3.z)
        var zAxis = SIMD3<Float>(hostFromWindow.columns.2.x, 0, hostFromWindow.columns.2.z)
        let zLen = simd_length(zAxis)
        zAxis = zLen > 1e-4 ? (zAxis / zLen) : SIMD3<Float>(0, 0, 1)
        let yAxis = SIMD3<Float>(0, 1, 0)
        let xAxis = simd_normalize(simd_cross(yAxis, zAxis))

        self.hostFromRoomMeters = simd_float4x4(
            SIMD4<Float>(xAxis.x, xAxis.y, xAxis.z, 0),
            SIMD4<Float>(yAxis.x, yAxis.y, yAxis.z, 0),
            SIMD4<Float>(zAxis.x, zAxis.y, zAxis.z, 0),
            SIMD4<Float>(winCenter.x, winCenter.y, winCenter.z, 1)
        )
        self.roomMetersFromHost = self.hostFromRoomMeters.inverse
        self.metersPerGameUnit = max(1e-5, metersPerGameUnit)
        self.isInitialized = true
    }

    /// Half-width in meters covered by the ±8000 game-unit s16 room mesh bounds.
    public var coverageHalfExtentMeters: Float {
        Self.maxCoordUnits * metersPerGameUnit
    }

    public func hostToRoomUnits(_ hostPoint: SIMD3<Float>) -> SIMD3<Float> {
        let m4 = roomMetersFromHost * SIMD4<Float>(hostPoint.x, hostPoint.y, hostPoint.z, 1)
        let invS = 1.0 / max(1e-6, metersPerGameUnit)
        return SIMD3<Float>(m4.x * invS, m4.y * invS, m4.z * invS)
    }

    public func hostVectorToRoomUnits(_ hostVec: SIMD3<Float>) -> SIMD3<Float> {
        let m4 = roomMetersFromHost * SIMD4<Float>(hostVec.x, hostVec.y, hostVec.z, 0)
        let invS = 1.0 / max(1e-6, metersPerGameUnit)
        return SIMD3<Float>(m4.x * invS, m4.y * invS, m4.z * invS)
    }

    public func roomUnitsToHost(_ roomUnits: SIMD3<Float>) -> SIMD3<Float> {
        let m = roomUnits * metersPerGameUnit
        let h4 = hostFromRoomMeters * SIMD4<Float>(m.x, m.y, m.z, 1)
        return SIMD3<Float>(h4.x, h4.y, h4.z)
    }

    public var hostFromRoomUnits: simd_float4x4 {
        let s = metersPerGameUnit
        let scale = simd_float4x4(diagonal: SIMD4<Float>(s, s, s, 1))
        return hostFromRoomMeters * scale
    }
}
