import Foundation
import GameController
import os

public struct N64Button: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let cRight = N64Button(rawValue: 0x0001)
    public static let cLeft  = N64Button(rawValue: 0x0002)
    public static let cDown  = N64Button(rawValue: 0x0004)
    public static let cUp    = N64Button(rawValue: 0x0008)
    public static let r      = N64Button(rawValue: 0x0010)
    public static let l      = N64Button(rawValue: 0x0020)
    public static let start  = N64Button(rawValue: 0x1000)
    public static let z      = N64Button(rawValue: 0x2000)
    public static let b      = N64Button(rawValue: 0x4000)
    public static let a      = N64Button(rawValue: 0x8000)
}

public struct N64InputState: Sendable {
    public var buttons: UInt16 = 0
    public var stickX: Int8 = 0
    public var stickY: Int8 = 0
    /// Host shortcut (not an N64 button): send Mario in the room back into the game.
    public var returnMario: Bool = false

    public init(buttons: UInt16 = 0, stickX: Int8 = 0, stickY: Int8 = 0) {
        self.buttons = buttons
        self.stickX = stickX
        self.stickY = stickY
    }
}

/// Aggregates GameController input (macOS + visionOS) and keyboard input (macOS).
public final class InputManager: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var pressedKeys = Set<UInt16>()
    private var shiftPressed = false

    private var activeController: ObjectIdentifier?
    private var reportedName: String?   // main queue only
    private static let swapABKey = "MarioSwapAB"
    private var _swapAB = UserDefaults.standard.bool(forKey: InputManager.swapABKey)

    /// Called on the main queue with the controller in use (nil: none connected) when it changes.
    public var onControllerChanged: ((String?) -> Void)?

    /// Exchange jump (A) and attack (B); remembered between launches.
    public var swapAB: Bool {
        get { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return _swapAB }
        set {
            os_unfair_lock_lock(&lock)
            _swapAB = newValue
            os_unfair_lock_unlock(&lock)
            UserDefaults.standard.set(newValue, forKey: Self.swapABKey)
        }
    }

    public init() {
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let c = note.object as? GCController {
                self?.connectionChanged()
                NSLog("[input] Controller connected: %@ (category=%@, extended=%d, layout=%@, A element shows %@)",
                      c.vendorName ?? "Unknown", c.productCategory, c.extendedGamepad != nil ? 1 : 0,
                      Self.layout(of: c).rawValue, c.extendedGamepad?.buttonA.sfSymbolsName ?? "n/a")
            }
        }
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let c = note.object as? GCController {
                self?.connectionChanged()
                NSLog("[input] Controller disconnected: \(c.vendorName ?? "Unknown")")
            }
        }
    }

    // macOS keyCode updates from NSView / NSEvent
    public func setKey(keyCode: UInt16, down: Bool) {
        os_unfair_lock_lock(&lock)
        if down {
            pressedKeys.insert(keyCode)
        } else {
            pressedKeys.remove(keyCode)
        }
        os_unfair_lock_unlock(&lock)
    }

    public func setShift(down: Bool) {
        os_unfair_lock_lock(&lock)
        shiftPressed = down
        os_unfair_lock_unlock(&lock)
    }

    /// Main queue. Polling stops while the game is paused (cartridge closed), so report connections here too.
    private func connectionChanged() {
        let all = GCController.controllers()
        let usable = all.filter { $0.extendedGamepad != nil }
        if usable.contains(where: { ($0.vendorName ?? $0.productCategory) == reportedName }) { return }
        if let c = usable.first {
            report(c.vendorName ?? c.productCategory)
        } else {
            report(all.first.map { "\($0.vendorName ?? $0.productCategory) (not supported)" })
        }
    }

    private func report(_ name: String?) {
        reportedName = name
        onControllerChanged?(name)
    }

    static func layout(of c: GCController) -> GamepadLayout {
        GamepadMapping.layout(forName: "\(c.vendorName ?? "") \(c.productCategory)")
    }

    /// GCExtendedGamepad's A/B/X/Y are documented as diamond positions (A bottom, B right, X left, Y top).
    /// If a controller's elements are labelled by print instead (Nintendo: the "A" element is the right
    /// button and shows an A), undo that so the reading is always by position.
    static func reading(of gp: GCExtendedGamepad, layout: GamepadLayout) -> GamepadReading {
        var r = GamepadReading()
        r.leftX = gp.leftThumbstick.xAxis.value
        r.leftY = gp.leftThumbstick.yAxis.value
        r.rightX = gp.rightThumbstick.xAxis.value
        r.rightY = gp.rightThumbstick.yAxis.value
        let byPrint = layout == .nintendo && (gp.buttonA.sfSymbolsName?.hasPrefix("a.") ?? false)
        r.south = (byPrint ? gp.buttonB : gp.buttonA).isPressed
        r.east = (byPrint ? gp.buttonA : gp.buttonB).isPressed
        r.west = (byPrint ? gp.buttonY : gp.buttonX).isPressed
        r.north = (byPrint ? gp.buttonX : gp.buttonY).isPressed
        r.leftShoulder = gp.leftShoulder.isPressed
        r.rightShoulder = gp.rightShoulder.isPressed
        r.leftTrigger = gp.leftTrigger.value
        r.rightTrigger = gp.rightTrigger.value
        r.menu = gp.buttonMenu.isPressed
        return r
    }

    private func pollGamepad() -> N64InputState? {
        var pads: [(id: ObjectIdentifier, reading: GamepadReading)] = []
        var byID: [ObjectIdentifier: GCController] = [:]
        for c in GCController.controllers() {
            guard let gp = c.extendedGamepad else { continue }   // e.g. a single Joy-Con: too few controls
            let id = ObjectIdentifier(c)
            pads.append((id, Self.reading(of: gp, layout: Self.layout(of: c))))
            byID[id] = c
        }
        let chosen = GamepadMapping.select(current: activeController, readings: pads)
        if chosen != activeController {
            activeController = chosen
            let name = chosen.flatMap { byID[$0] }.map { $0.vendorName ?? $0.productCategory }
            NSLog("[input] Using controller: %@", name ?? "none")
            if let name { DispatchQueue.main.async { [weak self] in self?.report(name) } }
        }
        guard let chosen, let c = byID[chosen], let pad = pads.first(where: { $0.id == chosen }) else { return nil }
        return GamepadMapping.map(pad.reading, layout: Self.layout(of: c), swapAB: swapAB)
    }

    public func poll() -> N64InputState {
        var buttons: UInt16 = 0
        var returnMario = false
        var sx: Float = 0
        var sy: Float = 0

        // 1. GameController: the controller being used, out of all connected ones
        if let pad = pollGamepad() {
            buttons = pad.buttons
            returnMario = pad.returnMario
            sx = Float(pad.stickX) / 80
            sy = Float(pad.stickY) / 80
        }

        // 2. Keyboard (macOS): WASD stick, Arrows C-buttons, J/Space=A, K=B, L=Z, Return=START, Shift=R
        os_unfair_lock_lock(&lock)
        let keys = pressedKeys
        let shift = shiftPressed
        os_unfair_lock_unlock(&lock)

        if !keys.isEmpty || shift {
            var kx: Float = 0
            var ky: Float = 0
            if keys.contains(13) { ky += 1 } // W
            if keys.contains(1)  { ky -= 1 } // S
            if keys.contains(0)  { kx -= 1 } // A
            if keys.contains(2)  { kx += 1 } // D
            if kx != 0 || ky != 0 {
                let len = hypot(kx, ky)
                sx = kx / len
                sy = ky / len
            }

            if keys.contains(126) { buttons |= N64Button.cUp.rawValue }    // Up Arrow
            if keys.contains(125) { buttons |= N64Button.cDown.rawValue }  // Down Arrow
            if keys.contains(123) { buttons |= N64Button.cLeft.rawValue }  // Left Arrow
            if keys.contains(124) { buttons |= N64Button.cRight.rawValue } // Right Arrow

            if keys.contains(38) || keys.contains(49) { buttons |= N64Button.a.rawValue } // J or Space
            if keys.contains(40) { buttons |= N64Button.b.rawValue }                      // K
            if keys.contains(37) { buttons |= N64Button.z.rawValue }                      // L
            if keys.contains(36) || keys.contains(76) { buttons |= N64Button.start.rawValue } // Return / Enter
            if shift { buttons |= N64Button.r.rawValue }
            if keys.contains(15) { returnMario = true }                                   // R: bring Mario back
        }

        let clampedX = Int8(max(-80, min(80, Int((sx * 80.0).rounded()))))
        let clampedY = Int8(max(-80, min(80, Int((sy * 80.0).rounded()))))
        var state = N64InputState(buttons: buttons, stickX: clampedX, stickY: clampedY)
        state.returnMario = returnMario
        return state
    }
}
