import ARKit
import Foundation
import simd

/// ARKit-specific helper extracting world-space palm perimeter joints from a `HandAnchor`.
/// Triangulation (`CarryPalmTriangulator`) and velocity estimation (`HandVelocityEstimator`)
/// live in `Core/Carry/CarryController.swift` so MacHost tests can share them without ARKit.
public struct PalmMeshBuilder {
    public static let perimeterJoints: [HandSkeleton.JointName] = [
        .wrist,
        .thumbKnuckle,
        .indexFingerKnuckle,
        .middleFingerKnuckle,
        .ringFingerKnuckle,
        .littleFingerKnuckle,
        .littleFingerMetacarpal
    ]

    public static func extractWorldVertices(from anchor: HandAnchor) -> (center: SIMD3<Float>, perimeter: [SIMD3<Float>])? {
        guard anchor.isTracked, let skeleton = anchor.handSkeleton else { return nil }
        let xform = anchor.originFromAnchorTransform

        var perimeter: [SIMD3<Float>] = []
        perimeter.reserveCapacity(perimeterJoints.count)
        for name in perimeterJoints {
            let j = skeleton.joint(name)
            if j.isTracked {
                let p4 = xform * j.anchorFromJointTransform.columns.3
                perimeter.append(SIMD3<Float>(p4.x, p4.y, p4.z))
            }
        }
        guard perimeter.count >= 3 else { return nil }

        let midJoint = skeleton.joint(.middleFingerMetacarpal)
        let center: SIMD3<Float>
        if midJoint.isTracked {
            let p4 = xform * midJoint.anchorFromJointTransform.columns.3
            center = SIMD3<Float>(p4.x, p4.y, p4.z)
        } else {
            center = perimeter.reduce(.zero, +) / Float(perimeter.count)
        }
        return (center, perimeter)
    }
}
