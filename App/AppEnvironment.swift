// AppEnvironment.swift — Thermik (MIT). Composition root (stores + samplers).
// Construction order matters (dependencies flow downwards). Services that need the whole environment
// (SamplingCoordinator, MenuBarController, WindowManager, CSVLoggingService) are created by AppDelegate.
import Foundation
import ThermikCore

@MainActor final class AppEnvironment {
    let isDemo: Bool
    let settings: SettingsStore
    let events: EventLogStore
    let router: AppRouter
    let visibility: VisibilityTracker
    let updater: AppUpdater
    let helper: HelperManager
    let sensors: SensorStore
    let system: SystemStore
    let history: HistoryStore
    let temperatureHistory: TemperatureHistoryService
    let thermalSessions: ThermalSessionStore
    let performance: PerformanceStore
    let diagnosticEvents: DiagnosticEventService
    let fans: FanStore
    let profiles: ProfileStore
    let alerts: AlertStore
    let diagnostics: DiagnosticsStore
    let sensorSampler: any SensorSampling
    let systemSampler: any SystemSampling

    /// The running app's environment, for entry points the system calls without one (App Intents, `thermik://`
    /// links). Set once by `init`; there is exactly one environment per process.
    private(set) static var current: AppEnvironment?

    /// `demo == true` with `-ThermikDemo YES`: synthetic data, mock helper and bundle-scoped temporary history.
    init(demo: Bool) {
        isDemo = demo; let base = demo ? Self.makeDemoBaseStores() : Self.makeBaseStores()
        (settings, events, router, visibility, updater, helper) = base
        let engine = demo ? Self.makeDemoEngineStores(settings: settings, helper: helper, events: events, router: router) : Self.makeEngineStores(settings: settings, helper: helper, events: events, router: router)
        (sensorSampler, systemSampler, sensors, system, history, fans, temperatureHistory) = engine
        diagnosticEvents = demo ? Self.makeDemoDiagnosticEventService(settings: settings) : Self.makeDiagnosticEventService(settings: settings)
        let stores = Self.makeProfileStatusAndSessionStores(settings: settings, sensors: sensors, system: system, history: history,
            fans: fans, helper: helper, sampler: systemSampler, events: events, router: router, diagnosticEvents: diagnosticEvents,
            temperatureHistory: temperatureHistory, directory: demo ? Self.demoThermalSessionDirectory : Self.thermalSessionDirectory)
        (alerts, diagnostics, thermalSessions, performance, profiles) = stores
        finishInitialization()
    }

    private static func makeProfileStatusAndSessionStores(settings: SettingsStore, sensors: SensorStore, system: SystemStore,
            history: HistoryStore, fans: FanStore, helper: HelperManager, sampler: any SystemSampling,
            events: EventLogStore, router: AppRouter, diagnosticEvents: DiagnosticEventService,
            temperatureHistory: TemperatureHistoryService, directory: URL)
            -> (AlertStore, DiagnosticsStore, ThermalSessionStore, PerformanceStore, ProfileStore) {
        let status = makeStatusStores(settings: settings, sensors: sensors, fans: fans, system: system, helper: helper,
                                      sampler: sampler, events: events, router: router, diagnosticEvents: diagnosticEvents)
        let sessions = makeThermalSessionPerformance(settings: settings, sensors: sensors, system: system, history: history,
            fans: fans, alerts: status.0, events: events, temperatureHistory: temperatureHistory, directory: directory)
        let profiles = ProfileStore(settings: settings)
        profiles.attach(ProfileApplicator(settings: settings, sensors: sensors, fans: fans))
        return (status.0, status.1, sessions.0, sessions.1, profiles)
    }

    private static func makeDiagnosticEventService(settings: SettingsStore) -> DiagnosticEventService {
        makeDiagnosticEventService(settings: settings, directory: diagnosticEventDirectory)
    }

    private static func makeDemoDiagnosticEventService(settings: SettingsStore) -> DiagnosticEventService {
        makeDiagnosticEventService(settings: settings, directory: demoDiagnosticEventDirectory)
    }

    private static func makeDiagnosticEventService(settings: SettingsStore, directory: URL) -> DiagnosticEventService {
        let repository = DiagnosticEventRepository(directory: directory, now: Date.init)
        return DiagnosticEventService(settings: settings, repository: repository)
    }

