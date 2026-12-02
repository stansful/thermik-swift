import Foundation
import Testing
@testable import ThermikCore

private func comparisonDate(_ second: TimeInterval) -> Date {
    Date(timeIntervalSince1970: second)
}

private func comparisonSample(_ second: TimeInterval, _ values: [SeriesID: Double]) -> ThermalSessionSample {
    ThermalSessionSample(date: comparisonDate(second), values: values)
}

private func comparisonSession(state: ThermalSessionState = .completed, machine: String = "MacTest",
                               chip: String = "TestChip", end: TimeInterval = 10,
                               samples: [ThermalSessionSample]? = nil) -> ThermalSession {
    let metadata = ThermalSessionMetadata(start: comparisonDate(0), end: state == .active ? nil : comparisonDate(end),
        trigger: .manual, state: state, machine: machine, chip: chip, fanMode: .curve, fanConfig: FanUserConfig())
    let defaultSamples = [comparisonSample(0, [.aggregate(.socHottest): 50])]
    return ThermalSession(metadata: metadata, samples: samples ?? defaultSamples, events: [])
}

private func compared(_ first: ThermalSession, _ second: ThermalSession,
                      threshold: Double = 50) throws -> ThermalSessionComparison {
    try ThermalSessionComparison.compare(first, second, thresholdC: threshold)
}

@Suite("ThermalSessionComparisonTests") struct ThermalSessionComparisonTests {
    @Test func temperatureIsTimeWeightedStrictlyThresholdedAndExcludesPreRoll() throws {
        let samples = [comparisonSample(-5, [.aggregate(.socHottest): 500]),
            comparisonSample(0, [.aggregate(.socHottest): 50, .sensor(.smc("Tp01")): 900]),
            comparisonSample(9, [.aggregate(.socHottest): 100]), comparisonSample(10, [.aggregate(.socHottest): 50])]
        let result = try compared(comparisonSession(samples: samples), comparisonSession())
        let temperature = try #require(result.first.temperature)
        #expect(temperature.averageC == 55 && temperature.peakC == 100)
        #expect(temperature.timeAboveThreshold == 1 && result.second.temperature?.timeAboveThreshold == 0)
    }

    @Test func missingSocHottestMakesTemperatureUnavailableForBothSessions() throws {
        let sensorOnly = [comparisonSample(0, [.sensor(.smc("Tp01")): 99])]
        let result = try compared(comparisonSession(samples: sensorOnly), comparisonSession())
        #expect(result.first.temperature == nil && result.second.temperature == nil)
    }

    @Test func fanAveragePeakAndMaximumDurationUseActualRPMWithoutDoubleCountingOverlap() throws {
        let samples = [comparisonSample(0, [.fanRPM(0): 1_000, .fanRPM(1): 2_000]),
            comparisonSample(5, [.fanRPM(0): 3_000, .fanRPM(1): 3_000]), comparisonSample(10, [:])]
        let result = try compared(comparisonSession(samples: samples), comparisonSession())
        let fan = try #require(result.first.fan)
        #expect(fan.averageRPM == 2_250 && fan.peakRPM == 3_000 && fan.timeAtMaximum == 5)
        #expect(result.second.fan == nil)
    }

    @Test func fanlessAndZeroRPMAreDifferentFromUnavailable() throws {
        let zero = [comparisonSample(0, [.fanRPM(0): 0])]
        let result = try compared(comparisonSession(samples: zero), comparisonSession())
        #expect(result.first.fan?.averageRPM == 0 && result.first.fan?.timeAtMaximum == 10)
        #expect(result.second.fan == nil)
    }

    @Test func usagePowerAndPressureUseOnlyAvailableMetrics() throws {
        let samples = [comparisonSample(0, [.cpuUsage: 25, .power(.systemTotal): 10, .pressure: 0]),
            comparisonSample(5, [.cpuUsage: 75, .power(.systemTotal): 30, .pressure: 2]),
            comparisonSample(10, [.pressure: 1])]
        let result = try compared(comparisonSession(samples: samples), comparisonSession())
        #expect(result.first.cpuUsage?.average == 50 && result.first.cpuUsage?.peak == 75)
        #expect(result.first.power[.systemTotal]?.average == 20 && result.first.power[.systemTotal]?.peak == 30)
        #expect(result.first.pressureDurations?[.nominal] == 5 && result.first.pressureDurations?[.heavy] == 5)
        #expect(result.second.cpuUsage == nil && result.second.power.isEmpty && result.second.pressureDurations == nil)
    }

    @Test func missingIntervalsDoNotBecomeZeroDurationAverages() throws {
        let instantOnly = [comparisonSample(10, [.aggregate(.socHottest): 80, .cpuUsage: 40])]
        let result = try compared(comparisonSession(samples: instantOnly), comparisonSession())
        #expect(result.first.temperature?.peakC == 80 && result.first.temperature?.averageC == nil)
        #expect(result.first.temperature?.timeAboveThreshold == nil && result.first.cpuUsage?.average == nil)
    }

    @Test(arguments: [ThermalSessionState.active, .interrupted]) func incompleteSessionsAreRejected(state: ThermalSessionState) {
        #expect(throws: ThermalSessionComparisonError.notCompleted) {
            try compared(comparisonSession(state: state), comparisonSession())
        }
    }

    @Test func differentMachineOrChipIsRejected() {
        #expect(throws: ThermalSessionComparisonError.machineMismatch) {
            try compared(comparisonSession(machine: "Other"), comparisonSession())
        }
        #expect(throws: ThermalSessionComparisonError.chipMismatch) {
            try compared(comparisonSession(chip: "Other"), comparisonSession())
        }
    }

    @Test(arguments: ["", " ", "unknown", "UNKNOWN", "unavailable"])
    func unavailableSessionIdentitiesAreRejected(identity: String) {
        #expect(throws: ThermalSessionComparisonError.self) {
            try compared(comparisonSession(machine: identity), comparisonSession(machine: identity))
        }
        #expect(throws: ThermalSessionComparisonError.self) {
            try compared(comparisonSession(chip: identity), comparisonSession(chip: identity))
        }
    }

    @Test(arguments: [0.0, -1.0]) func nonPositiveSessionDurationIsRejected(end: Double) {
        #expect(throws: ThermalSessionComparisonError.invalidDuration) {
            try compared(comparisonSession(end: end), comparisonSession())
        }
    }

    @Test(arguments: [Double.nan, .infinity]) func nonFiniteThresholdIsRejected(threshold: Double) {
        #expect(throws: ThermalSessionComparisonError.invalidThreshold) {
            try compared(comparisonSession(), comparisonSession(), threshold: threshold)
        }
    }
}
