import simd

/// Hand input for the cartridge (host space, meters).
public struct CartridgeHand: Sendable {
    public var isTracked: Bool
    public var isPinching: Bool
    public var pinchPosition: SIMD3<Float>

    public init(isTracked: Bool = false, isPinching: Bool = false, pinchPosition: SIMD3<Float> = .zero) {
        self.isTracked = isTracked
        self.isPinching = isPinching
        self.pinchPosition = pinchPosition
    }

    var pinching: Bool { isTracked && isPinching }
}

/// The game starts as a cartridge standing on your table. Pinch both of its ends and pull your hands apart:
/// it stretches into the game window, which stays open once it is wider than `openWidthThreshold`; let go
/// before that and it springs back into the cartridge. One hand pinching it moves it.
///
/// Pure state machine (no rendering, no ARKit) so that it can be tested on the Mac.
public final class CartridgeController {
    public enum Phase: Equatable, Sendable { case closed, opening, open }

    /// About the size of a real cartridge: width, height, depth (meters).
    public static let size = SIMD3<Float>(0.116, 0.076, 0.020)
    /// Released at least this wide, the window stays open.
    public static let openWidthThreshold: Float = 0.30
    /// An opened window is at least this wide (a quick small stretch still gives a usable window).
    public static let minOpenWidth: Float = 0.60
    public static let maxWidth: Float = 4.0
    /// A pinch within this distance of the cartridge (beyond its half-size) takes hold of it.
    public static let grabMarginMeters: Float = 0.07
    /// A stretch ends only after a hand has stopped pinching (or lost tracking) for this long: on device a
    /// pinch flickered off for a frame or two while pulling, which ended stretches early and sprang them back.
    public static let releaseDebounceSeconds: Double = 0.2

    public struct Output: Sendable {
        public var phase: Phase
        /// Window pose and width while opening, and on the frame it opens.
        public var windowTransform: simd_float4x4?
        public var windowWidth: Float?
        public var startedOpening = false
        public var didOpen = false
        public var didCollapse = false
    }

    public private(set) var phase: Phase
    public private(set) var isPlaced = false
    /// Cartridge pose: centre of the cartridge, upright, label (+Z) facing the user.
    public private(set) var hostFromCartridge = matrix_identity_float4x4
    public private(set) var openingTransform = matrix_identity_float4x4
    public private(set) var openingWidth: Float = CartridgeController.size.x
    /// Widest the current stretch has been: past the threshold once, letting go opens it even if the hands
    /// drifted back together while releasing.
    public private(set) var maxOpeningWidth: Float = CartridgeController.size.x
    private var releaseStartTime: Double?
    private var lastLeftPinch = SIMD3<Float>.zero
    private var lastRightPinch = SIMD3<Float>.zero

    private enum Grip {
        case none
        case move(isLeft: Bool, offset: SIMD3<Float>)
    }
    private var grip: Grip = .none
    /// Both hands must let go after a collapse before a new stretch can start.
    private var waitForRelease = false

    public init(skip: Bool = false) {
        phase = skip ? .open : .closed
    }

    /// Places the cartridge with its bottom on `surfacePoint` (a table top), facing `headPos`.
    public func place(onSurface surfacePoint: SIMD3<Float>, facing headPos: SIMD3<Float>) {
        let center = surfacePoint + SIMD3<Float>(0, Self.size.y * 0.5, 0)
        hostFromCartridge = Self.yawFacing(center: center, target: headPos)
        isPlaced = true
    }

    /// Places the cartridge floating at `center`, facing `headPos` (no table found).
    public func place(at center: SIMD3<Float>, facing headPos: SIMD3<Float>) {
        hostFromCartridge = Self.yawFacing(center: center, target: headPos)
        isPlaced = true
    }

    public var cartridgeCenter: SIMD3<Float> {
        SIMD3<Float>(hostFromCartridge.columns.3.x, hostFromCartridge.columns.3.y, hostFromCartridge.columns.3.z)
    }

    /// Whether a pinch at `p` takes hold of the cartridge.
    public func isOnCartridge(_ p: SIMD3<Float>) -> Bool {
        let local = hostFromCartridge.inverse * SIMD4<Float>(p.x, p.y, p.z, 1)
        let half = Self.size * 0.5 + SIMD3<Float>(repeating: Self.grabMarginMeters)
        return abs(local.x) <= half.x && abs(local.y) <= half.y && abs(local.z) <= half.z
    }

