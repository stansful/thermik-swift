import Foundation
@testable import ThermikCore
import XCTest

private actor CoordinatorSensorSampler: SensorSampling {
    func start() async throws -> SensorInventory {
        let identity = ChipIdentity(platformName: "test", targetType: nil, modelIdentifier: "TestMac", chipName: "TestChip",
                                    isAppleSilicon: true, smcPlatform: nil)
        return SensorInventory(identity: identity, sensors: [], headline: [:], safetySet: [],
                               fanProfile: .none, catalogStatus: .heuristic(platform: "test"), smcAvailable: true,
                               smcKeyCount: 0, dieLayout: [], fanNames: nil)
    }

    func sample(_ request: SampleRequest) async -> SensorFrame { .empty(Date()) }
    func willSleep() async {}
    func didWake() async {}
}

private actor CoordinatorSystemSampler: SystemSampling {
    private(set) var requests: [SystemSampleRequest] = []
    private var processCalls = 0

    func start() async -> MachineInfo {
        MachineInfo(modelIdentifier: "TestMac", marketingName: nil, boardID: nil, chip: "TestChip", isAppleSilicon: true,
                    isTranslated: false, osVersion: "test", memoryBytes: 0, logicalCPUs: 1, perfLevels: [],
                    cpuTopology: [], gpuName: nil, gpuCores: nil)
    }

    func sample(_ request: SystemSampleRequest) async -> SystemFrame {
        requests.append(request)
        let load = request.contains(.cpuLoad) ? [CoreLoad(user: 0.5, system: 0, nice: 0, idle: 0.5)] : nil
        let gpu = request.contains(.gpuUsage) ? GPUUtilization(model: nil, coreCount: nil, devicePercent: 20,
                                                               rendererPercent: nil, tilerPercent: nil, inUseSystemMemory: nil) : nil
        return SystemFrame(date: Date(), cpuLoad: load, memory: nil, gpu: gpu, soc: nil, battery: nil,
                           powerSources: nil, pressure: .nominal, processThermalState: .nominal)
    }

    func slowData(_ request: SlowDataRequest) async -> SlowSystemData { SlowSystemData() }
    func powerLog(limit: Int) async -> [PowerLogEvent] { [] }
    func topProcesses(limit: Int) async -> [ProcessCPU] {
        processCalls += 1
        return [ProcessCPU(pid: 1, name: "Controlled", cpuPercent: 10)]
    }
    func didWake() async {}
    func processCallCount() -> Int { processCalls }
    func lastRequest() -> SystemSampleRequest? { requests.last }
}

private enum CoordinatorRepositoryError: Error { case createFailed }

private actor CoordinatorSessionRepository: ThermalSessionRepositoryProtocol {
    private let failCreate: Bool
    private var createContinuation: CheckedContinuation<Void, Never>?
    init(failCreate: Bool = false) { self.failCreate = failCreate }

    func create(trigger: ThermalSessionTrigger, at start: Date?, machine: String, chip: String,
                fanMode: FanMode, fanConfig: FanUserConfig) async throws -> ThermalSessionMetadata {
        if failCreate { await waitForCreateRelease() }
        if failCreate { throw CoordinatorRepositoryError.createFailed }
        return ThermalSessionMetadata(start: start ?? Date(), trigger: trigger, machine: machine, chip: chip,
                                      fanMode: fanMode, fanConfig: fanConfig)
    }

    func append(samples: [ThermalSessionSample], events: [ThermalSessionEvent], to id: UUID) async throws {}
    func finish(id: UUID, at end: Date, state: ThermalSessionState) async throws {}
    func summaries() async throws -> [ThermalSessionSummary] { [] }
    func session(id: UUID) async throws -> ThermalSession? { nil }
    func delete(id: UUID) async throws {}
    func deleteAll() async throws {}
    func flush() async throws {}
    func usage() async throws -> Int { 0 }
    func releaseCreate() { createContinuation?.resume(); createContinuation = nil }

    private func waitForCreateRelease() async {
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { Task { await self.releaseCreate() } }
        await withCheckedContinuation { createContinuation = $0 }
    }
}

