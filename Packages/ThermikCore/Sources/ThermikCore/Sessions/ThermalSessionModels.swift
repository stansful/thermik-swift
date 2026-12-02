import Foundation

public enum ThermalSessionTrigger: String, Codable, Sendable, CaseIterable {
    case manual, alert, thermalPressure
}

public enum ThermalSessionState: String, Codable, Sendable {
    case active, completed, interrupted
}

public typealias ThermalSessionDiagnostics = @Sendable (UUID, BinarySegmentDiagnostic) -> Void

public enum ThermalSessionError: Error, Equatable {
    case invalidMetadata, invalidSample, invalidEvent, invalidSummary
    case sessionNotFound, sessionNotActive, sessionAlreadyExists, sessionActive
    case invalidState, invalidDirectory
}

public struct ThermalSessionMetadata: Equatable, Sendable {
    public let id: UUID
    public let start: Date
    public let end: Date?
    public let trigger: ThermalSessionTrigger
    public let state: ThermalSessionState
    public let machine: String
    public let chip: String
    public let fanMode: FanMode
    public let fanConfig: FanUserConfig
    public let isDamaged: Bool

    public init(id: UUID = UUID(), start: Date, end: Date? = nil, trigger: ThermalSessionTrigger,
                state: ThermalSessionState = .active, machine: String, chip: String,
                fanMode: FanMode, fanConfig: FanUserConfig, isDamaged: Bool = false) {
        self.id = id
        self.start = start
        self.end = end
        self.trigger = trigger
        self.state = state
        self.machine = machine
        self.chip = chip
        self.fanMode = fanMode
        self.fanConfig = fanConfig
        self.isDamaged = isDamaged
    }
}

public struct ThermalSessionSample: Equatable, Sendable {
    public let date: Date
    public let values: [SeriesID: Double]
    public let processes: [ProcessCPU]

    public init(date: Date, values: [SeriesID: Double] = [:], processes: [ProcessCPU] = []) {
        self.date = date
        self.values = values
        self.processes = processes
    }
}

public struct ThermalSessionEvent: Equatable, Sendable {
    public let date: Date
    public let kind: String
    public let detail: String?

    public init(date: Date, kind: String, detail: String? = nil) {
        self.date = date
        self.kind = kind
        self.detail = detail
    }
}

public struct ThermalSessionSummary: Equatable, Sendable {
    public let metadata: ThermalSessionMetadata
    public let sampleCount: Int
    public let eventCount: Int
    public let peakTemperature: Double?

    public init(metadata: ThermalSessionMetadata, sampleCount: Int, eventCount: Int, peakTemperature: Double?) {
        self.metadata = metadata
        self.sampleCount = sampleCount
        self.eventCount = eventCount
        self.peakTemperature = peakTemperature
    }
}

public struct ThermalSession: Equatable, Sendable {
    public let metadata: ThermalSessionMetadata
    public let samples: [ThermalSessionSample]
    public let events: [ThermalSessionEvent]

    public init(metadata: ThermalSessionMetadata, samples: [ThermalSessionSample], events: [ThermalSessionEvent]) {
        self.metadata = metadata
        self.samples = samples
        self.events = events
    }
}

struct ThermalSessionFinish: Equatable, Sendable {
    let end: Date
    let state: ThermalSessionState
    let sampleCount: Int
    let eventCount: Int
    let peakTemperature: Double?

    init(end: Date, state: ThermalSessionState, sampleCount: Int, eventCount: Int, peakTemperature: Double?) {
        self.end = end
        self.state = state
        self.sampleCount = sampleCount
        self.eventCount = eventCount
        self.peakTemperature = peakTemperature
    }
}
