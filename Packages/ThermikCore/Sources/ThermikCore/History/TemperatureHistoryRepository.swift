import Foundation

protocol TemperatureHistorySegmentStore: Sendable {
    @discardableResult func append(_ records: [BinarySegmentRecord]) async throws -> Int
    func read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord]
    func flush() async throws
    func usage() async throws -> Int
    func deleteAll() async throws
}

extension BinarySegmentStore: TemperatureHistorySegmentStore {}

public actor TemperatureHistoryRepository {
    private struct Identity: Hashable {
        let series: SeriesID
        let start: Date

        init(_ bucket: TemperatureBucket) {
            series = bucket.series
            start = bucket.start
        }
    }

    public static let defaultPolicy = SegmentPolicy(storeKind: 0x544d5054, formatVersion: 1,
                                                    maxBytes: 100_000_000, targetSegmentBytes: 4_000_000,
                                                    maxAge: 30 * 24 * 60 * 60)
    private let store: any TemperatureHistorySegmentStore

    public init(directory: URL, now: @escaping @Sendable () -> Date, diagnostics: BinarySegmentDiagnostics? = nil) {
        store = BinarySegmentStore(directory: directory, policy: Self.defaultPolicy, now: now, diagnostics: diagnostics)
    }

    init(store: any TemperatureHistorySegmentStore) {
        self.store = store
    }

    @discardableResult public func append(_ buckets: [TemperatureBucket]) async throws -> Int {
        let candidates = try uniqueBuckets(buckets)
        guard let from = candidates.map(\.start).min(), let to = candidates.map(\.start).max() else { return 0 }
        let records = try await store.read(from: from, to: to)
        let existing = try existingTable(TemperatureHistoryCodec.decode(records))
        try rejectConflicts(candidates, existing: existing)
        let missing = candidates.filter { existing[Identity($0)] == nil }
        return try await store.append(TemperatureHistoryCodec.encode(missing))
    }

    public func buckets(for ids: [SeriesID], from: Date, to: Date) async throws -> [TemperatureBucket] {
        let requested = Set(ids.filter(\.isTemperatureHistorySeries))
        guard !requested.isEmpty else { return [] }
        let records = try await store.read(from: from, to: to)
        return TemperatureHistoryCodec.decode(records).filter { requested.contains($0.series) }.sorted(by: Self.precedes)
    }

    public func flush() async throws {
        try await store.flush()
    }

    public func usage() async throws -> Int {
        try await store.usage()
    }

    public func deleteAll() async throws {
        try await store.deleteAll()
    }

    private func uniqueBuckets(_ buckets: [TemperatureBucket]) throws -> [TemperatureBucket] {
        var unique: [Identity: TemperatureBucket] = [:]
        for bucket in buckets {
            try TemperatureHistoryCodec.validate(bucket)
            if let existing = unique[Identity(bucket)], existing != bucket { throw TemperatureHistoryError.conflictingBucket }
            unique[Identity(bucket)] = bucket
        }
        return unique.values.sorted(by: Self.precedes)
    }

    private func existingTable(_ buckets: [TemperatureBucket]) throws -> [Identity: TemperatureBucket] {
        var table: [Identity: TemperatureBucket] = [:]
        for bucket in buckets {
            if let existing = table[Identity(bucket)], existing != bucket { throw TemperatureHistoryError.conflictingBucket }
            table[Identity(bucket)] = bucket
        }
        return table
    }

    private func rejectConflicts(_ buckets: [TemperatureBucket], existing: [Identity: TemperatureBucket]) throws {
        for bucket in buckets {
            if let saved = existing[Identity(bucket)], saved != bucket { throw TemperatureHistoryError.conflictingBucket }
        }
    }

    private static func precedes(_ lhs: TemperatureBucket, _ rhs: TemperatureBucket) -> Bool {
        lhs.start == rhs.start ? lhs.series.exportKey < rhs.series.exportKey : lhs.start < rhs.start
    }
}
