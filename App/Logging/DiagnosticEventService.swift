import Foundation
import Observation
import os
import ThermikCore

protocol DiagnosticEventRepositoryProtocol: Sendable {
    func append(_ events: [AppEvent]) async throws
    func events() async throws -> [PersistentDiagnosticEvent]
    func flush() async throws
    func usage() async throws -> Int
    func deleteAll() async throws
}

extension DiagnosticEventRepository: DiagnosticEventRepositoryProtocol {}

@MainActor protocol DiagnosticEventSettingsProviding: AnyObject {
    var diagnosticHistoryEnabled: Bool { get }
    func setDiagnosticHistoryObserver(_ observer: @escaping () -> Void)
}

struct DiagnosticEventDeletionResult: Sendable {
    let bytesRemoved: Int
    let remainingBytes: Int?
    let errorMessage: String?

    init(before: Int?, after: Int?, errorMessage: String?) {
        bytesRemoved = Self.removedBytes(before: before, after: after, errorMessage: errorMessage)
        remainingBytes = after
        self.errorMessage = errorMessage
    }

    private static func removedBytes(before: Int?, after: Int?, errorMessage: String?) -> Int {
        if let before, let after { return max(0, before - after) }
        guard errorMessage == nil else { return 0 }
        return before ?? 0
    }
}

enum DiagnosticEventServiceError: Error, Sendable {
    case closed
    case readFailed(String)
}

private typealias DiagnosticEventsContinuation =
    CheckedContinuation<Result<[PersistentDiagnosticEvent], DiagnosticEventServiceError>, Never>

private final class DiagnosticEventLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var closed = false

    var current: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func invalidate() {
        lock.lock()
        generation &+= 1
        lock.unlock()
    }

    func close() {
        lock.lock()
        closed = true
        generation &+= 1
        lock.unlock()
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed && generation == candidate
    }
}

private enum DiagnosticEventCommand: Sendable {
    case append([AppEvent], generation: UInt64)
    case retry([AppEvent], generation: UInt64, attempt: UUID)
    case flush
    case close(DispatchSemaphore)
    case events(DiagnosticEventsContinuation)
    case usage(CheckedContinuation<Int?, Never>)
    case delete(CheckedContinuation<DiagnosticEventDeletionResult, Never>)

    var blocksWhileSuspended: Bool {
        switch self {
        case .append, .flush, .close: return true
        case .retry, .events, .usage, .delete: return false
        }
    }
}

struct DiagnosticEventPumpFailure: Sendable {
    let events: [AppEvent]
    let generation: UInt64?
    let retryAttempt: UUID?

    init(events: [AppEvent], generation: UInt64?, retryAttempt: UUID? = nil) {
        self.events = events
        self.generation = generation
        self.retryAttempt = retryAttempt
    }
}

enum DiagnosticEventPumpNotice: Sendable {
    case wrote
    case retrySucceeded(UUID)
    case deleted
    case requeue([AppEvent], generation: UInt64)
    case writeFailed(DiagnosticEventPumpFailure)
}

@MainActor @Observable final class DiagnosticEventService {
    static let defaultBatchDelay: TimeInterval = 5
    static let pendingCapacity = 2_000

    @ObservationIgnored private let log = Logger(subsystem: "app.thermik.Thermik", category: "diagnostic-history")
    @ObservationIgnored var onWriteError: @MainActor (AppEventPayload) -> Void = { _ in }
    @ObservationIgnored private let settings: any DiagnosticEventSettingsProviding
    @ObservationIgnored private let repository: any DiagnosticEventRepositoryProtocol
    @ObservationIgnored private let batchDelay: TimeInterval
    @ObservationIgnored private let batchSleep: @Sendable (TimeInterval) async -> Void
    @ObservationIgnored private let lifecycle = DiagnosticEventLifecycle()
    @ObservationIgnored private var pendingEvents: [AppEvent] = []
    @ObservationIgnored private var commands: AsyncStream<DiagnosticEventCommand>.Continuation?
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var batchIdentity: UUID?
    @ObservationIgnored private var isClosed = false
    private(set) var writeRevision: UInt64 = 0
    private(set) var writeSuspended = false
    @ObservationIgnored private(set) var activeRetry: UUID?

