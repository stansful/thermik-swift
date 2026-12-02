import Foundation

enum TemperatureHistoryCodec {
    private struct Definition {
        let series: SeriesID
        let start: Date
    }

    private static let definitionKind: UInt32 = 1
    private static let bucketKind: UInt32 = 2
    private static let payloadVersion: UInt16 = 1

    static func encode(_ buckets: [TemperatureBucket]) throws -> [BinarySegmentRecord] {
        try buckets.forEach(validate)
        let groups = Dictionary(grouping: buckets, by: \.start)
        return try groups.keys.sorted().flatMap { try encodeGroup(groups[$0] ?? [], at: $0) }
    }

    static func decode(_ records: [BinarySegmentRecord]) -> [TemperatureBucket] {
        var series: [UInt32: Definition] = [:]
        var buckets: [TemperatureBucket] = []
        for record in records { decode(record, series: &series, buckets: &buckets) }
        return buckets
    }

    private static func encodeGroup(_ buckets: [TemperatureBucket], at start: Date) throws -> [BinarySegmentRecord] {
        let table = try seriesTable(for: buckets)
        let ordered = buckets.sorted { $0.series.exportKey < $1.series.exportKey }
        var records = try table.keys.sorted { $0.exportKey < $1.exportKey }.map {
            try encodeDefinition($0, table: table, at: start)
        }
        records += try ordered.map { try encodeBucket($0, table: table) }
        return records
    }

    private static func seriesTable(for buckets: [TemperatureBucket]) throws -> [SeriesID: UInt32] {
        let series = Set(buckets.map(\.series)).sorted { $0.exportKey < $1.exportKey }
        let pairs = try series.enumerated().map { offset, series -> (SeriesID, UInt32) in
            guard let id = UInt32(exactly: offset) else { throw TemperatureHistoryError.tooManySeries }
            return (series, id)
        }
        return Dictionary(uniqueKeysWithValues: pairs)
    }

    private static func encodeDefinition(_ series: SeriesID, table: [SeriesID: UInt32],
                                         at start: Date) throws -> BinarySegmentRecord {
        guard let id = table[series] else { throw TemperatureHistoryError.unsupportedSeries }
        let key = Data(series.exportKey.utf8)
        guard let length = UInt32(exactly: key.count) else { throw TemperatureHistoryError.stringTooLong }
        var writer = BinaryDataWriter()
        writer.append(payloadVersion); writer.append(id); writer.append(length); writer.append(key)
        return BinarySegmentRecord(timestamp: start, kind: definitionKind, payload: writer.data)
    }

    private static func encodeBucket(_ bucket: TemperatureBucket,
                                     table: [SeriesID: UInt32]) throws -> BinarySegmentRecord {
        guard let id = table[bucket.series] else { throw TemperatureHistoryError.unsupportedSeries }
        var writer = BinaryDataWriter()
        writer.append(payloadVersion); writer.append(id)
        writer.append(bucket.min.bitPattern); writer.append(bucket.avg.bitPattern); writer.append(bucket.max.bitPattern)
        writer.append(bucket.count)
        return BinarySegmentRecord(timestamp: bucket.start, kind: bucketKind, payload: writer.data)
    }

    private static func decode(_ record: BinarySegmentRecord, series: inout [UInt32: Definition],
                               buckets: inout [TemperatureBucket]) {
        switch record.kind {
        case definitionKind:
            guard let definition = try? decodeDefinition(record) else { return }
            series[definition.id] = Definition(series: definition.series, start: record.timestamp)
        case bucketKind:
            guard let bucket = try? decodeBucket(record, series: series) else { return }
            buckets.append(bucket)
        default: break
        }
    }

    private static func decodeDefinition(_ record: BinarySegmentRecord) throws -> (id: UInt32, series: SeriesID) {
        var reader = BinaryDataReader(data: record.payload)
        try validateVersion(try reader.readUInt16())
        let id = try reader.readUInt32()
        let key = try readString(&reader)
        guard reader.remaining == 0, let series = SeriesID(temperatureExportKey: key) else {
            throw TemperatureHistoryError.invalidPayload
        }
        return (id, series)
    }

    private static func decodeBucket(_ record: BinarySegmentRecord,
                                     series: [UInt32: Definition]) throws -> TemperatureBucket {
        var reader = BinaryDataReader(data: record.payload)
        try validateVersion(try reader.readUInt16())
        let id = try reader.readUInt32()
        let bucket = try readBucket(&reader, seriesID: id, series: series, start: record.timestamp)
        guard reader.remaining == 0, isValid(bucket) else { throw TemperatureHistoryError.invalidPayload }
        return bucket
    }

    private static func readBucket(_ reader: inout BinaryDataReader, seriesID: UInt32,
                                   series: [UInt32: Definition], start: Date) throws -> TemperatureBucket {
        guard let definition = series[seriesID], definition.start == start else { throw TemperatureHistoryError.invalidPayload }
        let min = Float(bitPattern: try reader.readUInt32())
        let avg = Float(bitPattern: try reader.readUInt32())
        let max = Float(bitPattern: try reader.readUInt32())
        let count = try reader.readUInt32()
        return TemperatureBucket(series: definition.series, start: start, min: min, avg: avg, max: max, count: count)
    }

    private static func readString(_ reader: inout BinaryDataReader) throws -> String {
        let length = try reader.readUInt32()
        guard let count = Int(exactly: length) else { throw TemperatureHistoryError.invalidPayload }
        let data = try reader.readData(count: count)
        guard let string = String(data: data, encoding: .utf8) else { throw TemperatureHistoryError.invalidPayload }
        return string
    }

    private static func validateVersion(_ version: UInt16) throws {
        guard version == payloadVersion else { throw TemperatureHistoryError.unsupportedVersion }
    }

    static func validate(_ bucket: TemperatureBucket) throws {
        guard bucket.series.isTemperatureHistorySeries else { throw TemperatureHistoryError.unsupportedSeries }
        guard isValid(bucket) else { throw TemperatureHistoryError.invalidBucket }
    }

    private static func isValid(_ bucket: TemperatureBucket) -> Bool {
        bucket.count > 0 && bucket.start.timeIntervalSince1970.isFinite &&
            [bucket.min, bucket.avg, bucket.max].allSatisfy { $0.isFinite } &&
            bucket.min <= bucket.avg && bucket.avg <= bucket.max
    }
}
