import Foundation

public struct TemperatureHistoryAccumulator: Sendable {
    private struct Key: Hashable, Sendable {
        let series: SeriesID
        let start: Date
    }

    private struct Partial: Sendable {
        var minimum: Double
        var maximum: Double
        var sum: Double
        var count: UInt32

        init(value: Double) {
            minimum = value
            maximum = value
            sum = value
            count = 1
        }

        mutating func add(_ value: Double) {
            minimum = Swift.min(minimum, value)
            maximum = Swift.max(maximum, value)
            sum += value
            count += count == UInt32.max ? 0 : 1
        }

        func bucket(series: SeriesID, start: Date) -> TemperatureBucket {
            TemperatureBucket(series: series, start: start, min: Float(minimum), avg: Float(sum / Double(count)),
                              max: Float(maximum), count: count)
        }
    }

    private var partials: [Key: Partial] = [:]
    private var lastDate: Date?

    public init() {}

    public mutating func record(_ values: [SeriesID: Double], at date: Date) {
        guard date.timeIntervalSince1970.isFinite else { return }
        resetAfterRollback(to: date)
        for (series, value) in values { record(value, series: series, at: date) }
        lastDate = date
    }

    public mutating func takeCompletedBuckets(before date: Date) -> [TemperatureBucket] {
        let completed = partials.filter { $0.key.start.addingTimeInterval(60) <= date }
        for key in completed.keys { partials.removeValue(forKey: key) }
        return completed.map { $0.value.bucket(series: $0.key.series, start: $0.key.start) }.sorted(by: Self.precedes)
    }

    public mutating func reset() {
        partials.removeAll()
        lastDate = nil
    }

    private mutating func resetAfterRollback(to date: Date) {
        guard let lastDate, date < lastDate else { return }
        reset()
    }

    private mutating func record(_ value: Double, series: SeriesID, at date: Date) {
        guard series.isTemperatureHistorySeries, value.isFinite else { return }
        let start = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 60) * 60)
        let key = Key(series: series, start: start)
        guard var partial = partials[key] else { partials[key] = Partial(value: value); return }
        partial.add(value)
        partials[key] = partial
    }

    private static func precedes(_ lhs: TemperatureBucket, _ rhs: TemperatureBucket) -> Bool {
        lhs.start == rhs.start ? lhs.series.exportKey < rhs.series.exportKey : lhs.start < rhs.start
    }
}
