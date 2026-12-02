import Foundation
import ThermikCore
import XCTest

private let historyTestSensor = SensorID.smc("Tp01")

@MainActor final class SettingsStore {
    private let defaults: UserDefaults?
    private var temperatureHistoryObserver: (() -> Void)?
    private var thermalSessionObserver: (() -> Void)?
    var temperatureHistoryEnabled = true { didSet { temperatureHistoryObserver?() } }
    var automaticThermalSessionsEnabled = false { didSet { automaticChanged() } }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        automaticThermalSessionsEnabled = defaults?.object(forKey: "sessions.automaticThermalSessionsEnabled") as? Bool ?? false
    }

    private func automaticChanged() {
        defaults?.set(automaticThermalSessionsEnabled, forKey: "sessions.automaticThermalSessionsEnabled")
        thermalSessionObserver?()
    }
    var allowFanControlFromLinks = false
    var updateInterval: Double = 2
    var showHiddenSensors = false
    var driveTemperatures = false
    var menuBar = MenuBarConfig()
    var alertsEnabled = false
    var alertRules: [AlertRule] = []
    var fans = FanUserConfig()
    var log = LogConfig()
    func setThermalSessionObserver(_ observer: @escaping () -> Void) { thermalSessionObserver = observer }
    func setTemperatureHistoryObserver(_ observer: @escaping () -> Void) { temperatureHistoryObserver = observer }
}

@MainActor final class LiveSensor {
    let id: SensorID
    let value: Double?
    let isPinned = false
    init(id: SensorID = historyTestSensor, value: Double?) { self.id = id; self.value = value }
}

struct CoordinatorSensor {
    let isHidden: Bool
    let sensor: Sensor
    var id: SensorID { sensor.id }
}

enum SensorSmoothing {
    static let gapFactor = 5.0
    static let staleFactor = 3.0
}

@MainActor final class SensorStore {
    var smoothed: [SensorID: Double] = [historyTestSensor: 42]
    var aggregates = AggregateValues.empty
    var nominalInterval: TimeInterval = 2
    var isLoaded = false
    var sensors: [CoordinatorSensor] = []
    func sensor(_ id: SensorID) -> LiveSensor? {
        guard let value = smoothed[id] else { return nil }
        return LiveSensor(id: id, value: value)
    }
    func requestedSensorIDs(includeAllVisible: Bool, extra: Set<SensorID>) -> [SensorID] {
        extra.sorted { $0.description < $1.description }
    }
    func load(inventory: SensorInventory) { isLoaded = true }
    func loadFailed(_ error: any Error) { isLoaded = false }
    func markStale() {}
}

@MainActor final class EventLogStore {
    private(set) var errors: [String] = []
    func record(_ payload: AppEventPayload) {
        guard case .error(let message) = payload else { return }
        errors.append(message)
    }
}

private actor HistoryTestGate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private enum HistoryServiceTestError: Error { case injected }

private actor GatedHistoryRepository: TemperatureHistoryRepositoryProtocol {
    private let gate: HistoryTestGate?
    private let bytesPerBucket: Int
    private var failures: Int
    private var attempts: [[TemperatureBucket]] = []
    private var written: [TemperatureBucket] = []
    private var flushCalls = 0

    init(gate: HistoryTestGate? = nil, failures: Int = 0, bytesPerBucket: Int = 20) {
        self.gate = gate
        self.failures = failures
        self.bytesPerBucket = bytesPerBucket
    }

    @discardableResult func append(_ buckets: [TemperatureBucket]) async throws -> Int {
        attempts.append(buckets)
        if let gate { await gate.wait() }
        if failures > 0 { failures -= 1; throw HistoryServiceTestError.injected }
        written.append(contentsOf: buckets)
        return buckets.count * bytesPerBucket
    }

    func flush() async { flushCalls += 1 }
    func usage() async -> Int { written.count }
    func deleteAll() async { written.removeAll() }
    func attemptMinutes() -> [TimeInterval] { attempts.flatMap { $0 }.map(\.start.timeIntervalSince1970) }
    func writtenMinutes() -> [TimeInterval] { written.map(\.start.timeIntervalSince1970) }
    func flushCount() -> Int { flushCalls }
}

