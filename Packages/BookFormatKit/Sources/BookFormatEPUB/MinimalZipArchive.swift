import BookFormatCore
import Compression
import Foundation

/// Minimal zero-dependency ZIP archive reader (STORE + raw DEFLATE via Apple `Compression`)
/// for EPUB and CBZ container inspection.
public struct MinimalZipArchive: Sendable {
    public struct Entry: Hashable, Sendable {
        public let path: String
        public let compressionMethod: UInt16
        public let compressedSize: Int
        public let uncompressedSize: Int
        public let localHeaderOffset: Int
    }

    private let data: Data
    public let entries: [Entry]
    private let entryMap: [String: Entry]

    public init(data: Data) throws {
        self.data = data
        guard data.count >= 22 else {
            throw BookFormatError.invalidArchive("文件过小，不是有效的 ZIP 容器")
        }

        let maxSearch = min(data.count, 65_557)
        let searchStart = data.count - maxSearch
        var eocdOffset: Int?
        var pos = data.count - 22
        while pos >= searchStart {
            if Self.readUInt32(data, at: pos) == 0x0605_4b50 {
                let commentLen = Int(Self.readUInt16(data, at: pos + 20))
                if pos + 22 + commentLen <= data.count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }

        guard let eocd = eocdOffset else {
            throw BookFormatError.invalidArchive("找不到 ZIP 中央目录结束记录")
        }

        let totalEntries = Int(Self.readUInt16(data, at: eocd + 10))
        let centralDirOffset = Int(Self.readUInt32(data, at: eocd + 16))
        guard centralDirOffset >= 0, centralDirOffset < data.count else {
            throw BookFormatError.invalidArchive("ZIP 中央目录偏移无效")
        }

        var parsed: [Entry] = []
        parsed.reserveCapacity(totalEntries)
        var map: [String: Entry] = [:]

        var cursor = centralDirOffset
        for _ in 0..<totalEntries {
            guard cursor + 46 <= data.count,
                  Self.readUInt32(data, at: cursor) == 0x0201_4b50 else {
                break
            }
            let method = Self.readUInt16(data, at: cursor + 10)
            let compressedSize = Int(Self.readUInt32(data, at: cursor + 20))
            let uncompressedSize = Int(Self.readUInt32(data, at: cursor + 24))
            let nameLen = Int(Self.readUInt16(data, at: cursor + 28))
            let extraLen = Int(Self.readUInt16(data, at: cursor + 30))
            let commentLen = Int(Self.readUInt16(data, at: cursor + 32))
            let localOffset = Int(Self.readUInt32(data, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= data.count else { break }

            let nameData = data.subdata(in: nameStart..<nameEnd)
            let path = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""

            let entry = Entry(
                path: path,
                compressionMethod: method,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localOffset
            )
            parsed.append(entry)
            map[path] = entry
            map[path.lowercased()] = entry

            cursor = nameEnd + extraLen + commentLen
        }

        self.entries = parsed
        self.entryMap = map
    }

    public func entry(named path: String) -> Entry? {
        let stripped = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalized = stripped.removingPercentEncoding ?? stripped
        return entryMap[normalized] ?? entryMap[normalized.lowercased()]
    }

    public func readData(for entry: Entry) throws -> Data {
        let offset = entry.localHeaderOffset
        guard offset >= 0,
              offset + 30 <= data.count,
              Self.readUInt32(data, at: offset) == 0x0403_4b50 else {
            throw BookFormatError.invalidArchive("损坏的 ZIP 条目：\(entry.path)")
        }

        let nameLen = Int(Self.readUInt16(data, at: offset + 26))
        let extraLen = Int(Self.readUInt16(data, at: offset + 28))
        let payloadStart = offset + 30 + nameLen + extraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count else {
            throw BookFormatError.invalidArchive("ZIP 条目长度越界：\(entry.path)")
        }

        let compressed = data.subdata(in: payloadStart..<payloadEnd)
        switch entry.compressionMethod {
        case 0:
            return compressed
        case 8:
            return try Self.inflateRawDeflate(compressed, expectedSize: entry.uncompressedSize, path: entry.path)
        default:
            throw BookFormatError.invalidArchive("不支持的 ZIP 压缩算法（method \(entry.compressionMethod)）")
        }
    }

    public func readData(named path: String) throws -> Data? {
        guard let e = entry(named: path) else { return nil }
        return try readData(for: e)
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int, path: String) throws -> Data {
        if compressed.isEmpty { return Data() }

        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let dummySrc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer {
            dummyDst.deallocate()
            dummySrc.deallocate()
        }

        var stream = compression_stream(
            dst_ptr: dummyDst,
            dst_size: 0,
            src_ptr: dummySrc,
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw BookFormatError.invalidArchive("解压失败：\(path)")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = max(65_536, min(expectedSize + 1024, 512_000))
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        if expectedSize > 0 { output.reserveCapacity(expectedSize) }

        try compressed.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            stream.src_ptr = base
            stream.src_size = compressed.count

            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    output.append(dstBuffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    break
                } else if status == COMPRESSION_STATUS_ERROR {
                    throw BookFormatError.invalidArchive("DEFLATE 流损坏：\(path)")
                } else if produced == 0 && stream.src_size == 0 {
                    break
                }
            }
        }
        return output
    }

    /// Builds a valid uncompressed (STORE) ZIP archive in memory (useful for unit tests & packaging).
    public static func buildStoreArchive(entries: [(path: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDir = Data()

        for item in entries {
            let pathData = Data(item.path.utf8)
            let localOffset = UInt32(archive.count)
            let crc = crc32(item.data)
            let size = UInt32(item.data.count)

            appendUInt32(&archive, 0x0403_4b50)
            appendUInt16(&archive, 20)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt32(&archive, crc)
            appendUInt32(&archive, size)
            appendUInt32(&archive, size)
            appendUInt16(&archive, UInt16(pathData.count))
            appendUInt16(&archive, 0)
            archive.append(pathData)
            archive.append(item.data)

            appendUInt32(&centralDir, 0x0201_4b50)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, crc)
            appendUInt32(&centralDir, size)
            appendUInt32(&centralDir, size)
            appendUInt16(&centralDir, UInt16(pathData.count))
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, 0)
            appendUInt32(&centralDir, localOffset)
            centralDir.append(pathData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDir.count)
        archive.append(centralDir)

        appendUInt32(&archive, 0x0605_4b50)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt32(&archive, cdSize)
        appendUInt32(&archive, cdOffset)
        appendUInt16(&archive, 0)

        return archive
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

    private static func appendUInt16(_ data: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ data: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc
    }
}
