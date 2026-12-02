import Foundation
@testable import ThermikCore
import XCTest

private let sessionPresentationID = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!

private func sessionPresentationDate(_ second: TimeInterval) -> Date {
    Date(timeIntervalSince1970: second)
}

private func sessionPresentationMetadata(state: ThermalSessionState = .completed, damaged: Bool = false) -> ThermalSessionMetadata {
    var config = FanUserConfig()
    config.mode = .curve
    config.fixedPercent = 63
    return ThermalSessionMetadata(id: sessionPresentationID, start: sessionPresentationDate(0),
        end: state == .active ? nil : sessionPresentationDate(20), trigger: .manual, state: state,
        machine: "MacTest", chip: "TestChip", fanMode: .curve, fanConfig: config, isDamaged: damaged)
}

private func sessionPresentationSummary(state: ThermalSessionState = .completed,
                                        peak: Double? = 81.25) -> ThermalSessionSummary {
    ThermalSessionSummary(metadata: sessionPresentationMetadata(state: state), sampleCount: 2, eventCount: 1,
                          peakTemperature: peak)
}

private func sessionPresentationFixture(state: ThermalSessionState = .completed, damaged: Bool = false) -> ThermalSession {
    let process = ProcessCPU(pid: 42, name: "Build", cpuPercent: 87.5)
    let first = ThermalSessionSample(date: sessionPresentationDate(0),
        values: [.aggregate(.socHottest): 50.25, .cpuUsage: 25, .pressure: 0], processes: [process])
    let second = ThermalSessionSample(date: sessionPresentationDate(10),
        values: [.aggregate(.socHottest): 55, .pressure: 2])
    let event = ThermalSessionEvent(date: sessionPresentationDate(10), kind: "thermalPressure", detail: "heavy")
    return ThermalSession(metadata: sessionPresentationMetadata(state: state, damaged: damaged), samples: [first, second], events: [event])
}

private actor SessionExportProbe {
    private var generations = 0
    private var written: [Data] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func generate() -> Data {
        generations += 1
        return Data("generated".utf8)
    }

    func generateAfterGate() async -> Data {
        generations += 1
        await withCheckedContinuation { continuation = $0 }
        return Data("generated".utf8)
    }

    func open() { continuation?.resume(); continuation = nil }
    func write(_ data: Data) { written.append(data) }
    func generationCount() -> Int { generations }
    func writeCount() -> Int { written.count }
}

private actor SessionDetailLoadProbe {
    private var requests = 0
    private var continuations: [Int: CheckedContinuation<ThermalSession?, Error>] = [:]

    func load(id: UUID) async throws -> ThermalSession? {
        let ordinal = requests
        requests += 1
        return try await withCheckedThrowingContinuation { continuations[ordinal] = $0 }
    }

    func complete(_ ordinal: Int, with session: ThermalSession?) {
        continuations.removeValue(forKey: ordinal)?.resume(returning: session)
    }

    func fail(_ ordinal: Int) {
        continuations.removeValue(forKey: ordinal)?.resume(throwing: SessionPresentationError.injected)
    }

    func requestCount() -> Int { requests }
}

private enum SessionPresentationError: Error { case injected }

@MainActor private func startSessionDetailLoad(_ coordinator: SessionDetailRequestCoordinator,
                                               _ probe: SessionDetailLoadProbe) -> Task<Void, Never> {
    Task { await coordinator.load(id: sessionPresentationID, using: probe.load) }
}

@MainActor private func completeSessionDetailLoad(_ probe: SessionDetailLoadProbe, _ ordinal: Int,
                                                  _ session: ThermalSession, _ task: Task<Void, Never>) async {
    await probe.complete(ordinal, with: session)
    await task.value
}

