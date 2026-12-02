import Foundation
import Testing
@testable import ThermikCore

private let historySensor = SeriesID.sensor(.smc("Tp01"))
private let historyAggregate = SeriesID.aggregate(.cpuAverage)

private func historyDate(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: second) }

private func historyBucket(_ series: SeriesID = historySensor, start: TimeInterval = 120,
                           min: Float = 40, avg: Float = 42, max: Float = 44,
                           count: UInt32 = 3) -> TemperatureBucket {
    TemperatureBucket(series: series, start: historyDate(start), min: min, avg: avg, max: max, count: count)
}

private func historyTemporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func historyRepository(_ directory: URL) -> TemperatureHistoryRepository {
    TemperatureHistoryRepository(directory: directory, now: { historyDate(1_000) })
}

private enum TemperatureHistoryTestError: Error { case postWrite, partialWrite }

private actor PostWriteFailingStore: TemperatureHistorySegmentStore {
    private let store: BinarySegmentStore
    private var failNext = true

    init(directory: URL) {
        store = BinarySegmentStore(directory: directory, policy: TemperatureHistoryRepository.defaultPolicy,
                                   now: { historyDate(1_000) })
    }

    @discardableResult func append(_ records: [BinarySegmentRecord]) async throws -> Int {
        let written = try await store.append(records)
        if failNext { failNext = false; throw TemperatureHistoryTestError.postWrite }
        return written
    }

    func read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord] { try await store.read(from: from, to: to) }
    func flush() async throws { try await store.flush() }
    func usage() async throws -> Int { try await store.usage() }
    func deleteAll() async throws { try await store.deleteAll() }
}

private final class PartialWriteFailure: @unchecked Sendable {
    private let lock = NSLock()
    private let prefix: Data
    private var calls = 0

    init(prefix: Data) { self.prefix = prefix + Data([0]) }

    func write(_ handle: FileHandle, data: Data) throws {
        lock.lock()
        calls += 1
        let shouldFail = calls == 2
        lock.unlock()
        if shouldFail { try handle.write(contentsOf: prefix); throw TemperatureHistoryTestError.partialWrite }
        try handle.write(contentsOf: data)
    }
}

private func partialWriteRepository(_ directory: URL, batch: [TemperatureBucket]) throws -> TemperatureHistoryRepository {
    let records = try TemperatureHistoryCodec.encode(batch)
    let prefix = try BinarySegmentFormat.encode(Array(records.prefix(2)))
    let writer = PartialWriteFailure(prefix: prefix)
    let store = BinarySegmentStore(directory: directory, policy: TemperatureHistoryRepository.defaultPolicy,
                                   now: { historyDate(1_000) }, writeData: writer.write)
    return TemperatureHistoryRepository(store: store)
}

private func historySegmentCount(_ directory: URL) throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).count
}

private func expectRecoveredHistory(_ repository: TemperatureHistoryRepository, directory: URL) async throws {
    let expected = [historyBucket(), historyBucket(start: 180), historyBucket(start: 240)]
    #expect(try await repository.buckets(for: [historySensor], from: historyDate(120), to: historyDate(240)) == expected)
    #expect(try historySegmentCount(directory) == 2)
}

private func writePartialHistory(_ records: [BinarySegmentRecord], directory: URL) throws {
    let header = try BinarySegmentFormat.header(policy: TemperatureHistoryRepository.defaultPolicy, createdAt: historyDate(1_000))
    let prefix = try BinarySegmentFormat.encode(Array(records.prefix(2)))
    let tail = try BinarySegmentFormat.encode(Array(records.suffix(2))).dropLast()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try (header + prefix + Data(tail)).write(to: directory.appendingPathComponent("segment-partial.thermik"))
}

@Suite("TemperatureHistoryRepositoryTests") struct TemperatureHistoryRepositoryTests {
    @Test func testCodecRoundTripsSensorAndAggregateBuckets() throws {
        let buckets = [historyBucket(historyAggregate, min: 50, avg: 55, max: 60), historyBucket()]
        let records = try TemperatureHistoryCodec.encode(buckets)
        #expect(records.count == 4)
        #expect(TemperatureHistoryCodec.decode(records) == buckets)
    }

