import Foundation
import ThermikCore
import ThermikSMC
import XCTest

@MainActor final class SensorStore {
    let inventory: SensorInventory? = nil
    let nominalInterval: TimeInterval = 2
    let isLoaded = false
}

@MainActor final class FanStore {
    let lastCommands: [Int: FanCommand] = [:]
    let profile: FanHardwareProfile = .none
    let hasFans = false
    let status = FanControlStatus.monitoringOnly(.connecting)
    let foreignControllerName: String? = nil
}

@MainActor final class SystemStore {
    let machine: MachineInfo? = nil
    let battery: BatterySnapshot? = nil
    let appleBatteryHealth: AppleBatteryHealth? = nil
    let pressure = ThermalPressure.nominal
    let pressureEventsToday = 0
    let nvme: [NVMeHealth] = []
    let boot: BootHistory? = nil
    let shutdownVerdict: ShutdownVerdict? = nil
}

@MainActor final class HelperManager {
    let health = HelperHealth.notApplicable
}

private actor ProductionSystemSampler: SystemSampling {
    func start() async -> MachineInfo { fatalError("Unused by production report regression") }
    func sample(_ request: SystemSampleRequest) async -> SystemFrame { fatalError("Unused by production report regression") }
    func slowData(_ request: SlowDataRequest) async -> SlowSystemData { SlowSystemData() }
    func powerLog(limit: Int) async -> [PowerLogEvent] { [] }
    func topProcesses(limit: Int) async -> [ProcessCPU] { [] }
    func didWake() async {}
}

private struct ProductionRepositorySnapshot: Sendable {
    let appendedCount: Int
    let reads: Int
}

private actor ProductionDiagnosticRepository: DiagnosticEventRepositoryProtocol {
    private var appended: [AppEvent] = []
    private var reads = 0

    func append(_ events: [AppEvent]) async throws { appended.append(contentsOf: events) }

    func events() async throws -> [PersistentDiagnosticEvent] {
        reads += 1
        return appended.compactMap { event in
            DiagnosticEventSanitizer.token(for: event.payload).map { PersistentDiagnosticEvent(date: event.date, token: $0) }
        }
    }

    func flush() async throws {}
    func usage() async throws -> Int { appended.count }
    func deleteAll() async throws { appended.removeAll() }
    func snapshot() -> ProductionRepositorySnapshot { ProductionRepositorySnapshot(appendedCount: appended.count, reads: reads) }
}

@MainActor private final class ProductionDiagnosticFixture {
    let suite = "DiagnosticProductionTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let settings: SettingsStore
    let events = EventLogStore()
    let repository = ProductionDiagnosticRepository()
    let diagnosticEvents: DiagnosticEventService
    let diagnostics: DiagnosticsStore

    init() {
        defaults = UserDefaults(suiteName: suite)!
        settings = SettingsStore(defaults: defaults)
        diagnosticEvents = DiagnosticEventService(settings: settings, repository: repository, batchDelay: 60)
        diagnostics = DiagnosticsStore(sensors: SensorStore(), fans: FanStore(), system: SystemStore(), helper: HelperManager(),
                                       sampler: ProductionSystemSampler(), events: events, diagnosticEvents: diagnosticEvents)
        events.onRecord = { [weak diagnosticEvents] payload, date in diagnosticEvents?.record(payload: payload, date: date) }
    }

    func close() {
        diagnosticEvents.closeBlocking(timeout: 1)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor private func isolatedProductionSettings() -> (SettingsStore, UserDefaults, String) {
    let suite = "DiagnosticProductionSettings.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    return (SettingsStore(defaults: defaults), defaults, suite)
}

private func waitForProductionCondition(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private func assertProductionTokens(_ repository: ProductionDiagnosticRepository, _ expected: [String]) async {
    let events = try? await repository.events()
    XCTAssertEqual(events?.map(\.token), expected)
}

private func assertProductionReads(_ repository: ProductionDiagnosticRepository, _ expected: Int) async {
    let snapshot = await repository.snapshot()
    XCTAssertEqual(snapshot.reads, expected)
}

@MainActor final class DiagnosticEventProductionTests: XCTestCase {
    func testRealSettingsStoreTransitionsAndReset() {
        let (settings, defaults, suite) = isolatedProductionSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(settings.diagnosticHistoryEnabled)
        var transitions: [Bool] = []
        settings.setDiagnosticHistoryObserver { transitions.append(settings.diagnosticHistoryEnabled) }
        settings.diagnosticHistoryEnabled = true; settings.diagnosticHistoryEnabled = false; settings.diagnosticHistoryEnabled = true
        settings.resetToDefaults()
        XCTAssertFalse(settings.diagnosticHistoryEnabled)
        XCTAssertEqual(transitions, [true, false, true, false])
        XCTAssertNil(defaults.object(forKey: DiagnosticEventSettings.enabledKey))
    }

    func testRealEventLogObserverPreservesMemoryAndCSVBehavior() async {
        let fixture = ProductionDiagnosticFixture(); defer { fixture.close() }
        fixture.settings.diagnosticHistoryEnabled = true
        fixture.events.record(.appLaunched(version: "private"), date: Date(timeIntervalSince1970: 100))
        fixture.events.record(.error("secret"), date: Date(timeIntervalSince1970: 101))
        let csv = fixture.events.drainCSVTokens()
        XCTAssertEqual(fixture.events.events.map(\.payload), [.appLaunched(version: "private"), .error("secret")])
        XCTAssertEqual(csv, ["launch:private", "error:secret"]); XCTAssertTrue(fixture.events.drainCSVTokens().isEmpty)
        let wrote = await waitForProductionCondition { await fixture.repository.snapshot().appendedCount == 2 }; XCTAssertTrue(wrote)
        await assertProductionTokens(fixture.repository, ["launch", "error"])
    }

    func testActualDiagnosticsStoreIncludesHistoryOnlyInExplicitReport() async throws {
        let fixture = ProductionDiagnosticFixture(); defer { fixture.close() }
        fixture.settings.diagnosticHistoryEnabled = true
        fixture.events.record(.error("private"), date: Date(timeIntervalSince1970: 100))
        let wrote = await waitForProductionCondition { await fixture.repository.snapshot().appendedCount == 1 }; XCTAssertTrue(wrote)
        let defaultReport = fixture.diagnostics.makeReport()
        await assertProductionReads(fixture.repository, 0)
        let explicit = try await fixture.diagnostics.makeReportWithEventHistory()
        XCTAssertFalse(defaultReport.contains("Diagnostic event history")); XCTAssertTrue(explicit.contains("Diagnostic event history"))
        await assertProductionReads(fixture.repository, 1)
    }
}
