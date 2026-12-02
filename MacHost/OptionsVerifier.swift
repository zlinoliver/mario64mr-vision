import Foundation
import Metal
import simd

/// Stage 4 Part C Mac Verification (`MacHost --verify-options`):
/// 1. Changing `UNITY_OPT_TEXTURES` (0..5) updates `SnapshotRenderer.samplerDescriptor` (`mipFilter` + `maxAnisotropy`).
/// 2. Modifying options in `gUnityOptions` and calling `syncFromBridge` writes `<saveDir>/options.json`.
/// 3. Restarting with a fresh `SM64OptionsManager` restores persisted options into `gUnityOptions`.
/// 4. Incrementing `UNITY_OPT_DEFAULTS` resets graphics options to defaults.
/// 5. Incrementing `UNITY_OPT_BRING_BACK` triggers `onBringBackRequested` -> `CarryController.requestReturnToGame()`.
enum OptionsVerifier {
    static func run(baseZipURL: URL) -> Int32 {
        var failures = 0
        func check(_ cond: Bool, _ msg: String) {
            if cond {
                print("  [PASS] \(msg)")
            } else {
                print("  [FAIL] \(msg)")
                failures += 1
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm64_verify_options_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        do {
            let savePath = try SM64DataManager.prepareData(baseZipURL: baseZipURL, saveDirectory: tmpDir)
            let bridge = SM64Bridge()
            guard bridge.initialize(savePath: savePath), bridge.error == 0 else {
                print("  [FAIL] sm64unity_init failed (err=\(bridge.error))")
                return 1
            }

            let manager = SM64OptionsManager(saveDirectory: tmpDir)
            manager.applyInitialOptions(to: bridge)

            // 1. Verify sampler descriptor updates across all 6 texture tiers (0..5)
            guard let device = MTLCreateSystemDefaultDevice(),
                  let renderer = SnapshotRenderer(device: device) else {
                print("  [FAIL] Failed to create Metal device / SnapshotRenderer")
                return 1
            }

            let expected: [(UInt32, MTLSamplerMipFilter, Int, String)] = [
                (0, .notMipmapped, 1, "N64"),
                (1, .linear, 1, "Mipmaps"),
                (2, .linear, 2, "Aniso 2x"),
                (3, .linear, 4, "Aniso 4x"),
                (4, .linear, 8, "Aniso 8x"),
                (5, .linear, 16, "Aniso 16x"),
            ]
            var allTiersOK = true
            for (tierVal, expMip, expAniso, label) in expected {
                bridge.writeOption(index: SM64OptionIndex.textures.rawValue, value: tierVal)
                manager.syncFromBridge(bridge)
                renderer.textureQuality = manager.textureQuality
                let desc = renderer.samplerDescriptor(linear: true, wrapS: 0, wrapT: 0)
                let ok = (desc.mipFilter == expMip && desc.maxAnisotropy == expAniso)
                if !ok { allTiersOK = false }
                print("    tier \(tierVal) (\(label)): mipFilter=\(desc.mipFilter == .linear ? "linear" : "notMipmapped") maxAnisotropy=\(desc.maxAnisotropy)")
            }
            check(allTiersOK, "Sampler descriptor updates mipFilter & maxAnisotropy across all 6 texture tiers (0..5)")

            // 2. Modify options and verify options.json is written to disk
            bridge.writeOption(index: SM64OptionIndex.textures.rawValue, value: 5) // Aniso 16x
            bridge.writeOption(index: SM64OptionIndex.foveation.rawValue, value: 0) // Off
            bridge.writeOption(index: SM64OptionIndex.hud.rawValue, value: 0) // Hidden
            bridge.writeOption(index: SM64OptionIndex.masterVolume.rawValue, value: 80)
            bridge.writeOption(index: SM64OptionIndex.diorama.rawValue, value: 0) // Near
            manager.syncFromBridge(bridge)

            let jsonURL = tmpDir.appendingPathComponent("options.json")
            let jsonExists = FileManager.default.fileExists(atPath: jsonURL.path)
            check(jsonExists, "options.json created at \(jsonURL.lastPathComponent)")

            // 3. Simulate restart: reset bridge options to different values, create fresh SM64OptionsManager, restore!
            bridge.writeOption(index: SM64OptionIndex.textures.rawValue, value: 0)
            bridge.writeOption(index: SM64OptionIndex.foveation.rawValue, value: 2)
            bridge.writeOption(index: SM64OptionIndex.hud.rawValue, value: 1)
            bridge.writeOption(index: SM64OptionIndex.masterVolume.rawValue, value: 127)
            bridge.writeOption(index: SM64OptionIndex.diorama.rawValue, value: 1)

            let restartedManager = SM64OptionsManager(saveDirectory: tmpDir)
            restartedManager.applyInitialOptions(to: bridge)
            let restoredRaw = bridge.readOptions()
            let restoredOK = restoredRaw.count >= SM64OptionIndex.count
                && restoredRaw[SM64OptionIndex.textures.rawValue] == 5
                && restoredRaw[SM64OptionIndex.foveation.rawValue] == 0
                && restoredRaw[SM64OptionIndex.hud.rawValue] == 0
                && restoredRaw[SM64OptionIndex.masterVolume.rawValue] == 80
                && restoredRaw[SM64OptionIndex.diorama.rawValue] == 0
            check(
                restoredOK,
                "Restarted SM64OptionsManager restored options.json into gUnityOptions (textures=5, foveation=0, hud=0, masterVol=80, diorama=0)"
            )

            // 4. Increment UNITY_OPT_DEFAULTS -> resets graphics options to upstream defaults (while keeping audio/hud)
            let curDef = restoredRaw[SM64OptionIndex.defaults.rawValue]
            bridge.writeOption(index: SM64OptionIndex.defaults.rawValue, value: curDef + 1)
            restartedManager.syncFromBridge(bridge)
            let afterDef = bridge.readOptions()
            let defaultsOK = afterDef[SM64OptionIndex.textures.rawValue] == SM64PersistedOptions.upstreamDefaults.textures
                && afterDef[SM64OptionIndex.foveation.rawValue] == SM64PersistedOptions.upstreamDefaults.foveation
                && afterDef[SM64OptionIndex.diorama.rawValue] == SM64PersistedOptions.upstreamDefaults.diorama
                && afterDef[SM64OptionIndex.masterVolume.rawValue] == 80 // audio preserved
            check(defaultsOK, "UNITY_OPT_DEFAULTS reset graphics options to defaults (textures=4, foveation=2, diorama=1) while preserving audio (80)")

            // 5. Increment UNITY_OPT_BRING_BACK -> fires callback
            var bringBackFired = false
            restartedManager.onBringBackRequested = { bringBackFired = true }
            let curBB = afterDef[SM64OptionIndex.bringBack.rawValue]
            bridge.writeOption(index: SM64OptionIndex.bringBack.rawValue, value: curBB + 1)
            restartedManager.syncFromBridge(bridge)
            check(bringBackFired, "UNITY_OPT_BRING_BACK counter increment triggered onBringBackRequested callback")

            check(bridge.error == 0, "Zero bridge errors (err=\(bridge.error))")
        } catch {
            print("  [FAIL] Exception: \(error)")
            failures += 1
        }

        print("verify_options: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
        return failures == 0 ? 0 : 1
    }
}