private func sessionJSONObject(_ session: ThermalSession) throws -> [String: Any] {
    let data = try SessionExport.json(session)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func sessionNonFiniteFixture() -> ThermalSession {
    let sample = ThermalSessionSample(date: sessionPresentationDate(0),
                                      values: [.cpuUsage: Double.nan, .gpuUsage: Double.infinity])
    return ThermalSession(metadata: sessionPresentationMetadata(), samples: [sample], events: [])
}

private func sessionLoadChart(_ samples: [ThermalSessionSample]) -> SessionTimelineChart {
    let session = ThermalSession(metadata: sessionPresentationMetadata(), samples: samples, events: [])
    return SessionTimelinePresentation(session: session).charts.first { $0.metric == .load }!
}

private func sessionPresentationWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

@MainActor final class ThermalSessionPresentationTests: XCTestCase {
    func testSessionsURLUsesRealRouter() {
        let url = URL(string: "thermik://open?page=sessions")!
        XCTAssertEqual(URLRouter.parse(url), .showMain(.sessions))
        XCTAssertEqual(Route.sessions.page, .sessions)
    }

    func testSessionsPageOrderingAndShortcuts() {
        let expected: [Route.Page] = [.overview, .sensors, .fans, .battery, .system, .sessions,
                                      .diagnostics, .logs, .alerts]
        XCTAssertEqual(Route.Page.contentPages, expected)
        XCTAssertEqual(Route.Page.sessions.shortcutDigit, 6)
        XCTAssertEqual(Route.Page.alerts.shortcutDigit, 9)
    }

    func testMainWindowModelOpensSessionsPage() {
        let model = MainWindowModel()
        model.open(.sessions)
        XCTAssertEqual(model.page, .sessions)
    }

    func testEmptySessionsState() {
        let state = SessionsPagePresentation.state(summaries: [], selectedID: nil)
        XCTAssertEqual(state, .empty)
    }

    func testSessionsListState() {
        let state = SessionsPagePresentation.state(summaries: [sessionPresentationSummary()], selectedID: nil)
        XCTAssertEqual(state, .list)
    }

    func testSessionDetailState() {
        let summaries = [sessionPresentationSummary()]
        let state = SessionsPagePresentation.state(summaries: summaries, selectedID: sessionPresentationID)
        XCTAssertEqual(state, .detail(sessionPresentationID))
    }

    func testSummaryShowsTriggerDurationAndState() {
        let item = SessionSummaryPresentation(summary: sessionPresentationSummary(), now: sessionPresentationDate(30))
        XCTAssertEqual(item.trigger, .manual)
        XCTAssertEqual(item.duration, 20)
        XCTAssertEqual(item.state, .completed)
    }

    func testSummaryUsesAvailablePeakFormatter() {
        let item = SessionSummaryPresentation(summary: sessionPresentationSummary())
        XCTAssertEqual(item.peakText(format: { "\($0)°" }), "81.25°")
    }

    func testDamagedSessionIsVisiblyIncomplete() {
        let model = SessionDetailReadModel(session: sessionPresentationFixture(damaged: true))
        XCTAssertTrue(model.isIncomplete)
        XCTAssertEqual(model.incompleteNotice, String(localized: "Damaged session: some recorded data is incomplete."))
    }

    func testMissingMetricDisplaysNotAvailable() {
        let item = SessionSummaryPresentation(summary: sessionPresentationSummary(peak: nil))
        XCTAssertEqual(item.peakText(format: { "\($0)°" }), String(localized: "Not available"))
        XCTAssertTrue(SessionTimelineReadModel(session: sessionPresentationFixture()).lineSegments(for: .gpuUsage).isEmpty)
    }

    func testTimelineSplitsLineAndAreaAtLongGap() {
        let samples = [0, 10, 600].map { ThermalSessionSample(date: sessionPresentationDate($0),
                                                               values: [.cpuUsage: Double($0)]) }
        let session = ThermalSession(metadata: sessionPresentationMetadata(), samples: samples, events: [])
        let timeline = SessionTimelineReadModel(session: session)
        XCTAssertEqual(timeline.lineSegments(for: .cpuUsage).map(\.count), [2, 1])
        XCTAssertEqual(timeline.areaSegments(for: .cpuUsage).map(\.count), [2, 1])
    }

    func testIsolatedOnlySampleProducesVisiblePointMark() throws {
        let sample = ThermalSessionSample(date: sessionPresentationDate(0), values: [.cpuUsage: 25])
        let series = try XCTUnwrap(sessionLoadChart([sample]).series.first)
        XCTAssertEqual(series.segments.map(\.count), [1])
        XCTAssertEqual(series.singletonPoints.map(\.seconds), [0])
    }

    func testSplitSinglePointSegmentsProduceVisiblePointMarks() throws {
        let samples = [0, 600].map { ThermalSessionSample(date: sessionPresentationDate($0),
                                                           values: [.cpuUsage: Double($0)]) }
        let series = try XCTUnwrap(sessionLoadChart(samples).series.first)
        XCTAssertEqual(series.segments.map(\.count), [1, 1])
        XCTAssertEqual(series.singletonPoints.map(\.seconds), [0, 600])
    }

    func testTimelineDoesNotBridgeMissingMetric() {
        let samples = [0, 10, 20, 30].map { second in
            let values: [SeriesID: Double] = second == 20 ? [:] : [.cpuUsage: Double(second)]
            return ThermalSessionSample(date: sessionPresentationDate(second), values: values)
        }
        let session = ThermalSession(metadata: sessionPresentationMetadata(), samples: samples, events: [])
        let timeline = SessionTimelineReadModel(session: session)
        XCTAssertEqual(timeline.lineSegments(for: .cpuUsage).map(\.count), [2, 1])
        XCTAssertEqual(timeline.areaSegments(for: .cpuUsage).map(\.count), [2, 1])
    }

    func testTimelineSharesPreRollDomainAndAlignsEvents() {
        let preRoll = ThermalSessionSample(date: sessionPresentationDate(-10), values: [.cpuUsage: 5])
        let event = ThermalSessionEvent(date: sessionPresentationDate(20), kind: "alert")
        let metadata = sessionPresentationMetadata()
        let extended = ThermalSessionMetadata(id: metadata.id, start: metadata.start, end: sessionPresentationDate(100),
            trigger: metadata.trigger, state: metadata.state, machine: metadata.machine, chip: metadata.chip,
            fanMode: metadata.fanMode, fanConfig: metadata.fanConfig)
        let session = ThermalSession(metadata: extended, samples: [preRoll], events: [event])
        let timeline = SessionTimelineReadModel(session: session)
        XCTAssertEqual(timeline.xDomain, -10...100)
        XCTAssertEqual(timeline.lineSegments(for: .cpuUsage).first?.first?.seconds, -10)
        XCTAssertEqual(timeline.eventMarkers.map(\.seconds), [20])
    }

    func testDetailHasTimestampedProcessesAndCorrelationDisclaimer() {
        let detail = SessionDetailReadModel(session: sessionPresentationFixture())
        XCTAssertEqual(detail.processSamples.map(\.date), [sessionPresentationDate(0)])
        XCTAssertEqual(detail.processSamples.first?.processes.first?.name, "Build")
        let expected = String(localized: "Process activity is correlated with this timeline; it does not prove that a process caused thermal pressure.")
        XCTAssertEqual(SessionDetailReadModel.processCorrelationDisclaimer, expected)
        XCTAssertFalse(expected.isEmpty)
    }

    func testInterruptedSessionIsVisiblyIncomplete() {
        XCTAssertTrue(SessionDetailReadModel(session: sessionPresentationFixture(state: .interrupted)).isIncomplete)
        XCTAssertFalse(SessionDetailReadModel(session: sessionPresentationFixture()).isIncomplete)
    }

    func testOlderSameSessionResultCannotOverwriteNewerDetail() async {
        let probe = SessionDetailLoadProbe(), coordinator = SessionDetailRequestCoordinator()
        let first = startSessionDetailLoad(coordinator, probe)
        let started = await sessionPresentationWaitUntil { await probe.requestCount() == 1 }
        let second = startSessionDetailLoad(coordinator, probe)
        let refreshed = await sessionPresentationWaitUntil { await probe.requestCount() == 2 }
        XCTAssertTrue(started && refreshed)
        await completeSessionDetailLoad(probe, 1, sessionPresentationFixture(state: .interrupted), second)
        await completeSessionDetailLoad(probe, 0, sessionPresentationFixture(), first)
        XCTAssertEqual(coordinator.detail?.metadata.state, .interrupted)
        XCTAssertFalse(coordinator.isLoadingDetail)
    }

    func testOlderSameSessionErrorDoesNotClearNewerLoadingState() async {
        let probe = SessionDetailLoadProbe(), coordinator = SessionDetailRequestCoordinator()
        let first = startSessionDetailLoad(coordinator, probe)
        let started = await sessionPresentationWaitUntil { await probe.requestCount() == 1 }
        let second = startSessionDetailLoad(coordinator, probe)
        let refreshed = await sessionPresentationWaitUntil { await probe.requestCount() == 2 }
        XCTAssertTrue(started && refreshed)
        await probe.fail(0)
        await first.value
        XCTAssertNil(coordinator.detailError)
        XCTAssertTrue(coordinator.isLoadingDetail)
        await completeSessionDetailLoad(probe, 1, sessionPresentationFixture(state: .interrupted), second)
        XCTAssertEqual(coordinator.detail?.metadata.state, .interrupted)
        XCTAssertFalse(coordinator.isLoadingDetail)
    }

    func testCSVContainsNumericColumnsAndBlankMissingValues() {
        let csv = String(decoding: SessionExport.csv(sessionPresentationFixture()), as: UTF8.self)
        let expected = "timestamp,aggregate:socHottest,cpu_usage,thermal_pressure\n"
            + "1970-01-01T00:00:00Z,50.25,25,0\n1970-01-01T00:00:10Z,55,,2\n"
        XCTAssertEqual(csv, expected)
        XCTAssertFalse(csv.contains("Build"))
    }

    func testJSONContainsMetadataAndImmutableFanConfiguration() throws {
        let root = try sessionPresentationJSON()
        let metadata = try XCTUnwrap(root["metadata"] as? [String: Any])
        let config = try XCTUnwrap(metadata["fanConfig"] as? [String: Any])
        XCTAssertEqual(metadata["id"] as? String, sessionPresentationID.uuidString)
        XCTAssertEqual(metadata["trigger"] as? String, "manual")
        XCTAssertEqual(metadata["state"] as? String, "completed")
        XCTAssertEqual(metadata["fanMode"] as? String, "curve")
        XCTAssertEqual(config["fixedPercent"] as? Double, 63)
    }

    func testJSONContainsEventsAndTimestampedProcessContent() throws {
        let root = try sessionPresentationJSON()
        let events = try XCTUnwrap(root["events"] as? [[String: Any]])
        let samples = try XCTUnwrap(root["samples"] as? [[String: Any]])
        let processes = try XCTUnwrap(samples.first?["processes"] as? [[String: Any]])
        XCTAssertEqual(events.first?["kind"] as? String, "thermalPressure")
        XCTAssertEqual(events.first?["detail"] as? String, "heavy")
        XCTAssertEqual(processes.first?["name"] as? String, "Build")
        XCTAssertEqual(processes.first?["cpuPercent"] as? Double, 87.5)
        XCTAssertEqual(samples.first?["timestamp"] as? String, "1970-01-01T00:00:00Z")
    }

    func testJSONContainsNumericSeriesContent() throws {
        let root = try sessionPresentationJSON()
        let samples = try XCTUnwrap(root["samples"] as? [[String: Any]])
        let values = try XCTUnwrap(samples.first?["values"] as? [[String: Any]])
        XCTAssertTrue(values.contains { $0["key"] as? String == "aggregate:socHottest" && $0["value"] as? Double == 50.25 })
        XCTAssertTrue(values.contains { $0["key"] as? String == "cpu_usage" && $0["value"] as? Double == 25 })
    }

    func testNonFiniteJSONUsesNullAndCSVUsesBlankCells() throws {
        let session = sessionNonFiniteFixture()
        let root = try sessionJSONObject(session)
        let samples = try XCTUnwrap(root["samples"] as? [[String: Any]])
        let values = try XCTUnwrap(samples.first?["values"] as? [[String: Any]])
        let nan = try XCTUnwrap(values.first { $0["key"] as? String == "cpu_usage" })
        let infinite = try XCTUnwrap(values.first { $0["key"] as? String == "gpu_usage" })
        XCTAssertEqual(nan["value"] as? NSNull, NSNull())
        XCTAssertEqual(infinite["value"] as? NSNull, NSNull())
        let csv = String(decoding: SessionExport.csv(session), as: UTF8.self)
        XCTAssertEqual(csv, "timestamp,cpu_usage,gpu_usage\n1970-01-01T00:00:00Z,,\n")
    }

    func testNonFiniteProcessCPUUsesNull() throws {
        let process = ProcessCPU(pid: 7, name: "Controlled", cpuPercent: -Double.infinity)
        let sample = ThermalSessionSample(date: sessionPresentationDate(0), processes: [process])
        let session = ThermalSession(metadata: sessionPresentationMetadata(), samples: [sample], events: [])
        let root = try sessionJSONObject(session)
        let samples = try XCTUnwrap(root["samples"] as? [[String: Any]])
        let processes = try XCTUnwrap(samples.first?["processes"] as? [[String: Any]])
        XCTAssertEqual(processes.first?["cpuPercent"] as? NSNull, NSNull())
    }

    func testStorageCopyUsesActualUsageAndLimits() {
        let actual = ByteCountFormatter.string(fromByteCount: 1_000_000, countStyle: .file)
        XCTAssertTrue(SessionStoragePresentation.usageLabel(bytes: 1_000_000).contains(actual))
        XCTAssertEqual(SessionStoragePresentation.usageLabel(bytes: nil), String(localized: "Calculating…"))
        XCTAssertEqual(SessionStoragePresentation.maximumBytes, 20_000_000)
        XCTAssertEqual(SessionStoragePresentation.maximumAge, 30 * 24 * 60 * 60)
    }

    func testCancelledExportDoesNotGenerateData() async {
        let probe = SessionExportProbe()
        let controller = SessionExportController(presentError: { _ in }, chooseURL: { _, _ in nil },
            generate: { _, _ in await probe.generate() }, write: { _, _ in })
        await controller.perform(session: sessionPresentationFixture(), format: .csv)
        let generations = await probe.generationCount()
        XCTAssertEqual(generations, 0)
    }

    func testConfirmedExportGeneratesAndWritesOnDemand() async {
        let probe = SessionExportProbe()
        let controller = SessionExportController(presentError: { _ in },
            chooseURL: { _, _ in URL(fileURLWithPath: "/tmp/controlled-session-export") },
            generate: { _, _ in await probe.generate() }, write: { data, _ in await probe.write(data) })
        await controller.perform(session: sessionPresentationFixture(), format: .csv)
        let generations = await probe.generationCount(), writes = await probe.writeCount()
        XCTAssertEqual(generations, 1)
        XCTAssertEqual(writes, 1)
    }

    func testExportControllerPreventsDuplicateOperations() async {
        let probe = SessionExportProbe()
        let controller = SessionExportController(presentError: { _ in },
            chooseURL: { _, _ in URL(fileURLWithPath: "/tmp/controlled-session-export") },
            generate: { _, _ in await probe.generateAfterGate() }, write: { _, _ in })
        let first = Task { await controller.perform(session: sessionPresentationFixture(), format: .csv) }
        let started = await sessionPresentationWaitUntil { @MainActor in controller.isExporting }
        XCTAssertTrue(started)
        await controller.perform(session: sessionPresentationFixture(), format: .json)
        let generations = await probe.generationCount()
        XCTAssertEqual(generations, 1)
        await probe.open(); await first.value
        XCTAssertFalse(controller.isExporting)
    }

    func testExportControllerReportsErrorsAndReenablesExport() async {
        var presented: [String] = []
        let controller = SessionExportController(presentError: { presented.append($0.localizedDescription) },
            chooseURL: { _, _ in URL(fileURLWithPath: "/tmp/controlled-session-export") },
            generate: { _, _ in throw SessionPresentationError.injected }, write: { _, _ in })
        await controller.perform(session: sessionPresentationFixture(), format: .json)
        XCTAssertEqual(presented.count, 1)
        XCTAssertFalse(controller.isExporting)
    }

    private func sessionPresentationJSON() throws -> [String: Any] {
        let data = try SessionExport.json(sessionPresentationFixture())
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