@MainActor private func coordinatorCaptureSource() -> ThermalSessionCaptureSource {
    ThermalSessionCaptureSource(metadata: {
        ThermalSessionCaptureMetadata(machine: "TestMac", chip: "TestChip", fanMode: .system, fanConfig: FanUserConfig())
    }, preRoll: { _, _ in [] }, values: {
        ThermalSessionCaptureValues.values(tick: $0, smoothed: $0.sensors.values, aggregates: [:])
    }, events: { [] }, alertRaised: { false })
}

@MainActor final class AppEnvironment {
    let settings: SettingsStore
    let events = EventLogStore()
    let router = AppRouter()
    let visibility = VisibilityTracker()
    let sensors = SensorStore()
    let system = SystemStore()
    let fans = FanStore()
    let performance = PerformanceStore()
    let history: HistoryStore
    let thermalSessions: ThermalSessionStore
    let sensorSampler: any SensorSampling
    let systemSampler: any SystemSampling

    init(settings: SettingsStore, sensorSampler: any SensorSampling, systemSampler: any SystemSampling,
         repository: any ThermalSessionRepositoryProtocol, source: ThermalSessionCaptureSource? = nil) {
        self.settings = settings
        self.sensorSampler = sensorSampler
        self.systemSampler = systemSampler
        history = HistoryStore(sensors: sensors)
        thermalSessions = ThermalSessionStore(repository: repository, settings: settings,
                                              source: source ?? coordinatorCaptureSource())
    }
}

@MainActor private final class CoordinatorTickRecorder: TickConsumer {
    let environment: AppEnvironment
    private(set) var ticks: [Tick] = []
    init(environment: AppEnvironment) { self.environment = environment }
    func consume(_ tick: Tick) { ticks.append(tick) }
}

@MainActor private func coordinatorFixture(failCreate: Bool = false)
        -> (SamplingCoordinator, ThermalSessionStore, CoordinatorSystemSampler, CoordinatorTickRecorder, CoordinatorSessionRepository) {
    let settings = SettingsStore()
    settings.updateInterval = 60
    let system = CoordinatorSystemSampler(), repository = CoordinatorSessionRepository(failCreate: failCreate)
    let environment = AppEnvironment(settings: settings, sensorSampler: CoordinatorSensorSampler(), systemSampler: system,
                                     repository: repository)
    let recorder = CoordinatorTickRecorder(environment: environment)
    let coordinator = SamplingCoordinator(env: environment, consumers: [environment.thermalSessions, recorder])
    return (coordinator, environment.thermalSessions, system, recorder, repository)
}

private func coordinatorWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

@MainActor private func coordinatorAdvance(_ coordinator: SamplingCoordinator, recorder: CoordinatorTickRecorder,
                                           count: Int) async -> Bool {
    if recorder.ticks.count >= count { return true }
    coordinator.requestTickSoon()
    return await coordinatorWaitUntil { @MainActor in recorder.ticks.count >= count }
}

@MainActor private func stopCoordinator(_ coordinator: SamplingCoordinator, store: ThermalSessionStore) {
    store.stop()
    coordinator.stop()
    store.closeBlocking(timeout: 1)
}

