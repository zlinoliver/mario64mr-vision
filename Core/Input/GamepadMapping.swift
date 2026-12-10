import Foundation

/// One controller's raw state, independent of GameController so that the mapping can be tested.
/// Face buttons are POSITIONS (south = bottom of the diamond), not printed letters.
public struct GamepadReading: Sendable, Equatable {
    public var leftX: Float = 0, leftY: Float = 0
    public var rightX: Float = 0, rightY: Float = 0
    public var south = false, east = false, west = false, north = false
    public var leftShoulder = false, rightShoulder = false
    public var leftTrigger: Float = 0, rightTrigger: Float = 0
    public var menu = false

    public init() {}

    /// Deliberate input (not stick drift): decides which of several connected controllers is in use.
    public var isActive: Bool {
        south || east || west || north || leftShoulder || rightShoulder || menu
            || leftTrigger > 0.3 || rightTrigger > 0.3
            || (leftX * leftX + leftY * leftY).squareRoot() > GamepadMapping.activeStick
            || (rightX * rightX + rightY * rightY).squareRoot() > GamepadMapping.activeStick
    }
}

public enum GamepadLayout: String, Sendable {
    /// Xbox, PlayStation, MFi: A / Cross at the bottom.
    case standard
    /// Nintendo: A on the right, B at the bottom. The game's texts say "press A", so follow the print.
    case nintendo
}

public enum GamepadMapping {
    static let stickDeadzone: Float = 0.15
    static let cStickThreshold: Float = 0.45
    static let activeStick: Float = 0.4

    /// - standard: bottom = A, right / left = B, top = send Mario back.
    /// - nintendo: right = A, bottom / left = B, top = send Mario back.
    /// `swapAB` exchanges the bottom and right buttons on either layout.
    public static func map(_ r: GamepadReading, layout: GamepadLayout, swapAB: Bool) -> N64InputState {
        var buttons: UInt16 = 0
        let aIsSouth = (layout == .standard) != swapAB
        if aIsSouth ? r.south : r.east { buttons |= N64Button.a.rawValue }
        if (aIsSouth ? r.east : r.south) || r.west { buttons |= N64Button.b.rawValue }
        if r.leftTrigger > 0.3 || r.leftShoulder { buttons |= N64Button.z.rawValue }
        if r.rightTrigger > 0.3 || r.rightShoulder { buttons |= N64Button.r.rawValue }
        if r.menu { buttons |= N64Button.start.rawValue }
        if r.rightY > cStickThreshold { buttons |= N64Button.cUp.rawValue }
        if r.rightY < -cStickThreshold { buttons |= N64Button.cDown.rawValue }
        if r.rightX < -cStickThreshold { buttons |= N64Button.cLeft.rawValue }
        if r.rightX > cStickThreshold { buttons |= N64Button.cRight.rawValue }

        var sx: Float = 0, sy: Float = 0
        let mag = (r.leftX * r.leftX + r.leftY * r.leftY).squareRoot()
        if mag > stickDeadzone {
            let scaled = min(1, (mag - stickDeadzone) / (1 - stickDeadzone))
            sx = r.leftX / mag * scaled
            sy = r.leftY / mag * scaled
        }
        var out = N64InputState(buttons: buttons,
                                stickX: Int8(max(-80, min(80, (sx * 80).rounded()))),
                                stickY: Int8(max(-80, min(80, (sy * 80).rounded()))))
        out.returnMario = r.north
        return out
    }

    /// Nintendo controllers report as e.g. "Switch Pro Controller" or "Nintendo Switch Joy-Con (L/R)".
    public static func layout(forName name: String) -> GamepadLayout {
        let n = name.lowercased()
        return ["nintendo", "switch", "joy-con", "joycon", "joy con"].contains { n.contains($0) } ? .nintendo : .standard
    }

    /// The controller being used: the current one while it has input, else another one that has, else the
    /// current one (or the first). So an idle PS VR2 pair does not block a gamepad picked up later.
    public static func select<ID: Hashable>(current: ID?, readings: [(id: ID, reading: GamepadReading)]) -> ID? {
        let cur = readings.first { $0.id == current }
        if let cur, cur.reading.isActive { return cur.id }
        return readings.first { $0.reading.isActive }?.id ?? cur?.id ?? readings.first?.id
    }
}
