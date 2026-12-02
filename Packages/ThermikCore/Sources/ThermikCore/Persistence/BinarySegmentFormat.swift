import Foundation

public enum BinarySegmentDiagnostic: String, Equatable, Hashable, Sendable {
    case incompleteSegment
    case unreadableSegment
    case invalidRecord
}

public typealias BinarySegmentDiagnostics = @Sendable (BinarySegmentDiagnostic) -> Void

public struct BinarySegmentRecord: Equatable, Sendable {
    public let timestamp: Date
    public let kind: UInt32
    public let payload: Data

    public init(timestamp: Date, kind: UInt32, payload: Data) {
        self.timestamp = timestamp
        self.kind = kind
        self.payload = payload
    }
}

public struct SegmentPolicy: Sendable {
    public let storeKind: UInt32
    public let formatVersion: UInt16
    public let maxBytes: Int
    public let targetSegmentBytes: Int
    public let maxAge: TimeInterval?

    public init(storeKind: UInt32, formatVersion: UInt16, maxBytes: Int, targetSegmentBytes: Int, maxAge: TimeInterval?) {
        self.storeKind = storeKind
        self.formatVersion = formatVersion
        self.maxBytes = maxBytes
        self.targetSegmentBytes = targetSegmentBytes
        self.maxAge = maxAge
    }
}

struct SegmentHeader: Sendable {
    let createdAt: Date
}

struct DecodedSegment {
    let records: [BinarySegmentRecord]
    let isComplete: Bool

    var timeRange: ClosedRange<Date>? { BinarySegmentFormat.timeRange(records) }
}

enum BinarySegmentFormatError: Error {
    case invalidMagic
    case unknownStore
    case unknownVersion
    case invalidPayloadLength
    case checksumMismatch
    case nonFiniteTimestamp
}

enum BinarySegmentFormat {
    static let headerSize = 18
    private static let magic: UInt32 = 0x4b534854

    static func header(policy: SegmentPolicy, createdAt: Date) throws -> Data {
        guard createdAt.timeIntervalSince1970.isFinite else { throw BinarySegmentFormatError.nonFiniteTimestamp }
        var writer = BinaryDataWriter()
        writer.append(magic)
        writer.append(policy.formatVersion)
        writer.append(policy.storeKind)
        writer.append(createdAt.timeIntervalSince1970)
        return writer.data
    }

    static func encode(_ records: [BinarySegmentRecord]) throws -> Data {
        var writer = BinaryDataWriter()
        for record in records { writer.append(try encode(record)) }
        return writer.data
    }

    static func decodeHeader(_ data: Data, policy: SegmentPolicy) throws -> SegmentHeader {
        var reader = BinaryDataReader(data: data)
        return try decodeHeader(&reader, policy: policy)
    }

    static func decode(_ data: Data, policy: SegmentPolicy) throws -> DecodedSegment {
        var reader = BinaryDataReader(data: data)
        _ = try decodeHeader(&reader, policy: policy)
        let decoded = decodeRecords(&reader)
        return DecodedSegment(records: decoded.records, isComplete: decoded.isComplete)
    }

    static func timeRange(_ records: [BinarySegmentRecord]) -> ClosedRange<Date>? {
        guard let first = records.first else { return nil }
        guard records.allSatisfy({ $0.timestamp.timeIntervalSince1970.isFinite }) else { return nil }
        return records.dropFirst().reduce(first.timestamp...first.timestamp) { range, record in
            min(range.lowerBound, record.timestamp)...max(range.upperBound, record.timestamp)
        }
    }

    private static func encode(_ record: BinarySegmentRecord) throws -> Data {
        let payloadLength = try validatedPayloadLength(for: record)
        var writer = BinaryDataWriter()
        writer.append(record.timestamp.timeIntervalSince1970)
        writer.append(record.kind)
        writer.append(payloadLength)
        writer.append(record.payload)
        writer.append(BinaryCRC32.checksum(writer.data))
        return writer.data
    }

    private static func validatedPayloadLength(for record: BinarySegmentRecord) throws -> UInt32 {
        guard record.timestamp.timeIntervalSince1970.isFinite else { throw BinarySegmentFormatError.nonFiniteTimestamp }
        guard let length = UInt32(exactly: record.payload.count) else { throw BinarySegmentFormatError.invalidPayloadLength }
        return length
    }

    private static func decodeHeader(_ reader: inout BinaryDataReader,
                                     policy: SegmentPolicy) throws -> SegmentHeader {
        guard try reader.readUInt32() == magic else { throw BinarySegmentFormatError.invalidMagic }
        let version = try reader.readUInt16()
        let storeKind = try reader.readUInt32()
        let createdAt = try reader.readDate()
        guard createdAt.timeIntervalSince1970.isFinite else { throw BinarySegmentFormatError.nonFiniteTimestamp }
        guard storeKind == policy.storeKind else { throw BinarySegmentFormatError.unknownStore }
        guard version == policy.formatVersion else { throw BinarySegmentFormatError.unknownVersion }
        return SegmentHeader(createdAt: createdAt)
    }

    private static func decodeRecords(_ reader: inout BinaryDataReader) -> (records: [BinarySegmentRecord], isComplete: Bool) {
        var records: [BinarySegmentRecord] = []
        while reader.remaining > 0 {
            guard let record = try? decodeRecord(&reader) else { return (records, false) }
            records.append(record)
        }
        return (records, true)
    }

    private static func decodeRecord(_ reader: inout BinaryDataReader) throws -> BinarySegmentRecord {
        let start = reader.offset
        let timestamp = try reader.readDate()
        guard timestamp.timeIntervalSince1970.isFinite else { throw BinarySegmentFormatError.nonFiniteTimestamp }
        let kind = try reader.readUInt32()
        let payload = try readPayload(&reader)
        let checksum = BinaryCRC32.checksum(reader.slice(from: start, to: reader.offset))
        guard try reader.readUInt32() == checksum else { throw BinarySegmentFormatError.checksumMismatch }
        return BinarySegmentRecord(timestamp: timestamp, kind: kind, payload: payload)
    }

    private static func readPayload(_ reader: inout BinaryDataReader) throws -> Data {
        let rawLength = try reader.readUInt32()
        guard let length = Int(exactly: rawLength), length <= reader.remaining - MemoryLayout<UInt32>.size else {
            throw BinarySegmentFormatError.invalidPayloadLength
        }
        return try reader.readData(count: length)
    }
}