@MainActor final class ThermalSessionSamplingCoordinatorTests: XCTestCase {
    func testRealCoordinatorGatesReadersDeliversProcessesAndKeepsInterval() async {
        let (coordinator, store, sampler, recorder, _) = coordinatorFixture()
        await coordinator.start()
        let inactive = await coordinatorAdvance(coordinator, recorder: recorder, count: 1)
        store.startManual()
        let active = await coordinatorAdvance(coordinator, recorder: recorder, count: 2)
        let requests = await sampler.requests, calls = await sampler.processCallCount()
        XCTAssertTrue(inactive && active); XCTAssertFalse(requests[0].contains(.soc))
        XCTAssertTrue(requests[1].isSuperset(of: [.cpuLoad, .gpuUsage, .soc])); XCTAssertEqual(calls, 1)
        XCTAssertEqual(recorder.ticks[1].topProcesses?.map(\.name), ["Controlled"])
        XCTAssertEqual(coordinator.interval, .seconds(60)); stopCoordinator(coordinator, store: store)
    }

    func testBackToBackCaptureRestartsProcessCadenceBeforeTenSeconds() async {
        let (coordinator, store, sampler, recorder, _) = coordinatorFixture()
        store.startManual()
        await coordinator.start()
        let first = await coordinatorAdvance(coordinator, recorder: recorder, count: 1)
        let created = await coordinatorWaitUntil { @MainActor in store.activeSessionID != nil }
        store.stop(); let ended = await coordinatorWaitUntil { @MainActor in store.activeSessionID == nil }
        store.startManual()
        let second = await coordinatorAdvance(coordinator, recorder: recorder, count: 2)
        let calls = await sampler.processCallCount()
        XCTAssertTrue(first && created && ended && second); XCTAssertEqual(calls, 2)
        XCTAssertEqual(recorder.ticks[1].topProcesses?.map(\.name), ["Controlled"])
        XCTAssertEqual(coordinator.interval, .seconds(60)); stopCoordinator(coordinator, store: store)
    }

    func testCreateFailureSuspendsRealCoordinatorSessionReaders() async {
        let (coordinator, store, sampler, recorder, repository) = coordinatorFixture(failCreate: true)
        await coordinator.start()
        _ = await coordinatorAdvance(coordinator, recorder: recorder, count: 1)
        store.startManual()
        let attempted = await coordinatorAdvance(coordinator, recorder: recorder, count: 2)
        await repository.releaseCreate()
        let suspended = await coordinatorWaitUntil { @MainActor in store.writeSuspended }
        let afterFailure = await coordinatorAdvance(coordinator, recorder: recorder, count: 3)
        let request = await sampler.lastRequest(), calls = await sampler.processCallCount()
        XCTAssertTrue(attempted && suspended && afterFailure)
        XCTAssertEqual(request, []); XCTAssertEqual(calls, 1); XCTAssertEqual(store.sessionReaderCount, 0)
        XCTAssertEqual(coordinator.interval, .seconds(60)); stopCoordinator(coordinator, store: store)
    }

    func testCaptureCountsIssuedProcessReaderAsAdditional() async {
        let (coordinator, store, sampler, recorder, _) = coordinatorFixture()
        await coordinator.start()
        _ = await coordinatorAdvance(coordinator, recorder: recorder, count: 1)
        store.startManual()
        let active = await coordinatorAdvance(coordinator, recorder: recorder, count: 2)
        let calls = await sampler.processCallCount()
        XCTAssertTrue(active); XCTAssertEqual(calls, 1)
        XCTAssertEqual(recorder.environment.performance.additionalReaderCounts, AdditionalReaderCounts(csv: 0, sessions: 4))
        stopCoordinator(coordinator, store: store)
    }

    func testCSVCountExcludesPeriodicReadersAlreadyDue() async {
        let (coordinator, store, _, recorder, _) = coordinatorFixture()
        let environment = recorder.environment
        environment.visibility.mainWindowVisible = true
        environment.settings.log.enabled = true; environment.settings.log.include = [.usage, .power]
        await coordinator.start()
        let delivered = await coordinatorAdvance(coordinator, recorder: recorder, count: 1)
        XCTAssertTrue(delivered)
        XCTAssertEqual(environment.performance.additionalReaderCounts, AdditionalReaderCounts(csv: 1, sessions: 0))
        stopCoordinator(coordinator, store: store)
    }
}
