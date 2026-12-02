import Foundation
import simd

/// Display mode for the VisionHost immersive space.
public enum PortalDisplayMode: String, Sendable {
    case portal
    case diorama
}

/// Pure-Swift controller for Stage 4 Part A (Tabletop Diorama mode).
/// Manages pedestal pose, level bounding-box focus, critically damped vertical Mario following,
/// single-hand pan & two-hand scale/yaw gestures, and pedestal cylinder geometry.
public final class DioramaController: @unchecked Sendable {
    public static let pedestalRadiusMeters: Float = 0.30     // 0.6 m diameter
    public static let pedestalThicknessMeters: Float = 0.03
    public static let defaultCylinderHeightMeters: Float = 0.60
    public static let minScaleMultiplier: Float = 0.25
    public static let maxScaleMultiplier: Float = 4.0
    public static let verticalDampingTau: Float = 0.5        // 0.5 s critically damped time constant

    public var cylinderHeightMeters: Float = DioramaController.defaultCylinderHeightMeters
    public private(set) var pedestalPosition: SIMD3<Float> = SIMD3(0, 0.9, -0.6)
    public private(set) var pedestalYaw: Float = 0.0
    public private(set) var isPlaced: Bool = false

    /// Focus point in SM64 game world coordinates (X/Z = level center + user pan, Y = critically damped Mario Y).
    public private(set) var focusGameWorld: SIMD3<Float> = .zero
    private var focusYVelocity: Float = 0.0
    private var hasInitializedFocus: Bool = false

    /// Base scale (meters per game unit) so level bbox width ≈ 0.8 m, multiplied by user gesture scale (0.25..4.0).
    public private(set) var baseMetersPerGameUnit: Float = 0.00012
    public private(set) var scaleMultiplier: Float = 1.0

    public var metersPerGameUnit: Float {
        baseMetersPerGameUnit * scaleMultiplier
    }

    private enum Gesture {
        case none
        case pan(isLeft: Bool, startPinch: SIMD3<Float>, startPedestalPos: SIMD3<Float>)
        case scaleRotate(startSpan: Float, startScale: Float, startAngle: Float, startYaw: Float)
    }
    private var gesture: Gesture = .none
    private var lastUpdateTime: Double?

    public init() {}

    public func resetPlacement() {
        isPlaced = false
        hasInitializedFocus = false
        focusYVelocity = 0
        scaleMultiplier = 1.0
        gesture = .none
        lastUpdateTime = nil
    }

    public func place(at position: SIMD3<Float>, facingHead headPos: SIMD3<Float>) {
        pedestalPosition = position
        let toHead = SIMD3<Float>(headPos.x - position.x, 0, headPos.z - position.z)
        if simd_length(toHead) > 1e-4 {
            pedestalYaw = atan2(toHead.x, toHead.z)
        }
        isPlaced = true
    }

    /// Fallback placement: 0.6 m in front of user, 0.5 m below eye level.
    public func placeFallback(fromHead headPose: simd_float4x4) {
        let headPos = SIMD3<Float>(headPose.columns.3.x, headPose.columns.3.y, headPose.columns.3.z)
        var forward = SIMD3<Float>(-headPose.columns.2.x, 0, -headPose.columns.2.z)
        let len = simd_length(forward)
        forward = len > 1e-4 ? (forward / len) : SIMD3<Float>(0, 0, -1)
        let pos = SIMD3<Float>(headPos.x + forward.x * 0.6, headPos.y - 0.5, headPos.z + forward.z * 0.6)
        place(at: pos, facingHead: headPos)
    }

