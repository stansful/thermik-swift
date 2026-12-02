import Foundation
import Testing
@testable import ThermikCore

private let testStoreKind: UInt32 = 0x11223344
private let fixtureHeader = Data([
    0x54, 0x48, 0x53, 0x4b, 0x02, 0x01, 0x44, 0x33, 0x22, 0x11,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40,
])
private let fixtureRecordBytes = Data([
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xf0, 0x3f,
    0x0d, 0x0c, 0x0b, 0x0a, 0x03, 0x00, 0x00, 0x00,
    0x01, 0x02, 0x03, 0x87, 0x55, 0x03, 0xff,
])
private let fixtureSegment = fixtureHeader + fixtureRecordBytes

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    var value: Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        date = date.addingTimeInterval(interval)
        lock.unlock()
    }
}

private final class SegmentDiagnosticCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var diagnostics: [BinarySegmentDiagnostic] = []

    func record(_ diagnostic: BinarySegmentDiagnostic) {
        lock.lock()
        diagnostics.append(diagnostic)
        lock.unlock()
    }

    var values: [BinarySegmentDiagnostic] {
        lock.lock()
        defer { lock.unlock() }
        return diagnostics
    }
}

private func testPolicy(maxBytes: Int = 1_000_000, targetSegmentBytes: Int = 1_000_000,
                        maxAge: TimeInterval? = nil) -> SegmentPolicy {
    SegmentPolicy(storeKind: testStoreKind, formatVersion: 0x0102, maxBytes: maxBytes,
                  targetSegmentBytes: targetSegmentBytes, maxAge: maxAge)
}

private func testRecord(_ second: Double = 1, payload: Data = Data([1, 2, 3])) -> BinarySegmentRecord {
    BinarySegmentRecord(timestamp: Date(timeIntervalSince1970: second), kind: 0x0a0b0c0d, payload: payload)
}

private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func segmentURLs(in directory: URL) throws -> [URL] {
    let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    return urls.filter { $0.lastPathComponent.hasPrefix("segment-") && $0.pathExtension == "thermik" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
}

private func writeFile(_ data: Data, name: String = "segment-fixture.thermik", directory: URL) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

private func fileSize(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.size] as? NSNumber)?.intValue ?? -1
}

private func damageLastPayloadByte(in directory: URL) throws -> (url: URL, data: Data) {
    let url = try segmentURLs(in: directory)[0]
    var data = try Data(contentsOf: url)
    data[data.count - 5] ^= 0xff
    try data.write(to: url)
    return (url, data)
}

private func truncateLastByte(in directory: URL) throws -> (url: URL, data: Data) {
    let url = try segmentURLs(in: directory)[0]
    var data = try Data(contentsOf: url)
    data.removeLast()
    try data.write(to: url)
    return (url, data)
}

private func makeSymlink(root: URL, directory: URL, name: String = "segment-link.thermik") throws -> (link: URL, target: URL) {
    let target = try writeFile(fixtureSegment, name: "outside.bin", directory: root)
    let link = directory.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    return (link, target)
}

private func writeForeignFixtures(in directory: URL) throws {
    var otherStore = fixtureSegment
    otherStore[6] ^= 0x01
    var otherVersion = fixtureSegment
    otherVersion[4] = 0x03
    _ = try writeFile(otherStore, name: "segment-store.thermik", directory: directory)
    _ = try writeFile(otherVersion, name: "segment-version.thermik", directory: directory)
}

private func segmentWithRecordTimestamp(_ second: Double) -> Data {
    var writer = BinaryDataWriter()
    writer.append(second)
    writer.append(UInt32(0x0a0b0c0d))
    writer.append(UInt32(3))
    writer.append(Data([1, 2, 3]))
    writer.append(BinaryCRC32.checksum(writer.data))
    return fixtureHeader + writer.data
}

private func segmentWithHeaderTimestamp(_ second: Double) -> Data {
    var writer = BinaryDataWriter()
    writer.append(UInt32(0x4b534854))
    writer.append(UInt16(0x0102))
    writer.append(testStoreKind)
    writer.append(second)
    return writer.data
}

private func writeDamagedSegments(_ count: Int, directory: URL) throws {
    for index in 0..<count {
        var data = fixtureSegment
        data[data.count - 5] ^= 0xff
        _ = try writeFile(data, name: "segment-\(index).thermik", directory: directory)
    }
}

private func appendSeparately(_ records: [BinarySegmentRecord], to store: BinarySegmentStore,
                              clock: TestClock) async throws {
    for record in records {
        try await store.append([record])
        clock.advance(by: 1)
    }
}

private func appendWithIntervals(_ records: [BinarySegmentRecord], intervals: [TimeInterval],
                                 to store: BinarySegmentStore, clock: TestClock) async throws {
    for (record, interval) in zip(records, intervals) {
        try await store.append([record])
        clock.advance(by: interval)
    }
}

