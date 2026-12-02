import Foundation
@testable import ThermikCore
import XCTest

private enum SessionStoreTestError: Error { case injected }

private final class SessionUnifiedLogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    var values: [String] { lock.lock(); defer { lock.unlock() }; return messages }
    func record(_ message: String) { lock.lock(); messages.append(message); lock.unlock() }
}

private final class SessionStoreClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ second: TimeInterval) { date = Date(timeIntervalSince1970: second) }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func set(_ second: TimeInterval) { lock.lock(); date = Date(timeIntervalSince1970: second); lock.unlock() }
}

private actor SessionRepositoryDouble: ThermalSessionRepositoryProtocol {
    private var metadata: [UUID: ThermalSessionMetadata] = [:]
    private var samples: [UUID: [ThermalSessionSample]] = [:]
    private var events: [UUID: [ThermalSessionEvent]] = [:]
    private var finishes: [UUID: ThermalSessionMetadata] = [:]
    private var appendAttempts = 0
    private var emptyAppendCalls = 0
    private var appendSizes: [Int] = []
    private var nextError: (any Error)?
    private var nextCreateError: (any Error)?
    private var nextFlushError: (any Error)?
    private var createAttempts = 0
    private var gateNextWrite = false
    private var gateNextStart = false
    private var gateContinuation: CheckedContinuation<Void, Never>?
    private var createContinuation: CheckedContinuation<Void, Never>?
    private(set) var flushCalls = 0

    func create(trigger: ThermalSessionTrigger, at start: Date?, machine: String, chip: String,
                fanMode: FanMode, fanConfig: FanUserConfig) async throws -> ThermalSessionMetadata {
        createAttempts += 1
        await waitForCreateGateIfNeeded()
        if let nextCreateError { self.nextCreateError = nil; throw nextCreateError }
        let value = ThermalSessionMetadata(start: start ?? Date(), trigger: trigger, machine: machine, chip: chip,
                                           fanMode: fanMode, fanConfig: fanConfig)
        return reconciledCreate(value)
    }

    private func reconciledCreate(_ value: ThermalSessionMetadata) -> ThermalSessionMetadata {
        let existing = metadata.values.first {
            $0.start == value.start && $0.trigger == value.trigger && $0.machine == value.machine &&
                $0.chip == value.chip && $0.fanMode == value.fanMode && $0.fanConfig == value.fanConfig
        }
        if let existing, finishes[existing.id] == nil { return existing }
        metadata[value.id] = value
        return value
    }

    func append(samples values: [ThermalSessionSample], events eventValues: [ThermalSessionEvent], to id: UUID) async throws {
        appendAttempts += 1
        if values.isEmpty && eventValues.isEmpty { emptyAppendCalls += 1 }
        appendSizes.append(values.count)
        await waitForGateIfNeeded()
        if let nextError { self.nextError = nil; throw nextError }
        samples[id, default: []].append(contentsOf: values)
        events[id, default: []].append(contentsOf: eventValues)
    }

    func finish(id: UUID, at end: Date, state: ThermalSessionState) async throws {
        guard let initial = metadata[id] else { throw ThermalSessionError.sessionNotFound }
        finishes[id] = ThermalSessionMetadata(id: id, start: initial.start, end: end, trigger: initial.trigger,
                                              state: state, machine: initial.machine, chip: initial.chip,
                                              fanMode: initial.fanMode, fanConfig: initial.fanConfig)
    }

    func summaries() async throws -> [ThermalSessionSummary] {
        metadata.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { summary(for: $0) }
    }

    func session(id: UUID) async throws -> ThermalSession? {
        guard let initial = finishes[id] ?? metadata[id] else { return nil }
        return ThermalSession(metadata: initial, samples: samples[id] ?? [], events: events[id] ?? [])
    }

    func delete(id: UUID) async throws {
        metadata[id] = nil; samples[id] = nil; events[id] = nil; finishes[id] = nil
    }

    func deleteAll() async throws {
        metadata.removeAll(); samples.removeAll(); events.removeAll(); finishes.removeAll()
    }

    func flush() async throws {
        flushCalls += 1
        if let nextFlushError { self.nextFlushError = nil; throw nextFlushError }
    }

    func usage() async throws -> Int { samples.values.reduce(0) { $0 + $1.count } }
    func createCount() -> Int { metadata.count }
    func createAttemptCount() -> Int { createAttempts }
    func batchSizes() -> [Int] { appendSizes }
    func attemptCount() -> Int { appendAttempts }
    func emptyWriteCount() -> Int { emptyAppendCalls }
    func finishCount() -> Int { finishes.count }
    func storedSamples(_ id: UUID) -> [ThermalSessionSample] { samples[id] ?? [] }

    func failNextAppend() { nextError = SessionStoreTestError.injected }
    func failNextCreate() { nextCreateError = SessionStoreTestError.injected }
    func failNextFlush() { nextFlushError = SessionStoreTestError.injected }
    func gateNextAppend() { gateNextWrite = true }
    func gateNextCreate() { gateNextStart = true }
    func releaseAppend() { gateContinuation?.resume(); gateContinuation = nil }
    func releaseCreate() { createContinuation?.resume(); createContinuation = nil }

    private func waitForGateIfNeeded() async {
        guard gateNextWrite else { return }
        gateNextWrite = false
        await withCheckedContinuation { gateContinuation = $0 }
    }

    private func waitForCreateGateIfNeeded() async {
        guard gateNextStart else { return }
        gateNextStart = false
        await withCheckedContinuation { createContinuation = $0 }
    }

    private func summary(for id: UUID) -> ThermalSessionSummary? {
        guard let value = finishes[id] ?? metadata[id] else { return nil }
        return ThermalSessionSummary(metadata: value, sampleCount: samples[id]?.count ?? 0,
                                     eventCount: events[id]?.count ?? 0, peakTemperature: nil)
    }
}

