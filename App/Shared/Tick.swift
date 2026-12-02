// Tick.swift — Thermik (MIT). One sampling tick fanned out to all consumers.
import Foundation
import ThermikCore

struct Tick: Sendable {
    let sequence: UInt64
    let date: Date
    /// Seconds since the previous tick (nominal interval on the first tick / after wake).
    let dt: TimeInterval
    let sensors: SensorFrame
    /// nil when the system sampler did not run this tick (its cadence is slower).
    let system: SystemFrame?
    let isFirstAfterWake: Bool
    /// Session-only top-five process results; nil when no process reader ran for this tick.
    let topProcesses: [ProcessCPU]?

    init(sequence: UInt64, date: Date, dt: TimeInterval, sensors: SensorFrame, system: SystemFrame?,
         isFirstAfterWake: Bool, topProcesses: [ProcessCPU]? = nil) {
        self.sequence = sequence
        self.date = date
        self.dt = dt
        self.sensors = sensors
        self.system = system
        self.isFirstAfterWake = isFirstAfterWake
        self.topProcesses = topProcesses
    }
}

/// Registered with SamplingCoordinator in a FIXED order (SPEC §2.3.3). Called on the main actor once per tick.
/// Must be cheap (< 1 ms), must not await, must not throw. Later consumers may read earlier stores.
@MainActor protocol TickConsumer: AnyObject {
    func consume(_ tick: Tick)
}
