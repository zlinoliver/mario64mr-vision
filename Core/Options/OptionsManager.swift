import Foundation
import os

/// Indices into `gUnityOptions[]`, matching `enum UnityOption` in `sm64_bridge.h`.
public enum SM64OptionIndex: Int, CaseIterable, Sendable {
    case refresh = 0
    case resolution = 1
    case antialiasing = 2
    case foveation = 3
    case textures = 4
    case sharpening = 5
    case bringBack = 6
    case defaults = 7
    case masterVolume = 8
    case musicVolume = 9
    case sfxVolume = 10
    case envVolume = 11
    case hud = 12
    case hands = 13
    case diorama = 14

    public static let count = 15
}

/// Texture filtering tier corresponding to `UNITY_OPT_TEXTURES`.
public enum SM64TextureQualityTier: Int, Codable, Hashable, Sendable {
    case n64 = 0
    case mipmaps = 1
    case aniso2x = 2
    case aniso4x = 3
    case aniso8x = 4
    case aniso16x = 5

    public init(rawClamped value: UInt32) {
        self = SM64TextureQualityTier(rawValue: Int(min(value, 5))) ?? .n64
    }

    public var usesMipmaps: Bool {
        self != .n64
    }

    public var maxAnisotropy: Int {
        switch self {
        case .n64, .mipmaps: return 1
        case .aniso2x: return 2
        case .aniso4x: return 4
        case .aniso8x: return 8
        case .aniso16x: return 16
        }
    }

    public var label: String {
        switch self {
        case .n64: return "N64"
        case .mipmaps: return "Mipmaps"
        case .aniso2x: return "Aniso 2x"
        case .aniso4x: return "Aniso 4x"
        case .aniso8x: return "Aniso 8x"
        case .aniso16x: return "Aniso 16x"
        }
    }
}

/// Antialiasing mode corresponding to `UNITY_OPT_ANTIALIASING`.
public enum SM64AntialiasingMode: Int, Codable, Hashable, Sendable {
    case off = 0
    case msaa2x = 1
    case msaa4x = 2

    public init(rawClamped value: UInt32) {
        self = SM64AntialiasingMode(rawValue: Int(min(value, 2))) ?? .off
    }

    public var sampleCount: Int {
        switch self {
        case .off: return 1
        case .msaa2x: return 2
        case .msaa4x: return 4
        }
    }
}

/// Persisted subset of `gUnityOptions` stored in `<saveDir>/options.json`.
public struct SM64PersistedOptions: Codable, Equatable, Sendable {
    public var refresh: UInt32
    public var resolution: UInt32
    public var antialiasing: UInt32
    public var foveation: UInt32
    public var textures: UInt32
    public var sharpening: UInt32
    public var masterVolume: UInt32
    public var musicVolume: UInt32
    public var sfxVolume: UInt32
    public var envVolume: UInt32
    public var hud: UInt32
    public var hands: UInt32
    public var diorama: UInt32

    /// Matches upstream `unity_mr.c`:
    /// `{ 2, 3, 2, 2, 4, 0, 0, 0, 127, 127, 127, 127, 1, 0, 1 }`
    public static let upstreamDefaults = SM64PersistedOptions(
        refresh: 2,
        resolution: 3,
        antialiasing: 2,
        foveation: 2,
        textures: 4,
        sharpening: 0,
        masterVolume: 127,
        musicVolume: 127,
        sfxVolume: 127,
        envVolume: 127,
        hud: 1,
        hands: 0,
        diorama: 1
    )

    public init(
        refresh: UInt32,
        resolution: UInt32,
        antialiasing: UInt32,
        foveation: UInt32,
        textures: UInt32,
        sharpening: UInt32,
        masterVolume: UInt32,
        musicVolume: UInt32,
        sfxVolume: UInt32,
        envVolume: UInt32,
        hud: UInt32,
        hands: UInt32,
        diorama: UInt32
    ) {
        self.refresh = refresh
        self.resolution = resolution
        self.antialiasing = antialiasing
        self.foveation = foveation
        self.textures = textures
        self.sharpening = sharpening
        self.masterVolume = masterVolume
        self.musicVolume = musicVolume
        self.sfxVolume = sfxVolume
        self.envVolume = envVolume
        self.hud = hud
        self.hands = hands
        self.diorama = diorama
    }

