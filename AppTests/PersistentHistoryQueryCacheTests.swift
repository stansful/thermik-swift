import Foundation
import ThermikCore
import XCTest

private let cacheSeries = SeriesID.sensor(.smc("Tp01"))

private func cacheDate(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: second) }

private func cacheBucket(_ series: SeriesID = cacheSeries, start: TimeInterval = 600) -> TemperatureBucket {
    TemperatureBucket(series: series, start: cacheDate(start), min: 40, avg: 42, max: 44, count: 3)
}

@MainActor private func cacheFixture() -> (URL, TemperatureHistoryRepository, PersistentHistoryQueryCache) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let repository = TemperatureHistoryRepository(directory: root, now: { cacheDate(1_000) })
    return (root, repository, PersistentHistoryQueryCache(repository: repository, now: { cacheDate(1_000) }))
}

private actor CacheQueryGate {
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]
    private(set) var readCount = 0

    func wait() async -> Int {
        let read = readCount
        readCount += 1
        await withCheckedContinuation { continuations[read] = $0 }
        return read
    }

    func isWaiting() -> Bool { readCount > 0 }

    func release() { releaseAll() }

    func release(_ read: Int) {
        continuations[read]?.resume()
        continuations[read] = nil
    }

    func releaseAll() {
        let pending = continuations
        continuations.removeAll()
        for continuation in pending.values { continuation.resume() }
    }
}

private actor GatedPersistentQuery: PersistentHistoryQuerying {
    private let gate: CacheQueryGate
    init(gate: CacheQueryGate) { self.gate = gate }

    func buckets(for ids: [SeriesID], from: Date, to: Date) async throws -> [TemperatureBucket] {
        let read = await gate.wait()
        return [cacheBucket(start: 600 + TimeInterval(read * 60))]
    }
}

private func cacheWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

@MainActor final class PersistentHistoryQueryCacheTests: XCTestCase {
    func testColdQueryLeavesCacheEmptyUntilActorReadCompletes() async throws {
        let gate = CacheQueryGate(), cache = PersistentHistoryQueryCache(repository: GatedPersistentQuery(gate: gate))
        let task = Task { @MainActor in try await cache.load(ids: [cacheSeries], window: .h1) }
        let started = await cacheWaitUntil { await gate.isWaiting() }
        XCTAssertTrue(started); XCTAssertEqual(cache.count, 0)
        await gate.release()
        _ = try await task.value
        XCTAssertEqual(cache.buckets(for: cacheSeries, window: .h1)?.count, 1)
    }

    func testConcurrentIdenticalLoadsShareOneRepositoryReadAndResult() async throws {
        let gate = CacheQueryGate(), cache = PersistentHistoryQueryCache(repository: GatedPersistentQuery(gate: gate))
        let first = Task { @MainActor in try await cache.load(ids: [cacheSeries], window: .h1) }
        let started = await cacheWaitUntil { await gate.readCount == 1 }; XCTAssertTrue(started)
        let second = Task { @MainActor in try await cache.load(ids: [cacheSeries], window: .h1) }
        try await Task.sleep(for: .milliseconds(20))
        let reads = await gate.readCount; XCTAssertEqual(reads, 1)
        await gate.releaseAll()
        let results = try await (first.value, second.value)
        XCTAssertEqual(results.0, results.1)
        XCTAssertEqual(cache.buckets(for: cacheSeries, window: .h1), [cacheBucket()])
    }

    func testRevisionChangeDuringInflightQueryDoesNotStoreStaleResult() async throws {
        let gate = CacheQueryGate(), cache = PersistentHistoryQueryCache(repository: GatedPersistentQuery(gate: gate))
        let oldTask = Task { @MainActor in try await cache.load(ids: [cacheSeries], window: .h1) }
        let oldStarted = await cacheWaitUntil { await gate.readCount == 1 }; XCTAssertTrue(oldStarted)
        cache.invalidate(revision: 1); let newTask = Task { @MainActor in try await cache.load(ids: [cacheSeries], window: .h1) }
        let started = await cacheWaitUntil { await gate.readCount == 2 }; XCTAssertTrue(started)
        guard started else { await gate.releaseAll(); return }
        await gate.release(1)
        let newResult = try await newTask.value; XCTAssertEqual(newResult[cacheSeries], [cacheBucket(start: 660)])
        await gate.release(0); _ = try await oldTask.value
        XCTAssertEqual(cache.buckets(for: cacheSeries, window: .h1), newResult[cacheSeries])
    }

    func testFreshDoesNotJoinInflightLoadOrRetainResult() async throws {
        let gate = CacheQueryGate(), cache = PersistentHistoryQueryCache(repository: GatedPersistentQuery(gate: gate))
        let load = Task { @MainActor in try await cache.load(ids: [cacheSeries], window: .h1) }
        let loadStarted = await cacheWaitUntil { await gate.readCount == 1 }; XCTAssertTrue(loadStarted)
        let fresh = Task { @MainActor in try await cache.fresh(ids: [cacheSeries], window: .h1, through: cacheDate(1_000)) }
        let started = await cacheWaitUntil { await gate.readCount == 2 }; XCTAssertTrue(started)
        guard started else { await gate.releaseAll(); return }
        await gate.release(1)
        let result = try await fresh.value; XCTAssertEqual(result[cacheSeries], [cacheBucket(start: 660)]); XCTAssertEqual(cache.count, 0)
        await gate.release(0); _ = try await load.value
        XCTAssertEqual(cache.buckets(for: cacheSeries, window: .h1), [cacheBucket()])
    }

    func testNewWriteRevisionInvalidatesCompletedRange() async throws {
        let (root, repository, cache) = cacheFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([cacheBucket()]); _ = try await cache.load(ids: [cacheSeries], window: .h1)
        XCTAssertEqual(cache.count, 1)
        try await repository.append([cacheBucket(start: 660)]); cache.invalidate(revision: 1)
        XCTAssertEqual(cache.count, 0)
        _ = try await cache.load(ids: [cacheSeries], window: .h1)
        XCTAssertEqual(cache.buckets(for: cacheSeries, window: .h1)?.count, 2)
    }

    func testCacheKeepsAtMostEightCompletedSeriesRanges() async throws {
        let (root, repository, cache) = cacheFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = (0..<9).map { SeriesID.sensor(.smc("T\($0)")) }
        try await repository.append(ids.map { cacheBucket($0) }); _ = try await cache.load(ids: ids, window: .h1)
        let retained = ids.filter { cache.buckets(for: $0, window: .h1) != nil }.count
        XCTAssertEqual(cache.count, 8); XCTAssertEqual(retained, 8)
    }

    func testNonTemperatureSeriesHasNoPersistentResult() async throws {
        let (root, repository, cache) = cacheFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([cacheBucket()])
        let result = try await cache.load(ids: [cacheSeries, .fanRPM(0)], window: .h1)
        XCTAssertEqual(result[cacheSeries]?.count, 1); XCTAssertEqual(result[.fanRPM(0)]?.isEmpty, true)
        XCTAssertEqual(cache.buckets(for: .fanRPM(0), window: .h1)?.isEmpty, true)
    }
}