    private static var diagnosticEventDirectory: URL {
        DiagnosticEventLocation.production(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private static var demoDiagnosticEventDirectory: URL {
        DiagnosticEventLocation.demo(temporary: FileManager.default.temporaryDirectory,
                                     bundleIdentifier: Bundle.main.bundleIdentifier ?? "unidentified")
    }

    private static func makeDemoBaseStores()
            -> (SettingsStore, EventLogStore, AppRouter, VisibilityTracker, AppUpdater, HelperManager) {
        makeBaseStores(updater: { AppUpdater.forDemo(settings: $0) }, helper: HelperManager(demo: true))
    }

    private static func makeBaseStores()
            -> (SettingsStore, EventLogStore, AppRouter, VisibilityTracker, AppUpdater, HelperManager) {
        makeBaseStores(updater: { AppUpdater.forCurrentLaunch(settings: $0) }, helper: HelperManager(demo: false))
    }

    private static func makeBaseStores(updater: (SettingsStore) -> AppUpdater, helper: HelperManager)
            -> (SettingsStore, EventLogStore, AppRouter, VisibilityTracker, AppUpdater, HelperManager) {
        let settings = SettingsStore(), events = EventLogStore(), router = AppRouter(), visibility = VisibilityTracker()
        return (settings, events, router, visibility, updater(settings), helper)
    }

    private static func makeDemoEngineStores(settings: SettingsStore, helper: HelperManager,
                                             events: EventLogStore, router: AppRouter)
            -> (any SensorSampling, any SystemSampling, SensorStore, SystemStore, HistoryStore, FanStore, TemperatureHistoryService) {
        makeEngineStores(sensorSampler: DemoSensorSampler(), systemSampler: DemoSystemSampler(), settings: settings,
                         helper: helper, events: events, router: router, historyDirectory: demoTemperatureHistoryDirectory)
    }

    private static func makeEngineStores(settings: SettingsStore, helper: HelperManager,
                                         events: EventLogStore, router: AppRouter)
            -> (any SensorSampling, any SystemSampling, SensorStore, SystemStore, HistoryStore, FanStore, TemperatureHistoryService) {
        makeEngineStores(sensorSampler: SensorSampler(), systemSampler: SystemSampler(), settings: settings,
                         helper: helper, events: events, router: router, historyDirectory: temperatureHistoryDirectory)
    }

    private static func makeEngineStores(sensorSampler: any SensorSampling, systemSampler: any SystemSampling,
                                         settings: SettingsStore, helper: HelperManager, events: EventLogStore,
                                         router: AppRouter, historyDirectory: URL)
            -> (any SensorSampling, any SystemSampling, SensorStore, SystemStore, HistoryStore, FanStore, TemperatureHistoryService) {
        let sensors = SensorStore(settings: settings), system = SystemStore(); system.attach(events: events)
        let history = HistoryStore(sensors: sensors)
        let fans = FanStore(settings: settings, sensors: sensors, system: system, helper: helper, events: events, router: router)
        let temperatureHistory = makeTemperatureHistory(settings: settings, sensors: sensors, events: events, history: history,
                                                        directory: historyDirectory)
        helper.prepareEngineForMaintenance = { [weak fans] in await fans?.prepareForHelperMaintenance() }
        history.attach(fans: fans, system: system)
        return (sensorSampler, systemSampler, sensors, system, history, fans, temperatureHistory)
    }

    private static func makeTemperatureHistory(settings: SettingsStore, sensors: SensorStore, events: EventLogStore,
                                               history: HistoryStore, directory: URL) -> TemperatureHistoryService {
        let diagnostics = TemperatureHistoryDamageReporter(events: events)
        let repository = TemperatureHistoryRepository(directory: directory, now: Date.init, diagnostics: diagnostics.report)
        let recorder = TemperatureHistoryService(settings: settings, sensors: sensors, events: events, repository: repository)
        history.attachPersistentHistory(repository: repository, recorder: recorder)
        return recorder
    }

    private static var temperatureHistoryDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Thermik/TemperatureHistory", isDirectory: true)
    }

    private static var demoTemperatureHistoryDirectory: URL {
        TemperatureHistoryLocation.demo(temporary: FileManager.default.temporaryDirectory,
                                        bundleIdentifier: Bundle.main.bundleIdentifier ?? "unidentified")
    }

    private static func makeStatusStores(settings: SettingsStore, sensors: SensorStore, fans: FanStore, system: SystemStore,
                                         helper: HelperManager, sampler: any SystemSampling, events: EventLogStore, router: AppRouter,
                                         diagnosticEvents: DiagnosticEventService) -> (AlertStore, DiagnosticsStore) {
        let alerts = AlertStore(settings: settings, sensors: sensors, fans: fans, system: system, events: events, router: router)
        let diagnostics = DiagnosticsStore(sensors: sensors, fans: fans, system: system, helper: helper, sampler: sampler,
                                           events: events, diagnosticEvents: diagnosticEvents)
        return (alerts, diagnostics)
    }

    private static func makeThermalSessionPerformance(settings: SettingsStore, sensors: SensorStore, system: SystemStore,
            history: HistoryStore, fans: FanStore, alerts: AlertStore, events: EventLogStore,
            temperatureHistory: TemperatureHistoryService, directory: URL) -> (ThermalSessionStore, PerformanceStore) {
        let source = makeThermalSessionSource(settings: settings, sensors: sensors, system: system, history: history,
                                              fans: fans, alerts: alerts, events: events)
        let damage = ThermalSessionDamageReporter(events: events)
        let repository = ThermalSessionRepository(directory: directory, diagnostics: damage.report)
        let sessions = ThermalSessionStore(repository: repository, settings: settings, source: source)
        let performance = PerformanceStore(historyCounters: { [weak temperatureHistory] in
            temperatureHistory?.writeCounters ?? .zero
        })
        return (sessions, performance)
    }

    private static func makeThermalSessionSource(settings: SettingsStore, sensors: SensorStore, system: SystemStore,
            history: HistoryStore, fans: FanStore, alerts: AlertStore, events: EventLogStore) -> ThermalSessionCaptureSource {
        ThermalSessionCaptureSource(metadata: { sessionMetadata(system: system, fans: fans, settings: settings) },
            preRoll: { history.sessionPreRoll(ids: $0, start: $1) },
            values: { sessionValues(tick: $0, sensors: sensors) },
            events: { events.events }, alertRaised: { alerts.hasActiveAlert })
    }

    private static func sessionMetadata(system: SystemStore, fans: FanStore, settings: SettingsStore) -> ThermalSessionCaptureMetadata {
        let machine = system.machine
        return ThermalSessionCaptureMetadata(machine: machine?.modelIdentifier ?? "unknown", chip: machine?.chip ?? "unknown",
                                             fanMode: fans.mode, fanConfig: settings.fans)
    }

    private static func sessionValues(tick: Tick, sensors: SensorStore) -> [SeriesID: Double] {
        var smoothed: [SensorID: Double] = [:]
        for id in tick.sensors.values.keys { smoothed[id] = sensors.sensor(id)?.value }
        return ThermalSessionCaptureValues.values(tick: tick, smoothed: smoothed, aggregates: sensors.aggregates.values)
    }

    private static var thermalSessionDirectory: URL {
        ThermalSessionLocation.production(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private static var demoThermalSessionDirectory: URL {
        ThermalSessionLocation.demo(temporary: FileManager.default.temporaryDirectory,
                                    bundleIdentifier: Bundle.main.bundleIdentifier ?? "unidentified")
    }

    private func finishInitialization() {
        events.onRecord = { [weak diagnosticEvents] payload, date in diagnosticEvents?.record(payload: payload, date: date) }
        diagnosticEvents.onWriteError = { [weak events] payload in events?.record(payload) }
        alerts.attach(diagnostics: diagnostics, systemSampler: systemSampler)
        Self.current = self
        startHelperMaintenanceFixtureIfNeeded()
    }

    private func startHelperMaintenanceFixtureIfNeeded() {
        guard isDemo, UserDefaults.standard.string(forKey: MockFanHelperClient.maintenanceFixtureKey) != nil else { return }
        Task { @MainActor [weak self] in await self?.runHelperMaintenanceFixture() }
    }

    private func runHelperMaintenanceFixture() async {
        await fixturePause()
        fans.setMode(.fixed)
        await fixturePause()
        fans.setMode(.system)
        await fixturePause()
        fans.setMode(.fixed)
        await fixturePause()
        try? await helper.upgrade()
    }

    private func fixturePause() async { try? await Task.sleep(for: .seconds(1)) }

    static var launchedInDemoMode: Bool { UserDefaults.standard.bool(forKey: "ThermikDemo") }
}