private actor DeletionHistoryRepository: TemperatureHistoryRepositoryProtocol, PersistentHistoryQuerying {
    private let gate: HistoryTestGate?
    private let remainingAfterDelete: Int
    private let failure: HistoryServiceTestError?
    private let usageFailure: HistoryServiceTestError?
    private var bytes = 100
    private var deleteStarted = false

    init(gate: HistoryTestGate? = nil, remainingAfterDelete: Int = 0, failure: HistoryServiceTestError? = nil,
         usageFailure: HistoryServiceTestError? = nil) {
        self.gate = gate
        self.remainingAfterDelete = remainingAfterDelete
        self.failure = failure
        self.usageFailure = usageFailure
    }

    @discardableResult func append(_ buckets: [TemperatureBucket]) async throws -> Int { bytes = 100; return 0 }
    func flush() async throws {}
    func usage() async throws -> Int {
        if deleteStarted, let usageFailure { throw usageFailure }
        return bytes
    }
    func buckets(for ids: [SeriesID], from: Date, to: Date) async throws -> [TemperatureBucket] {
        [TemperatureBucket(series: .sensor(historyTestSensor), start: Date(timeIntervalSince1970: 600),
                           min: 40, avg: 42, max: 44, count: 3)]
    }

    func deleteAll() async throws {
        deleteStarted = true
        if let gate { await gate.wait() }
        bytes = remainingAfterDelete
        if let failure { throw failure }
    }

    func isDeleteStarted() -> Bool { deleteStarted }
}

@MainActor private func deletionHistoryFixture(_ repository: DeletionHistoryRepository)
        -> (HistoryStore, TemperatureHistoryService, SensorStore) {
    let sensors = SensorStore()
    let service = TemperatureHistoryService(settings: SettingsStore(), sensors: sensors,
                                            events: EventLogStore(), repository: repository)
    let history = HistoryStore(sensors: sensors, now: { Date(timeIntervalSince1970: 1_000) })
    history.attachPersistentHistory(repository: repository, recorder: service, now: { Date(timeIntervalSince1970: 1_000) })
    return (history, service, sensors)
}

private final class UnifiedLogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    func record(_ message: String) { lock.lock(); messages.append(message); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return messages }
}

private func damagedHistoryRoot() async throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let directory = root.appendingPathComponent("TemperatureHistory")
    let repository = TemperatureHistoryRepository(directory: directory, now: { Date(timeIntervalSince1970: 1_000) })
    try await repository.append([TemperatureBucket(series: .sensor(historyTestSensor), start: Date(timeIntervalSince1970: 600),
                                                  min: 40, avg: 42, max: 44, count: 3)])
    let url = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)[0]
    var data = try Data(contentsOf: url)
    data.removeLast()
    try data.write(to: url)
    return root
}

private func waitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

@MainActor private func historyFixture(repository: any TemperatureHistoryRepositoryProtocol)
        -> (TemperatureHistoryService, SettingsStore, SensorStore, EventLogStore) {
    let settings = SettingsStore(), sensors = SensorStore(), events = EventLogStore()
    let service = TemperatureHistoryService(settings: settings, sensors: sensors, events: events, repository: repository)
    return (service, settings, sensors, events)
}

@MainActor private func historySample(_ second: TimeInterval, service: TemperatureHistoryService, sensors: SensorStore) {
    let date = Date(timeIntervalSince1970: second)
    let frame = SensorFrame(date: date, values: [historyTestSensor: 42], raw: [:], gated: [], fans: nil,
                            power: .empty, isPostWake: false)
    service.consume(Tick(sequence: UInt64(second), date: date, dt: 1, sensors: frame, system: nil, isFirstAfterWake: false))
}

@MainActor private func completeHistoryMinute(_ start: TimeInterval, service: TemperatureHistoryService, sensors: SensorStore) {
    historySample(start + 5, service: service, sensors: sensors)
    historySample(start + 60, service: service, sensors: sensors)
}

