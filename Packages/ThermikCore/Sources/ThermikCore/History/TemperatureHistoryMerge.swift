import Foundation

public enum TemperatureHistoryMerge {
    private static let persistedDuration: TimeInterval = 60

    public static func samples(persistent: [TemperatureBucket], live: [Sample]) -> [Sample] {
        let cut = persistedThrough(persistent)
        let restored = persistent.map { Sample(time: midpoint($0), value: $0.avg) }
        return (restored + live.filter { isLive($0.time, atOrAfter: cut) }).sorted { $0.time < $1.time }
    }

    public static func buckets(persistent: [TemperatureBucket], live: [Bucket]) -> [Bucket] {
        let cut = persistedThrough(persistent)
        let restored = persistent.map(persistentBucket)
        return (restored + live.filter { isLive($0.time, atOrAfter: cut) }).sorted { $0.time < $1.time }
    }

    public static func stats(persistent: [TemperatureBucket], live: [Bucket]) -> SeriesStats? {
        let merged = buckets(persistent: persistent, live: live)
        let count = merged.reduce(0) { $0 + $1.count }
        guard count > 0, let minimum = merged.map(\.min).min(), let maximum = merged.map(\.max).max() else { return nil }
        let sum = merged.reduce(0.0) { $0 + Double($1.avg) * Double($1.count) }
        return SeriesStats(min: minimum, avg: Float(sum / Double(count)), max: maximum, count: count)
    }

    private static func persistedThrough(_ buckets: [TemperatureBucket]) -> Date? {
        buckets.lazy.map { $0.start.addingTimeInterval(persistedDuration) }.max()
    }

    private static func midpoint(_ bucket: TemperatureBucket) -> Date {
        bucket.start.addingTimeInterval(persistedDuration / 2)
    }

    private static func persistentBucket(_ bucket: TemperatureBucket) -> Bucket {
        Bucket(time: midpoint(bucket), min: bucket.min, avg: bucket.avg, max: bucket.max, count: Int(bucket.count))
    }

    private static func isLive(_ date: Date, atOrAfter cut: Date?) -> Bool {
        guard let cut else { return true }
        return date >= cut
    }
}
