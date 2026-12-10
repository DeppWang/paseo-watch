import Foundation

public enum ProtectedRecords {
    public static let maxChunkData = 65_513
    private static let overhead = 24

    public enum Kind: UInt8, Sendable {
        case text = 0
        case binary = 1
    }

    public enum RecordError: Error, Equatable {
        case invalidLength, invalidHeader
    }

    public static func encode(_ data: Data, kind: Kind, sender: inout NoiseCipherState) throws -> Data {
        guard let length = UInt32(exactly: data.count) else { throw RecordError.invalidLength }
        let layout = recordLayout(for: length)
        guard Int(exactly: layout.wireLength) != nil,
              let count = Int(exactly: layout.chunks) else { throw RecordError.invalidLength }
        var wire = Data()
        var next = sender
        for index in 0..<count {
            let start = index * maxChunkData
            let size = min(maxChunkData, data.count - start)
            var plain = Data([kind.rawValue, flags(index, count)])
            var bigEndian = length.bigEndian
            withUnsafeBytes(of: &bigEndian) { plain.append(contentsOf: $0) }
            plain.append(contentsOf: data.dropFirst(start).prefix(size))
            let ciphertext = try next.encrypt(plain)
            wire.append(UInt8(ciphertext.count >> 8))
            wire.append(UInt8(truncatingIfNeeded: ciphertext.count))
            wire.append(ciphertext)
        }
        sender = next
        return wire
    }

    public static func decode(
        _ record: Data, receiver: inout NoiseCipherState
    ) throws -> (kind: Kind, data: Data) {
        guard record.count >= overhead else { throw RecordError.invalidLength }
        var offset = record.startIndex
        var next = receiver

        func readChunk() throws -> Data {
            guard record.endIndex - offset >= 2 else { throw RecordError.invalidLength }
            let length = Int(record[offset]) << 8 | Int(record[offset + 1])
            offset += 2
            guard length >= overhead - 2, record.endIndex - offset >= length else {
                throw RecordError.invalidLength
            }
            let ciphertext = Data(record[offset..<(offset + length)])
            offset += length
            return try next.decrypt(ciphertext)
        }

        let first = try readChunk()
        guard let kind = Kind(rawValue: first[0]) else { throw RecordError.invalidHeader }
        let totalLength = first[2..<6].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let layout = recordLayout(for: totalLength)
        // Check the claimed length before converting to Int or allocating the frame.
        guard layout.wireLength == UInt64(record.count),
              let length = Int(exactly: totalLength),
              let count = Int(exactly: layout.chunks) else { throw RecordError.invalidLength }
        var data = Data()
        for index in 0..<count {
            let plain = index == 0 ? first : try readChunk()
            guard plain.prefix(1) == first.prefix(1),
                  plain[1] == flags(index, count),
                  plain[2..<6] == first[2..<6] else { throw RecordError.invalidHeader }
            let expected = min(maxChunkData, length - index * maxChunkData)
            guard plain.count - 6 == expected else { throw RecordError.invalidLength }
            data.append(contentsOf: plain.dropFirst(6))
        }
        guard offset == record.endIndex else { throw RecordError.invalidLength }
        receiver = next
        return (kind, data)
    }

    static func recordLayout(for totalLength: UInt32) -> (chunks: UInt64, wireLength: UInt64) {
        let length = UInt64(totalLength)
        let chunkSize = UInt64(maxChunkData)
        let chunks = max(1, (length + chunkSize - 1) / chunkSize)
        return (chunks, length + chunks * UInt64(overhead))
    }

    private static func flags(_ index: Int, _ count: Int) -> UInt8 {
        (index == 0 ? 1 : 0) | (index == count - 1 ? 2 : 0)
    }
}
