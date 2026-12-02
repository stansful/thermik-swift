import Foundation
import ThermikCore
import XCTest

private actor DiagnosticTestGate {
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

private actor DiagnosticSleepController {
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]
    private var entered = 0
    private var finished: [Int] = []

    func wait() async {
        entered += 1
        let identity = entered
        await withCheckedContinuation { continuations[identity] = $0 }
        finished.append(identity)
    }

    func resume(_ identity: Int) {
        continuations[identity]?.resume()
        continuations[identity] = nil
    }

    func enteredCount() -> Int { entered }
    func finishedIDs() -> [Int] { finished }
}

private struct DiagnosticRepositorySnapshot: Sendable {
    let attempts: Int
    let tokens: [String]
    let flushes: Int
    let reads: Int
}

private enum DiagnosticTestError: Error { case injected }

private actor DiagnosticRepositoryDouble: DiagnosticEventRepositoryProtocol {
    private let gate: DiagnosticTestGate?
    private let retryGate: DiagnosticTestGate?
    private let appendFailures: Int
    private let flushFailures: Int
    private var appended: [AppEvent] = []
    private var attempts = 0
    private var flushes = 0
    private var reads = 0

    init(gate: DiagnosticTestGate? = nil, retryGate: DiagnosticTestGate? = nil,
         appendFailures: Int = 0, flushFailures: Int = 0) {
        self.gate = gate
        self.retryGate = retryGate
        self.appendFailures = appendFailures
        self.flushFailures = flushFailures
    }

    func append(_ events: [AppEvent]) async throws {
        attempts += 1
        if attempts == 1 { await gate?.wait() }
        if attempts == 2 { await retryGate?.wait() }
        guard attempts > appendFailures else { throw DiagnosticTestError.injected }
        appended.append(contentsOf: events)
    }

    func events() async throws -> [PersistentDiagnosticEvent] {
        reads += 1
        return appended.compactMap { event in
            DiagnosticEventSanitizer.token(for: event.payload).map { PersistentDiagnosticEvent(date: event.date, token: $0) }
        }
    }

    func flush() async throws {
        flushes += 1
        guard flushes > flushFailures else { throw DiagnosticTestError.injected }
    }
    func usage() async throws -> Int { appended.count }
    func deleteAll() async throws { appended.removeAll() }

    func snapshot() -> DiagnosticRepositorySnapshot {
        let tokens = appended.compactMap { DiagnosticEventSanitizer.token(for: $0.payload) }
        return DiagnosticRepositorySnapshot(attempts: attempts, tokens: tokens, flushes: flushes, reads: reads)
    }
}

@MainActor private final class DiagnosticSettingsDouble: DiagnosticEventSettingsProviding {
    private var observer: (() -> Void)?
    var diagnosticHistoryEnabled = false { didSet { observer?() } }

    func setDiagnosticHistoryObserver(_ observer: @escaping () -> Void) {
        self.observer = observer
    }
}

@MainActor private func diagnosticFixture(_ repository: any DiagnosticEventRepositoryProtocol,
                                          batchDelay: TimeInterval = 60)
        -> (DiagnosticEventService, DiagnosticSettingsDouble) {
    let settings = DiagnosticSettingsDouble()
    let service = DiagnosticEventService(settings: settings, repository: repository, batchDelay: batchDelay)
    return (service, settings)
}

@MainActor private func realDiagnosticFixture(directory: URL)
        -> (DiagnosticEventService, DiagnosticSettingsDouble) {
    let repository = DiagnosticEventRepository(directory: directory, now: { Date(timeIntervalSince1970: 1_000) })
    return diagnosticFixture(repository)
}

private func diagnosticTemporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("DiagnosticTask2Tests-\(UUID().uuidString)", isDirectory: true)
}