@MainActor private func sessionMetadata() -> ThermalSessionCaptureMetadata {
    ThermalSessionCaptureMetadata(machine: "TestMac", chip: "TestChip", fanMode: .system, fanConfig: FanUserConfig())
}

@MainActor private func sessionSource(
        preRoll: @escaping ([SeriesID], Date) -> [ThermalSessionSample] = { _, _ in [] },
        events: @escaping () -> [AppEvent] = { [] },
        alertRaised: @escaping () -> Bool = { false }) -> ThermalSessionCaptureSource {
    ThermalSessionCaptureSource(metadata: sessionMetadata, preRoll: preRoll, values: {
        ThermalSessionCaptureValues.values(tick: $0, smoothed: $0.sensors.values, aggregates: [:])
    }, events: events, alertRaised: alertRaised)
}

private func sessionTick(_ second: TimeInterval, values: [SensorID: Double] = [.smc("Tp01"): 50],
                         pressure: ThermalPressure = .nominal,
                         topProcesses: [ProcessCPU]? = nil) -> Tick {
    let date = Date(timeIntervalSince1970: second)
    let sensors = SensorFrame(date: date, values: values, raw: [:], gated: [], fans: nil, power: .empty, isPostWake: false)
    let system = SystemFrame(date: date, cpuLoad: nil, memory: nil, gpu: nil, soc: nil, battery: nil,
                             powerSources: nil, pressure: pressure, processThermalState: .nominal)
    return Tick(sequence: UInt64(max(0, second)), date: date, dt: 1, sensors: sensors, system: system,
                isFirstAfterWake: false, topProcesses: topProcesses)
}

@MainActor private func sessionFakeFixture(_ second: TimeInterval = 0,
        configuration: ThermalSessionStore.Configuration = .init(),
        source: ThermalSessionCaptureSource? = nil) -> (SessionRepositoryDouble, ThermalSessionStore, SettingsStore, SessionStoreClock) {
    let clock = SessionStoreClock(second), repository = SessionRepositoryDouble(), settings = SettingsStore()
    let store = ThermalSessionStore(repository: repository, settings: settings, source: source ?? sessionSource(),
                                    now: clock.now, configuration: configuration)
    return (repository, store, settings, clock)
}

private func sessionTemporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func sessionWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private func releaseAndFinishSession(_ repository: SessionRepositoryDouble) async -> Bool {
    await repository.releaseAppend()
    return await sessionWaitUntil { await repository.finishCount() == 1 }
}

