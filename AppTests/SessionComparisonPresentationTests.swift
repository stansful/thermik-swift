import Foundation
@testable import ThermikCore
import XCTest

private let comparisonPresentationA = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
private let comparisonPresentationB = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!

private func comparisonPresentationSample(_ second: TimeInterval, _ values: [SeriesID: Double]) -> ThermalSessionSample {
    ThermalSessionSample(date: Date(timeIntervalSince1970: second), values: values)
}

private func comparisonPresentationSession(id: UUID = comparisonPresentationA, start: Double = 0, end: Double = 10,
        state: ThermalSessionState = .completed, machine: String = "MacTest", chip: String = "TestChip",
        config: FanUserConfig = FanUserConfig(), samples: [ThermalSessionSample]? = nil, damaged: Bool = false) -> ThermalSession {
    let metadata = ThermalSessionMetadata(id: id, start: Date(timeIntervalSince1970: start),
        end: state == .active ? nil : Date(timeIntervalSince1970: end), trigger: .manual, state: state,
        machine: machine, chip: chip, fanMode: config.mode, fanConfig: config, isDamaged: damaged)
    let values = samples ?? [comparisonPresentationSample(start, [.aggregate(.socHottest): 50])]
    return ThermalSession(metadata: metadata, samples: values, events: [])
}

private func comparisonPresentationSummary(_ session: ThermalSession) -> ThermalSessionSummary {
    ThermalSessionSummary(metadata: session.metadata, sampleCount: session.samples.count, eventCount: 0,
                          peakTemperature: nil)
}

private func comparisonPresentation(_ first: ThermalSession, _ second: ThermalSession) throws -> SessionComparisonPresentation {
    try SessionComparisonPresentation(first: first, second: second, thresholdC: 50)
}

@MainActor final class SessionComparisonPresentationTests: XCTestCase {
    func testSelectionIncludesOnlyCompletedSessionsAndMatchingDistinctSecond() throws {
        let first = comparisonPresentationSession(), second = comparisonPresentationSession(id: comparisonPresentationB)
        let active = comparisonPresentationSession(state: .active), other = comparisonPresentationSession(chip: "Other")
        let summaries = [first, second, active, other].map(comparisonPresentationSummary)
        XCTAssertEqual(SessionComparisonPresentation.firstOptions(summaries).map { $0.metadata.id },
                       [first, second, other].map { $0.metadata.id })
        let options = SessionComparisonPresentation.secondOptions(summaries, first: first.metadata.id)
        XCTAssertEqual(options.map { $0.metadata.id }, [second.metadata.id])
    }

    func testDamagedCompletedSessionIsExcludedFromSelection() {
        let damaged = comparisonPresentationSession(damaged: true)
        let valid = comparisonPresentationSession(id: comparisonPresentationB)
        let options = SessionComparisonPresentation.firstOptions([damaged, valid].map(comparisonPresentationSummary))
        XCTAssertEqual(options.map { $0.metadata.id }, [valid.metadata.id])
    }

    func testConfigurationLabelsComeFromImmutableSnapshots() throws {
        var config = FanUserConfig(); config.mode = .curve; config.curveAC = FanPresets.curve(.cool)
        let first = comparisonPresentationSession(config: config), second = comparisonPresentationSession(id: comparisonPresentationB)
        let presentation = try comparisonPresentation(first, second)
        XCTAssertEqual(presentation.configurationLabels[0], "Curve · Cool")
        XCTAssertEqual(presentation.configurationLabels[1], "Auto · Balanced")
    }

    func testMissingSocHottestShowsUnavailableAndSuppressesTemperatureOverlay() throws {
        let first = comparisonPresentationSession(samples: [comparisonPresentationSample(0, [.sensor(.smc("Tp01")): 99])])
        let second = comparisonPresentationSession(id: comparisonPresentationB)
        let presentation = try comparisonPresentation(first, second)
        let row = try XCTUnwrap(presentation.rows().first { $0.id == "temperature.peak" })
        XCTAssertEqual(row.first, String(localized: "Not available")); XCTAssertEqual(row.second, row.first)
        XCTAssertNil(presentation.temperatureChart())
    }