    init(settings: any DiagnosticEventSettingsProviding, repository: any DiagnosticEventRepositoryProtocol,
         batchDelay: TimeInterval = DiagnosticEventService.defaultBatchDelay,
         batchSleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.settings = settings
        self.repository = repository
        self.batchDelay = batchDelay
        self.batchSleep = batchSleep
        settings.setDiagnosticHistoryObserver { [weak self] in self?.diagnosticHistorySettingChanged() }
    }

    func record(payload: AppEventPayload, date: Date) {
        guard !isClosed, settings.diagnosticHistoryEnabled else { return }
        appendPending(AppEvent(date: date, payload: payload))
        guard !writeSuspended else { return }
        if Self.isPrompt(payload) { submitPending(); return }
        scheduleBatch()
    }

    func events() async throws -> [PersistentDiagnosticEvent] {
        guard !isClosed else { throw DiagnosticEventServiceError.closed }
        submitPending()
        let result = await withCheckedContinuation { (continuation: DiagnosticEventsContinuation) in
            send(.events(continuation))
        }
        return try result.get()
    }

    func usage() async -> Int? {
        guard !isClosed else { return nil }
        return await withCheckedContinuation { continuation in send(.usage(continuation)) }
    }

    func deleteSavedEvents() async -> DiagnosticEventDeletionResult? {
        guard !isClosed else { return nil }
        invalidatePending()
        return await withCheckedContinuation { continuation in send(.delete(continuation)) }
    }

    func flush() {
        guard !isClosed, settings.diagnosticHistoryEnabled, !writeSuspended else { return }
        submitPending()
        send(.flush)
    }

    func retryAfterWriteFailure() {
        guard !isClosed, settings.diagnosticHistoryEnabled, writeSuspended else { return }
        batchTask?.cancel(); batchTask = nil; batchIdentity = nil
        let events = pendingEvents
        pendingEvents.removeAll()
        let attempt = UUID()
        activeRetry = attempt
        send(.retry(events, generation: lifecycle.current, attempt: attempt))
    }

    func closeBlocking(timeout: TimeInterval) {
        guard !isClosed else { return }
        submitPending()
        isClosed = true; activeRetry = nil
        batchTask?.cancel(); batchIdentity = nil
        guard let commands else { lifecycle.close(); return }
        let done = DispatchSemaphore(value: 0)
        commands.yield(.close(done))
        commands.finish()
        _ = done.wait(timeout: .now() + timeout)
        lifecycle.close()
    }

    private static func isPrompt(_ payload: AppEventPayload) -> Bool {
        switch payload {
        case .helperReverted, .helperStatus, .safetyOverride, .error: return true
        case .alertRaised, .alertCleared, .fanModeChanged, .systemWillSleep, .systemDidWake,
             .powerSourceChanged, .thermalPressureChanged, .appLaunched: return false
        }
    }

    private func diagnosticHistorySettingChanged() {
        invalidatePending()
    }

    private func invalidatePending() {
        lifecycle.invalidate()
        activeRetry = nil
        pendingEvents.removeAll()
        batchTask?.cancel()
        batchTask = nil
        batchIdentity = nil
    }

    private func scheduleBatch() {
        guard batchTask == nil else { return }
        let generation = lifecycle.current, delay = batchDelay, sleep = batchSleep, identity = UUID()
        batchIdentity = identity
        batchTask = Task { @MainActor [weak self] in
            await sleep(delay)
            self?.submitScheduledBatch(identity: identity, generation: generation)
        }
    }

    private func submitScheduledBatch(identity: UUID, generation: UInt64) {
        guard !Task.isCancelled, batchIdentity == identity, lifecycle.isCurrent(generation), !isClosed,
              settings.diagnosticHistoryEnabled else { return }
        batchTask = nil; batchIdentity = nil
        submitPending()
    }

    private func appendPending(_ event: AppEvent) {
        pendingEvents.append(event)
        trimPending()
    }