    /// Computes initial static-geometry bounding box center & base scale from a snapshot so level width ≈ 0.8 m.
    public func initializeFocusIfNeeded(from snapshot: FrameSnapshot) {
        guard !hasInitializedFocus else { return }
        let cam = SM64WorldMath.matrixFromBridge(snapshot.camera)
        let camInv = cam.inverse

        var minX: Float = .greatestFiniteMagnitude
        var maxX: Float = -.greatestFiniteMagnitude
        var minZ: Float = .greatestFiniteMagnitude
        var maxZ: Float = -.greatestFiniteMagnitude
        var sampleCount = 0

        for (i, batch) in snapshot.batches.enumerated() {
            guard batch.triangle_count > 0, batch.float_count > 0 else { continue }
            let tag = i < snapshot.tags.count ? snapshot.tags[i] : 0
            if tag != 0 { continue }
            let proj = SM64WorldMath.matrixFromBridge(snapshot.projections, offset: i * 16)
            guard SM64WorldMath.isPerspective(proj) else { continue }
            let unproj = camInv * proj.inverse
            let vcount = Int(batch.triangle_count) * 3
            let strideF = Int(batch.float_count) / vcount
            // Sample every 3rd vertex for speed
            for v in stride(from: 0, to: vcount, by: 3) {
                let base = Int(batch.first_float) + v * strideF
                guard base + 3 < snapshot.vertices.count else { break }
                let clip = SIMD4<Float>(
                    snapshot.vertices[base + 0] / SM64WorldMath.aspectXScale,
                    snapshot.vertices[base + 1],
                    snapshot.vertices[base + 2],
                    snapshot.vertices[base + 3]
                )
                let w4 = unproj * clip
                guard abs(w4.w) > 1e-5 else { continue }
                let wx = w4.x / w4.w
                let wz = w4.z / w4.w
                if abs(wx) < 16000 && abs(wz) < 16000 {
                    if wx < minX { minX = wx }
                    if wx > maxX { maxX = wx }
                    if wz < minZ { minZ = wz }
                    if wz > maxZ { maxZ = wz }
                    sampleCount += 1
                }
            }
        }

        if sampleCount > 20 && maxX > minX && maxZ > minZ {
            let cx = (minX + maxX) * 0.5
            let cz = (minZ + maxZ) * 0.5
            let span = max(maxX - minX, maxZ - minZ)
            focusGameWorld = SIMD3<Float>(cx, snapshot.marioPosition.y, cz)
            baseMetersPerGameUnit = 0.80 / max(2000.0, span)
            hasInitializedFocus = true
            NSLog("[diorama] Initialized focus=(%.0f, %.0f, %.0f), bbox_span=%.0f -> s_d=%.6f m/unit",
                  cx, snapshot.marioPosition.y, cz, span, baseMetersPerGameUnit)
        } else if snapshot.marioStatus > 0 {
            focusGameWorld = snapshot.marioPosition
            baseMetersPerGameUnit = 0.00012
            hasInitializedFocus = true
        }
    }

    /// Critically damped vertical follow of Mario's Y coordinate (tau = 0.5 s).
    public func updateVerticalFollow(marioY: Float, now: Double) {
        guard hasInitializedFocus else { return }
        let dt: Float
        if let prev = lastUpdateTime {
            dt = Float(min(0.1, max(0.001, now - prev)))
        } else {
            dt = 1.0 / 60.0
        }
        lastUpdateTime = now

        // Critically damped spring: omega = 2 / tau
        let omega: Float = 2.0 / Self.verticalDampingTau
        let diff = focusGameWorld.y - marioY
        let expTerm = exp(-omega * dt)
        let newDiff = (diff + (focusYVelocity + omega * diff) * dt) * expTerm
        let newVel = (focusYVelocity - omega * (focusYVelocity + omega * diff) * dt) * expTerm
        focusGameWorld.y = marioY + newDiff
        focusYVelocity = newVel
    }

    /// Single-hand rim drag moves pedestal horizontally along the table; two-hand pinch scales (0.25..4x) and yaws.
    public func updateGestures(left: CarryHandState, right: CarryHandState) {
        let lp = left.isTracked && left.isPinching
        let rp = right.isTracked && right.isPinching

        func isNearPedestalRim(_ pt: SIMD3<Float>) -> Bool {
            let d = pt - pedestalPosition
            let r = hypot(d.x, d.z)
            return abs(d.y) <= 0.15 && r >= Self.pedestalRadiusMeters * 0.5 && r <= Self.pedestalRadiusMeters + 0.12
        }

        if lp && rp {
            let span = max(0.05, simd_length(right.pinchPosition - left.pinchPosition))
            let angle = atan2(right.pinchPosition.x - left.pinchPosition.x,
                              right.pinchPosition.z - left.pinchPosition.z)
            switch gesture {
            case .scaleRotate(let startSpan, let startScale, let startAngle, let startYaw):
                let ratio = span / startSpan
                scaleMultiplier = min(Self.maxScaleMultiplier, max(Self.minScaleMultiplier, startScale * ratio))
                pedestalYaw = startYaw + (angle - startAngle)
            case .pan, .none:
                if case .pan = gesture {
                    gesture = .scaleRotate(startSpan: span, startScale: scaleMultiplier, startAngle: angle, startYaw: pedestalYaw)
                } else if isNearPedestalRim(left.pinchPosition) || isNearPedestalRim(right.pinchPosition) {
                    gesture = .scaleRotate(startSpan: span, startScale: scaleMultiplier, startAngle: angle, startYaw: pedestalYaw)
                }
            }
            return
        }

        if lp || rp {
            let isLeft = lp
            let pt = isLeft ? left.pinchPosition : right.pinchPosition
            switch gesture {
            case .pan(let activeLeft, let startPinch, let startPed) where activeLeft == isLeft:
                let delta = pt - startPinch
                // Pan horizontally along the tabletop plane (preserve pedestal Y)
                pedestalPosition = SIMD3<Float>(startPed.x + delta.x, startPed.y, startPed.z + delta.z)
            case .scaleRotate:
                gesture = .pan(isLeft: isLeft, startPinch: pt, startPedestalPos: pedestalPosition)
            case .none, .pan:
                if isNearPedestalRim(pt) {
                    gesture = .pan(isLeft: isLeft, startPinch: pt, startPedestalPos: pedestalPosition)
                } else {
                    gesture = .none
                }
            }
            return
        }

        gesture = .none
    }

