import Foundation
import ThermikCore
import XCTest

private final class PerformanceReader: SelfMetricsReading {
    var cpu: Double? = 0
    var memory: UInt64? = 1_024
    private(set) var reads = 0
    func cpuTimeSeconds() -> Double? { cpu }
    func memoryFootprintBytes() -> UInt64? { reads += 1; return memory }
}

@MainActor private func performanceFixture(capacity: Int = 120, reader: PerformanceReader = PerformanceReader())
        -> (PerformanceStore, PerformanceReader) {
    let sampler = SelfMetricsSampler(reader: reader)
    return (PerformanceStore(selfMetricsSampler: sampler, windowCapacity: capacity), reader)
}

@MainActor private func recordPerformance(_ store: PerformanceStore, sample: Double, consumer: Double, at: Double) {
    store.recordTick(sampleMilliseconds: sample, consumerMilliseconds: consumer, sensorCount: 85, interval: 2,
                     sessionReaderCount: 0, at: at)
}

@MainActor final class PerformanceStoreTests: XCTestCase {
    func testRollingPercentilesUseNearestRankOverSortedValues() {
        let (store, _) = performanceFixture(capacity: 4)
        for (index, value) in [4.0, 1, 3, 2].enumerated() { recordPerformance(store, sample: value, consumer: value * 2, at: Double(index)) }
        XCTAssertEqual(store.sampleMetrics, RollingMetricSummary(p50: 2, p95: 4, max: 4, count: 4))
        XCTAssertEqual(store.consumerMetrics, RollingMetricSummary(p50: 4, p95: 8, max: 8, count: 4))
    }

    func testRollingWindowsEvictOldestValuesAtCapacity() {
        let (store, _) = performanceFixture(capacity: 3)
        for (index, value) in [1.0, 2, 3, 4].enumerated() { recordPerformance(store, sample: value, consumer: value * 10, at: Double(index)) }
        XCTAssertEqual(store.sampleMetrics, RollingMetricSummary(p50: 3, p95: 4, max: 4, count: 3))
        XCTAssertEqual(store.consumerMetrics, RollingMetricSummary(p50: 30, p95: 40, max: 40, count: 3))
    }

    func testClockRollbackResetsRollingWindows() {
        let (store, _) = performanceFixture()
        recordPerformance(store, sample: 100, consumer: 200, at: 10)
        recordPerformance(store, sample: 50, consumer: 100, at: 20)
        recordPerformance(store, sample: 1, consumer: 2, at: 5)
        XCTAssertEqual(store.sampleMetrics, RollingMetricSummary(p50: 1, p95: 1, max: 1, count: 1))
        XCTAssertEqual(store.consumerMetrics, RollingMetricSummary(p50: 2, p95: 2, max: 2, count: 1))
    }

    func testTickPublishesSelfMetricsSensorCountAndCadence() {
        let reader = PerformanceReader()
        let sampler = SelfMetricsSampler(reader: reader)
        let store = PerformanceStore(selfMetricsSampler: sampler)
        recordPerformance(store, sample: 1, consumer: 2, at: 0)
        recordPerformance(store, sample: 1, consumer: 2, at: 10)
        XCTAssertEqual(store.memoryBytes, 1_024)
        XCTAssertEqual(store.sensorCount, 85)
        XCTAssertEqual(store.cadenceSeconds, 2)
        XCTAssertEqual(reader.reads, 2)
    }

    func testTickPublishesLatestHistoryCounters() {
        var counters = TemperatureHistoryWriteCounters(batches: 2, bytes: 123, errors: 1)
        let store = PerformanceStore(historyCounters: { counters })
        recordPerformance(store, sample: 1, consumer: 2, at: 0)
        counters = TemperatureHistoryWriteCounters(batches: 3, bytes: 456, errors: 2)
        recordPerformance(store, sample: 1, consumer: 2, at: 10)
        XCTAssertEqual(store.historyCounters, counters)
    }

    func testCSVOffAddsNoReaders() {
        let actual: SystemSampleRequest = [.cpuLoad, .gpuUsage, .soc]
        XCTAssertEqual(AdditionalReaderBudget.csv(actual: actual, logging: [], existing: []), 0)
    }

    func testCSVUsageAndPowerAddThreeRequestedReaders() {
        let actual: SystemSampleRequest = [.cpuLoad, .gpuUsage, .soc]
        let logging: SystemSampleRequest = [.cpuLoad, .gpuUsage, .soc]
        XCTAssertEqual(AdditionalReaderBudget.csv(actual: actual, logging: logging, existing: []), 3)
    }

    func testSystemPageReadersAreNotDoubleCounted() {
        let readers: SystemSampleRequest = [.cpuLoad, .gpuUsage, .soc]
        XCTAssertEqual(AdditionalReaderBudget.csv(actual: readers, logging: readers, existing: readers), 0)
    }

    func testTickPublishesActualSessionReaderCount() {
        let store = PerformanceStore()
        store.recordTick(sampleMilliseconds: 1, consumerMilliseconds: 2, sensorCount: 85, interval: 2,
                         csvReaderCount: 2, sessionReaderCount: 3, at: 0)
        XCTAssertEqual(store.additionalReaderCounts, AdditionalReaderCounts(csv: 2, sessions: 3))
    }

    func testInactiveSessionAddsNoReaders() {
        XCTAssertEqual(AdditionalReaderBudget.sessions(actual: [], session: [], existing: []), 0)
    }

    func testActiveSessionAddsThreeAbsentReaders() {
        let readers: SystemSampleRequest = [.cpuLoad, .gpuUsage, .soc]
        XCTAssertEqual(AdditionalReaderBudget.sessions(actual: readers, session: readers, existing: []), 3)
    }

    func testSystemPageAddsNoAdditionalSessionReaders() {
        let readers: SystemSampleRequest = [.cpuLoad, .gpuUsage, .soc]
        XCTAssertEqual(AdditionalReaderBudget.sessions(actual: readers, session: readers, existing: readers), 0)
    }

    func testCSVOverlapCountsOnlyRemainingSessionReader() {
        let readers: SystemSampleRequest = [.cpuLoad, .gpuUsage, .soc]
        let existing: SystemSampleRequest = [.cpuLoad, .gpuUsage]
        XCTAssertEqual(AdditionalReaderBudget.sessions(actual: readers, session: readers, existing: existing), 1)
    }

    func testInvalidTickDurationsDoNotPolluteRollingMetrics() {
        let (store, _) = performanceFixture()
        recordPerformance(store, sample: .nan, consumer: .infinity, at: 0)
        recordPerformance(store, sample: -1, consumer: -2, at: 1)
        XCTAssertEqual(store.sampleMetrics.count, 0)
        XCTAssertEqual(store.consumerMetrics.count, 0)
        XCTAssertNil(store.sampleMetrics.p50)
    }
}
