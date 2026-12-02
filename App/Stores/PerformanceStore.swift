import Foundation
import Observation
import ThermikCore

struct RollingMetricSummary: Equatable, Sendable {
    let p50: Double?
    let p95: Double?
    let max: Double?
    let count: Int

    static let empty = RollingMetricSummary(p50: nil, p95: nil, max: nil, count: 0)
}

private struct RollingMetricWindow {
    let capacity: Int
    private var values: [Double] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    mutating func append(_ value: Double) {
        if values.count == capacity { values.removeFirst() }
        values.append(value)
    }

    mutating func removeAll() {
        values.removeAll()
    }

    var summary: RollingMetricSummary {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .empty }
        return RollingMetricSummary(p50: percentile(sorted, 0.50), p95: percentile(sorted, 0.95),
                                    max: sorted.last, count: sorted.count)
    }

    private func percentile(_ sorted: [Double], _ quantile: Double) -> Double {
        let rank = Int((Double(sorted.count) * quantile).rounded(.up))
        return sorted[max(0, min(sorted.count - 1, rank - 1))]
    }
}

struct TemperatureHistoryWriteCounters: Equatable, Sendable {
    var batches: UInt64
    var bytes: UInt64
    var errors: UInt64

    static let zero = TemperatureHistoryWriteCounters(batches: 0, bytes: 0, errors: 0)
}

struct AdditionalReaderCounts: Equatable, Sendable {
    let csv: Int
    let sessions: Int
}

enum AdditionalReaderBudget {
    static func csv(actual: SystemSampleRequest, logging: SystemSampleRequest, existing: SystemSampleRequest) -> Int {
        actual.intersection(logging).subtracting(existing).rawValue.nonzeroBitCount
    }

    static func sessions(actual: SystemSampleRequest, session: SystemSampleRequest, existing: SystemSampleRequest) -> Int {
        actual.intersection(session).subtracting(existing).rawValue.nonzeroBitCount
    }
}

@MainActor @Observable final class PerformanceStore {
    @ObservationIgnored private let selfMetricsSampler: SelfMetricsSampler
    @ObservationIgnored private let historyCounterSource: @MainActor () -> TemperatureHistoryWriteCounters
    @ObservationIgnored private var sampleWindow: RollingMetricWindow
    @ObservationIgnored private var consumerWindow: RollingMetricWindow
    @ObservationIgnored private var lastTickAt: TimeInterval?
    private(set) var sampleMetrics: RollingMetricSummary = .empty
    private(set) var consumerMetrics: RollingMetricSummary = .empty
    private(set) var cpuPercent: Double?
    private(set) var memoryBytes: UInt64?
    private(set) var sensorCount = 0
    private(set) var cadenceSeconds: TimeInterval = 0
    private(set) var historyCounters: TemperatureHistoryWriteCounters = .zero
    private(set) var additionalReaderCounts = AdditionalReaderCounts(csv: 0, sessions: 0)

    init(selfMetricsSampler: SelfMetricsSampler = SelfMetricsSampler(), windowCapacity: Int = 120,
         historyCounters: @escaping @MainActor () -> TemperatureHistoryWriteCounters = { .zero }) {
        self.selfMetricsSampler = selfMetricsSampler
        self.historyCounterSource = historyCounters
        sampleWindow = RollingMetricWindow(capacity: windowCapacity)
        consumerWindow = RollingMetricWindow(capacity: windowCapacity)
    }

    func recordTick(sampleMilliseconds: Double, consumerMilliseconds: Double, sensorCount: Int,
                    interval: TimeInterval, csvReaderCount: Int = 0, sessionReaderCount: Int,
                    at timestamp: TimeInterval) {
        guard timestamp.isFinite else { return }
        resetWindowsIfNeeded(at: timestamp)
        appendDurations(sampleMilliseconds, consumerMilliseconds)
        updateSelfMetrics(at: timestamp)
        self.sensorCount = max(0, sensorCount)
        cadenceSeconds = interval.isFinite && interval >= 0 ? interval : 0
        historyCounters = historyCounterSource()
        additionalReaderCounts = AdditionalReaderCounts(csv: max(0, csvReaderCount), sessions: max(0, sessionReaderCount))
    }

    private func resetWindowsIfNeeded(at timestamp: TimeInterval) {
        let rolledBack = lastTickAt.map { timestamp < $0 } ?? false
        lastTickAt = timestamp
        guard rolledBack else { return }
        sampleWindow.removeAll()
        consumerWindow.removeAll()
    }

    private func appendDurations(_ sample: Double, _ consumer: Double) {
        if isValid(sample) { sampleWindow.append(sample) }
        if isValid(consumer) { consumerWindow.append(consumer) }
        sampleMetrics = sampleWindow.summary
        consumerMetrics = consumerWindow.summary
    }

    private func isValid(_ value: Double) -> Bool {
        value.isFinite && value >= 0
    }

    private func updateSelfMetrics(at timestamp: TimeInterval) {
        let snapshot = selfMetricsSampler.sample(at: timestamp)
        cpuPercent = snapshot.cpuPercent
        memoryBytes = snapshot.memoryBytes
    }
}