private func expectRotation(store: BinarySegmentStore, directory: URL, damaged: (url: URL, data: Data),
                            expected: [BinarySegmentRecord]) async throws {
    let currentData = try Data(contentsOf: damaged.url)
    #expect(currentData == damaged.data)
    #expect(try segmentURLs(in: directory).count == 2)
    #expect(try await store.read(from: nil, to: nil) == expected)
}

@Suite("BinarySegmentStoreTests") struct BinarySegmentStoreTests {
    @Test func testAppendReturnsActualNewlyWrittenBytes() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BinarySegmentStore(directory: root, policy: testPolicy(), now: Date.init)
        let first = try await store.append([testRecord()])
        let second = try await store.append([testRecord(2)])
        let empty = try await store.append([])
        #expect(first == 41 && second == 23 && empty == 0)
        #expect(try await store.usage() == 64)
    }

    @Test func testRoundTripRecords() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: { Date(timeIntervalSince1970: 2) })
        let records = [testRecord(), testRecord(2, payload: Data([4, 5]))]
        try await store.append(records)
        try await store.flush()
        let reopened = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        #expect(try await reopened.read(from: nil, to: nil) == records)
        #expect(try segmentURLs(in: directory).count == 1)
    }

    @Test func testReadFiltersInclusiveTimeRange() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        let records = [testRecord(1), testRecord(2), testRecord(3), testRecord(4)]
        try await store.append(records)
        let from = Date(timeIntervalSince1970: 2)
        let to = Date(timeIntervalSince1970: 3)
        #expect(try await store.read(from: from, to: to) == Array(records[1...2]))
    }

    @Test func testExactLittleEndianFixture() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: { Date(timeIntervalSince1970: 2) })
        try await store.append([testRecord()])
        try await store.flush()
        let urls = try segmentURLs(in: directory)
        #expect(urls.count == 1)
        #expect(try Data(contentsOf: urls[0]) == fixtureSegment)
    }

    @Test func testBadCRCRejectsRecordAndPreservesValidPrefix() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        let records = [testRecord(), testRecord(2)]
        try await store.append(records)
        _ = try damageLastPayloadByte(in: directory)
        #expect(try await store.read(from: nil, to: nil) == [records[0]])
    }

    @Test func testImpossibleLengthRejectsRecordWithoutAllocation() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await store.append([testRecord()])
        let url = try segmentURLs(in: directory)[0]
        var data = try Data(contentsOf: url)
        data.replaceSubrange(30..<34, with: [0xff, 0xff, 0xff, 0xff])
        try data.write(to: url)
        #expect(try await store.read(from: nil, to: nil) == [])
    }

    @Test func testUnknownStoreAndVersionAreIgnored() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        try writeForeignFixtures(in: directory)
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        #expect(try await store.read(from: nil, to: nil) == [])
        #expect(try await store.usage() == 0)
    }

    @Test func testPartialTailReadsValidPrefix() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        let records = [testRecord(), testRecord(2)]
        try await store.append(records)
        _ = try truncateLastByte(in: directory)
        #expect(try await store.read(from: nil, to: nil) == [records[0]])
    }

    @Test func testDamagedActiveSegmentReadsValidPrefixAndRotates() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        let records = [testRecord(), testRecord(2)]
        try await store.append(records)
        let damaged = try damageLastPayloadByte(in: directory)
        #expect(try await store.read(from: nil, to: nil) == [records[0]])
        try await store.append([testRecord(3)])
        try await expectRotation(store: store, directory: directory, damaged: damaged, expected: [records[0], testRecord(3)])
    }

    @Test func testDirectlyDamagedActiveRotatesWithoutInterveningRead() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        let records = [testRecord(), testRecord(2)]
        try await store.append(records)
        let damaged = try damageLastPayloadByte(in: directory)
        try await store.append([testRecord(3)])
        try await expectRotation(store: store, directory: directory, damaged: damaged, expected: [records[0], testRecord(3)])
    }

    @Test func testDirectlyTruncatedActiveRotatesWithoutInterveningRead() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        let records = [testRecord(), testRecord(2)]
        try await store.append(records)
        let damaged = try truncateLastByte(in: directory)
        try await store.append([testRecord(3)])
        try await expectRotation(store: store, directory: directory, damaged: damaged, expected: [records[0], testRecord(3)])
    }

    @Test func testAbsentDirectoryReadDoesNotCreateIt() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(try await store.read(from: nil, to: nil) == [])
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func testOtherNonAppendOperationsDoNotCreateDirectory() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await store.append([])
        #expect(try await store.usage() == 0)
        try await store.flush()
        try await store.deleteAll()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func testAppendReopenAppendsToSameHealthySegment() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await store.append([testRecord(1)])
        let reopened = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await reopened.append([testRecord(2)])
        #expect(try await reopened.read(from: nil, to: nil) == [testRecord(1), testRecord(2)])
        #expect(try segmentURLs(in: directory).count == 1)
    }

    @Test func testAgePruningDeletesOnlyExpiredSealedSegments() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(Date(timeIntervalSince1970: 10_000))
        let directory = root.appendingPathComponent("store")
        let policy = testPolicy(targetSegmentBytes: 1, maxAge: 100)
        let store = BinarySegmentStore(directory: directory, policy: policy, now: { clock.value })
        let records = [testRecord(9_950), testRecord(10_051), testRecord(10_102)]
        try await appendWithIntervals(records, intervals: [50, 51, 0], to: store, clock: clock)
        #expect(try await store.read(from: nil, to: nil) == [testRecord(10_051), testRecord(10_102)])
    }

    @Test func testScaledCapRotatesAndDeletesOldestSegments() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(Date(timeIntervalSince1970: 10_000))
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(maxBytes: 90, targetSegmentBytes: 1), now: { clock.value })
        let records = [testRecord(1), testRecord(2), testRecord(3)]
        try await appendSeparately(records, to: store, clock: clock)
        #expect(try await store.read(from: nil, to: nil) == [testRecord(2), testRecord(3)])
        #expect(try await store.usage() == 82)
        #expect(try segmentURLs(in: directory).count == 2)
    }

    @Test func testActiveOnlyRecordExceedingCapIsRejected() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(maxBytes: 40), now: Date.init)
        await #expect(throws: (any Error).self) { try await store.append([testRecord()]) }
        #expect(try await store.usage() == 0)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func testActiveOnlyCapCrossingRotatesAndDeletesSealedSegment() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(maxBytes: 64), now: Date.init)
        try await store.append([testRecord(1), testRecord(2)])
        try await store.append([testRecord(3)])
        #expect(try await store.usage() == 41)
        #expect(try await store.read(from: nil, to: nil) == [testRecord(3)])
        #expect(try segmentURLs(in: directory).count == 1)
    }

    @Test func testOversizedBatchIsRejectedWithoutChangingActiveSegment() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(maxBytes: 100), now: Date.init)
        let originals = [testRecord(1), testRecord(2)]
        try await store.append(originals)
        let oversized = (3...6).map { testRecord(Double($0)) }
        await #expect(throws: (any Error).self) { try await store.append(oversized) }
        #expect(try await store.read(from: nil, to: nil) == originals)
        #expect(try await store.usage() == 64)
    }

    @Test func testUsageMeasuresOnlyOwnedRegularFiles() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await store.append([testRecord(), testRecord(2)])
        _ = try writeFile(Data(repeating: 0xaa, count: 100), name: "unrelated.bin", directory: directory)
        let owned = try segmentURLs(in: directory)[0]
        #expect(try await store.usage() == fileSize(owned))
        #expect(try await store.usage() == 64)
    }

    @Test func testDeleteAllLeavesSymlinkAndUnrelatedFiles() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await store.append([testRecord()])
        let owned = try segmentURLs(in: directory)[0]
        let unrelated = try writeFile(Data([0xaa]), name: "notes.txt", directory: directory)
        let symlink = try makeSymlink(root: root, directory: directory)
        try await store.deleteAll()
        #expect(!FileManager.default.fileExists(atPath: owned.path) && FileManager.default.fileExists(atPath: unrelated.path) && FileManager.default.fileExists(atPath: symlink.link.path) && FileManager.default.fileExists(atPath: symlink.target.path))
    }

    @Test func testSymlinkSegmentIsNotReadCountedOrAppended() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let symlink = try makeSymlink(root: root, directory: directory)
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await store.append([testRecord(2)])
        #expect(try Data(contentsOf: symlink.target) == fixtureSegment)
        #expect(try await store.read(from: nil, to: nil) == [testRecord(2)])
        #expect(try await store.usage() == 41)
        #expect(try segmentURLs(in: directory).count == 2)
    }

    @Test func testIncompleteSegmentDamageIsReportedOnce() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        try writeDamagedSegments(1, directory: directory)
        let collector = SegmentDiagnosticCollector()
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init, diagnostics: collector.record)
        _ = try await store.read(from: nil, to: nil)
        _ = try await store.read(from: nil, to: nil)
        #expect(collector.values == [.incompleteSegment])
    }

    @Test func testDamageReportingIsBoundedAcrossSegments() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        try writeDamagedSegments(40, directory: directory)
        let collector = SegmentDiagnosticCollector()
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init, diagnostics: collector.record)
        _ = try await store.read(from: nil, to: nil)
        _ = try await store.read(from: nil, to: nil)
        #expect(collector.values.count == 32)
    }

    @Test func testFirstReadEnforcesRecordAgeWithoutAppend() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let initial = BinarySegmentStore(directory: directory, policy: testPolicy(), now: { Date(timeIntervalSince1970: 10_000) })
        try await initial.append([testRecord(1), testRecord(10_000)])
        let reopened = BinarySegmentStore(directory: directory, policy: testPolicy(maxAge: 100),
                                          now: { Date(timeIntervalSince1970: 10_051) })
        let result = (try await reopened.read(from: nil, to: nil), try await reopened.usage())
        #expect(result.0 == [testRecord(10_000)])
        #expect(result.1 == 41)
    }

    @Test func testOverCapStartupEnforcesCapBeforeUsage() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let clock = TestClock(Date(timeIntervalSince1970: 10_000))
        let initial = BinarySegmentStore(directory: directory, policy: testPolicy(targetSegmentBytes: 1), now: { clock.value })
        try await appendSeparately([testRecord(1), testRecord(2), testRecord(3)], to: initial, clock: clock)
        let reopened = BinarySegmentStore(directory: directory, policy: testPolicy(maxBytes: 90, targetSegmentBytes: 1), now: { clock.value })
        let result = (try await reopened.usage(), try await reopened.read(from: nil, to: nil))
        #expect(result.0 == 82)
        #expect(result.1 == [testRecord(2), testRecord(3)])
    }

    @Test func testOverCapStartupTrimsOnlyActiveSegment() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let initial = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await initial.append([testRecord(1), testRecord(2), testRecord(3)])
        let reopened = BinarySegmentStore(directory: directory, policy: testPolicy(maxBytes: 64), now: Date.init)
        let usage = try await reopened.usage()
        let records = try await reopened.read(from: nil, to: nil)
        #expect(usage == 64)
        #expect(records == [testRecord(2), testRecord(3)])
    }

    @Test func testLongLivedActiveSegmentDropsOnlyExpiredRecords() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(Date(timeIntervalSince1970: 10_000))
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(maxAge: 100), now: { clock.value })
        try await store.append([testRecord(9_900)])
        clock.advance(by: 51)
        try await store.append([testRecord(10_051)])
        #expect(try await store.read(from: nil, to: nil) == [testRecord(10_051)])
        #expect(try segmentURLs(in: directory).count == 1)
    }

    @Test func testOldCreatedSegmentWithRecentRecordsIsNotDeleted() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(Date(timeIntervalSince1970: 10_000))
        let directory = root.appendingPathComponent("store")
        let policy = testPolicy(targetSegmentBytes: 64, maxAge: 100)
        let store = BinarySegmentStore(directory: directory, policy: policy, now: { clock.value })
        try await appendWithIntervals([testRecord(9_950), testRecord(10_051), testRecord(10_052)],
                                      intervals: [51, 1, 0], to: store, clock: clock)
        #expect(try await store.read(from: nil, to: nil) == [testRecord(10_051), testRecord(10_052)])
    }

    @Test func testStartupCleansOwnedRewriteTempWithoutTouchingSymlinkOrUnrelatedFile() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store"), initial = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        try await initial.append([testRecord()])
        let (stale, unrelated) = try (writeFile(Data(repeating: 0xaa, count: 200), name: ".rewrite-stale.tmp", directory: directory), writeFile(Data([0xbb]), name: "unrelated.tmp", directory: directory))
        let symlink = try makeSymlink(root: root, directory: directory, name: ".rewrite-link.tmp")
        let reopened = BinarySegmentStore(directory: directory, policy: testPolicy(maxBytes: 41), now: Date.init)
        #expect(try await reopened.usage() == 41)
        #expect(try await reopened.read(from: nil, to: nil) == [testRecord()])
        #expect(!FileManager.default.fileExists(atPath: stale.path) && FileManager.default.fileExists(atPath: unrelated.path) && FileManager.default.fileExists(atPath: symlink.link.path) && FileManager.default.fileExists(atPath: symlink.target.path))
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func testAppendRejectsNonFiniteTimestamp(_ second: Double) async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        await #expect(throws: (any Error).self) { try await store.append([testRecord(second)]) }
        #expect(try await store.usage() == 0)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func testReadRejectsNonFiniteRecordTimestamp(_ second: Double) async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        _ = try writeFile(segmentWithRecordTimestamp(second), directory: directory)
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        #expect(try await store.read(from: nil, to: nil) == [])
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func testReadRejectsNonFiniteHeaderTimestamp(_ second: Double) async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("store")
        _ = try writeFile(segmentWithHeaderTimestamp(second), directory: directory)
        let store = BinarySegmentStore(directory: directory, policy: testPolicy(), now: Date.init)
        #expect(try await store.usage() == 0)
        #expect(try await store.read(from: nil, to: nil) == [])
    }
}