    /// Transform from pedestal local space (meters, top center at origin, +Y up) to host world space.
    public var hostFromPedestal: simd_float4x4 {
        let c = cos(pedestalYaw)
        let s = sin(pedestalYaw)
        return simd_float4x4(
            SIMD4<Float>( c, 0, -s, 0),
            SIMD4<Float>( 0, 1,  0, 0),
            SIMD4<Float>( s, 0,  c, 0),
            SIMD4<Float>(pedestalPosition.x, pedestalPosition.y, pedestalPosition.z, 1)
        )
    }

    /// Transform from SM64 game world coordinates to pedestal local space (meters): `S(s_d) * T(-focus)`.
    public var pedestalFromGameWorld: simd_float4x4 {
        let s = metersPerGameUnit
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4<Float>(-focusGameWorld.x * s, -focusGameWorld.y * s, -focusGameWorld.z * s, 1)
        t.columns.0.x = s
        t.columns.1.y = s
        t.columns.2.z = s
        return t
    }

    /// `hostFromGameWorld = T(pedestal) * R_yaw * S(s_d) * T(-focus)`.
    public var hostFromGameWorld: simd_float4x4 {
        hostFromPedestal * pedestalFromGameWorld
    }

    /// Floating HUD panel transform 0.30 m above pedestal center, yaw-facing the user's head.
    public func hudPanelTransform(facingHead headPos: SIMD3<Float>) -> simd_float4x4 {
        let center = pedestalPosition + SIMD3<Float>(0, 0.30, 0)
        var zAxis = SIMD3<Float>(headPos.x - center.x, 0, headPos.z - center.z)
        let len = simd_length(zAxis)
        zAxis = len > 1e-4 ? (zAxis / len) : SIMD3<Float>(0, 0, 1)
        let yAxis = SIMD3<Float>(0, 1, 0)
        let xAxis = simd_normalize(simd_cross(yAxis, zAxis))
        return simd_float4x4(
            SIMD4<Float>(xAxis.x, xAxis.y, xAxis.z, 0),
            SIMD4<Float>(yAxis.x, yAxis.y, yAxis.z, 0),
            SIMD4<Float>(zAxis.x, zAxis.y, zAxis.z, 0),
            SIMD4<Float>(center.x, center.y, center.z, 1)
        )
    }

    /// Builds a triangulated cylinder pedestal in pedestal local space (top face at y=0, bottom at y=-thickness).
    public static func buildPedestalTriangles(segments: Int = 48) -> [SIMD3<Float>] {
        let r = pedestalRadiusMeters
        let yTop: Float = 0.0
        let yBot: Float = -pedestalThicknessMeters
        var verts: [SIMD3<Float>] = []
        verts.reserveCapacity(segments * 12)
        for i in 0..<segments {
            let a0 = Float(i) / Float(segments) * 2.0 * .pi
            let a1 = Float(i + 1) / Float(segments) * 2.0 * .pi
            let x0 = cos(a0) * r, z0 = sin(a0) * r
            let x1 = cos(a1) * r, z1 = sin(a1) * r
            // Top cap
            verts.append(SIMD3(0, yTop, 0))
            verts.append(SIMD3(x1, yTop, z1))
            verts.append(SIMD3(x0, yTop, z0))
            // Side wall (2 triangles)
            verts.append(SIMD3(x0, yTop, z0))
            verts.append(SIMD3(x1, yTop, z1))
            verts.append(SIMD3(x1, yBot, z1))
            verts.append(SIMD3(x0, yTop, z0))
            verts.append(SIMD3(x1, yBot, z1))
            verts.append(SIMD3(x0, yBot, z0))
        }
        return verts
    }
}
