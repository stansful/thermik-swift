import Foundation
import ThermikCore
import XCTest

private actor PresentationExportGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func open() { continuation?.resume(); continuation = nil }
}

private enum PresentationExportError: Error { case injected }

private func presentationWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private func presentationDate() -> Date {
    ISO8601DateFormatter().date(from: "2026-11-20T15:30:00Z")!
}

@MainActor final class PersistentHistoryPresentationTests: XCTestCase {
    func testAbsentTemperatureHistorySettingDefaultsOn() {
        let suite = "ThermikTests.HistoryPresentation." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(TemperatureHistorySettings.isEnabled(in: defaults))
    }

    func testExplicitFalseTemperatureHistorySettingSurvivesDecode() {
        let suite = "ThermikTests.HistoryPresentation." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: TemperatureHistorySettings.enabledKey)
        XCTAssertFalse(TemperatureHistorySettings.isEnabled(in: defaults))
    }

    func testDemoHistoryLocationIsTemporaryAndBundleScoped() {
        let temporary = URL(fileURLWithPath: "/tmp/isolated", isDirectory: true)
        let location = TemperatureHistoryLocation.demo(temporary: temporary, bundleIdentifier: "example.Task4Demo")
        XCTAssertEqual(location.path, "/tmp/isolated/ThermikHistoryDemo/example.Task4Demo/TemperatureHistory")
    }

    func testLongRangeTitles() {
        XCTAssertEqual(HistoryChartPresentation.rangeTitle(.d7), "7 d")
        XCTAssertEqual(HistoryChartPresentation.rangeTitle(.d30), "30 d")
    }

    func testLongRangeAxisUsesDayAndMonth() {
        let label = HistoryChartPresentation.axisLabel(presentationDate(), window: .d7,
                                                       locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertEqual(label, "Nov 20")
    }

    func testEnvelopeRangesIncludeLongWindows() {
        XCTAssertFalse(HistoryChartPresentation.usesEnvelope(.h1))
        XCTAssertEqual([HistoryWindow.h6, .h24, .d7, .d30].map(HistoryChartPresentation.usesEnvelope), [true, true, true, true])
    }

    func testEmptyAndSinglePointChartInputShowsPlaceholder() {
        XCTAssertTrue(HistoryChartPresentation.showsPlaceholder(sampleCounts: []))
        XCTAssertTrue(HistoryChartPresentation.showsPlaceholder(sampleCounts: [0, 1]))
        XCTAssertFalse(HistoryChartPresentation.showsPlaceholder(sampleCounts: [2]))
    }

    func testSparseLongRangeChartSplitsRealGap() {
        let samples = [0, 60, 7_200].map { Sample(time: Date(timeIntervalSince1970: $0), value: 42) }
        let segments = HistoryChartPresentation.envelopeSegments(samples, window: .d7)
        XCTAssertEqual(segments.map(\.count), [2, 1])
    }

    func testShortRangeLinesAndAreasSplitRestoredGap() {
        let samples = [0, 60, 120, 7_200].map { Sample(time: Date(timeIntervalSince1970: $0), value: 42) }
        let segments = HistoryChartPresentation.lineSegments(samples, window: .h1)
        XCTAssertEqual(segments.map(\.count), [3, 1])
        XCTAssertEqual(segments[0].map(\.time), samples.prefix(3).map(\.time))
        XCTAssertEqual(segments[1].map(\.time), [samples[3].time])
    }

    func testTwoDistantSamplesSplitLineAndArea() {
        let samples = [0, 600].map { Sample(time: Date(timeIntervalSince1970: $0), value: 42) }
        let line = HistoryChartPresentation.lineSegments(samples, window: .h1)
        let area = HistoryChartPresentation.envelopeSegments(samples, window: .h1)
        XCTAssertEqual(line.map(\.count), [1, 1])
        XCTAssertEqual(area.map(\.count), [1, 1])
    }

    func testThreeSamplesWithOutlierGapSplitLineAndArea() {
        let samples = [0, 60, 600].map { Sample(time: Date(timeIntervalSince1970: $0), value: 42) }
        let line = HistoryChartPresentation.lineSegments(samples, window: .h1)
        let area = HistoryChartPresentation.envelopeSegments(samples, window: .h1)
        XCTAssertEqual(line.map(\.count), [2, 1])
        XCTAssertEqual(area.map(\.count), [2, 1])
    }

    func testRegularSpacingKeepsLineAndAreaJoined() {
        let samples = [0, 60, 120, 180].map { Sample(time: Date(timeIntervalSince1970: $0), value: 42) }
        let line = HistoryChartPresentation.lineSegments(samples, window: .h1)
        let area = HistoryChartPresentation.envelopeSegments(samples, window: .h1)
        XCTAssertEqual(line.map(\.count), [4])
        XCTAssertEqual(area.map(\.count), [4])
    }

    func testExportControllerPreventsDuplicateOperations() async {
        let gate = PresentationExportGate(), controller = HistoryExportController(presentError: { _ in })
        var starts = 0
        let first = Task { @MainActor in await controller.perform { starts += 1; await gate.wait() } }
        let started = await presentationWaitUntil { @MainActor in controller.isExporting }
        XCTAssertTrue(started)
        await controller.perform { starts += 1 }
        XCTAssertEqual(starts, 1)
        await gate.open(); await first.value
        XCTAssertFalse(controller.isExporting)
    }

    func testExportWriterWritesData() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data("timestamp,aggregate:cpuAverage\n".utf8)
        try await HistoryExportController.write(data, to: url)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testExportControllerPresentsErrorsAndReenablesExport() async {
        var presented: [String] = []
        let controller = HistoryExportController(presentError: { presented.append($0.localizedDescription) })
        await controller.perform { throw PresentationExportError.injected }
        XCTAssertEqual(presented.count, 1)
        XCTAssertFalse(controller.isExporting)
    }
}