@MainActor final class TemperatureHistoryServiceTests: XCTestCase {
    func testWriteCountersCountSuccessfulBatchesActualBytesAndFailures() async {
        let repository = GatedHistoryRepository(failures: 1)
        let (service, _, sensors, _) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        let failed = await waitUntil { @MainActor in service.writeCounters.errors == 1 }; XCTAssertTrue(failed)
        XCTAssertEqual(service.writeCounters, TemperatureHistoryWriteCounters(batches: 0, bytes: 0, errors: 1))
        service.retryWriting()
        let wrote = await waitUntil { @MainActor in service.writeCounters.batches == 1 }; XCTAssertTrue(wrote)
        XCTAssertEqual(service.writeCounters, TemperatureHistoryWriteCounters(batches: 1, bytes: 20, errors: 1))
    }

    func testZeroByteAppendDoesNotCountWriteOrInvalidateConsumers() async {
        let repository = GatedHistoryRepository(bytesPerBucket: 0)
        let (service, _, sensors, _) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        _ = await service.usage()
        await Task.yield()
        XCTAssertEqual(service.writeCounters, .zero)
        XCTAssertEqual(service.writeRevision, 0)
    }

    func testQueuedAppendDoesNotExecuteAfterDisable() async {
        let gate = HistoryTestGate(), repository = GatedHistoryRepository(gate: gate)
        let (service, settings, sensors, _) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        let entered = await waitUntil { await repository.attemptMinutes().count == 1 }; XCTAssertTrue(entered)
        completeHistoryMinute(180, service: service, sensors: sensors)
        settings.temperatureHistoryEnabled = false; historySample(245, service: service, sensors: sensors)
        await gate.open(); _ = await service.usage()
        let minutes = await repository.attemptMinutes(); XCTAssertEqual(minutes, [120])
    }

    func testNormalCloseDrainsQueuedCompletedMinutes() async {
        let gate = HistoryTestGate(), repository = GatedHistoryRepository(gate: gate)
        let (service, _, sensors, _) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        let entered = await waitUntil { await repository.attemptMinutes().count == 1 }; XCTAssertTrue(entered)
        completeHistoryMinute(180, service: service, sensors: sensors)
        Task.detached { await gate.open() }
        service.closeBlocking(timeout: 1)
        let minutes = await repository.writtenMinutes()
        XCTAssertEqual(minutes, [120, 180])
        let flushes = await repository.flushCount(); XCTAssertEqual(flushes, 1)
    }

    func testTimedOutCloseInvalidatesQueuedAppend() async {
        let gate = HistoryTestGate(), repository = GatedHistoryRepository(gate: gate)
        let (service, _, sensors, _) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        let entered = await waitUntil { await repository.attemptMinutes().count == 1 }; XCTAssertTrue(entered)
        completeHistoryMinute(180, service: service, sensors: sensors)
        service.closeBlocking(timeout: 0)
        await gate.open()
        let flushed = await waitUntil { await repository.flushCount() == 1 }; XCTAssertTrue(flushed)
        let minutes = await repository.attemptMinutes(); XCTAssertEqual(minutes, [120])
    }

    func testSettingTransitionInvalidatesQueuedAppendWithoutAnotherTick() async {
        let gate = HistoryTestGate(), repository = GatedHistoryRepository(gate: gate)
        let (service, settings, sensors, _) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        let entered = await waitUntil { await repository.attemptMinutes().count == 1 }; XCTAssertTrue(entered)
        completeHistoryMinute(180, service: service, sensors: sensors)
        settings.temperatureHistoryEnabled = false
        await gate.open(); _ = await service.usage()
        let minutes = await repository.attemptMinutes(); XCTAssertEqual(minutes, [120])
    }

    func testWriteFailureSuspendsUntilExplicitRetry() async {
        let repository = GatedHistoryRepository(failures: 1)
        let (service, _, sensors, events) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        let failed = await waitUntil { @MainActor in service.lastError != nil }; XCTAssertTrue(failed)
        completeHistoryMinute(180, service: service, sensors: sensors)
        service.retryWriting(); _ = await service.usage()
        XCTAssertEqual(events.errors.count, 1)
        let minutes = await repository.writtenMinutes(); XCTAssertEqual(minutes, [120, 180])
    }