    @Test func testCodecIgnoresUnknownFutureRecordKinds() throws {
        let bucket = historyBucket()
        let records = try TemperatureHistoryCodec.encode([bucket])
        let future = BinarySegmentRecord(timestamp: bucket.start, kind: 99, payload: Data([1, 2, 3]))
        #expect(TemperatureHistoryCodec.decode([records[0], future, records[1]]) == [bucket])
    }

    @Test(arguments: [SeriesID.fanRPM(0), .fanTarget(0), .power(.systemTotal), .cpuUsage, .gpuUsage, .pressure])
    func testRepositoryRejectsNonTemperatureSeries(_ series: SeriesID) async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("history")
        let repository = historyRepository(directory)
        await #expect(throws: TemperatureHistoryError.unsupportedSeries) {
            try await repository.append([historyBucket(series)])
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func testAccumulatorAggregatesAndIsolatesSeries() {
        var accumulator = TemperatureHistoryAccumulator()
        accumulator.record([historySensor: 40, historyAggregate: 70], at: historyDate(125))
        accumulator.record([historySensor: 44, historyAggregate: 60], at: historyDate(130))
        accumulator.record([historySensor: 42, historyAggregate: 65], at: historyDate(135))
        let buckets = accumulator.takeCompletedBuckets(before: historyDate(180))
        #expect(buckets.count == 2)
        #expect(buckets.first { $0.series == historySensor } == historyBucket())
        #expect(buckets.first { $0.series == historyAggregate } == historyBucket(historyAggregate, min: 60, avg: 65, max: 70))
    }

    @Test func testAccumulatorFiltersNonFiniteAndNonTemperatureValues() {
        var accumulator = TemperatureHistoryAccumulator()
        accumulator.record([historySensor: .nan, historyAggregate: .infinity, .fanRPM(0): 1_000], at: historyDate(125))
        accumulator.record([historySensor: 42, historyAggregate: -.infinity], at: historyDate(130))
        let buckets = accumulator.takeCompletedBuckets(before: historyDate(180))
        #expect(buckets == [historyBucket(min: 42, avg: 42, max: 42, count: 1)])
    }

    @Test func testAccumulatorRetainsPartialMinute() {
        var accumulator = TemperatureHistoryAccumulator()
        accumulator.record([historySensor: 42], at: historyDate(125))
        #expect(accumulator.takeCompletedBuckets(before: historyDate(179)).isEmpty)
        let expected = historyBucket(min: 42, avg: 42, max: 42, count: 1)
        #expect(accumulator.takeCompletedBuckets(before: historyDate(180)) == [expected])
    }

    @Test func testAccumulatorResetsAfterWallClockRollback() {
        var accumulator = TemperatureHistoryAccumulator()
        accumulator.record([historySensor: 50], at: historyDate(190))
        accumulator.record([historySensor: 40], at: historyDate(125))
        let buckets = accumulator.takeCompletedBuckets(before: historyDate(300))
        #expect(buckets == [historyBucket(min: 40, avg: 40, max: 40, count: 1)])
    }

