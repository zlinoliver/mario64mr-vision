import simd

/// One Euro filter (Casiez et al.) for a 3D point: strong smoothing while the hand is slow (removes tracking
/// jitter, which two-hand window gestures amplify into width and yaw wobble), little while it moves fast (no lag).
public struct OneEuroFilter3: Sendable {
    public var minCutoff: Float = 1.2     // Hz
    public var beta: Float = 0.8          // speed coefficient (1/m)
    public var dCutoff: Float = 1.0       // Hz
    private var x: SIMD3<Float>?
    private var dx = SIMD3<Float>.zero

    public init(minCutoff: Float = 1.2, beta: Float = 0.8) { self.minCutoff = minCutoff; self.beta = beta }

    private static func alpha(cutoff: Float, dt: Float) -> Float {
        let tau = 1 / (2 * Float.pi * cutoff)
        return 1 / (1 + tau / dt)
    }

    public mutating func reset() { x = nil; dx = .zero }

    public mutating func filter(_ value: SIMD3<Float>, dt: Float) -> SIMD3<Float> {
        guard let prev = x, dt > 0 else { x = value; dx = .zero; return value }
        let rawDx = (value - prev) / dt
        let ad = Self.alpha(cutoff: dCutoff, dt: dt)
        dx = dx + (rawDx - dx) * ad
        let cutoff = minCutoff + beta * simd_length(dx)
        let a = Self.alpha(cutoff: cutoff, dt: dt)
        let out = prev + (value - prev) * a
        x = out
        return out
    }
}