    func testProlongedWriteFailureBoundsPendingAndRetriesSafely() async {
        let repository = GatedHistoryRepository(failures: 1)
        let (service, _, sensors, _) = historyFixture(repository: repository)
        completeHistoryMinute(120, service: service, sensors: sensors)
        let failed = await waitUntil { @MainActor in service.lastError != nil }; XCTAssertTrue(failed)
        for minute in 0..<1_500 { completeHistoryMinute(180 + TimeInterval(minute * 60), service: service, sensors: sensors) }
        XCTAssertLessThanOrEqual(service.pendingBucketCount, 1_440)
        let pending = service.pendingBucketCount
        service.retryWriting(); _ = await service.usage()
        let minutes = await repository.writtenMinutes()
        XCTAssertEqual(minutes.count, pending)
        XCTAssertEqual(Set(minutes).count, pending)
        XCTAssertEqual(service.pendingBucketCount, 0)
    }

    func testDamageReportsMemoryAndUnifiedLogWithoutDiagnosticPersistence() async throws {
        let root = try await damagedHistoryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let events = EventLogStore(), unifiedLog = UnifiedLogCollector()
        let reporter = TemperatureHistoryDamageReporter(events: events, unifiedLog: unifiedLog.record)
        let directory = root.appendingPathComponent("TemperatureHistory")
        let repository = TemperatureHistoryRepository(directory: directory, now: Date.init, diagnostics: reporter.report)
        _ = try await repository.buckets(for: [.sensor(historyTestSensor)], from: .distantPast, to: .distantFuture)
        let reported = await waitUntil { @MainActor in events.errors.count == 1 && unifiedLog.values.count == 1 }
        XCTAssertTrue(reported)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("DiagnosticEvents").path))
    }

    func testRewriteDuringDeleteDoesNotChangeMeasuredResult() async {
        let gate = HistoryTestGate(), repository = DeletionHistoryRepository(gate: gate)
        let (history, service, sensors) = deletionHistoryFixture(repository)
        let deletion = Task { @MainActor in await history.deleteSavedTemperatureHistory() }
        let started = await waitUntil { await repository.isDeleteStarted() }; XCTAssertTrue(started)
        completeHistoryMinute(120, service: service, sensors: sensors)
        await gate.open()
        let result = await deletion.value
        let rewritten = await waitUntil { await (try? repository.usage()) == 100 }; XCTAssertTrue(rewritten)
        XCTAssertEqual(result?.bytesRemoved, 100)
        XCTAssertEqual(result?.remainingBytes, 0)
    }

    func testSuccessfulDeleteWithUsageFailureStillReportsMeasuredBytes() async {
        let repository = DeletionHistoryRepository(usageFailure: .injected)
        let (history, service, _) = deletionHistoryFixture(repository)
        let result = await history.deleteSavedTemperatureHistory()
        XCTAssertEqual(result?.bytesRemoved, 100)
        XCTAssertNil(result?.remainingBytes)
        XCTAssertNil(result?.errorMessage)
        _ = service
    }

    func testPartialDeleteFailureReportsBytesAndInvalidatesCache() async {
        let repository = DeletionHistoryRepository(remainingAfterDelete: 40, failure: .injected)
        let (history, service, _) = deletionHistoryFixture(repository)
        await history.loadPersistent(ids: [.sensor(historyTestSensor)], window: .h1)
        XCTAssertEqual(history.samples(.sensor(historyTestSensor), window: .h1, maxPoints: 10).count, 1)
        let revision = history.persistentRequestRevision
        let result = await history.deleteSavedTemperatureHistory()
        XCTAssertEqual(result?.bytesRemoved, 60)
        XCTAssertEqual(result?.remainingBytes, 40)
        XCTAssertNotNil(result?.errorMessage)
        let invalidated = await waitUntil { @MainActor in history.persistentRequestRevision > revision }; XCTAssertTrue(invalidated)
        XCTAssertTrue(history.samples(.sensor(historyTestSensor), window: .h1, maxPoints: 10).isEmpty)
        _ = service
    }
}
