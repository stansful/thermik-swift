import Foundation

public enum ThermalSessionComparisonError: Error, Equatable {
    case notCompleted, damaged, machineMismatch, chipMismatch, invalidDuration, invalidThreshold, invalidIdentity
}

public struct ThermalSessionComparison: Equatable, Sendable {
    public struct ValueSummary: Equatable, Sendable {
        public let average: Double?
        public let peak: Double
    }

    public struct TemperatureSummary: Equatable, Sendable {
        public let peakC: Double
        public let averageC: Double?
        public let timeAboveThreshold: TimeInterval?
    }

    public struct FanSummary: Equatable, Sendable {
        public let averageRPM: Double?
        public let peakRPM: Double
        public let timeAtMaximum: TimeInterval?
    }

    public struct Metrics: Equatable, Sendable {
        public let temperature: TemperatureSummary?
        public let fan: FanSummary?
        public let pressureDurations: [ThermalPressure: TimeInterval]?
        public let power: [PowerChannel: ValueSummary]
        public let cpuUsage: ValueSummary?
        public let gpuUsage: ValueSummary?
    }

    public let first: Metrics
    public let second: Metrics
    public let thresholdC: Double

    public static func compare(_ first: ThermalSession, _ second: ThermalSession,
                               thresholdC: Double) throws -> ThermalSessionComparison {
        try validate(first, second, thresholdC: thresholdC)
        let left = SessionSamples(session: first), right = SessionSamples(session: second)
        let temperatures = TemperaturePair(left: left, right: right, thresholdC: thresholdC)
        return ThermalSessionComparison(first: metrics(left, temperature: temperatures.first),
            second: metrics(right, temperature: temperatures.second), thresholdC: thresholdC)
    }

    private static func validate(_ first: ThermalSession, _ second: ThermalSession, thresholdC: Double) throws {
        guard thresholdC.isFinite else { throw ThermalSessionComparisonError.invalidThreshold }
        try validate(first); try validate(second)
        guard first.metadata.machine == second.metadata.machine else { throw ThermalSessionComparisonError.machineMismatch }
        guard first.metadata.chip == second.metadata.chip else { throw ThermalSessionComparisonError.chipMismatch }
    }

    private static func validate(_ session: ThermalSession) throws {
        guard !session.metadata.isDamaged else { throw ThermalSessionComparisonError.damaged }
        guard session.metadata.state == .completed, let end = session.metadata.end else {
            throw ThermalSessionComparisonError.notCompleted
        }
        let duration = end.timeIntervalSince(session.metadata.start)
        guard duration.isFinite && duration > 0 else { throw ThermalSessionComparisonError.invalidDuration }
        try validateIdentity(session.metadata)
    }

    private static func validateIdentity(_ metadata: ThermalSessionMetadata) throws {
        try validateIdentity(metadata.machine); try validateIdentity(metadata.chip)
    }

    private static func validateIdentity(_ value: String) throws {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty && normalized != "unknown" && normalized != "unavailable" else {
            throw ThermalSessionComparisonError.invalidIdentity
        }
    }

    private static func metrics(_ samples: SessionSamples, temperature: TemperatureSummary?) -> Metrics {
        Metrics(temperature: temperature, fan: FanSummaryBuilder.make(samples.fans),
            pressureDurations: samples.pressureDurations, power: samples.powerSummaries,
            cpuUsage: samples.series(.cpuUsage).valueSummary, gpuUsage: samples.series(.gpuUsage).valueSummary)
    }
}

private struct MetricInterval {
    let start: Date
    var end: Date
    let value: Double
}

private struct MetricSeries {
    let values: [Double]
    let intervals: [MetricInterval]

    init(samples: [ThermalSessionSample], id: SeriesID, end: Date) {
        values = samples.compactMap { $0.values[id] }.filter(\.isFinite)
        intervals = samples.indices.compactMap { Self.interval(samples, index: $0, id: id, end: end) }
    }

    var valueSummary: ThermalSessionComparison.ValueSummary? {
        guard let peak = values.max() else { return nil }
        return ThermalSessionComparison.ValueSummary(average: weightedAverage, peak: peak)
    }

    var weightedAverage: Double? {
        let duration = intervals.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) }
        guard duration > 0 else { return nil }
        return intervals.reduce(0.0) { $0 + $1.value * $1.end.timeIntervalSince($1.start) } / duration
    }

    func duration(where predicate: (Double) -> Bool) -> TimeInterval {
        intervals.filter { predicate($0.value) }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
    }

    private static func interval(_ samples: [ThermalSessionSample], index: Int,
                                 id: SeriesID, end: Date) -> MetricInterval? {
        let sample = samples[index]
        guard let value = sample.values[id], value.isFinite else { return nil }
        let next = index + 1 < samples.count ? samples[index + 1].date : end
        guard next > sample.date else { return nil }
        return MetricInterval(start: sample.date, end: next, value: value)
    }
}

