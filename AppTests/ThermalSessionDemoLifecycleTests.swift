import Foundation
@testable import ThermikCore
import XCTest

@MainActor private final class DemoScenario {
    var captureIndex = 0

    func values(at date: Date) -> [SeriesID: Double] {
        let offset = Double(captureIndex * 10)
        return [.aggregate(.socHottest): 50 + offset, .fanRPM(0): 2_000 + offset * 50,
            .cpuUsage: 25 + offset, .gpuUsage: 20 + offset, .power(.systemTotal): 10 + offset,
            .pressure: Double(captureIndex)]
    }

    func metadata() -> ThermalSessionCaptureMetadata {
        var config = FanUserConfig()
        config.mode = .curve
        config.curveAC = FanPresets.curve(captureIndex == 0 ? .balanced : .cool)
        return ThermalSessionCaptureMetadata(machine: "DemoMac", chip: "DemoChip", fanMode: config.mode, fanConfig: config)
    }
}

private actor DemoSensorSampler: SensorSampling {
    func start() async throws -> SensorInventory {
        let identity = ChipIdentity(platformName: "demo", targetType: nil, modelIdentifier: "DemoMac", chipName: "DemoChip",
                                    isAppleSilicon: true, smcPlatform: nil)
        return SensorInventory(identity: identity, sensors: [], headline: [:], safetySet: [], fanProfile: .none,
                               catalogStatus: .heuristic(platform: "demo"), smcAvailable: true, smcKeyCount: 0,
                               dieLayout: [], fanNames: nil)
    }

    func sample(_ request: SampleRequest) async -> SensorFrame { .empty(Date()) }
    func willSleep() async {}
    func didWake() async {}
}

private actor DemoSystemSampler: SystemSampling {
    private(set) var requests: [SystemSampleRequest] = []
    private var processes = 0

    func start() async -> MachineInfo {
        MachineInfo(modelIdentifier: "DemoMac", marketingName: nil, boardID: nil, chip: "DemoChip", isAppleSilicon: true,
                    isTranslated: false, osVersion: "demo", memoryBytes: 0, logicalCPUs: 1, perfLevels: [],
                    cpuTopology: [], gpuName: nil, gpuCores: nil)
    }

    func sample(_ request: SystemSampleRequest) async -> SystemFrame {
        requests.append(request)
        return SystemFrame(date: Date(), cpuLoad: nil, memory: nil, gpu: nil, soc: nil, battery: nil,
                           powerSources: nil, pressure: .heavy, processThermalState: .nominal)
    }

    func slowData(_ request: SlowDataRequest) async -> SlowSystemData { SlowSystemData() }
    func powerLog(limit: Int) async -> [PowerLogEvent] { [] }

    func topProcesses(limit: Int) async -> [ProcessCPU] {
        processes += 1
        return [ProcessCPU(pid: 42, name: "Isolated demo", cpuPercent: 25)]
    }

    func didWake() async {}
    func processCount() -> Int { processes }
}

@MainActor private func demoSource(_ scenario: DemoScenario) -> ThermalSessionCaptureSource {
    ThermalSessionCaptureSource(metadata: scenario.metadata, preRoll: { _, _ in [] },
        values: { scenario.values(at: $0.date) }, events: { [] }, alertRaised: { false })
}

@MainActor private struct DemoFixture {
    let environment: AppEnvironment, coordinator: SamplingCoordinator
    let repository: ThermalSessionRepository, scenario: DemoScenario, sampler: DemoSystemSampler
    let directory: URL
    var store: ThermalSessionStore { environment.thermalSessions }
    var performance: PerformanceStore { environment.performance }
}

@MainActor private func makeDemoFixture(_ directory: URL, defaults: UserDefaults) -> DemoFixture {
    let settings = SettingsStore(defaults: defaults); settings.updateInterval = 60
    let scenario = DemoScenario(), sampler = DemoSystemSampler()
    let repository = ThermalSessionRepository(directory: directory)
    let environment = AppEnvironment(settings: settings, sensorSampler: DemoSensorSampler(), systemSampler: sampler,
                                     repository: repository, source: demoSource(scenario))
    let coordinator = SamplingCoordinator(env: environment, consumers: [environment.thermalSessions])
    return DemoFixture(environment: environment, coordinator: coordinator, repository: repository,
                       scenario: scenario, sampler: sampler, directory: directory)
}

