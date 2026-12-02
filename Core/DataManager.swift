import Foundation

public enum SM64DataError: Error, CustomStringConvertible, Equatable {
    case baseZipNotFound(String)
    case invalidZipArchive(String)
    case missingRequiredEntries([String])
    case corruptEntry(String)

    public var description: String {
        switch self {
        case .baseZipNotFound(let hint):
            return "base.zip not found: \(hint)"
        case .invalidZipArchive(let reason):
            return "Invalid ZIP archive: \(reason)"
        case .missingRequiredEntries(let missing):
            return "Not a valid Mario 64 MR Vision base.zip (missing: \(missing.joined(separator: ", ")))"
        case .corruptEntry(let entry):
            return "Corrupt entry inside base.zip: \(entry)"
        }
    }
}

public enum SM64DataManager {
    public static let requiredBaseZipEntries: [String] = [
        "sound/sequences.bin",
        "sound/sound_data.ctl",
        "sound/sound_data.tbl",
        "gfx/textures/skybox_tiles/water.0.rgba16.png",
    ]

    public static func defaultSaveDirectory() throws -> URL {
        let fm = FileManager.default
        let appSupport = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        #if os(macOS)
        let dir = appSupport.appendingPathComponent("Mario64MR-AVP", isDirectory: true)
        #else
        let dir = appSupport
        #endif
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func importedBaseZipURL(saveDirectory: URL) -> URL {
        saveDirectory
            .appendingPathComponent("res", isDirectory: true)
            .appendingPathComponent("base.zip")
    }

    /// Resolves `base.zip` with embedded bundle data taking priority over user-imported data
    /// (preserving `MARIO_EMBED_DATA=1` as the development switch).
    public static func resolveBaseZipURL(saveDirectory: URL, bundle: Bundle = .main) -> (url: URL, isEmbedded: Bool)? {
        if let embedded = bundle.url(forResource: "base", withExtension: "zip"),
           FileManager.default.fileExists(atPath: embedded.path) {
            return (embedded, true)
        }
        let imported = importedBaseZipURL(saveDirectory: saveDirectory)
        if FileManager.default.fileExists(atPath: imported.path) {
            return (imported, false)
        }
        return nil
    }

    /// Validates that `url` is a readable ZIP archive containing key SM64 resource entries
    /// and that a sample compressed skybox PNG entry decodes cleanly.
    public static func validateBaseZip(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SM64DataError.baseZipNotFound(url.path)
        }
        guard let reader = ZipArchiveReader(url: url), reader.entryCount > 0 else {
            throw SM64DataError.invalidZipArchive("File is not a valid ZIP archive or has no entries.")
        }
        let missing = requiredBaseZipEntries.filter { !reader.contains($0) }
        if !missing.isEmpty {
            throw SM64DataError.missingRequiredEntries(missing)
        }
        // Verify we can actually inflate a compressed texture entry and see a valid PNG header
        let probeEntry = "gfx/textures/skybox_tiles/water.0.rgba16.png"
        guard let pngData = reader.readEntry(probeEntry),
              pngData.count >= 8,
              pngData[0] == 0x89, pngData[1] == 0x50, pngData[2] == 0x4E, pngData[3] == 0x47 else {
            throw SM64DataError.corruptEntry(probeEntry)
        }
    }

    /// Validates `sourceURL` first; only if valid, atomically copies it to `<saveDirectory>/res/base.zip`.
    /// Never overwrites an existing valid `base.zip` when validation fails.
    @discardableResult
    public static func importBaseZip(from sourceURL: URL, toSaveDirectory saveDirectory: URL) throws -> URL {
        try validateBaseZip(at: sourceURL)

        let fm = FileManager.default
        let resDir = saveDirectory.appendingPathComponent("res", isDirectory: true)
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)
        let dst = resDir.appendingPathComponent("base.zip")
        let tmpDst = resDir.appendingPathComponent("base.zip.importing.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmpDst) }

        try fm.copyItem(at: sourceURL, to: tmpDst)
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: tmpDst)
        } else {
            try fm.moveItem(at: tmpDst, to: dst)
        }
        return dst
    }

    /// Copies `baseZipURL` into `<saveDirectory>/res/base.zip` if needed and returns `saveDirectory.path`.
    public static func prepareData(baseZipURL: URL, saveDirectory: URL) throws -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: baseZipURL.path) else {
            throw SM64DataError.baseZipNotFound(baseZipURL.path)
        }
        let resDir = saveDirectory.appendingPathComponent("res", isDirectory: true)
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)
        let dst = resDir.appendingPathComponent("base.zip")

        if baseZipURL.standardizedFileURL == dst.standardizedFileURL {
            return saveDirectory.path
        }

        var needsCopy = true
        if fm.fileExists(atPath: dst.path),
           let srcAttrs = try? fm.attributesOfItem(atPath: baseZipURL.path),
           let dstAttrs = try? fm.attributesOfItem(atPath: dst.path),
           let srcSize = srcAttrs[.size] as? NSNumber,
           let dstSize = dstAttrs[.size] as? NSNumber,
           srcSize == dstSize {
            needsCopy = false
        }
        if needsCopy {
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.copyItem(at: baseZipURL, to: dst)
        }
        return saveDirectory.path
    }
}
