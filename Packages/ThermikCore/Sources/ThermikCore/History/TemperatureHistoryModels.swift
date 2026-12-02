import Foundation

public struct TemperatureBucket: Equatable, Sendable {
    public let series: SeriesID
    public let start: Date
    public let min: Float
    public let avg: Float
    public let max: Float
    public let count: UInt32

    public init(series: SeriesID, start: Date, min: Float, avg: Float, max: Float, count: UInt32) {
        self.series = series
        self.start = start
        self.min = min
        self.avg = avg
        self.max = max
        self.count = count
    }
}

public enum TemperatureHistoryError: Error, Equatable {
    case unsupportedSeries
    case conflictingBucket
    case invalidBucket
    case invalidPayload
    case unsupportedVersion
    case stringTooLong
    case tooManySeries
}

extension SeriesID {
    public var exportKey: String {
        switch self {
        case .sensor(let id): id.description
        case .aggregate(let kind): "aggregate:\(kind.rawValue)"
        case .fanRPM(let index): "fan\(index)_rpm"
        case .fanTarget(let index): "fan\(index)_target"
        case .power(let channel): "power:\(channel.rawValue)"
        case .cpuUsage: "cpu_usage"
        case .gpuUsage: "gpu_usage"
        case .pressure: "thermal_pressure"
        }
    }

    var isTemperatureHistorySeries: Bool {
        switch self {
        case .sensor, .aggregate: true
        case .fanRPM, .fanTarget, .power, .cpuUsage, .gpuUsage, .pressure: false
        }
    }

    init?(temperatureExportKey: String) {
        let prefix = "aggregate:"
        if temperatureExportKey.hasPrefix(prefix) {
            guard let kind = AggregateKind(rawValue: String(temperatureExportKey.dropFirst(prefix.count))) else { return nil }
            self = .aggregate(kind)
            return
        }
        guard let sensor = SensorID(temperatureExportKey) else { return nil }
        self = .sensor(sensor)
    }
}