private func demoWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private func demoCleanup(_ root: URL, suite: String, defaults: UserDefaults) {
    defaults.removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(at: root)
}

@MainActor private func verifyFreshDemo(_ fixture: DemoFixture) async {
    let delivered = await demoWaitUntil { @MainActor in fixture.performance.sampleMetrics.count > 0 }
    let processes = await fixture.sampler.processCount()
    XCTAssertTrue(delivered && !fixture.store.isCapturing)
    XCTAssertFalse(fixture.environment.settings.automaticThermalSessionsEnabled)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.path))
    XCTAssertEqual(processes, 0)
    XCTAssertEqual(fixture.performance.additionalReaderCounts, AdditionalReaderCounts(csv: 0, sessions: 0))
}

@MainActor private func recordDemoSession(_ fixture: DemoFixture, expected: Int,
                                          readers: AdditionalReaderCounts) async {
    fixture.store.startManual(); fixture.coordinator.requestTickSoon()
    let active = await demoWaitUntil { @MainActor in fixture.performance.additionalReaderCounts == readers }
    let processes = await fixture.sampler.processCount()
    XCTAssertTrue(active); XCTAssertEqual(processes, expected)
    fixture.store.stop()
    let finished = await demoWaitUntil { @MainActor in
        guard fixture.store.activeSessionID == nil else { return false }
        return (try? await fixture.repository.summaries().count) == expected
    }
    XCTAssertTrue(finished)
}

@MainActor private func configureDemoCSVOverlap(_ fixture: DemoFixture) {
    fixture.environment.visibility.mainWindowVisible = true
    fixture.environment.visibility.visiblePage = .sessions
    fixture.environment.settings.log.enabled = true
    fixture.environment.settings.log.include = [.usage, .power]
}

@MainActor private func recordTwoDemoSessions(_ fixture: DemoFixture) async {
    await recordDemoSession(fixture, expected: 1, readers: AdditionalReaderCounts(csv: 0, sessions: 4))
    fixture.scenario.captureIndex = 1
    configureDemoCSVOverlap(fixture)
    await recordDemoSession(fixture, expected: 2, readers: AdditionalReaderCounts(csv: 3, sessions: 1))
    fixture.coordinator.stop(); fixture.store.closeBlocking(timeout: 1)
}

private func reopenedDemoSessions(_ directory: URL) async throws -> (ThermalSession, ThermalSession) {
    let repository = ThermalSessionRepository(directory: directory)
    let summaries = try await repository.summaries().filter { $0.metadata.trigger == .manual }
    XCTAssertEqual(summaries.count, 2); XCTAssertTrue(summaries.allSatisfy { $0.metadata.state == .completed })
    let first = try await repository.session(id: summaries[0].metadata.id)
    let second = try await repository.session(id: summaries[1].metadata.id)
    return (try XCTUnwrap(first), try XCTUnwrap(second))
}

private func verifyDemoExports(_ session: ThermalSession, root: URL) async throws {
    let exports = root.appendingPathComponent("Exports", isDirectory: true)
    try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
    let csvURL = exports.appendingPathComponent("demo.csv"), jsonURL = exports.appendingPathComponent("demo.json")
    let csv = try await SessionExport.generate(session, as: .csv), json = try await SessionExport.generate(session, as: .json)
    try await HistoryExportController.write(csv, to: csvURL)
    try await HistoryExportController.write(json, to: jsonURL)
    XCTAssertEqual(try Data(contentsOf: csvURL), csv); XCTAssertEqual(try Data(contentsOf: jsonURL), json)
    XCTAssertTrue(String(decoding: csv, as: UTF8.self).contains("aggregate:socHottest"))
}

private func verifyDemoComparison(_ first: ThermalSession, _ second: ThermalSession) throws {
    let comparison = try ThermalSessionComparison.compare(first, second, thresholdC: 50)
    XCTAssertEqual(comparison.first.temperature?.timeAboveThreshold, 0)
    XCTAssertGreaterThan(comparison.second.temperature?.timeAboveThreshold ?? -1, 0)
    let presentation = try SessionComparisonPresentation(first: first, second: second, thresholdC: 50)
    XCTAssertNotNil(presentation.temperatureChart()); XCTAssertNotNil(presentation.fanChart())
    XCTAssertEqual(presentation.configurationLabels, ["Curve · Balanced", "Curve · Cool"])
}