    public init(fromRaw raw: [UInt32]) {
        func val(_ idx: SM64OptionIndex, fallback: UInt32) -> UInt32 {
            idx.rawValue < raw.count ? raw[idx.rawValue] : fallback
        }
        let d = Self.upstreamDefaults
        self.refresh = val(.refresh, fallback: d.refresh)
        self.resolution = val(.resolution, fallback: d.resolution)
        self.antialiasing = val(.antialiasing, fallback: d.antialiasing)
        self.foveation = val(.foveation, fallback: d.foveation)
        self.textures = val(.textures, fallback: d.textures)
        self.sharpening = val(.sharpening, fallback: d.sharpening)
        self.masterVolume = val(.masterVolume, fallback: d.masterVolume)
        self.musicVolume = val(.musicVolume, fallback: d.musicVolume)
        self.sfxVolume = val(.sfxVolume, fallback: d.sfxVolume)
        self.envVolume = val(.envVolume, fallback: d.envVolume)
        self.hud = val(.hud, fallback: d.hud)
        self.hands = val(.hands, fallback: d.hands)
        self.diorama = val(.diorama, fallback: d.diorama)
    }

    public func applyGraphicsDefaults() -> SM64PersistedOptions {
        var copy = self
        let d = Self.upstreamDefaults
        copy.refresh = d.refresh
        copy.resolution = d.resolution
        copy.antialiasing = d.antialiasing
        copy.foveation = d.foveation
        copy.textures = d.textures
        copy.sharpening = d.sharpening
        copy.hands = d.hands
        copy.diorama = d.diorama
        return copy
    }
}

/// Synchronizes `sm64unity_options()` with host graphics state and `<saveDir>/options.json`.
///
/// Threading contract:
/// - `applyInitialOptions(to:)` and `syncFromBridge(_:)` are called on the game logic thread.
/// - Read properties (`textureQuality`, `antialiasing`, `foveationEnabled`, `dioramaDrawFar`,
///   `foveationPendingRestart`) are lock-protected and safe to read from render/UI threads.
public final class SM64OptionsManager: @unchecked Sendable {
    public let saveDirectory: URL?
    public let optionsFileURL: URL?

    private var lock = os_unfair_lock_s()
    private var current: SM64PersistedOptions = .upstreamDefaults
    private var lastBringBackCounter: UInt32 = 0
    private var lastDefaultsCounter: UInt32 = 0
    private var initializedCounters = false
    private var loggedUnsupported = Set<SM64OptionIndex>()

    /// Tracks the foveation setting that was active when the immersive space was opened.
    private var appliedFoveationEnabled: Bool?
    private var _foveationPendingRestart: Bool = false

    /// Called on the logic thread when the user presses "Bring Mario Back" in the in-game menu.
    public var onBringBackRequested: (() -> Void)?

    /// Called when `foveationPendingRestart` changes (for UI status display).
    public var onFoveationRestartNoteChanged: ((Bool) -> Void)?

    public init(saveDirectory: URL?) {
        self.saveDirectory = saveDirectory
        self.optionsFileURL = saveDirectory?.appendingPathComponent("options.json")
        if let loaded = Self.readFromDisk(url: self.optionsFileURL) {
            self.current = loaded
        }
    }

    public var currentOptions: SM64PersistedOptions {
        os_unfair_lock_lock(&lock)
        let copy = current
        os_unfair_lock_unlock(&lock)
        return copy
    }

    public var textureQuality: SM64TextureQualityTier {
        SM64TextureQualityTier(rawClamped: currentOptions.textures)
    }

    public var antialiasing: SM64AntialiasingMode {
        SM64AntialiasingMode(rawClamped: currentOptions.antialiasing)
    }

    /// Maps `UNITY_OPT_FOVEATION` (`0` = off, `1..4` = on) to visionOS Compositor Services foveation.
    public var foveationEnabled: Bool {
        currentOptions.foveation != 0
    }