private struct SessionSamples {
    let samples: [ThermalSessionSample]
    let end: Date

    init(session: ThermalSession) {
        let start = session.metadata.start
        samples = session.samples.filter { $0.date >= start && $0.date <= (session.metadata.end ?? start) }
            .sorted { $0.date < $1.date }
        end = session.metadata.end ?? start
    }

    func series(_ id: SeriesID) -> MetricSeries {
        MetricSeries(samples: samples, id: id, end: end)
    }

    var fans: [MetricSeries] {
        fanIndices.map { series(.fanRPM($0)) }
    }

    var fanIndices: [Int] {
        let ids = samples.flatMap { $0.values.keys }
        return Set(ids.compactMap(Self.fanIndex)).sorted()
    }

    var powerSummaries: [PowerChannel: ThermalSessionComparison.ValueSummary] {
        var result: [PowerChannel: ThermalSessionComparison.ValueSummary] = [:]
        for channel in PowerChannel.allCases { addPower(channel, to: &result) }
        return result
    }

    var pressureDurations: [ThermalPressure: TimeInterval]? {
        var result: [ThermalPressure: TimeInterval] = [:]
        for interval in series(.pressure).intervals { addPressure(interval, to: &result) }
        return result.isEmpty ? nil : result
    }

    private static func fanIndex(_ id: SeriesID) -> Int? {
        guard case .fanRPM(let index) = id else { return nil }
        return index
    }

    private func addPower(_ channel: PowerChannel,
                          to result: inout [PowerChannel: ThermalSessionComparison.ValueSummary]) {
        result[channel] = series(.power(channel)).valueSummary
    }

    private func addPressure(_ interval: MetricInterval, to result: inout [ThermalPressure: TimeInterval]) {
        guard let raw = UInt64(exactly: interval.value), let pressure = ThermalPressure(rawValue: raw) else { return }
        result[pressure, default: 0] += interval.end.timeIntervalSince(interval.start)
    }
}

private struct TemperaturePair {
    let first: ThermalSessionComparison.TemperatureSummary?
    let second: ThermalSessionComparison.TemperatureSummary?

    init(left: SessionSamples, right: SessionSamples, thresholdC: Double) {
        let first = Self.summary(left.series(.aggregate(.socHottest)), thresholdC: thresholdC)
        let second = Self.summary(right.series(.aggregate(.socHottest)), thresholdC: thresholdC)
        let available = first != nil && second != nil
        self.first = available ? first : nil; self.second = available ? second : nil
    }

    private static func summary(_ series: MetricSeries, thresholdC: Double) -> ThermalSessionComparison.TemperatureSummary? {
        guard let peak = series.values.max() else { return nil }
        let above = series.intervals.isEmpty ? nil : series.duration { $0 > thresholdC }
        return ThermalSessionComparison.TemperatureSummary(peakC: peak, averageC: series.weightedAverage,
                                                           timeAboveThreshold: above)
    }
}

private struct FanSummaryBuilder {
    static func make(_ series: [MetricSeries]) -> ThermalSessionComparison.FanSummary? {
        let values = series.flatMap(\.values)
        guard let peak = values.max() else { return nil }
        return ThermalSessionComparison.FanSummary(averageRPM: average(series), peakRPM: peak,
                                                   timeAtMaximum: maximumDuration(series, peak: peak))
    }

    private static func average(_ series: [MetricSeries]) -> Double? {
        let intervals = series.flatMap(\.intervals)
        let duration = intervals.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) }
        guard duration > 0 else { return nil }
        return intervals.reduce(0.0) { $0 + $1.value * $1.end.timeIntervalSince($1.start) } / duration
    }

    private static func maximumDuration(_ series: [MetricSeries], peak: Double) -> TimeInterval? {
        guard series.contains(where: { !$0.intervals.isEmpty }) else { return nil }
        let intervals = series.flatMap(\.intervals).filter { $0.value == peak }
        return mergedDuration(intervals)
    }

    private static func mergedDuration(_ intervals: [MetricInterval]) -> TimeInterval {
        let sorted = intervals.sorted { $0.start < $1.start }
        guard var current = sorted.first else { return 0 }
        var total: TimeInterval = 0
        for next in sorted.dropFirst() { merge(next, into: &current, total: &total) }
        return total + current.end.timeIntervalSince(current.start)
    }

    private static func merge(_ next: MetricInterval, into current: inout MetricInterval, total: inout TimeInterval) {
        guard next.start > current.end else { current.end = max(current.end, next.end); return }
        total += current.end.timeIntervalSince(current.start)
        current = next
    }
}