    public func step(left: CartridgeHand, right: CartridgeHand, headPos: SIMD3<Float>, now: Double) -> Output {
        var out = Output(phase: phase)
        guard phase != .open, isPlaced else { return out }

        if waitForRelease {
            if !left.pinching && !right.pinching { waitForRelease = false }
            return out
        }

        switch phase {
        case .closed:
            if left.pinching && right.pinching && isOnCartridge(left.pinchPosition) && isOnCartridge(right.pinchPosition) {
                grip = .none
                phase = .opening
                maxOpeningWidth = Self.size.x
                releaseStartTime = nil
                updateOpening(left: left.pinchPosition, right: right.pinchPosition, headPos: headPos)
                out.startedOpening = true
            } else if case .move(let isLeft, let offset) = grip {
                let hand = isLeft ? left : right
                if hand.pinching {
                    hostFromCartridge = Self.yawFacing(center: hand.pinchPosition + offset, target: headPos)
                } else {
                    grip = .none
                }
            } else {
                for (isLeft, hand) in [(true, left), (false, right)] where hand.pinching && isOnCartridge(hand.pinchPosition) {
                    grip = .move(isLeft: isLeft, offset: cartridgeCenter - hand.pinchPosition)
                    break
                }
            }

        case .opening:
            if left.pinching && right.pinching {
                releaseStartTime = nil
                updateOpening(left: left.pinchPosition, right: right.pinchPosition, headPos: headPos)
            } else if releaseStartTime == nil || now - releaseStartTime! < Self.releaseDebounceSeconds {
                // Possibly a tracking/pinch flicker: hold, following whichever hand is still pinching.
                if releaseStartTime == nil { releaseStartTime = now }
                updateOpening(left: left.pinching ? left.pinchPosition : lastLeftPinch,
                              right: right.pinching ? right.pinchPosition : lastRightPinch, headPos: headPos)
            } else if maxOpeningWidth >= Self.openWidthThreshold {
                openingWidth = max(openingWidth, Self.minOpenWidth)
                phase = .open
                out.didOpen = true
            } else {
                phase = .closed
                out.didCollapse = true
                // The hand still pinching must let go first, so the collapse does not turn into a move.
                waitForRelease = left.pinching || right.pinching
            }

        case .open:
            break
        }

        out.phase = phase
        if phase == .opening || out.didOpen {
            out.windowTransform = openingTransform
            out.windowWidth = openingWidth
        }
        return out
    }

    private func updateOpening(left: SIMD3<Float>, right: SIMD3<Float>, headPos: SIMD3<Float>) {
        lastLeftPinch = left
        lastRightPinch = right
        openingWidth = min(Self.maxWidth, max(Self.size.x, simd_distance(left, right)))
        maxOpeningWidth = max(maxOpeningWidth, openingWidth)
        let center = (left + right) * 0.5
        var xAxis = SIMD3<Float>(right.x - left.x, 0, right.z - left.z)
        if simd_length(xAxis) < 1e-4 {
            openingTransform = Self.yawFacing(center: center, target: headPos)
            return
        }
        xAxis = simd_normalize(xAxis)
        let yAxis = SIMD3<Float>(0, 1, 0)
        var zAxis = simd_normalize(simd_cross(xAxis, yAxis))
        let toHead = SIMD3<Float>(headPos.x - center.x, 0, headPos.z - center.z)
        if simd_dot(zAxis, toHead) < 0 { zAxis = -zAxis; xAxis = -xAxis }
        openingTransform = simd_float4x4(SIMD4<Float>(xAxis, 0), SIMD4<Float>(yAxis, 0), SIMD4<Float>(zAxis, 0), SIMD4<Float>(center, 1))
    }

    static func yawFacing(center: SIMD3<Float>, target: SIMD3<Float>) -> simd_float4x4 {
        var z = SIMD3<Float>(target.x - center.x, 0, target.z - center.z)
        z = simd_length(z) < 1e-4 ? SIMD3<Float>(0, 0, 1) : simd_normalize(z)
        let y = SIMD3<Float>(0, 1, 0)
        let x = simd_normalize(simd_cross(y, z))
        return simd_float4x4(SIMD4<Float>(x, 0), SIMD4<Float>(y, 0), SIMD4<Float>(z, 0), SIMD4<Float>(center, 1))
    }
}