    /// Maps `UNITY_OPT_DIORAMA` (`0` = near Mario, `1` = whole level).
    public var dioramaDrawFar: Bool {
        currentOptions.diorama != 0
    }

    public var foveationPendingRestart: Bool {
        os_unfair_lock_lock(&lock)
        let pending = _foveationPendingRestart
        os_unfair_lock_unlock(&lock)
        return pending
    }

    /// Called by `PortalLayerConfiguration` when the immersive space opens to record the active foveation state.
    public func noteAppliedFoveation(_ enabled: Bool) {
        os_unfair_lock_lock(&lock)
        appliedFoveationEnabled = enabled
        let changed = _foveationPendingRestart != false
        _foveationPendingRestart = false
        os_unfair_lock_unlock(&lock)
        if changed {
            onFoveationRestartNoteChanged?(false)
        }
    }

    /// Writes persisted options into `gUnityOptions[]` on the logic thread BEFORE the first game tick.
    public func applyInitialOptions(to bridge: SM64Bridge) {
        let opts = currentOptions
        writeToBridge(opts, bridge: bridge)
        let raw = bridge.readOptions()
        if raw.count >= SM64OptionIndex.count {
            os_unfair_lock_lock(&lock)
            lastBringBackCounter = raw[SM64OptionIndex.bringBack.rawValue]
            lastDefaultsCounter = raw[SM64OptionIndex.defaults.rawValue]
            initializedCounters = true
            os_unfair_lock_unlock(&lock)
        }
        NSLog(
            "[options] Applied initial options: textures=%@ aa=%dx foveation=%@ diorama=%@ vol=(%u,%u,%u,%u) hud=%u",
            textureQuality.label,
            antialiasing.sampleCount,
            foveationEnabled ? "on" : "off",
            dioramaDrawFar ? "whole" : "near",
            opts.masterVolume, opts.musicVolume, opts.sfxVolume, opts.envVolume, opts.hud
        )
    }

    /// Polls `sm64unity_options()` every tick on the logic thread and applies/persists changes.
    public func syncFromBridge(_ bridge: SM64Bridge) {
        let raw = bridge.readOptions()
        guard raw.count >= SM64OptionIndex.count else { return }

        let bringBackNow = raw[SM64OptionIndex.bringBack.rawValue]
        let defaultsNow = raw[SM64OptionIndex.defaults.rawValue]

        var shouldBringBack = false
        var shouldResetDefaults = false
        var prevOpts: SM64PersistedOptions = .upstreamDefaults

        os_unfair_lock_lock(&lock)
        if !initializedCounters {
            lastBringBackCounter = bringBackNow
            lastDefaultsCounter = defaultsNow
            initializedCounters = true
        } else {
            if bringBackNow != lastBringBackCounter {
                lastBringBackCounter = bringBackNow
                shouldBringBack = true
            }
            if defaultsNow != lastDefaultsCounter {
                lastDefaultsCounter = defaultsNow
                shouldResetDefaults = true
            }
        }
        prevOpts = current
        os_unfair_lock_unlock(&lock)

        var newOpts = SM64PersistedOptions(fromRaw: raw)
        if shouldResetDefaults {
            newOpts = newOpts.applyGraphicsDefaults()
            writeToBridge(newOpts, bridge: bridge)
            NSLog("[options] Reset graphics options to defaults (UNITY_OPT_DEFAULTS=%u)", defaultsNow)
        }

        if newOpts != prevOpts {
            logOptionChanges(from: prevOpts, to: newOpts)
            var foveationNoteChanged = false
            var foveationPending = false

            os_unfair_lock_lock(&lock)
            current = newOpts
            if let applied = appliedFoveationEnabled {
                let desired = newOpts.foveation != 0
                let nextPending = (desired != applied)
                if nextPending != _foveationPendingRestart {
                    _foveationPendingRestart = nextPending
                    foveationNoteChanged = true
                    foveationPending = nextPending
                }
            }
            os_unfair_lock_unlock(&lock)

            saveToDisk(newOpts)
            if foveationNoteChanged {
                onFoveationRestartNoteChanged?(foveationPending)
            }
        }

        if shouldBringBack {
            NSLog("[options] Bring Mario Back requested (UNITY_OPT_BRING_BACK=%u)", bringBackNow)
            onBringBackRequested?()
        }
    }

