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

    private let stickDeadzone: Float = 0.15
    private let cStickThreshold: Float = 0.45

    public init() {
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { note in
            if let c = note.object as? GCController {
                NSLog("[input] Controller connected: \(c.vendorName ?? "Unknown")")
            }
        }
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { note in
            if let c = note.object as? GCController {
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

    public func poll() -> N64InputState {
        var buttons: UInt16 = 0
        var returnMario = false
        var sx: Float = 0
        var sy: Float = 0

        // 1. GameController (first connected controller with extendedGamepad)
        for controller in GCController.controllers() {
            guard let gp = controller.extendedGamepad else { continue }

            let lx = gp.leftThumbstick.xAxis.value
            let ly = gp.leftThumbstick.yAxis.value
            let mag = hypot(lx, ly)
            if mag > stickDeadzone {
                let scaled = min(1.0, (mag - stickDeadzone) / (1.0 - stickDeadzone))
                sx = (lx / mag) * scaled
                sy = (ly / mag) * scaled
            }

            if gp.rightThumbstick.yAxis.value > cStickThreshold { buttons |= N64Button.cUp.rawValue }
            if gp.rightThumbstick.yAxis.value < -cStickThreshold { buttons |= N64Button.cDown.rawValue }
            if gp.rightThumbstick.xAxis.value < -cStickThreshold { buttons |= N64Button.cLeft.rawValue }
            if gp.rightThumbstick.xAxis.value > cStickThreshold { buttons |= N64Button.cRight.rawValue }

            if gp.buttonA.isPressed { buttons |= N64Button.a.rawValue }
            if gp.buttonB.isPressed || gp.buttonX.isPressed { buttons |= N64Button.b.rawValue }
            if gp.leftTrigger.value > 0.3 || gp.leftShoulder.isPressed { buttons |= N64Button.z.rawValue }
            if gp.rightTrigger.value > 0.3 || gp.rightShoulder.isPressed { buttons |= N64Button.r.rawValue }
            if gp.buttonMenu.isPressed { buttons |= N64Button.start.rawValue }
            // Y (Triangle on PS VR2 Sense) is unused by the N64 mapping: bring Mario back from the room.
            returnMario = gp.buttonY.isPressed
            break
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