    func testTemperatureOverlayUsesSocHottestFromBothWithRelativeTime() throws {
        let firstSamples = [comparisonPresentationSample(0, [.aggregate(.socHottest): 50, .sensor(.smc("Tp01")): 900]),
                            comparisonPresentationSample(10, [.aggregate(.socHottest): 60])]
        let secondSamples = [comparisonPresentationSample(100, [.aggregate(.socHottest): 55]),
                             comparisonPresentationSample(105, [.aggregate(.socHottest): 65])]
        let first = comparisonPresentationSession(samples: firstSamples)
        let second = comparisonPresentationSession(id: comparisonPresentationB, start: 100, end: 110, samples: secondSamples)
        let chart = try XCTUnwrap(try comparisonPresentation(first, second).temperatureChart())
        XCTAssertEqual(chart.series.map { $0.points.map(\.value) }, [[50, 60], [55, 65]])
        XCTAssertEqual(chart.series.map { $0.points.map(\.seconds) }, [[0, 10], [0, 5]])
    }

    func testZeroRPMRemainsZeroWhileFanlessIsUnavailable() throws {
        let zero = comparisonPresentationSession(samples: [comparisonPresentationSample(0, [.fanRPM(0): 0])])
        let fanless = comparisonPresentationSession(id: comparisonPresentationB)
        let presentation = try comparisonPresentation(zero, fanless)
        let row = try XCTUnwrap(presentation.rows().first { $0.id == "fan.average" })
        XCTAssertEqual(row.first, ThermikFormat.rpmWithUnit(0)); XCTAssertEqual(row.second, String(localized: "Not available"))
    }

    func testLoadedResultIsHiddenImmediatelyWhenSelectionChanges() throws {
        let first = comparisonPresentationSession(), second = comparisonPresentationSession(id: comparisonPresentationB)
        let loaded = SessionComparisonLoaded(firstID: comparisonPresentationA, secondID: comparisonPresentationB,
                                             first: first, second: second)
        XCTAssertNotNil(loaded.presentation(firstID: comparisonPresentationA, secondID: comparisonPresentationB, thresholdC: 50))
        XCTAssertNil(loaded.presentation(firstID: comparisonPresentationA, secondID: UUID(), thresholdC: 50))
    }

    func testSelectionMismatchDoesNotShowComparisonErrorWhileLoading() {
        let first = comparisonPresentationSession(), second = comparisonPresentationSession(id: comparisonPresentationB)
        let loaded = SessionComparisonLoaded(firstID: comparisonPresentationA, secondID: comparisonPresentationB,
                                             first: first, second: second)
        XCTAssertFalse(loaded.showsError(firstID: comparisonPresentationA, secondID: UUID(), thresholdC: 50))
        XCTAssertFalse(loaded.showsError(firstID: comparisonPresentationA, secondID: comparisonPresentationB, thresholdC: 50))
    }

    func testMatchingInvalidLoadedPairShowsComparisonError() {
        let invalid = comparisonPresentationSession(end: 0), second = comparisonPresentationSession(id: comparisonPresentationB)
        let loaded = SessionComparisonLoaded(firstID: comparisonPresentationA, secondID: comparisonPresentationB,
                                             first: invalid, second: second)
        XCTAssertTrue(loaded.showsError(firstID: comparisonPresentationA, secondID: comparisonPresentationB, thresholdC: 50))
    }

    func testCaveatNamesWorkloadAndAmbientLimitsWithoutTuningClaim() {
        let caveat = SessionComparisonPresentation.caveat
        XCTAssertTrue(caveat.contains("workloads") && caveat.contains("ambient"))
        XCTAssertTrue(caveat.contains("No automatic tuning"))
    }
}
