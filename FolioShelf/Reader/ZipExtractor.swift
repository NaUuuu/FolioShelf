import Foundation
import zlib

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

/// Pure Swift + native libz ZIP archive extractor.
/// Handles all real-world EPUB & CBZ quirks:
/// - Central Directory & ZIP64 records (immune to streaming bit-3 data descriptors)
/// - 0-byte deflated entries (common in Calibre / Sigil / Pandoc EPUBs)
/// - Streaming raw DEFLATE + automatic zlib/gzip fallback via libz
/// - UTF-8, GB18030 (Chinese), Shift-JIS (Japanese), and CP437/Latin-1 entry names
/// - Graceful skipping of macOS resource forks (__MACOSX/) and broken non-content junk
enum ZipExtractor {
    private static let eocdSignature: UInt32 = 0x06054b50
    private static let zip64LocatorSignature: UInt32 = 0x07064b50
    private static let zip64EOCDSignature: UInt32 = 0x06064b50
    private static let cdSignature: UInt32 = 0x02014b50
    private static let lfhSignature: UInt32 = 0x04034b50

    static func extract(archiveURL: URL, to destinationDir: URL) throws {
        let data = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
        let count = data.count
        guard count >= 22 else { throw ZipExtractorError.invalidArchive }

        // 1. Locate End of Central Directory (EOCD), scanning backwards up to 65557 bytes
        let minOffset = max(0, count - 65557)
        var eocdOffset: Int? = nil
        var pos = count - 22
        while pos >= minOffset {
            if readUInt32(data, at: pos) == eocdSignature {
                let commentLen = Int(readUInt16(data, at: pos + 20))
                if pos + 22 + commentLen <= count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocd = eocdOffset else { throw ZipExtractorError.invalidArchive }

        var totalEntries = UInt64(readUInt16(data, at: eocd + 10))
        var cdSize = UInt64(readUInt32(data, at: eocd + 12))
        var cdOffset = UInt64(readUInt32(data, at: eocd + 16))

        // 1b. Check for ZIP64 End of Central Directory Locator right before EOCD
        if eocd >= 20, readUInt32(data, at: eocd - 20) == zip64LocatorSignature {
            let zip64EOCDOffset = Int(readUInt64(data, at: eocd - 12))
            if zip64EOCDOffset >= 0,
               zip64EOCDOffset + 56 <= count,
               readUInt32(data, at: zip64EOCDOffset) == zip64EOCDSignature {
                if totalEntries == 0xFFFF {
                    totalEntries = readUInt64(data, at: zip64EOCDOffset + 32)
                }
                if cdSize == 0xFFFFFFFF {
                    cdSize = readUInt64(data, at: zip64EOCDOffset + 40)
                }
                if cdOffset == 0xFFFFFFFF {
                    cdOffset = readUInt64(data, at: zip64EOCDOffset + 48)
                }
            }
        }

        let cdOffsetInt = Int(cdOffset)
        let cdEnd = min(count, cdOffsetInt + Int(cdSize))
        guard cdOffsetInt >= 0, cdOffsetInt < count else {
            throw ZipExtractorError.invalidArchive
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let standardizedDest = destinationDir.standardizedFileURL.path

        // 2. Walk Central Directory entries
        var cursor = cdOffsetInt
        var extractedFilesCount = 0

        while cursor + 46 <= cdEnd, readUInt32(data, at: cursor) == cdSignature {
            let flags = readUInt16(data, at: cursor + 8)
            let compressionMethod = readUInt16(data, at: cursor + 10)
            var compressedSize = UInt64(readUInt32(data, at: cursor + 20))
            var uncompressedSize = UInt64(readUInt32(data, at: cursor + 24))
            let fileNameLen = Int(readUInt16(data, at: cursor + 28))
            let extraLen = Int(readUInt16(data, at: cursor + 30))
            let commentLen = Int(readUInt16(data, at: cursor + 32))
            var localHeaderOffset = UInt64(readUInt32(data, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + fileNameLen
            let extraEnd = nameEnd + extraLen
            guard extraEnd <= cdEnd else { break }

            // Parse ZIP64 Extra Field (Header ID 0x0001) if any field is 0xFFFFFFFF
            if extraLen >= 4 && (uncompressedSize == 0xFFFFFFFF || compressedSize == 0xFFFFFFFF || localHeaderOffset == 0xFFFFFFFF) {
                parseZip64Extra(
                    data: data,
                    start: nameEnd,
                    end: extraEnd,
                    uncompressedSize: &uncompressedSize,
                    compressedSize: &compressedSize,
                    localHeaderOffset: &localHeaderOffset
                )
            }

            let nameData = data.subdata(in: nameStart..<nameEnd)
            let isUTF8Flag = (flags & 0x0800) != 0
            let rawName = decodeEntryName(nameData, preferUTF8: isUTF8Flag)

            cursor = extraEnd + commentLen

            // Normalize path separators, skip directories, OS junk, and path traversal
            var normalizedName = rawName.replacingOccurrences(of: "\\", with: "/")
            while normalizedName.hasPrefix("/") {
                normalizedName.removeFirst()
            }
            if normalizedName.isEmpty
                || normalizedName.hasSuffix("/")
                || normalizedName.contains("..")
                || normalizedName.hasPrefix("__MACOSX/")
                || normalizedName.hasSuffix("/.DS_Store")
                || normalizedName == ".DS_Store" {
                continue
            }

            let outURL = destinationDir.appendingPathComponent(normalizedName).standardizedFileURL
            guard outURL.path.hasPrefix(standardizedDest) else { continue }

            // Read local file header to find exact payload offset
            let lfhOff = Int(localHeaderOffset)
            guard lfhOff >= 0,
                  lfhOff + 30 <= count,
                  readUInt32(data, at: lfhOff) == lfhSignature else { continue }
            let lfhNameLen = Int(readUInt16(data, at: lfhOff + 26))
            let lfhExtraLen = Int(readUInt16(data, at: lfhOff + 28))
            let payloadStart = lfhOff + 30 + lfhNameLen + lfhExtraLen
            let compLen = Int(compressedSize)
            let payloadEnd = payloadStart + compLen
            guard payloadStart >= 0, payloadEnd >= payloadStart, payloadEnd <= count else { continue }

            let outData: Data
            if uncompressedSize == 0 && (compressionMethod == 0 || compLen <= 2) {
                // Valid 0-byte stored or 0-byte raw-DEFLATE entry (e.g. 0x03 0x00)
                outData = Data()
            } else if compressionMethod == 0 {
                outData = data.subdata(in: payloadStart..<payloadEnd)
            } else if compressionMethod == 8 {
                let compressed = data.subdata(in: payloadStart..<payloadEnd)
                do {
                    outData = try inflateWithZlib(compressed, expectedSize: Int(uncompressedSize))
                } catch {
                    // Only abort if this looks like essential book content; skip broken non-essential junk
                    let lower = normalizedName.lowercased()
                    let isCritical = lower.hasSuffix(".opf") || lower.hasSuffix(".xhtml") || lower.hasSuffix(".html") || lower.hasSuffix(".htm") || lower.hasSuffix(".xml")
                    if isCritical {
                        throw error
                    }
                    continue
                }
            } else {
                continue
            }

            let parentDir = outURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            try outData.write(to: outURL, options: .atomic)
            extractedFilesCount += 1
        }

        if extractedFilesCount == 0 {
            throw ZipExtractorError.invalidArchive
        }
    }

    // MARK: - Streaming libz Inflate (Raw DEFLATE + zlib/gzip Auto-Fallback)

    private static func inflateWithZlib(_ compressed: Data, expectedSize: Int) throws -> Data {
        if compressed.isEmpty { return Data() }

        // 1. Standard ZIP raw DEFLATE (-MAX_WBITS = -15)
        if let decoded = runZlibInflate(compressed, windowBits: -MAX_WBITS, expectedSize: expectedSize) {
            return decoded
        }
        // 2. Fallback: zlib-wrapped DEFLATE (MAX_WBITS = 15) for non-compliant generators
        if let decoded = runZlibInflate(compressed, windowBits: MAX_WBITS, expectedSize: expectedSize) {
            return decoded
        }
        // 3. Fallback: auto-detect zlib/gzip header (MAX_WBITS + 32)
        if let decoded = runZlibInflate(compressed, windowBits: MAX_WBITS + 32, expectedSize: expectedSize) {
            return decoded
        }
        throw ZipExtractorError.decompressionFailed
    }

    private static func runZlibInflate(_ compressed: Data, windowBits: Int32, expectedSize: Int) -> Data? {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data()
        if expectedSize > 0 && expectedSize < 64 * 1024 * 1024 {
            output.reserveCapacity(expectedSize)
        }

        let chunkSize = 65536
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var status: Int32 = Z_OK

        compressed.withUnsafeBytes { srcRaw in
            guard let srcBase = srcRaw.bindMemory(to: Bytef.self).baseAddress else {
                status = Z_DATA_ERROR
                return
            }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: srcBase)
            stream.avail_in = uInt(compressed.count)

            while status == Z_OK {
                let prevTotalOut = stream.total_out
                status = buffer.withUnsafeMutableBytes { dstRaw -> Int32 in
                    guard let dstBase = dstRaw.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_BUF_ERROR
                    }
                    stream.next_out = dstBase
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let produced = Int(stream.total_out - prevTotalOut)
                if produced > 0 {
                    output.append(buffer, count: produced)
                }

                if status == Z_STREAM_END {
                    break
                }
                if status == Z_BUF_ERROR && stream.avail_in == 0 {
                    // Some quirky EPUB tools omit final flush bits; accept if we already got expected bytes
                    if expectedSize == 0 || output.count == expectedSize {
                        status = Z_STREAM_END
                    }
                    break
                }
            }
        }

        if status == Z_STREAM_END {
            return output
        }
        return nil
    }

    // MARK: - ZIP64 & Filename Decoding Helpers

    private static func parseZip64Extra(
        data: Data,
        start: Int,
        end: Int,
        uncompressedSize: inout UInt64,
        compressedSize: inout UInt64,
        localHeaderOffset: inout UInt64
    ) {
        var pos = start
        while pos + 4 <= end {
            let headerId = readUInt16(data, at: pos)
            let fieldSize = Int(readUInt16(data, at: pos + 2))
            let fieldStart = pos + 4
            let fieldEnd = fieldStart + fieldSize
            guard fieldEnd <= end else { break }

            if headerId == 0x0001 {
                var f = fieldStart
                if uncompressedSize == 0xFFFFFFFF && f + 8 <= fieldEnd {
                    uncompressedSize = readUInt64(data, at: f)
                    f += 8
                }
                if compressedSize == 0xFFFFFFFF && f + 8 <= fieldEnd {
                    compressedSize = readUInt64(data, at: f)
                    f += 8
                }
                if localHeaderOffset == 0xFFFFFFFF && f + 8 <= fieldEnd {
                    localHeaderOffset = readUInt64(data, at: f)
                }
                return
            }
            pos = fieldEnd
        }
    }

    private static func decodeEntryName(_ data: Data, preferUTF8: Bool) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if !preferUTF8 {
            let gb18030 = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
            if let zh = String(data: data, encoding: gb18030) {
                return zh
            }
            if let sjis = String(data: data, encoding: .shiftJIS) {
                return sjis
            }
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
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

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32(data, at: offset))
        let hi = UInt64(readUInt32(data, at: offset + 4))
        return lo | (hi << 32)
    }
}
