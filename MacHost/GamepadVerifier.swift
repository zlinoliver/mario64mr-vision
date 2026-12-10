import Foundation

/// `--verify-gamepad`: button mapping per controller family and the choice between several controllers.
enum GamepadVerifier {
    static func run() -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ msg: String) { print("  [\(ok ? "PASS" : "FAIL")] \(msg)"); if !ok { failures += 1 } }
        func press(_ set: (inout GamepadReading) -> Void) -> GamepadReading { var r = GamepadReading(); set(&r); return r }
        func buttons(_ r: GamepadReading, _ l: GamepadLayout, swap: Bool = false) -> UInt16 { GamepadMapping.map(r, layout: l, swapAB: swap).buttons }
        let A = N64Button.a.rawValue, B = N64Button.b.rawValue
        let south = press { $0.south = true }, east = press { $0.east = true }
        let west = press { $0.west = true }, north = press { $0.north = true }

        for n in ["Xbox Wireless Controller", "DualSense Wireless Controller", "DUALSHOCK 4 Wireless Controller", "PlayStation VR2 Sense Controllers (L/R)"] {
            check(GamepadMapping.layout(forName: n) == .standard, "\(n): standard layout")
        }
        for n in ["Switch Pro Controller", "Nintendo Switch Joy-Con (L/R)", "Joy-Con (L/R)"] {
            check(GamepadMapping.layout(forName: n) == .nintendo, "\(n): Nintendo layout")
        }
        check(buttons(south, .standard) == A && buttons(east, .standard) == B && buttons(west, .standard) == B, "standard: bottom=A, right/left=B")
        check(buttons(east, .nintendo) == A && buttons(south, .nintendo) == B && buttons(west, .nintendo) == B, "Nintendo: printed A=A, printed B/Y=B")
        check(buttons(south, .standard, swap: true) == B && buttons(east, .standard, swap: true) == A, "swap A/B on standard")
        check(buttons(south, .nintendo, swap: true) == A && buttons(east, .nintendo, swap: true) == B, "swap A/B on Nintendo")
        for l in [GamepadLayout.standard, .nintendo] {
            let m = GamepadMapping.map(north, layout: l, swapAB: false)
            check(m.returnMario && m.buttons == 0, "\(l.rawValue): top button only sends Mario back")
        }
        check(buttons(press { $0.leftTrigger = 1 }, .nintendo) == N64Button.z.rawValue
              && buttons(press { $0.rightShoulder = true }, .standard) == N64Button.r.rawValue
              && buttons(press { $0.menu = true }, .standard) == N64Button.start.rawValue, "triggers/shoulders = Z/R, menu = Start")
        let up = GamepadMapping.map(press { $0.leftY = 1 }, layout: .standard, swapAB: false)
        let drift = GamepadMapping.map(press { $0.leftX = 0.1 }, layout: .standard, swapAB: false)
        check(up.stickY == 80 && up.stickX == 0 && drift.stickX == 0, "full stick = 80, drift ignored")

        let idle = GamepadReading(), drifting = press { $0.leftX = 0.2 }
        check(GamepadMapping.select(current: nil, readings: [(id: 1, reading: idle), (id: 2, reading: idle)]) == 1, "nothing used yet: first controller")
        check(GamepadMapping.select(current: 1, readings: [(id: 1, reading: drifting), (id: 2, reading: south)]) == 2, "idle (drifting) controller yields to the one pressed")
        check(GamepadMapping.select(current: 2, readings: [(id: 1, reading: south), (id: 2, reading: south)]) == 2, "both used: keeps the current one")
        check(GamepadMapping.select(current: 2, readings: [(id: 1, reading: idle), (id: 2, reading: idle)]) == 2, "both idle: keeps the current one")
        check(GamepadMapping.select(current: 2, readings: [(id: 1, reading: idle)]) == 1, "current one disconnected: falls back")
        check(GamepadMapping.select(current: 2, readings: [(id: Int, reading: GamepadReading)]()) == nil, "no controller")
        print("[gamepad] Result: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
        return failures == 0 ? 0 : 1
    }
}