    private func requeue(_ events: [AppEvent], generation: UInt64?) {
        guard !events.isEmpty, !isClosed, settings.diagnosticHistoryEnabled else { return }
        if let generation, !lifecycle.isCurrent(generation) { return }
        pendingEvents.insert(contentsOf: events, at: 0)
        trimPending()
    }

    private func trimPending() {
        guard pendingEvents.count > Self.pendingCapacity else { return }
        pendingEvents.removeFirst(pendingEvents.count - Self.pendingCapacity)
    }

    private func submitPending() {
        guard !pendingEvents.isEmpty, !isClosed, settings.diagnosticHistoryEnabled, !writeSuspended else { return }
        batchTask?.cancel()
        batchTask = nil
        batchIdentity = nil
        send(.append(pendingEvents, generation: lifecycle.current))
        pendingEvents.removeAll()
    }

    private func send(_ command: DiagnosticEventCommand) {
        if commands == nil { startPump() }
        commands?.yield(command)
    }

    private func startPump() {
        let (stream, continuation) = AsyncStream.makeStream(of: DiagnosticEventCommand.self)
        commands = continuation
        let notice: @Sendable (DiagnosticEventPumpNotice) -> Void = { [weak self] notice in
            Task { @MainActor in self?.handle(notice) }
        }
        let repository = self.repository, lifecycle = self.lifecycle
        Task.detached(priority: .utility) { await Self.pump(stream, repository: repository, lifecycle: lifecycle, notice: notice) }
    }

