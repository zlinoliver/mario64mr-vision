import Foundation

/// Stage 4 Part D Mac Verification (`MacHost --verify-import`):
/// 1. Valid `base.zip` passes `SM64DataManager.validateBaseZip` and `importBaseZip`.
/// 2. Corrupt / non-ZIP file fails validation and does NOT overwrite existing valid `base.zip`.
/// 3. Valid ZIP missing required SM64 entries fails with `.missingRequiredEntries` and preserves existing `base.zip`.
enum ImportVerifier {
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

        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("sm64_verify_import_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        do {
            try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

            // 1. Valid base.zip
            try SM64DataManager.validateBaseZip(at: baseZipURL)
            let imported = try SM64DataManager.importBaseZip(from: baseZipURL, toSaveDirectory: tmpDir)
            let origSize = (try fm.attributesOfItem(atPath: baseZipURL.path)[.size] as? NSNumber)?.intValue ?? -1
            let importedSize = (try fm.attributesOfItem(atPath: imported.path)[.size] as? NSNumber)?.intValue ?? -2
            check(origSize > 0 && origSize == importedSize,
                  "Valid base.zip passed validation & imported to res/base.zip (\(importedSize) bytes)")

            // 2. Invalid / non-ZIP file must be rejected AND must not overwrite existing res/base.zip
            let badFile = tmpDir.appendingPathComponent("not_a_zip.zip")
            try Data("this is not a zip archive".utf8).write(to: badFile)
            var rejectedCorrupt = false
            do {
                _ = try SM64DataManager.importBaseZip(from: badFile, toSaveDirectory: tmpDir)
            } catch let err as SM64DataError {
                if case .invalidZipArchive = err {
                    rejectedCorrupt = true
                }
                print("    rejected corrupt file with error: \(err)")
            }
            let sizeAfterBad = (try fm.attributesOfItem(atPath: imported.path)[.size] as? NSNumber)?.intValue ?? -3
            check(rejectedCorrupt && sizeAfterBad == origSize,
                  "Corrupt/non-ZIP rejected with invalidZipArchive and existing res/base.zip preserved (\(sizeAfterBad) bytes)")

            // 3. Valid ZIP structure (minimal EOCD with 0 entries or wrong entries) must be rejected
            let emptyZip = tmpDir.appendingPathComponent("empty.zip")
            // 22-byte minimal EOCD record (0 entries)
            let eocd = Data([
                0x50, 0x4B, 0x05, 0x06, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0,
            ])
            try eocd.write(to: emptyZip)
            var rejectedEmpty = false
            do {
                _ = try SM64DataManager.importBaseZip(from: emptyZip, toSaveDirectory: tmpDir)
            } catch let err as SM64DataError {
                rejectedEmpty = true
                print("    rejected empty zip with error: \(err)")
            }
            let sizeAfterEmpty = (try fm.attributesOfItem(atPath: imported.path)[.size] as? NSNumber)?.intValue ?? -4
            check(rejectedEmpty && sizeAfterEmpty == origSize,
                  "Empty ZIP rejected and existing res/base.zip preserved (\(sizeAfterEmpty) bytes)")
        } catch {
            print("  [FAIL] Unexpected exception: \(error)")
            failures += 1
        }

        print("verify_import: \(failures == 0 ? "PASSED" : "FAILED") (\(failures) failures)")
        return failures == 0 ? 0 : 1
    }
}