    @Test func testRepositoryAppendReturnsOnlyNewlyWrittenBytes() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = historyRepository(root)
        let first = try await repository.append([historyBucket()])
        let duplicate = try await repository.append([historyBucket()])
        #expect(first > BinarySegmentFormat.headerSize)
        #expect(duplicate == 0)
    }

    @Test func testRepositoryAppendsReopensAndQueriesInclusiveRange() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = historyRepository(root.appendingPathComponent("history"))
        try await repository.append([historyBucket()])
        try await repository.flush()
        let reopened = historyRepository(root.appendingPathComponent("history"))
        #expect(try await reopened.buckets(for: [historySensor], from: historyDate(120), to: historyDate(120)) == [historyBucket()])
    }

    @Test func testReopenedRangeQueryFindsDefinitionsAtLaterBatchBoundary() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("history")
        let repository = historyRepository(directory)
        try await repository.append([historyBucket()])
        try await repository.append([historyBucket(start: 180)])
        let reopened = historyRepository(directory)
        #expect(try await reopened.buckets(for: [historySensor], from: historyDate(180), to: historyDate(180)) == [historyBucket(start: 180)])
    }

    @Test func testDefaultPolicyHasExactTemperatureLimits() {
        let policy = TemperatureHistoryRepository.defaultPolicy
        #expect(policy.maxBytes == 100_000_000)
        #expect(policy.maxAge == TimeInterval(30 * 24 * 60 * 60))
        #expect(policy.targetSegmentBytes == 4_000_000)
        #expect(policy.formatVersion == 1)
    }

    @Test func testSparseQueriesReturnOnlyRealBuckets() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = historyRepository(root.appendingPathComponent("history"))
        try await repository.append([historyBucket(), historyBucket(start: 240), historyBucket(historyAggregate, start: 180)])
        let queried = try await repository.buckets(for: [historySensor], from: historyDate(120), to: historyDate(300))
        #expect(queried == [historyBucket(), historyBucket(start: 240)])
        #expect(try await repository.buckets(for: [historySensor], from: historyDate(180), to: historyDate(180)).isEmpty)
    }

    @Test func testDeleteAllRemovesSavedBucketsAndUsage() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = historyRepository(root.appendingPathComponent("history"))
        try await repository.append([historyBucket()])
        #expect(try await repository.usage() > 0)
        try await repository.deleteAll()
        #expect(try await repository.usage() == 0)
        #expect(try await repository.buckets(for: [historySensor], from: historyDate(0), to: historyDate(300)).isEmpty)
    }

    @Test func testStableExportKeysRemainMachineIdentifiers() {
        #expect(historySensor.exportKey == "smc:Tp01")
        #expect(historyAggregate.exportKey == "aggregate:cpuAverage")
        #expect(SeriesID.fanRPM(2).exportKey == "fan2_rpm")
        #expect(SeriesID.power(.systemTotal).exportKey == "power:systemTotal")
    }

    @Test func testMalformedDefinitionCannotReusePreviousMinuteSeries() throws {
        let first = try TemperatureHistoryCodec.encode([historyBucket()])
        let second = try TemperatureHistoryCodec.encode([historyBucket(historyAggregate, start: 180)])
        let malformed = BinarySegmentRecord(timestamp: historyDate(180), kind: 1, payload: Data([0xff]))
        let decoded = TemperatureHistoryCodec.decode([first[0], first[1], malformed, second[1]])
        #expect(decoded == [historyBucket()])
    }

    @Test func testRepeatedAppendIsIdempotent() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = historyRepository(root.appendingPathComponent("history"))
        try await repository.append([historyBucket()])
        try await repository.append([historyBucket()])
        let buckets = try await repository.buckets(for: [historySensor], from: historyDate(120), to: historyDate(120))
        #expect(buckets == [historyBucket()])
    }

    @Test func testConflictingCompletedBucketIsRejectedWithoutOverwrite() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = historyRepository(root.appendingPathComponent("history"))
        try await repository.append([historyBucket()])
        await #expect(throws: TemperatureHistoryError.conflictingBucket) {
            try await repository.append([historyBucket(avg: 43)])
        }
        #expect(try await repository.buckets(for: [historySensor], from: historyDate(120), to: historyDate(120)) == [historyBucket()])
    }

    @Test func testRetryAfterReadablePartialPrefixAppendsOnlyMissingBucket() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("history")
        let expected = [historyBucket(), historyBucket(start: 180)]
        let records = try TemperatureHistoryCodec.encode(expected)
        try writePartialHistory(records, directory: directory)
        let repository = historyRepository(directory)
        try await repository.append(expected)
        #expect(try await repository.buckets(for: [historySensor], from: historyDate(120), to: historyDate(180)) == expected)
    }

    @Test func testSameInstancePartialWriteRetryReconcilesReadablePrefix() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("history"), batch = [historyBucket(start: 180), historyBucket(start: 240)]
        let repository = try partialWriteRepository(directory, batch: batch)
        try await repository.append([historyBucket()])
        await #expect(throws: TemperatureHistoryTestError.partialWrite) { try await repository.append(batch) }
        try await repository.append(batch)
        try await expectRecoveredHistory(repository, directory: directory)
    }

    @Test func testRetryAfterPostWriteErrorDoesNotDuplicateBucket() async throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PostWriteFailingStore(directory: root.appendingPathComponent("history"))
        let repository = TemperatureHistoryRepository(store: store)
        await #expect(throws: TemperatureHistoryTestError.postWrite) { try await repository.append([historyBucket()]) }
        try await repository.append([historyBucket()])
        #expect(try await repository.buckets(for: [historySensor], from: historyDate(120), to: historyDate(120)) == [historyBucket()])
    }
}
