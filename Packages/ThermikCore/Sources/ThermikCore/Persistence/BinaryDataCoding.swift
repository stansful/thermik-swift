import Foundation

enum BinaryDataCodingError: Error {
    case invalidLength
}

struct BinaryDataWriter {
    private(set) var data = Data()

    mutating func append(_ value: UInt16) { appendInteger(value) }
    mutating func append(_ value: UInt32) { appendInteger(value) }
    mutating func append(_ value: UInt64) { appendInteger(value) }
    mutating func append(_ value: Double) { appendInteger(value.bitPattern) }
    mutating func append(_ value: Data) { data.append(value) }

    private mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}

struct BinaryDataReader {
    let data: Data
    private(set) var offset = 0

    var remaining: Int { data.count - offset }

    mutating func readUInt16() throws -> UInt16 { try readInteger() }
    mutating func readUInt32() throws -> UInt32 { try readInteger() }
    mutating func readUInt64() throws -> UInt64 { try readInteger() }
    mutating func readDouble() throws -> Double { Double(bitPattern: try readUInt64()) }
    mutating func readDate() throws -> Date { Date(timeIntervalSince1970: try readDouble()) }

    mutating func readData(count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw BinaryDataCodingError.invalidLength }
        let start = data.index(data.startIndex, offsetBy: offset)
        let end = data.index(start, offsetBy: count)
        offset += count
        return Data(data[start..<end])
    }

    func slice(from start: Int, to end: Int) -> Data {
        let lower = data.index(data.startIndex, offsetBy: start)
        let upper = data.index(data.startIndex, offsetBy: end)
        return Data(data[lower..<upper])
    }

    private mutating func readInteger<T: FixedWidthInteger>() throws -> T {
        let bytes = try readData(count: MemoryLayout<T>.size)
        return bytes.enumerated().reduce(T.zero) { $0 | (T($1.element) << ($1.offset * 8)) }
    }
}

enum BinaryCRC32 {
    private static let table = (0..<256).map { BinaryCRC32.entry(for: UInt32($0)) }

    static func checksum(_ data: Data) -> UInt32 {
        let value = data.reduce(UInt32.max) { ($0 >> 8) ^ table[Int(($0 ^ UInt32($1)) & 0xff)] }
        return value ^ UInt32.max
    }

    private static func entry(for value: UInt32) -> UInt32 {
        (0..<8).reduce(value) { value, _ in
            (value & 1) == 1 ? (value >> 1) ^ 0xedb88320 : value >> 1
        }
    }
}
