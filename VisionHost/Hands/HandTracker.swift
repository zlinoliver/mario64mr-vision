import ARKit
import Foundation
import os
import simd

/// Thread-safe snapshot of a single tracked hand's pinch and joint state.
/// Designed to be reused in Stage 3 for direct hand interaction with Mario / menus.
public struct TrackedHandState: Sendable {
    public var isTracked: Bool = false
    public var isPinching: Bool = false
    public var pinchDistance: Float = .greatestFiniteMagnitude
    public var pinchPosition: SIMD3<Float> = .zero
    public var thumbTip: SIMD3<Float> = .zero
    public var indexTip: SIMD3<Float> = .zero
    public var wristPosition: SIMD3<Float> = .zero
    public var palmCenter: SIMD3<Float> = .zero
    public var palmPerimeter: [SIMD3<Float>] = []
    public var originFromHand: simd_float4x4 = matrix_identity_float4x4
    /// Fingertips hidden (seen from behind, e.g. reaching down to the floor): the pinch point is carried along
    /// with the hand from where it last was relative to it.
    public var isEstimated: Bool = false
    var pinchInHand = SIMD4<Float>(0, 0, 0, 1)

    public init() {}
}

public struct HandTrackingSnapshot: Sendable {
    public var left = TrackedHandState()
    public var right = TrackedHandState()

    public init() {}
}

/// Wraps ARKit `HandTrackingProvider` with pinch hysteresis (< 1.5 cm engage, > 2.5 cm release)
/// and lock-free-fast `snapshot()` reads for the Compositor Services render thread.
public final class HandTracker: @unchecked Sendable {
    public static let pinchEngageMeters: Float = 0.020  // 1.5 cm was missed often on device (title face)
    public static let pinchReleaseMeters: Float = 0.032

    public let provider = HandTrackingProvider()

    private var lock = os_unfair_lock_s()
    private var state = HandTrackingSnapshot()
    private var updateTask: Task<Void, Never>?

    public init() {}

    public var isSupported: Bool {
        HandTrackingProvider.isSupported
    }

    /// Starts consuming `provider.anchorUpdates`. Call after `arSession.run([... provider])`.
    public func startListening() {
        guard updateTask == nil else { return }
        updateTask = Task { [weak self] in
            guard let self else { return }
            for await update in self.provider.anchorUpdates {
                self.processAnchorUpdate(update)
            }
        }
    }

    public func stop() {
        updateTask?.cancel()
        updateTask = nil
    }

    public func snapshot() -> HandTrackingSnapshot {
        os_unfair_lock_lock(&lock)
        let copy = state
        os_unfair_lock_unlock(&lock)
        return copy
    }

    /// Queries predicted hand poses at `timestamp` (e.g. drawable presentationTime) for low-latency
    /// interaction, falling back to the latest `anchorUpdates` stream state per hand if unavailable.
    public func snapshot(at timestamp: TimeInterval) -> HandTrackingSnapshot {
        var result = snapshot()
        guard HandTrackingProvider.isSupported, provider.state == .running else {
            return result
        }
        let (leftAnchor, rightAnchor) = provider.handAnchors(at: timestamp)
        if let leftAnchor, let predicted = buildState(from: leftAnchor, previous: result.left) {
            os_unfair_lock_lock(&lock)
            state.left = predicted
            os_unfair_lock_unlock(&lock)
            result.left = predicted
        }
        if let rightAnchor, let predicted = buildState(from: rightAnchor, previous: result.right) {
            os_unfair_lock_lock(&lock)
            state.right = predicted
            os_unfair_lock_unlock(&lock)
            result.right = predicted
        }
        return result
    }

    private func buildState(from anchor: HandAnchor, previous: TrackedHandState) -> TrackedHandState? {
        guard anchor.isTracked, let skeleton = anchor.handSkeleton else { return nil }
        let thumbJoint = skeleton.joint(.thumbTip)
        let indexJoint = skeleton.joint(.indexFingerTip)
        let wristJoint = skeleton.joint(.wrist)
        let originFromAnchor = anchor.originFromAnchorTransform
        guard thumbJoint.isTracked && indexJoint.isTracked else {
            // Returning nil here kept the old position: a held piece froze in the air while the hand went on.
            guard previous.isTracked else { return nil }
            var hand = previous
            hand.isEstimated = true
            let p = originFromAnchor * previous.pinchInHand
            let moved = SIMD3<Float>(p.x, p.y, p.z) - previous.pinchPosition
            hand.pinchPosition += moved
            hand.thumbTip += moved
            hand.indexTip += moved
            let w = originFromAnchor * wristJoint.anchorFromJointTransform.columns.3
            hand.wristPosition = SIMD3<Float>(w.x, w.y, w.z)
            hand.originFromHand = originFromAnchor
            if let palm = PalmMeshBuilder.extractWorldVertices(from: anchor) {
                hand.palmCenter = palm.center
                hand.palmPerimeter = palm.perimeter
            }
            return hand
        }

        let thumbWorld4 = originFromAnchor * thumbJoint.anchorFromJointTransform.columns.3
        let indexWorld4 = originFromAnchor * indexJoint.anchorFromJointTransform.columns.3
        let wristWorld4 = originFromAnchor * wristJoint.anchorFromJointTransform.columns.3

        let thumbPos = SIMD3<Float>(thumbWorld4.x, thumbWorld4.y, thumbWorld4.z)
        let indexPos = SIMD3<Float>(indexWorld4.x, indexWorld4.y, indexWorld4.z)
        let wristPos = SIMD3<Float>(wristWorld4.x, wristWorld4.y, wristWorld4.z)
        let dist = simd_length(thumbPos - indexPos)
        let pinchMid = (thumbPos + indexPos) * 0.5

        var hand = previous
        hand.isTracked = true
        hand.pinchDistance = dist
        hand.thumbTip = thumbPos
        hand.indexTip = indexPos
        hand.wristPosition = wristPos
        hand.pinchPosition = pinchMid
        hand.originFromHand = originFromAnchor
        hand.isEstimated = false
        hand.pinchInHand = originFromAnchor.inverse * SIMD4<Float>(pinchMid, 1)
        if let palm = PalmMeshBuilder.extractWorldVertices(from: anchor) {
            hand.palmCenter = palm.center
            hand.palmPerimeter = palm.perimeter
        } else {
            hand.palmCenter = wristPos
            hand.palmPerimeter = []
        }
        if hand.isPinching {
            if dist > Self.pinchReleaseMeters {
                hand.isPinching = false
            }
        } else {
            if dist < Self.pinchEngageMeters {
                hand.isPinching = true
            }
        }
        return hand
    }

    private func processAnchorUpdate(_ update: AnchorUpdate<HandAnchor>) {
        let anchor = update.anchor
        let isLeft = (anchor.chirality == .left)

        if update.event == .removed || !anchor.isTracked {
            os_unfair_lock_lock(&lock)
            if isLeft {
                state.left = TrackedHandState()
            } else {
                state.right = TrackedHandState()
            }
            os_unfair_lock_unlock(&lock)
            return
        }

        os_unfair_lock_lock(&lock)
        let prev = isLeft ? state.left : state.right
        os_unfair_lock_unlock(&lock)

        guard let hand = buildState(from: anchor, previous: prev) else { return }

        os_unfair_lock_lock(&lock)
        if isLeft {
            state.left = hand
        } else {
            state.right = hand
        }
        os_unfair_lock_unlock(&lock)
    }
}
