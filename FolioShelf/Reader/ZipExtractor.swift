import Compression
import Foundation

enum ZipExtractorError: LocalizedError {
    case invalidArchive
    case unsupportedCompression(UInt16)
    case decompressionFailed

    var errorDescription: String? {
        switch self {
        case .invalidArchive: return "电子书压缩包格式无效或已损坏"
        case .unsupportedCompression(let m): return "不支持的压缩方式 (\(m))"
        case .decompressionFailed: return "电子书内容解压失败"
        }
    }
}

/// Pure Swift, zero-dependency ZIP archive extractor using Apple's built-in Compression framework.
/// Reliably handles EPUB and CBZ archives created by Calibre, Sigil, InDesign, and standard tools.
enum ZipExtractor {
    private static let eocdSignature: UInt32 = 0x06054b50
    private static let cdSignature: UInt32 = 0x02014b50
    private static let lfhSignature: UInt32 = 0x04034b50

    static func extract(archiveURL: URL, to destinationDir: URL) throws {
        let data = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
        let count = data.count
        guard count >= 22 else { throw ZipExtractorError.invalidArchive }

        // 1. Locate End of Central Directory (EOCD) scanning backwards up to 65557 bytes
        let minOffset = max(0, count - 65557)
        var eocdOffset: Int? = nil
        var pos = count - 22
        while pos >= minOffset {
            if readUInt32(data, at: pos) == eocdSignature {
                eocdOffset = pos
                break
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else { throw ZipExtractorError.invalidArchive }

        let totalEntries = Int(readUInt16(data, at: eocd + 10))
        let cdSize = Int(readUInt32(data, at: eocd + 12))
        let cdOffset = Int(readUInt32(data, at: eocd + 16))
        guard cdOffset >= 0, cdOffset + cdSize <= count else {
            throw ZipExtractorError.invalidArchive
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let standardizedDest = destinationDir.standardizedFileURL.path

        // 2. Walk Central Directory entries (immune to streaming data-descriptor local headers)
        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize

        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdEnd, readUInt32(data, at: cursor) == cdSignature else { break }

            let compressionMethod = readUInt16(data, at: cursor + 10)
            let compressedSize = Int(readUInt32(data, at: cursor + 20))
            let uncompressedSize = Int(readUInt32(data, at: cursor + 24))
            let fileNameLen = Int(readUInt16(data, at: cursor + 28))
            let extraLen = Int(readUInt16(data, at: cursor + 30))
            let commentLen = Int(readUInt16(data, at: cursor + 32))
            let localHeaderOffset = Int(readUInt32(data, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + fileNameLen
            guard nameEnd <= cdEnd else { break }

            let nameData = data.subdata(in: nameStart..<nameEnd)
            let rawName = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""

            cursor = nameEnd + extraLen + commentLen

            // Normalize path separators & prevent path traversal
            let normalizedName = rawName.replacingOccurrences(of: "\\", with: "/")
            if normalizedName.isEmpty || normalizedName.hasSuffix("/") || normalizedName.contains("..") {
                continue
            }

            let outURL = destinationDir.appendingPathComponent(normalizedName).standardizedFileURL
            guard outURL.path.hasPrefix(standardizedDest) else { continue }

            // Read local file header to find exact payload offset
            guard localHeaderOffset + 30 <= count,
                  readUInt32(data, at: localHeaderOffset) == lfhSignature else { continue }
            let lfhNameLen = Int(readUInt16(data, at: localHeaderOffset + 26))
            let lfhExtraLen = Int(readUInt16(data, at: localHeaderOffset + 28))
            let payloadStart = localHeaderOffset + 30 + lfhNameLen + lfhExtraLen
            let payloadEnd = payloadStart + compressedSize
            guard payloadStart >= 0, payloadEnd <= count else { continue }

            let outData: Data
            if compressionMethod == 0 {
                outData = data.subdata(in: payloadStart..<payloadEnd)
            } else if compressionMethod == 8 {
                let compressed = data.subdata(in: payloadStart..<payloadEnd)
                outData = try inflateRawDeflate(compressed, expectedSize: uncompressedSize)
            } else {
                continue
            }

            let parentDir = outURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            try outData.write(to: outURL, options: .atomic)
        }
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        if compressed.isEmpty { return Data() }
        // Grow buffer if expectedSize is 0 or underestimated
        var dstCapacity = max(expectedSize + 64, max(compressed.count * 4, 4096))

        for _ in 0..<4 {
            var output = Data(count: dstCapacity)
            let decodedSize = output.withUnsafeMutableBytes { dstPtr -> Int in
                compressed.withUnsafeBytes { srcPtr -> Int in
                    guard let dst = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                          let src = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dst, dstCapacity,
                        src, compressed.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if decodedSize > 0 && decodedSize < dstCapacity {
                output.count = decodedSize
                return output
            }
            if decodedSize == expectedSize && expectedSize > 0 {
                output.count = decodedSize
                return output
            }
            dstCapacity *= 4
            if dstCapacity > 128 * 1024 * 1024 { break }
        }
        throw ZipExtractorError.decompressionFailed
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