@MainActor private func makeDemoStore(_ directory: URL, settings: SettingsStore,
                                      scenario: DemoScenario) -> ThermalSessionStore {
    ThermalSessionStore(repository: ThermalSessionRepository(directory: directory), settings: settings,
                        source: demoSource(scenario))
}

private func demoTick(pressure: ThermalPressure) -> Tick {
    let date = Date(), sensors = SensorFrame.empty(date)
    let system = SystemFrame(date: date, cpuLoad: nil, memory: nil, gpu: nil, soc: nil, battery: nil,
                             powerSources: nil, pressure: pressure, processThermalState: .nominal)
    return Tick(sequence: 1, date: date, dt: 1, sensors: sensors, system: system, isFirstAfterWake: false)
}

@MainActor private func retriggerDemoIncident(_ store: ThermalSessionStore) {
    store.consume(demoTick(pressure: .nominal)); store.consume(demoTick(pressure: .heavy))
}

@MainActor private func verifyAutomaticOptIn(_ root: URL, settings: SettingsStore) async throws {
    let directory = root.appendingPathComponent("Automatic", isDirectory: true)
    let repository = ThermalSessionRepository(directory: directory), scenario = DemoScenario()
    let store = ThermalSessionStore(repository: repository, settings: settings, source: demoSource(scenario))
    store.consume(demoTick(pressure: .heavy))
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    settings.automaticThermalSessionsEnabled = true; retriggerDemoIncident(store)
    let started = await demoWaitUntil { @MainActor in store.activeSessionID != nil }
    store.stop(); store.closeBlocking(timeout: 1)
    let summaries = try await repository.summaries()
    XCTAssertTrue(started); XCTAssertEqual(summaries.map { $0.metadata.trigger }, [.thermalPressure])
}

@MainActor private func verifyInterruptedDemo(_ root: URL, settings: SettingsStore) async throws {
    let directory = root.appendingPathComponent("Interrupted", isDirectory: true), start = Date()
    let repository = ThermalSessionRepository(directory: directory, now: { start })
    let metadata = try await repository.create(trigger: .manual, machine: "DemoMac", chip: "DemoChip",
                                               fanMode: .curve, fanConfig: FanUserConfig())
    try await repository.append(samples: [ThermalSessionSample(date: start)], to: metadata.id)
    let reopened = ThermalSessionRepository(directory: directory, now: { start.addingTimeInterval(10) })
    let summaries = try await reopened.summaries(), detail = try await reopened.session(id: metadata.id)
    let store = makeDemoStore(directory, settings: settings, scenario: DemoScenario())
    XCTAssertEqual(summaries.first?.metadata.state, .interrupted); XCTAssertFalse(store.isCapturing)
    XCTAssertNil(store.activeSessionID); XCTAssertEqual(detail?.samples.count, 1)
}

@MainActor final class ThermalSessionDemoLifecycleTests: XCTestCase {
    func testIsolatedRecordReopenExportCompareAndResourceLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ThermikTask4Demo-\(UUID())")
        let suite = "ThermikTask4Demo.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { demoCleanup(root, suite: suite, defaults: defaults) }
        let fixture = makeDemoFixture(root.appendingPathComponent("Sessions"), defaults: defaults)
        defer { fixture.coordinator.stop(); fixture.store.closeBlocking(timeout: 1) }
        await fixture.coordinator.start(); await verifyFreshDemo(fixture)
        await recordTwoDemoSessions(fixture)
        let (first, second) = try await reopenedDemoSessions(root.appendingPathComponent("Sessions"))
        try await verifyDemoExports(first, root: root); try verifyDemoComparison(first, second)
    }

    func testAutomaticOptInAndInterruptedRecoveryRemainControlled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ThermikTask4Recovery-\(UUID())")
        let suite = "ThermikTask4Recovery.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { demoCleanup(root, suite: suite, defaults: defaults) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.automaticThermalSessionsEnabled)
        try await verifyAutomaticOptIn(root, settings: settings)
        try await verifyInterruptedDemo(root, settings: settings)
    }
}