@MainActor private func assertSleepCreateRecovery(_ repository: SessionRepositoryDouble, _ store: ThermalSessionStore,
                                                  recovered: Bool, attemptsBeforeRetry: Int) async throws {
    defer { store.closeBlocking(timeout: 1) }
    let attempts = await repository.createAttemptCount(), sessions = await repository.createCount()
    XCTAssertTrue(recovered); XCTAssertEqual(attemptsBeforeRetry, 1); XCTAssertEqual(attempts, 2); XCTAssertEqual(sessions, 1)
    let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
    XCTAssertEqual(detail?.samples.map(\.date.timeIntervalSince1970), [0, 1]); XCTAssertEqual(detail?.metadata.state, .completed)
    XCTAssertNil(store.lastError); XCTAssertFalse(store.writeSuspended)
}

@MainActor private func revokeConsentDuringBlockedCreate(_ repository: SessionRepositoryDouble,
        _ store: ThermalSessionStore, _ settings: SettingsStore) async -> Int {
    await repository.gateNextCreate()
    settings.automaticThermalSessionsEnabled = true; store.consume(sessionTick(0, pressure: .heavy))
    let entered = await sessionWaitUntil { await repository.createAttemptCount() == 1 }
    settings.automaticThermalSessionsEnabled = false; store.startManual()
    let finishes = await repository.finishCount()
    XCTAssertTrue(entered && !store.isCapturing && !store.needsSessionSampling)
    XCTAssertEqual(finishes, 0)
    return await repository.createAttemptCount()
}