    nonisolated private static func pump(_ stream: AsyncStream<DiagnosticEventCommand>,
                                         repository: any DiagnosticEventRepositoryProtocol,
                                         lifecycle: DiagnosticEventLifecycle,
                                         notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async {
        var suspended = false
        for await command in stream {
            if suspended, command.blocksWhileSuspended { skip(command, notice: notice); continue }
            if case .retry = command { suspended = false }
            let failure = await process(command, repository: repository, lifecycle: lifecycle, notice: notice)
            if let failure { suspended = true; notice(.writeFailed(failure)) }
        }
    }

    nonisolated private static func skip(_ command: DiagnosticEventCommand,
                                         notice: @Sendable (DiagnosticEventPumpNotice) -> Void) {
        switch command {
        case .append(let events, let generation): notice(.requeue(events, generation: generation))
        case .close(let done): done.signal()
        default: break
        }
    }

    nonisolated private static func process(_ command: DiagnosticEventCommand,
                                            repository: any DiagnosticEventRepositoryProtocol,
                                            lifecycle: DiagnosticEventLifecycle,
                                            notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async -> DiagnosticEventPumpFailure? {
        switch command {
        case .append(let events, let generation): return await append(events, generation: generation, repository: repository, lifecycle: lifecycle, notice: notice)
        case .retry(let events, let generation, let attempt): return await retry(events, generation: generation, attempt: attempt, repository: repository, lifecycle: lifecycle, notice: notice)
        case .flush: return await flush(repository: repository, notice: notice)
        case .close(let done): return await close(repository: repository, done: done, notice: notice)
        case .events(let continuation): await readEvents(repository: repository, continuation: continuation); return nil
        case .usage(let continuation): continuation.resume(returning: try? await repository.usage()); return nil
        case .delete(let continuation): await delete(repository: repository, continuation: continuation, notice: notice); return nil
        }
    }

    nonisolated private static func retry(_ events: [AppEvent], generation: UInt64, attempt: UUID,
                                          repository: any DiagnosticEventRepositoryProtocol,
                                          lifecycle: DiagnosticEventLifecycle,
                                          notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async -> DiagnosticEventPumpFailure? {
        if events.isEmpty { return await flush(repository: repository, successNotice: .retrySucceeded(attempt), retryAttempt: attempt, notice: notice) }
        return await append(events, generation: generation, repository: repository, lifecycle: lifecycle,
                            successNotice: .retrySucceeded(attempt), retryAttempt: attempt, notice: notice)
    }

    nonisolated private static func append(_ events: [AppEvent], generation: UInt64,
                                           repository: any DiagnosticEventRepositoryProtocol,
                                           lifecycle: DiagnosticEventLifecycle,
                                           successNotice: DiagnosticEventPumpNotice = .wrote,
                                           retryAttempt: UUID? = nil,
                                           notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async -> DiagnosticEventPumpFailure? {
        guard lifecycle.isCurrent(generation) else { return nil }
        do { try await repository.append(events); notice(successNotice); return nil }
        catch { return DiagnosticEventPumpFailure(events: events, generation: generation, retryAttempt: retryAttempt) }
    }

    nonisolated private static func flush(repository: any DiagnosticEventRepositoryProtocol,
                                          successNotice: DiagnosticEventPumpNotice = .wrote,
                                          retryAttempt: UUID? = nil,
                                          notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async -> DiagnosticEventPumpFailure? {
        do { try await repository.flush(); notice(successNotice); return nil }
        catch { return DiagnosticEventPumpFailure(events: [], generation: nil, retryAttempt: retryAttempt) }
    }

    nonisolated private static func close(repository: any DiagnosticEventRepositoryProtocol,
                                          done: DispatchSemaphore,
                                          notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async -> DiagnosticEventPumpFailure? {
        defer { done.signal() }
        return await flush(repository: repository, notice: notice)
    }

    nonisolated private static func readEvents(repository: any DiagnosticEventRepositoryProtocol,
                                               continuation: DiagnosticEventsContinuation) async {
        do {
            continuation.resume(returning: .success(try await repository.events()))
        } catch {
            continuation.resume(returning: .failure(.readFailed(error.localizedDescription)))
        }
    }

    nonisolated private static func delete(repository: any DiagnosticEventRepositoryProtocol,
                                           continuation: CheckedContinuation<DiagnosticEventDeletionResult, Never>,
                                           notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async {
        var before: Int?
        do {
            before = try await repository.usage()
            try await repository.deleteAll()
        } catch {
            await finishDelete(repository: repository, before: before, error: error, continuation: continuation, notice: notice)
            return
        }
        await finishDelete(repository: repository, before: before, error: nil, continuation: continuation, notice: notice)
    }

    nonisolated private static func finishDelete(repository: any DiagnosticEventRepositoryProtocol, before: Int?,
                                                 error: (any Error)?,
                                                 continuation: CheckedContinuation<DiagnosticEventDeletionResult, Never>,
                                                 notice: @Sendable (DiagnosticEventPumpNotice) -> Void) async {
        let after = try? await repository.usage()
        let result = DiagnosticEventDeletionResult(before: before, after: after, errorMessage: error?.localizedDescription)
        notice(.deleted)
        continuation.resume(returning: result)
    }

    func handle(_ notice: DiagnosticEventPumpNotice) {
        switch notice {
        case .wrote: noteWriteRevision()
        case .retrySucceeded(let attempt): noteWriteRevision(); recoverAfterRetry(attempt)
        case .deleted: noteWriteRevision()
        case .requeue(let events, let generation): requeue(events, generation: generation)
        case .writeFailed(let failure): handleWriteFailure(failure)
        }
    }

    private func handleWriteFailure(_ failure: DiagnosticEventPumpFailure) {
        if failure.retryAttempt == nil || failure.retryAttempt == activeRetry { activeRetry = nil }
        requeue(failure.events, generation: failure.generation)
        let shouldReport = !writeSuspended
        writeSuspended = true
        guard shouldReport else { return }
        log.error("Diagnostic event history write failed; writes suspended until retry or relaunch")
        onWriteError(.error("Diagnostic event history writes are paused. Retry explicitly or relaunch Thermik."))
    }

    private func recoverAfterRetry(_ attempt: UUID) {
        guard activeRetry == attempt else { return }
        activeRetry = nil
        recoverAfterWrite()
    }

    private func recoverAfterWrite() {
        guard writeSuspended else { return }
        writeSuspended = false
        submitPending()
    }

    private func noteWriteRevision() {
        writeRevision &+= 1
    }
}

enum DiagnosticEventReport {
    static func withEventHistory(base: String, service: DiagnosticEventService) async throws -> String {
        let events = try await service.events()
        return base + DiagnosticsEngine.persistedEventsMarkdown(events, limit: 50)
    }
}
