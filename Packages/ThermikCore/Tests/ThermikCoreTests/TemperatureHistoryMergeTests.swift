import Foundation
import Testing
@testable import ThermikCore

private let mergeSeries = SeriesID.sensor(.smc("Tp01"))

private func mergeDate(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: second) }

private func mergeBucket(start: TimeInterval = 120, min: Float = 40, avg: Float = 42, max: Float = 44,
                         count: UInt32 = 3) -> TemperatureBucket {
    TemperatureBucket(series: mergeSeries, start: mergeDate(start), min: min, avg: avg, max: max, count: count)
}

private func mergeLiveBucket(_ second: TimeInterval, min: Float, avg: Float, max: Float, count: Int = 1) -> Bucket {
    Bucket(time: mergeDate(second), min: min, avg: avg, max: max, count: count)
}

private func mergeSamples(_ persistent: [TemperatureBucket], _ live: [Sample]) -> [Sample] {
    TemperatureHistoryMerge.samples(persistent: persistent, live: live)
}

@Suite("TemperatureHistoryMergeTests") struct TemperatureHistoryMergeTests {
    @Test func testLongWindowDurations() {
        #expect(HistoryWindow.d7.rawValue == 604_800)
        #expect(HistoryWindow.d30.rawValue == 2_592_000)
    }

    @Test func testRestoredOnlyDataFeedsSamplesBucketsAndStats() {
        let restored = [mergeBucket()]
        #expect(mergeSamples(restored, []) == [Sample(time: mergeDate(150), value: 42)])
        #expect(TemperatureHistoryMerge.buckets(persistent: restored, live: []) ==
                [mergeLiveBucket(150, min: 40, avg: 42, max: 44, count: 3)])
        #expect(TemperatureHistoryMerge.stats(persistent: restored, live: []) ==
                SeriesStats(min: 40, avg: 42, max: 44, count: 3))
    }

    @Test func testLiveOnlyDataPassesThrough() {
        let samples = [Sample(time: mergeDate(120), value: 40), Sample(time: mergeDate(180), value: 44)]
        let buckets = [mergeLiveBucket(120, min: 40, avg: 40, max: 40)]
        #expect(mergeSamples([], samples) == samples)
        #expect(TemperatureHistoryMerge.buckets(persistent: [], live: buckets) == buckets)
        #expect(TemperatureHistoryMerge.stats(persistent: [], live: buckets) == SeriesStats(min: 40, avg: 40, max: 40, count: 1))
    }

    @Test func testExactOverlapBoundaryDoesNotDuplicatePersistedMinute() {
        let restored = [mergeBucket()]
        let samples = [Sample(time: mergeDate(179), value: 99), Sample(time: mergeDate(180), value: 50)]
        let live = [mergeLiveBucket(180, min: 50, avg: 50, max: 50)]
        #expect(mergeSamples(restored, samples).map(\.time) == [mergeDate(150), mergeDate(180)])
        #expect(TemperatureHistoryMerge.stats(persistent: restored, live: live) == SeriesStats(min: 40, avg: 44, max: 50, count: 4))
    }

    @Test func testMultipleDisjointGapsRemainEmpty() {
        let restored = [mergeBucket(start: 0), mergeBucket(start: 120), mergeBucket(start: 360)]
        let output = mergeSamples(restored, [Sample(time: mergeDate(420), value: 50)])
        #expect(output.map(\.time) == [mergeDate(30), mergeDate(150), mergeDate(390), mergeDate(420)])
        #expect(output.map(\.value) == [42, 42, 42, 50])
        #expect(output.count == 4)
    }

    @Test func testWeightedStatsPreserveCountsAndExtrema() {
        let restored = [mergeBucket(start: 0, min: 30, avg: 40, max: 50, count: 2),
                        mergeBucket(start: 120, min: 45, avg: 60, max: 70, count: 4)]
        let live = [mergeLiveBucket(180, min: 80, avg: 80, max: 80)]
        let stats = TemperatureHistoryMerge.stats(persistent: restored, live: live)
        #expect(stats?.count == 7)
        #expect(stats.map { abs($0.avg - Float(400.0 / 7.0)) < 0.0001 } == true)
        #expect(stats?.min == 30 && stats?.max == 80)
    }

    @Test func testBackwardInputUsesLatestEndAndSortsOutput() {
        let restored = [mergeBucket(start: 180), mergeBucket(start: 120)]
        let live = [Sample(time: mergeDate(240), value: 50), Sample(time: mergeDate(180), value: 99)]
        let output = mergeSamples(restored, live)
        #expect(output.map(\.time) == [mergeDate(150), mergeDate(210), mergeDate(240)])
        #expect(output.map(\.value) == [42, 42, 50])
    }

    @Test func testEnvelopeBucketsKeepSampleCounts() {
        let samples = [Sample(time: mergeDate(0), value: 40), Sample(time: mergeDate(1), value: 42)]
        #expect(Downsample.envelope(samples, columns: 1).map(\.count) == [2])
    }

    @Test func testEmptyMergeHasNoSamplesBucketsOrStats() {
        #expect(mergeSamples([], []).isEmpty)
        #expect(TemperatureHistoryMerge.buckets(persistent: [], live: []).isEmpty)
        #expect(TemperatureHistoryMerge.stats(persistent: [], live: []) == nil)
    }

    @Test(arguments: [HistoryWindow.d7, .d30]) func testSparseLongRangeContainsOnlyRealBucket(window: HistoryWindow) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = mergeDate(4_000_000), repository = TemperatureHistoryRepository(directory: root, now: { now })
        #expect(try await repository.buckets(for: [mergeSeries], from: now - window.rawValue, to: now).isEmpty)
        try await repository.append([mergeBucket(start: 3_999_940)])
        #expect(try await repository.buckets(for: [mergeSeries], from: now - window.rawValue, to: now) == [mergeBucket(start: 3_999_940)])
    }
}