@MainActor final class ThermalSessionStoreTests: XCTestCase {
    func testDefaultOffCreatesNoDirectoryReadersOrCaptureWork() {
        let root = sessionTemporaryDirectory(), directory = root.appendingPathComponent("ThermalSessions")
        let repository = ThermalSessionRepository(directory: directory, now: { Date(timeIntervalSince1970: 0) })
        let store = ThermalSessionStore(repository: repository, settings: SettingsStore(), source: sessionSource(alertRaised: { true }))
        store.consume(sessionTick(0, pressure: .heavy)); store.flush(); store.closeBlocking(timeout: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(store.sessionReaderCount, 0)
        XCTAssertNil(ThermalSessionSamplingPolicy.processRequest(capturing: store.isCapturing, elapsed: nil))
    }

    func testDamageReporterUsesMemoryAndUnifiedLogWithoutPersistentHistory() async {
        let root = sessionTemporaryDirectory(), events = EventLogStore(), unifiedLog = SessionUnifiedLogCollector()
        let reporter = ThermalSessionDamageReporter(events: events, unifiedLog: unifiedLog.record)
        reporter.report(UUID(), .invalidRecord)
        let delivered = await sessionWaitUntil { @MainActor in events.errors.count == 1 && unifiedLog.values.count == 1 }
        XCTAssertTrue(delivered)
        XCTAssertEqual(events.errors.first, "thermal_session_invalidRecord")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("DiagnosticEvents").path))
    }

    func testManualStartCreatesOneImmutableSessionAndEnablesOnlySessionReaders() async {
        let (repository, store, _, _) = sessionFakeFixture(10)
        store.startManual()
        let created = await sessionWaitUntil { await repository.createCount() == 1 }
        XCTAssertTrue(created); XCTAssertTrue(store.isCapturing); XCTAssertEqual(store.currentState, .active(.manual))
        XCTAssertEqual(store.sessionReaderCount, 3)
        XCTAssertEqual(ThermalSessionSamplingPolicy.systemReaders(capturing: true), [.cpuLoad, .gpuUsage, .soc])
        store.closeBlocking(timeout: 1)
    }

    func testSuccessfulStartPublishesActiveSummaryImmediately() async {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual()
        let published = await sessionWaitUntil { @MainActor in
            guard let id = store.activeSessionID else { return false }
            return store.summaries.contains { $0.metadata.id == id && $0.metadata.state == .active }
        }
        XCTAssertTrue(published)
        store.closeBlocking(timeout: 1)
    }

    func testPreRollUsesTwoMinutesOfHistoryAndStripsProcesses() async throws {
        var requested: [SeriesID] = []
        let process = ProcessCPU(pid: 1, name: "old", cpuPercent: 10)
        let source = sessionSource(preRoll: { ids, _ in
            requested = ids
            return [879, 880, 999].map { ThermalSessionSample(date: Date(timeIntervalSince1970: $0), processes: [process]) }
        })
        let (repository, store, _, _) = sessionFakeFixture(1_000, source: source)
        store.consume(sessionTick(999)); store.startManual(); store.closeBlocking(timeout: 1)
        _ = await sessionWaitUntil { @MainActor in store.lastSessionID != nil }
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        XCTAssertEqual(detail?.samples.map(\.date.timeIntervalSince1970), [880, 999])
        XCTAssertTrue(detail?.samples.allSatisfy { $0.processes.isEmpty } == true)
        XCTAssertEqual(Set(requested), Set([SeriesID.sensor(.smc("Tp01")), .pressure]))
    }

    func testLiveSamplesAppendInTenSecondBatches() async {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual()
        _ = await sessionWaitUntil { await repository.createCount() == 1 }
        for second in 0...9 { store.consume(sessionTick(Double(second))) }
        let initialBatches = await repository.batchSizes()
        XCTAssertEqual(initialBatches, [])
        store.consume(sessionTick(10))
        let wrote = await sessionWaitUntil { await repository.batchSizes() == [11] }
        XCTAssertTrue(wrote)
        store.closeBlocking(timeout: 1)
    }

    func testBatchWritesSamplesAndEventsInOneOrderedRepositoryCall() async throws {
        let event = AppEvent(date: Date(timeIntervalSince1970: 0), payload: .systemDidWake)
        let (repository, store, _, _) = sessionFakeFixture(source: sessionSource(events: { [event] }))
        store.startManual(); _ = await sessionWaitUntil { await repository.createCount() == 1 }
        store.consume(sessionTick(0)); store.closeBlocking(timeout: 1)
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        let attempts = await repository.attemptCount()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(detail?.samples.count, 1); XCTAssertEqual(detail?.events.count, 1)
    }

    func testEventOnlyBatchSkipsEmptyRepositoryWrites() async throws {
        var events: [AppEvent] = []
        let (repository, store, _, _) = sessionFakeFixture(10, source: sessionSource(events: { events }))
        store.consume(sessionTick(9)); store.startManual()
        _ = await sessionWaitUntil { await repository.createCount() == 1 }
        events = [AppEvent(date: Date(timeIntervalSince1970: 10), payload: .systemDidWake)]
        store.consume(sessionTick(9)); store.closeBlocking(timeout: 1)
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        let emptyWrites = await repository.emptyWriteCount()
        XCTAssertEqual(emptyWrites, 0); XCTAssertEqual(detail?.events.count, 1)
        XCTAssertEqual(detail?.samples.count, 0)
    }

    func testCaptureUsesOnlyCurrentRequestedValuesAndAtMostFiveProcesses() async throws {
        let ids = [SensorID.smc("Tp01"), .smc("Tp02")]
        let processes = (0..<6).map { ProcessCPU(pid: Int32($0), name: "p\($0)", cpuPercent: Double($0)) }
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); store.consume(sessionTick(0, values: Dictionary(uniqueKeysWithValues: zip(ids, [50, 60])), topProcesses: processes))
        store.closeBlocking(timeout: 1)
        _ = await sessionWaitUntil { @MainActor in store.lastSessionID != nil }
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        XCTAssertEqual(detail?.samples.first?.values, [.sensor(ids[0]): 50, .sensor(ids[1]): 60, .pressure: 0])
        XCTAssertEqual(detail?.samples.first?.processes.count, 5)
    }

    func testCreateFailureWaitsForExplicitRetryWithoutCooldownOrDuplicates() async {
        let (repository, store, settings, _) = sessionFakeFixture()
        settings.automaticThermalSessionsEnabled = true; await repository.failNextCreate()
        store.consume(sessionTick(0, pressure: .heavy))
        let failed = await sessionWaitUntil { @MainActor in store.lastError != nil }
        store.consume(sessionTick(1, pressure: .heavy)); let beforeRetry = await repository.createAttemptCount()
        XCTAssertTrue(failed); XCTAssertEqual(store.currentState, .active(.thermalPressure)); XCTAssertEqual(beforeRetry, 1)
        XCTAssertEqual(store.sessionReaderCount, 0); store.retryWriting()
        let retried = await sessionWaitUntil { @MainActor in store.activeSessionID != nil }
        let attempts = await repository.createAttemptCount(), sessions = await repository.createCount()
        XCTAssertTrue(retried); XCTAssertEqual(attempts, 2); XCTAssertEqual(sessions, 1); store.closeBlocking(timeout: 1)
    }

    func testFailureSuspendsWritesWithGenericErrorAndRetryDrains() async throws {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); _ = await sessionWaitUntil { await repository.createCount() == 1 }
        await repository.failNextAppend(); store.consume(sessionTick(0)); store.flush()
        let failed = await sessionWaitUntil { @MainActor in store.lastError != nil }
        XCTAssertTrue(failed); XCTAssertEqual(store.lastError, ThermalSessionStore.genericErrorMessage)
        XCTAssertEqual(store.sessionReaderCount, 0)
        store.consume(sessionTick(1)); store.flush()
        let attempts = await repository.attemptCount()
        XCTAssertEqual(store.pendingSampleCount, 2); XCTAssertEqual(attempts, 1)
        store.retryWriting()
        let drained = await sessionWaitUntil { @MainActor in store.pendingSampleCount == 0 }
        let id = try XCTUnwrap(store.activeSessionID)
        let restored = await repository.storedSamples(id)
        XCTAssertTrue(drained); XCTAssertEqual(restored.count, 2)
        store.closeBlocking(timeout: 1)
    }

    func testPendingSamplesStayBoundedAndDropOldestDuringFailure() async throws {
        let configuration = ThermalSessionStore.Configuration(pendingSampleLimit: 3)
        let (repository, store, _, _) = sessionFakeFixture(configuration: configuration)
        store.startManual(); _ = await sessionWaitUntil { await repository.createCount() == 1 }
        await repository.failNextAppend(); store.consume(sessionTick(0)); store.flush()
        _ = await sessionWaitUntil { @MainActor in store.writeSuspended }
        for second in 1...4 { store.consume(sessionTick(Double(second))); store.flush() }
        XCTAssertEqual(store.pendingSampleCount, 3); store.retryWriting()
        let drained = await sessionWaitUntil { @MainActor in store.pendingSampleCount == 0 }
        let id = try XCTUnwrap(store.activeSessionID)
        let dates = await repository.storedSamples(id).map(\.date.timeIntervalSince1970)
        XCTAssertTrue(drained)
        XCTAssertEqual(dates, [2, 3, 4])
        store.closeBlocking(timeout: 1)
    }

    func testFlushFailureRetriesFlushWhenNoBatchesRemain() async {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); _ = await sessionWaitUntil { @MainActor in store.activeSessionID != nil }
        await repository.failNextFlush(); store.flush()
        let failed = await sessionWaitUntil { @MainActor in store.writeSuspended }
        XCTAssertTrue(failed); XCTAssertEqual(store.pendingSampleCount, 0)
        store.retryWriting()
        let retried = await sessionWaitUntil { await repository.flushCalls == 2 }
        let attempts = await repository.attemptCount()
        XCTAssertTrue(retried); XCTAssertEqual(attempts, 0); XCTAssertNil(store.lastError)
        store.closeBlocking(timeout: 1)
    }

    func testNormalCloseDrainsPartialBatchAndFinishes() async throws {
        let (repository, store, _, _) = sessionFakeFixture(42)
        store.startManual(); store.consume(sessionTick(42)); store.closeBlocking(timeout: 1)
        _ = await sessionWaitUntil { @MainActor in store.lastSessionID != nil }
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        XCTAssertEqual(detail?.metadata.state, .completed)
        XCTAssertEqual(detail?.samples.map(\.date.timeIntervalSince1970), [42])
        XCTAssertFalse(store.isCapturing)
    }

    func testFlushPersistsWithoutEndingCapture() async throws {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); store.consume(sessionTick(0)); store.flush()
        let flushed = await sessionWaitUntil { @MainActor in store.writeRevision > 0 }
        let finishes = await repository.finishCount()
        XCTAssertTrue(flushed); XCTAssertTrue(store.isCapturing); XCTAssertEqual(finishes, 0)
        store.closeBlocking(timeout: 1)
    }

    func testSleepDrainAcknowledgesWritesWithoutEndingCapture() async throws {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); _ = await sessionWaitUntil { @MainActor in store.activeSessionID != nil }
        store.consume(sessionTick(0)); store.sleepBlocking(timeout: 1)
        let flushes = await repository.flushCalls, finishes = await repository.finishCount()
        let id = try XCTUnwrap(store.activeSessionID), saved = await repository.storedSamples(id)
        XCTAssertEqual(flushes, 1); XCTAssertEqual(finishes, 0); XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(store.isCapturing); XCTAssertEqual(store.currentState, .active(.manual))
        store.closeBlocking(timeout: 1)
    }

    func testSleepDrainPreservesAutomaticPostRollDeadline() async {
        let (repository, store, settings, _) = sessionFakeFixture()
        settings.automaticThermalSessionsEnabled = true; store.consume(sessionTick(0, pressure: .heavy))
        _ = await sessionWaitUntil { @MainActor in store.activeSessionID != nil }
        store.consume(sessionTick(10)); store.sleepBlocking(timeout: 1); store.consume(sessionTick(309))
        XCTAssertTrue(store.isCapturing)
        store.consume(sessionTick(310))
        let finished = await sessionWaitUntil { await repository.finishCount() == 1 }
        XCTAssertTrue(finished); store.closeBlocking(timeout: 1)
    }

    func testSleepDrainPreservesTwoHourDeadline() async {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); _ = await sessionWaitUntil { @MainActor in store.activeSessionID != nil }
        store.sleepBlocking(timeout: 1); store.consume(sessionTick(7_199))
        XCTAssertTrue(store.isCapturing)
        store.consume(sessionTick(7_200))
        let finished = await sessionWaitUntil { await repository.finishCount() == 1 }
        XCTAssertTrue(finished); store.closeBlocking(timeout: 1)
    }

    func testSleepTimeoutDuringCreateReconcilesOnExplicitRetryAndFinishes() async throws {
        let (repository, store, _, _) = sessionFakeFixture()
        await repository.gateNextCreate(); store.startManual(); store.consume(sessionTick(0))
        let entered = await sessionWaitUntil { await repository.createAttemptCount() == 1 }
        store.sleepBlocking(timeout: 0.05); await repository.releaseCreate()
        let released = await sessionWaitUntil { await repository.createCount() == 1 }
        let beforeRetry = await repository.createAttemptCount(); store.retryWriting()
        let active = await sessionWaitUntil { @MainActor in store.activeSessionID != nil }
        store.consume(sessionTick(1)); store.stop()
        let finished = await sessionWaitUntil { await repository.finishCount() == 1 }
        try await assertSleepCreateRecovery(repository, store, recovered: entered && released && active && finished, attemptsBeforeRetry: beforeRetry)
    }

    func testSleepDrainTimeoutSuspendsAndInvalidatesQueuedWrites() async {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); _ = await sessionWaitUntil { @MainActor in store.activeSessionID != nil }
        await repository.gateNextAppend(); store.consume(sessionTick(0)); store.sleepBlocking(timeout: 0.05)
        XCTAssertTrue(store.isCapturing); XCTAssertTrue(store.writeSuspended)
        XCTAssertEqual(store.lastError, ThermalSessionStore.genericErrorMessage); XCTAssertEqual(store.sessionReaderCount, 0)
        await repository.releaseAppend(); _ = await sessionWaitUntil { await repository.attemptCount() == 1 }
        store.consume(sessionTick(1)); store.flush()
        let attempts = await repository.attemptCount(), flushes = await repository.flushCalls, finishes = await repository.finishCount()
        XCTAssertEqual(attempts, 1); XCTAssertEqual(flushes, 0); XCTAssertEqual(finishes, 0)
    }

    func testCloseTimeoutInvalidatesQueuedFinishAndFlush() async {
        let (repository, store, _, _) = sessionFakeFixture()
        store.startManual(); _ = await sessionWaitUntil { await repository.createCount() == 1 }
        await repository.gateNextAppend(); store.consume(sessionTick(0))
        store.closeBlocking(timeout: 0.05)
        await repository.releaseAppend()
        _ = await sessionWaitUntil { await repository.attemptCount() == 1 }
        let finishes = await repository.finishCount(), flushes = await repository.flushCalls
        XCTAssertEqual(finishes, 0); XCTAssertEqual(flushes, 0)
    }

    func testRealTemporaryStorageRoundTripsManualCapture() async throws {
        let root = sessionTemporaryDirectory(), directory = root.appendingPathComponent("ThermalSessions")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = ThermalSessionRepository(directory: directory, now: { Date(timeIntervalSince1970: 1) })
        let store = ThermalSessionStore(repository: repository, settings: SettingsStore(), source: sessionSource(),
                                        now: { Date(timeIntervalSince1970: 1) })
        store.startManual(); store.consume(sessionTick(1)); store.closeBlocking(timeout: 1)
        _ = await sessionWaitUntil { @MainActor in store.lastSessionID != nil }
        let id = try XCTUnwrap(store.lastSessionID)
        let restored = try await ThermalSessionRepository(directory: directory, now: { Date(timeIntervalSince1970: 2) }).session(id: id)
        XCTAssertEqual(restored?.metadata.state, .completed)
        XCTAssertEqual(restored?.samples.map(\.date.timeIntervalSince1970), [1])
    }

    func testRelaunchMarksExistingCaptureInterruptedWithoutResuming() async throws {
        let root = sessionTemporaryDirectory(), directory = root.appendingPathComponent("ThermalSessions")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = ThermalSessionRepository(directory: directory, now: { Date(timeIntervalSince1970: 1) })
        let metadata = try await original.create(trigger: .manual, machine: "TestMac", chip: "TestChip",
                                                 fanMode: .system, fanConfig: FanUserConfig())
        try await original.append(samples: [ThermalSessionSample(date: Date(timeIntervalSince1970: 1))], to: metadata.id)
        let reopened = ThermalSessionRepository(directory: directory, now: { Date(timeIntervalSince1970: 2) })
        let store = ThermalSessionStore(repository: reopened, settings: SettingsStore(), source: sessionSource())
        try await store.reloadSummaries()
        XCTAssertEqual(store.summaries.first?.metadata.state, .interrupted)
        XCTAssertEqual(store.summaries.first?.sampleCount, 1); XCTAssertFalse(store.isCapturing)
    }

    func testUsageDetailAndDeleteForwardToRealRepository() async throws {
        let root = sessionTemporaryDirectory(), directory = root.appendingPathComponent("ThermalSessions")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = ThermalSessionRepository(directory: directory, now: { Date(timeIntervalSince1970: 1) })
        let store = ThermalSessionStore(repository: repository, settings: SettingsStore(), source: sessionSource(),
                                        now: { Date(timeIntervalSince1970: 1) })
        store.startManual(); store.consume(sessionTick(1)); store.closeBlocking(timeout: 1)
        _ = await sessionWaitUntil { @MainActor in store.lastSessionID != nil }
        let id = try XCTUnwrap(store.lastSessionID)
        let initialUsage = try await store.usage(), initialDetail = try await store.detail(id: id)
        XCTAssertGreaterThan(initialUsage, 0); XCTAssertNotNil(initialDetail)
        try await store.delete(id: id)
        let finalUsage = try await store.usage()
        XCTAssertEqual(finalUsage, 0); XCTAssertTrue(store.summaries.isEmpty)
    }

    func testAutomaticDisableStopsCaptureAndQueuedWrites() async {
        let (repository, store, settings, _) = sessionFakeFixture()
        settings.automaticThermalSessionsEnabled = true
        store.consume(sessionTick(0, pressure: .heavy))
        await repository.gateNextAppend()
        store.consume(sessionTick(1)); store.flush()
        let entered = await sessionWaitUntil { await repository.attemptCount() == 1 }
        settings.automaticThermalSessionsEnabled = false
        store.consume(sessionTick(2)); store.flush()
        let finished = await releaseAndFinishSession(repository), attempts = await repository.attemptCount()
        XCTAssertTrue(entered && finished); XCTAssertFalse(store.isCapturing); XCTAssertEqual(attempts, 1)
    }

    func testConsentRevocationDuringBlockedCreateSuccessFinishesWithoutOverlap() async {
        let (repository, store, settings, _) = sessionFakeFixture()
        let attempts = await revokeConsentDuringBlockedCreate(repository, store, settings)
        await repository.releaseCreate()
        let finished = await sessionWaitUntil { await repository.finishCount() == 1 }
        let finalAttempts = await repository.createAttemptCount(), sessions = await repository.createCount()
        XCTAssertTrue(finished && attempts == 1 && finalAttempts == 1 && sessions == 1)
        XCTAssertNil(store.lastError); XCTAssertFalse(store.writeSuspended); XCTAssertNil(store.activeSessionID)
        store.closeBlocking(timeout: 1)
    }

    func testConsentRevocationDuringBlockedCreateFailureExposesRetryWithoutOverlap() async {
        let (repository, store, settings, _) = sessionFakeFixture(); await repository.failNextCreate()
        let attempts = await revokeConsentDuringBlockedCreate(repository, store, settings)
        await repository.releaseCreate()
        let failed = await sessionWaitUntil { @MainActor in store.lastError != nil }
        let finishes = await repository.finishCount()
        XCTAssertTrue(failed && attempts == 1 && finishes == 0)
        XCTAssertTrue(store.writeSuspended && !store.needsSessionSampling && !store.isCapturing)
        store.retryWriting()
        let recovered = await sessionWaitUntil { await repository.finishCount() == 1 }
        XCTAssertTrue(recovered); XCTAssertNil(store.lastError); store.closeBlocking(timeout: 1)
    }

    func testAutomaticCaptureRecordsTriggerEventWithoutOlderBackfill() async throws {
        let old = AppEvent(date: Date(timeIntervalSince1970: -1), payload: .systemDidWake)
        let error = AppEvent(date: Date(timeIntervalSince1970: 0), payload: .error("free-form /private/path"))
        let trigger = AppEvent(date: Date(timeIntervalSince1970: 0), payload: .alertRaised(ruleID: UUID(), subject: .thermalPressure(.heavy), value: nil, sensorID: nil))
        let source = sessionSource(events: { [old, error, trigger] }, alertRaised: { true })
        let (repository, store, settings, _) = sessionFakeFixture(source: source)
        settings.automaticThermalSessionsEnabled = true
        store.consume(sessionTick(0)); store.closeBlocking(timeout: 1)
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        XCTAssertEqual(detail?.events.map(\.date), [Date(timeIntervalSince1970: 0)])
        XCTAssertEqual(detail?.events.first?.kind, trigger.payload.csvToken)
    }

    func testManualRollbackDropsPreStartLiveTickButKeepsRealPreRoll() async throws {
        let source = sessionSource(preRoll: { _, _ in [ThermalSessionSample(date: Date(timeIntervalSince1970: 900))] })
        let (repository, store, _, _) = sessionFakeFixture(10, source: source)
        store.consume(sessionTick(1_000)); store.startManual()
        store.consume(sessionTick(10)); store.consume(sessionTick(1_001)); store.closeBlocking(timeout: 1)
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        XCTAssertEqual(detail?.metadata.start, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(detail?.samples.map(\.date.timeIntervalSince1970), [900, 1_001])
    }

    func testAutomaticRollbackDropsTriggerTickBeforeClampedStart() async throws {
        let source = sessionSource(preRoll: { _, _ in [ThermalSessionSample(date: Date(timeIntervalSince1970: 900))] })
        let (repository, store, settings, _) = sessionFakeFixture(source: source)
        settings.automaticThermalSessionsEnabled = true
        store.consume(sessionTick(1_000)); store.consume(sessionTick(10, pressure: .heavy))
        store.consume(sessionTick(1_001, pressure: .heavy)); store.closeBlocking(timeout: 1)
        let id = try XCTUnwrap(store.lastSessionID), detail = try await repository.session(id: id)
        XCTAssertEqual(detail?.metadata.start, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(detail?.metadata.trigger, .thermalPressure)
        XCTAssertEqual(detail?.samples.map(\.date.timeIntervalSince1970), [900, 1_001])
    }

    func testTopProcessPolicyIsActiveOnlyAndCadenceLimited() {
        XCTAssertNil(ThermalSessionSamplingPolicy.processRequest(capturing: false, elapsed: nil))
        XCTAssertEqual(ThermalSessionSamplingPolicy.processRequest(capturing: true, elapsed: nil)?.limit, 5)
        XCTAssertNil(ThermalSessionSamplingPolicy.processRequest(capturing: true, elapsed: 9.74))
        XCTAssertEqual(ThermalSessionSamplingPolicy.processRequest(capturing: true, elapsed: 9.75)?.limit, 5)
    }
}