private func waitForDiagnosticCondition(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

@MainActor private func waitForDiagnosticMainCondition(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private func diagnosticDiskText(_ directory: URL) -> String {
    let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return urls.compactMap { try? String(decoding: Data(contentsOf: $0), as: UTF8.self) }.joined()
}

private func assertDiagnosticAttempts(_ repository: DiagnosticRepositoryDouble, _ expected: Int) async {
    let snapshot = await repository.snapshot()
    XCTAssertEqual(snapshot.attempts, expected)
}

private func assertDiagnosticReads(_ repository: DiagnosticRepositoryDouble, _ expected: Int) async {
    let snapshot = await repository.snapshot()
    XCTAssertEqual(snapshot.reads, expected)
}

@MainActor private func beginGatedRetry() async
        -> (DiagnosticEventService, DiagnosticSettingsDouble, DiagnosticTestGate) {
    let gate = DiagnosticTestGate(), repository = DiagnosticRepositoryDouble(gate: gate)
    let (service, settings) = diagnosticFixture(repository)
    settings.diagnosticHistoryEnabled = true
    let event = AppEvent(date: Date(timeIntervalSince1970: 100), payload: .error("retry"))
    service.handle(.writeFailed(.init(events: [event], generation: nil)))
    service.retryAfterWriteFailure()
    let started = await waitForDiagnosticCondition { await repository.snapshot().attempts == 1 }; XCTAssertTrue(started)
    return (service, settings, gate)
}

@MainActor private func assertPromptDiagnostic(_ payload: AppEventPayload) async {
    let repository = DiagnosticRepositoryDouble()
    let (service, settings) = diagnosticFixture(repository)
    settings.diagnosticHistoryEnabled = true
    service.record(payload: payload, date: Date(timeIntervalSince1970: 100))
    let wrote = await waitForDiagnosticCondition { await repository.snapshot().attempts == 1 }
    XCTAssertTrue(wrote)
    service.closeBlocking(timeout: 1)
}

@MainActor private func runCanceledBatchSetup(_ service: DiagnosticEventService, _ settings: DiagnosticSettingsDouble,
                                              _ repository: DiagnosticRepositoryDouble,
                                              _ sleeper: DiagnosticSleepController) async {
    settings.diagnosticHistoryEnabled = true
    service.record(payload: .systemWillSleep, date: Date(timeIntervalSince1970: 100))
    let first = await waitForDiagnosticCondition { await sleeper.enteredCount() == 1 }; XCTAssertTrue(first)
    service.record(payload: .error("prompt"), date: Date(timeIntervalSince1970: 101))
    let wrote = await waitForDiagnosticCondition { await repository.snapshot().attempts == 1 }; XCTAssertTrue(wrote)
    service.record(payload: .systemDidWake, date: Date(timeIntervalSince1970: 102))
    let second = await waitForDiagnosticCondition { await sleeper.enteredCount() == 2 }; XCTAssertTrue(second)
}

@MainActor final class DiagnosticEventServiceTests: XCTestCase {
    func testAbsentSettingDefaultsFalseAndResetRemovesConsent() {
        let suite = "DiagnosticTask2Tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        XCTAssertFalse(DiagnosticEventSettings.isEnabled(in: defaults))
        defaults.set(true, forKey: DiagnosticEventSettings.enabledKey)
        DiagnosticEventSettings.reset(in: defaults)
        XCTAssertFalse(DiagnosticEventSettings.isEnabled(in: defaults))
        defaults.removePersistentDomain(forName: suite)
    }

    func testOffServiceCreatesNoDirectoryOrWrites() async {
        let root = diagnosticTemporaryRoot(), directory = root.appendingPathComponent("DiagnosticEvents"); defer { try? FileManager.default.removeItem(at: root) }
        let (service, _) = realDiagnosticFixture(directory: directory)
        service.record(payload: .error("private path"), date: Date())
        service.flush()
        let usage = await service.usage()
        XCTAssertEqual(usage, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        service.closeBlocking(timeout: 1)
    }

    func testEnableDoesNotBackfillAndPersistsOnlySanitizedLaterEvents() async throws {
        let root = diagnosticTemporaryRoot(), directory = root.appendingPathComponent("DiagnosticEvents"); defer { try? FileManager.default.removeItem(at: root) }
        let (service, settings) = realDiagnosticFixture(directory: directory)
        service.record(payload: .appLaunched(version: "before-consent"), date: Date(timeIntervalSince1970: 900))
        settings.diagnosticHistoryEnabled = true
        service.record(payload: .error("/Users/private/task2-secret"), date: Date(timeIntervalSince1970: 1_000))
        service.flush()
        let events = try await service.events()
        XCTAssertEqual(events.map(\.token), ["error"])
        XCTAssertFalse(diagnosticDiskText(directory).contains("task2-secret"))
        service.closeBlocking(timeout: 1)
    }

    func testCanceledOldBatchCannotSubmitNewRoutineBatchEarly() async {
        let repository = DiagnosticRepositoryDouble(), sleeper = DiagnosticSleepController()
        let settings = DiagnosticSettingsDouble()
        let service = DiagnosticEventService(settings: settings, repository: repository,
                                             batchSleep: { _ in await sleeper.wait() })
        await runCanceledBatchSetup(service, settings, repository, sleeper)
        await sleeper.resume(1)
        let finished = await waitForDiagnosticCondition { await sleeper.finishedIDs() == [1] }; XCTAssertTrue(finished)
        await Task.yield(); _ = await service.usage()
        await assertDiagnosticAttempts(repository, 1)
        await sleeper.resume(2); service.closeBlocking(timeout: 1)
    }

    func testRoutineEventUsesFiveSecondBatching() async {
        XCTAssertEqual(DiagnosticEventService.defaultBatchDelay, 5)
        let repository = DiagnosticRepositoryDouble()
        let (service, settings) = diagnosticFixture(repository, batchDelay: 0.08)
        settings.diagnosticHistoryEnabled = true
        service.record(payload: .appLaunched(version: "1"), date: Date())
        try? await Task.sleep(for: .milliseconds(10))
        await assertDiagnosticAttempts(repository, 0)
        let wrote = await waitForDiagnosticCondition { await repository.snapshot().attempts == 1 }
        XCTAssertTrue(wrote)
        service.closeBlocking(timeout: 1)
    }

    func testSafetyEventAppendsPromptly() async { await assertPromptDiagnostic(.safetyOverride(engaged: true, temperatureC: 99)) }
    func testHelperEventAppendsPromptly() async { await assertPromptDiagnostic(.helperReverted(reason: "leaseExpired")) }
    func testErrorEventAppendsPromptly() async { await assertPromptDiagnostic(.error("private")) }

    func testDisableCancelsScheduledBatchWithoutAnotherEvent() async {
        let repository = DiagnosticRepositoryDouble()
        let (service, settings) = diagnosticFixture(repository, batchDelay: 0.03)
        settings.diagnosticHistoryEnabled = true
        service.record(payload: .appLaunched(version: "1"), date: Date())
        settings.diagnosticHistoryEnabled = false
        try? await Task.sleep(for: .milliseconds(80))
        await assertDiagnosticAttempts(repository, 0)
        service.closeBlocking(timeout: 1)
    }

    func testDisableInvalidatesQueuedAppendWithoutAnotherEvent() async {
        let gate = DiagnosticTestGate(), repository = DiagnosticRepositoryDouble(gate: gate)
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .helperStatus(.connecting), date: Date())
        let entered = await waitForDiagnosticCondition { await repository.snapshot().attempts == 1 }
        XCTAssertTrue(entered)
        service.record(payload: .error("queued"), date: Date())
        settings.diagnosticHistoryEnabled = false
        await gate.open(); _ = await service.usage()
        await assertDiagnosticAttempts(repository, 1)
        service.closeBlocking(timeout: 1)
    }

    func testNormalCloseDrainsPendingBatchAndFlushes() async {
        let repository = DiagnosticRepositoryDouble()
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true
        service.record(payload: .appLaunched(version: "1"), date: Date())
        service.closeBlocking(timeout: 1)
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.attempts, 1)
        XCTAssertEqual(snapshot.flushes, 1)
    }

    func testTimedOutCloseInvalidatesQueuedAppend() async {
        let gate = DiagnosticTestGate(), repository = DiagnosticRepositoryDouble(gate: gate)
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .helperStatus(.connecting), date: Date())
        let entered = await waitForDiagnosticCondition { await repository.snapshot().attempts == 1 }
        XCTAssertTrue(entered)
        service.record(payload: .error("queued"), date: Date())
        service.closeBlocking(timeout: 0); await gate.open()
        let flushed = await waitForDiagnosticCondition { await repository.snapshot().flushes == 1 }
        XCTAssertTrue(flushed)
        await assertDiagnosticAttempts(repository, 1)
    }

    func testOnlyExplicitReportPathLoadsPersistedHistory() async throws {
        let repository = DiagnosticRepositoryDouble()
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("private"), date: Date(timeIntervalSince1970: 1_000))
        service.flush()
        let defaultReport = DiagnosticsEngine.eventsMarkdown([], limit: 50)
        await assertDiagnosticReads(repository, 0)
        let explicit = try await DiagnosticEventReport.withEventHistory(base: defaultReport, service: service)
        XCTAssertTrue(explicit.contains("Diagnostic event history"))
        await assertDiagnosticReads(repository, 1)
        service.closeBlocking(timeout: 1)
    }

    func testDeleteRemovesSavedEventsAndReportsActualUsage() async throws {
        let root = diagnosticTemporaryRoot(), directory = root.appendingPathComponent("DiagnosticEvents"); defer { try? FileManager.default.removeItem(at: root) }
        let (service, settings) = realDiagnosticFixture(directory: directory)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("private"), date: Date(timeIntervalSince1970: 1_000))
        service.flush()
        let before = await service.usage(), result = await service.deleteSavedEvents()
        let after = await service.usage(), events = try await service.events()
        XCTAssertGreaterThan(before ?? 0, 0)
        XCTAssertEqual(result?.bytesRemoved, before)
        XCTAssertEqual(after, 0); XCTAssertTrue(events.isEmpty)
        service.closeBlocking(timeout: 1)
    }

    func testAppendFailureSuspendsLaterWritesAndReportsOnce() async {
        let repository = DiagnosticRepositoryDouble(appendFailures: 1), events = EventLogStore()
        let (service, settings) = diagnosticFixture(repository)
        service.onWriteError = { events.record($0) }
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("first secret"), date: Date())
        let failed = await waitForDiagnosticMainCondition { service.writeSuspended }; XCTAssertTrue(failed)
        service.record(payload: .error("later"), date: Date()); service.flush(); _ = await service.usage()
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.attempts, 1); XCTAssertEqual(snapshot.flushes, 0)
        XCTAssertEqual(events.errors.count, 1); XCTAssertFalse(events.errors.joined().contains("secret"))
        service.closeBlocking(timeout: 1)
    }

    func testFlushFailureSuspendsLaterAppendAndFlushAttempts() async {
        let repository = DiagnosticRepositoryDouble(flushFailures: 1), events = EventLogStore()
        let (service, settings) = diagnosticFixture(repository)
        service.onWriteError = { events.record($0) }
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("first"), date: Date())
        let appended = await waitForDiagnosticCondition { await repository.snapshot().attempts == 1 }; XCTAssertTrue(appended)
        service.flush()
        let failed = await waitForDiagnosticMainCondition { service.writeSuspended }; XCTAssertTrue(failed)
        service.record(payload: .error("later"), date: Date()); service.flush(); _ = await service.usage()
        let snapshot = await repository.snapshot()
        XCTAssertEqual(snapshot.attempts, 1); XCTAssertEqual(snapshot.flushes, 1); XCTAssertEqual(events.errors.count, 1)
        service.closeBlocking(timeout: 1)
    }

    func testStaleOrdinarySuccessDeliveredAfterFailureKeepsRetryAvailable() async {
        let repository = DiagnosticRepositoryDouble()
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true
        let staleSuccess = DiagnosticEventPumpNotice.wrote
        service.handle(.writeFailed(.init(events: [], generation: nil)))
        service.handle(staleSuccess)
        XCTAssertTrue(service.writeSuspended)
        service.retryAfterWriteFailure()
        let recovered = await waitForDiagnosticMainCondition { !service.writeSuspended }; XCTAssertTrue(recovered)
        service.closeBlocking(timeout: 1)
    }

    func testFailedExplicitRetryKeepsWritesSuspended() async {
        let repository = DiagnosticRepositoryDouble(appendFailures: 2)
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("first"), date: Date())
        let failed = await waitForDiagnosticMainCondition { service.writeSuspended }; XCTAssertTrue(failed)
        service.retryAfterWriteFailure()
        let attempted = await waitForDiagnosticCondition { await repository.snapshot().attempts == 2 }; XCTAssertTrue(attempted)
        _ = await service.usage()
        XCTAssertTrue(service.writeSuspended)
        service.closeBlocking(timeout: 1)
    }

    func testStaleRetrySuccessAfterNewerFailureKeepsSuspension() async {
        let (service, _, gate) = await beginGatedRetry()
        let retryA = service.activeRetry!
        service.retryAfterWriteFailure()
        let retryB = service.activeRetry!
        service.handle(.writeFailed(.init(events: [], generation: nil, retryAttempt: retryB)))
        service.handle(.retrySucceeded(retryA))
        XCTAssertTrue(service.writeSuspended)
        await gate.open()
        service.closeBlocking(timeout: 1)
    }

    func testDisableInvalidatesInFlightRetrySuccess() async {
        let (service, settings, gate) = await beginGatedRetry()
        let retryA = service.activeRetry!
        settings.diagnosticHistoryEnabled = false
        settings.diagnosticHistoryEnabled = true
        service.handle(.retrySucceeded(retryA))
        XCTAssertTrue(service.writeSuspended)
        await gate.open()
        service.closeBlocking(timeout: 1)
    }

    func testTimedOutCloseInvalidatesInFlightRetrySuccess() async {
        let (service, _, gate) = await beginGatedRetry()
        let retryA = service.activeRetry!
        service.closeBlocking(timeout: 0)
        service.handle(.retrySucceeded(retryA))
        XCTAssertTrue(service.writeSuspended)
        await gate.open()
    }

    func testSuccessfulRetryRecoversOnlyAfterPumpConfirmation() async {
        let gate = DiagnosticTestGate(), repository = DiagnosticRepositoryDouble(retryGate: gate, appendFailures: 1)
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("first"), date: Date())
        let failed = await waitForDiagnosticMainCondition { service.writeSuspended }; XCTAssertTrue(failed)
        service.retryAfterWriteFailure()
        let started = await waitForDiagnosticCondition { await repository.snapshot().attempts == 2 }; XCTAssertTrue(started)
        XCTAssertTrue(service.writeSuspended)
        await gate.open()
        let recovered = await waitForDiagnosticMainCondition { !service.writeSuspended }; XCTAssertTrue(recovered)
        service.closeBlocking(timeout: 1)
    }

    func testExplicitRetryResumesSuspendedWrites() async throws {
        let repository = DiagnosticRepositoryDouble(appendFailures: 1)
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("first"), date: Date(timeIntervalSince1970:100))
        let failed = await waitForDiagnosticMainCondition { service.writeSuspended }; XCTAssertTrue(failed)
        service.record(payload: .systemDidWake, date: Date(timeIntervalSince1970:101)); service.retryAfterWriteFailure()
        let recovered = await waitForDiagnosticMainCondition { !service.writeSuspended }; XCTAssertTrue(recovered)
        let events = try await repository.events()
        XCTAssertEqual(events.map(\.token), ["error", "wake"])
        XCTAssertEqual(events.map(\.date), [Date(timeIntervalSince1970:100), Date(timeIntervalSince1970:101)])
        service.closeBlocking(timeout: 1)
    }

    func testSuspendedPendingEventsKeepNewestTwoThousand() async throws {
        let repository = DiagnosticRepositoryDouble(appendFailures: 1)
        let (service, settings) = diagnosticFixture(repository)
        settings.diagnosticHistoryEnabled = true; service.record(payload: .error("first"), date: Date(timeIntervalSince1970:0))
        let failed = await waitForDiagnosticMainCondition { service.writeSuspended }; XCTAssertTrue(failed)
        for offset in 1...2_005 { service.record(payload: .appLaunched(version: "x"), date: Date(timeIntervalSince1970:Double(offset))) }
        service.retryAfterWriteFailure()
        let recovered = await waitForDiagnosticMainCondition { !service.writeSuspended }; XCTAssertTrue(recovered)
        let events = try await repository.events()
        XCTAssertEqual(events.count, 2_000); XCTAssertEqual(events.first?.date, Date(timeIntervalSince1970:6))
        XCTAssertEqual(events.last?.date, Date(timeIntervalSince1970:2_005))
        service.closeBlocking(timeout: 1)
    }

    func testDemoLocationIsIsolatedByBundleIdentifier() {
        let temporary = URL(fileURLWithPath: "/tmp")
        let first = DiagnosticEventLocation.demo(temporary: temporary, bundleIdentifier: "first")
        let second = DiagnosticEventLocation.demo(temporary: temporary, bundleIdentifier: "second")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, "DiagnosticEvents")
    }
}
