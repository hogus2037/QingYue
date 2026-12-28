import Foundation
import Compression

enum BodyCompression {
    private static let rawFlag: UInt8 = 0x00
    private static let lzfseFlag: UInt8 = 0x01

    static func compress(_ text: String) -> Data {
        let input = Data(text.utf8)
        guard input.count >= 128 else {
            var out = Data([rawFlag])
            out.append(input)
            return out
        }

        let dstCapacity = input.count + 64
        var dstBuffer = [UInt8](repeating: 0, count: dstCapacity)
        let compressedSize: Int = input.withUnsafeBytes { srcPtr in
            guard let base = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return 0
            }
            return compression_encode_buffer(
                &dstBuffer,
                dstCapacity,
                base,
                input.count,
                nil,
                COMPRESSION_LZFSE
            )
        }

        guard compressedSize > 0, compressedSize + 5 < input.count else {
            var out = Data([rawFlag])
            out.append(input)
            return out
        }

        var out = Data(capacity: 5 + compressedSize)
        out.append(lzfseFlag)
        var lengthLE = UInt32(input.count).littleEndian
        withUnsafeBytes(of: &lengthLE) { out.append(contentsOf: $0) }
        out.append(contentsOf: dstBuffer.prefix(compressedSize))
        return out
    }

    static func decompress(_ data: Data) -> String? {
        guard let flag = data.first else { return "" }
        if flag == rawFlag {
            return String(data: data.dropFirst(), encoding: .utf8)
        }
        guard flag == lzfseFlag, data.count > 5 else { return nil }

        let lengthData = data[data.startIndex.advanced(by: 1)..<data.startIndex.advanced(by: 5)]
        var lengthLE: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &lengthLE) { lengthData.copyBytes(to: $0) }
        let expectedSize = Int(UInt32(littleEndian: lengthLE))
        guard expectedSize > 0 else { return "" }

        let payload = data.dropFirst(5)
        var dstBuffer = [UInt8](repeating: 0, count: expectedSize)
        let decodedSize: Int = payload.withUnsafeBytes { srcPtr in
            guard let base = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return 0
            }
            return compression_decode_buffer(
                &dstBuffer,
                expectedSize,
                base,
                payload.count,
                nil,
                COMPRESSION_LZFSE
            )
        }
        guard decodedSize > 0 else { return nil }
        return String(bytes: dstBuffer.prefix(decodedSize), encoding: .utf8)
    }
}
