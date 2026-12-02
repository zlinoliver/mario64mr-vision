import Compression
import Foundation

/// Minimal read-only ZIP archive reader backed by Apple's `Compression` framework (macOS + visionOS).
public final class ZipArchiveReader: @unchecked Sendable {
    private struct Entry {
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let data: Data
    private let entries: [String: Entry]

    public init?(url: URL) {
        guard let fileData = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }
        self.data = fileData

        // Locate End of Central Directory record (0x06054b50)
        let minEOCD = 22
        guard fileData.count >= minEOCD else { return nil }
        let searchStart = max(0, fileData.count - 65557)
        var eocdOffset = -1
        for i in stride(from: fileData.count - minEOCD, through: searchStart, by: -1) {
            if fileData[i] == 0x50 && fileData[i + 1] == 0x4B && fileData[i + 2] == 0x05 && fileData[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
        }
        guard eocdOffset >= 0 else { return nil }

        func readU16(_ off: Int) -> UInt16 {
            UInt16(fileData[off]) | (UInt16(fileData[off + 1]) << 8)
        }
        func readU32(_ off: Int) -> UInt32 {
            UInt32(fileData[off])
                | (UInt32(fileData[off + 1]) << 8)
                | (UInt32(fileData[off + 2]) << 16)
                | (UInt32(fileData[off + 3]) << 24)
        }

        let cdCount = Int(readU16(eocdOffset + 10))
        var offset = Int(readU32(eocdOffset + 16))
        var map: [String: Entry] = [:]
        map.reserveCapacity(cdCount)

        for _ in 0..<cdCount {
            guard offset + 46 <= fileData.count, readU32(offset) == 0x02014B50 else { break }
            let method = readU16(offset + 10)
            let compSize = Int(readU32(offset + 20))
            let uncompSize = Int(readU32(offset + 24))
            let nameLen = Int(readU16(offset + 28))
            let extraLen = Int(readU16(offset + 30))
            let commentLen = Int(readU16(offset + 32))
            let localOff = Int(readU32(offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLen <= fileData.count else { break }
            if let name = String(data: fileData[nameStart..<(nameStart + nameLen)], encoding: .utf8) {
                map[name] = Entry(
                    compressionMethod: method,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localOff
                )
            }
            offset = nameStart + nameLen + extraLen + commentLen
        }
        self.entries = map
    }

    public var entryCount: Int { entries.count }

    public func contains(_ name: String) -> Bool {
        entries[name] != nil
    }

    public func readEntry(_ name: String) -> Data? {
        guard let entry = entries[name] else { return nil }
        let lh = entry.localHeaderOffset
        guard lh + 30 <= data.count else { return nil }
        let nameLen = Int(UInt16(data[lh + 26]) | (UInt16(data[lh + 27]) << 8))
        let extraLen = Int(UInt16(data[lh + 28]) | (UInt16(data[lh + 29]) << 8))
        let payloadStart = lh + 30 + nameLen + extraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadEnd <= data.count else { return nil }

        let compressed = data[payloadStart..<payloadEnd]
        if entry.compressionMethod == 0 {
            return Data(compressed)
        } else if entry.compressionMethod == 8 {
            // Raw DEFLATE (COMPRESSION_ZLIB in Apple's Compression framework decodes raw deflate!)
            var out = Data(count: entry.uncompressedSize)
            let decodedSize = out.withUnsafeMutableBytes { dstRaw in
                compressed.withUnsafeBytes { srcRaw in
                    guard let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress,
                          let src = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return 0
                    }
                    return compression_decode_buffer(
                        dst, entry.uncompressedSize,
                        src, entry.compressedSize,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            guard decodedSize == entry.uncompressedSize else { return nil }
            return out
        }
        return nil
    }
}