    private func writeToBridge(_ opts: SM64PersistedOptions, bridge: SM64Bridge) {
        bridge.writeOption(index: SM64OptionIndex.refresh.rawValue, value: opts.refresh)
        bridge.writeOption(index: SM64OptionIndex.resolution.rawValue, value: opts.resolution)
        bridge.writeOption(index: SM64OptionIndex.antialiasing.rawValue, value: opts.antialiasing)
        bridge.writeOption(index: SM64OptionIndex.foveation.rawValue, value: opts.foveation)
        bridge.writeOption(index: SM64OptionIndex.textures.rawValue, value: opts.textures)
        bridge.writeOption(index: SM64OptionIndex.sharpening.rawValue, value: opts.sharpening)
        bridge.writeOption(index: SM64OptionIndex.masterVolume.rawValue, value: opts.masterVolume)
        bridge.writeOption(index: SM64OptionIndex.musicVolume.rawValue, value: opts.musicVolume)
        bridge.writeOption(index: SM64OptionIndex.sfxVolume.rawValue, value: opts.sfxVolume)
        bridge.writeOption(index: SM64OptionIndex.envVolume.rawValue, value: opts.envVolume)
        bridge.writeOption(index: SM64OptionIndex.hud.rawValue, value: opts.hud)
        bridge.writeOption(index: SM64OptionIndex.hands.rawValue, value: opts.hands)
        bridge.writeOption(index: SM64OptionIndex.diorama.rawValue, value: opts.diorama)
    }

    private func logOptionChanges(from old: SM64PersistedOptions, to new: SM64PersistedOptions) {
        if old.textures != new.textures {
            let tier = SM64TextureQualityTier(rawClamped: new.textures)
            NSLog("[options] Texture quality -> %@ (mipmaps=%@, maxAnisotropy=%d)", tier.label, tier.usesMipmaps ? "on" : "off", tier.maxAnisotropy)
        }
        if old.antialiasing != new.antialiasing {
            let aa = SM64AntialiasingMode(rawClamped: new.antialiasing)
            NSLog("[options] Antialiasing -> %dx (stored; foveated layered MSAA depth-resolve deferred)", aa.sampleCount)
        }
        if old.foveation != new.foveation {
            NSLog("[options] Foveation -> %@ (takes effect on next immersive space entry)", new.foveation != 0 ? "on" : "off")
        }
        if old.diorama != new.diorama {
            NSLog("[options] Diorama draw range -> %@", new.diorama != 0 ? "whole level" : "near Mario")
        }
        if old.refresh != new.refresh, loggedUnsupported.insert(.refresh).inserted {
            NSLog("[options] Refresh rate option ignored on visionOS (managed by Compositor Services)")
        }
        if old.resolution != new.resolution, loggedUnsupported.insert(.resolution).inserted {
            NSLog("[options] Resolution scale option ignored on visionOS (managed by Compositor Services)")
        }
        if old.sharpening != new.sharpening, loggedUnsupported.insert(.sharpening).inserted {
            NSLog("[options] Sharpening option ignored on visionOS")
        }
        if old.hands != new.hands, loggedUnsupported.insert(.hands).inserted {
            NSLog("[options] Hands display option ignored on visionOS (system passthrough hands)")
        }
    }

    private func saveToDisk(_ opts: SM64PersistedOptions) {
        guard let url = optionsFileURL else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(opts)
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("[options] Failed to save options.json: %@", "\(error)")
        }
    }

    public static func readFromDisk(url: URL?) -> SM64PersistedOptions? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(SM64PersistedOptions.self, from: data)
        } catch {
            NSLog("[options] Failed to load options.json (using defaults): %@", "\(error)")
            return nil
        }
    }
}
