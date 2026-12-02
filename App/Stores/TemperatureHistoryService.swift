import AppKit
import Foundation
import Observation
import os
import ThermikCore

protocol TemperatureHistoryRepositoryProtocol: Sendable {
    @discardableResult func append(_ buckets: [TemperatureBucket]) async throws -> Int
    func flush() async throws
    func usage() async throws -> Int
    func deleteAll() async throws
}

extension TemperatureHistoryRepository: TemperatureHistoryRepositoryProtocol {}

struct TemperatureHistoryDamageReporter: Sendable {
    private let recordEvent: @Sendable (BinarySegmentDiagnostic) -> Void
    private let unifiedLog: @Sendable (String) -> Void

    init(events: EventLogStore) {
        let log = Logger(subsystem: "app.thermik.Thermik", category: "temperature-history")
        self.init(events: events, unifiedLog: { log.error("Temperature history damage: \($0, privacy: .public)") })
    }

    init(events: EventLogStore, unifiedLog: @escaping @Sendable (String) -> Void) {
        self.unifiedLog = unifiedLog
        recordEvent = { diagnostic in
            Task { @MainActor in events.record(.error("Temperature history: \(diagnostic.rawValue)")) }
        }
    }

    func report(_ diagnostic: BinarySegmentDiagnostic) {
        unifiedLog(diagnostic.rawValue)
        recordEvent(diagnostic)
    }
}

struct TemperatureHistoryDeletionResult: Sendable {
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

private final class TemperatureHistoryLifecycle: @unchecked Sendable {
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
        lock.unlock()
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed && generation == candidate
    }
}

@MainActor @Observable final class TemperatureHistoryService: TickConsumer {
    private static let pendingBucketLimit = 1_440
    private static let pendingBucketAge: TimeInterval = 24 * 60 * 60

    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let sensors: SensorStore
    @ObservationIgnored private let events: EventLogStore
    @ObservationIgnored private let repository: any TemperatureHistoryRepositoryProtocol
    private(set) var lastError: String?
    private(set) var writeRevision: UInt64 = 0
    private(set) var writeCounters: TemperatureHistoryWriteCounters = .zero
    var pendingBucketCount: Int { pendingBuckets.count }

    private enum Ack: Sendable {
        case semaphore(DispatchSemaphore)
        func signal() {
            switch self { case .semaphore(let semaphore): semaphore.signal() }
        }
    }

    private enum Command: Sendable {
        case append([TemperatureBucket], generation: UInt64)
        case flush(generation: UInt64)
        case retry
        case close(Ack)
        case usage(CheckedContinuation<Int?, Never>)
        case delete(CheckedContinuation<TemperatureHistoryDeletionResult, Never>)
    }

    private enum Report: Sendable {
        case wrote(Int)
        case restored([TemperatureBucket], generation: UInt64)
        case writeFailed(String, [TemperatureBucket], generation: UInt64)
        case failed(String)
        case deleted
        case deleteFailed(String)
    }

    private struct PumpState: Sendable {
        var writeSuspended = false
    }

    @ObservationIgnored private var accumulator = TemperatureHistoryAccumulator()
    @ObservationIgnored private var pendingBuckets: [TemperatureBucket] = []
    @ObservationIgnored private let lifecycle = TemperatureHistoryLifecycle()
    @ObservationIgnored private var commands: AsyncStream<Command>.Continuation?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var writeSuspended = false
    @ObservationIgnored private let log = Logger(subsystem: "app.thermik.Thermik", category: "temperature-history")
    @ObservationIgnored private var writeRevisionObserver: ((UInt64) -> Void)?

    init(settings: SettingsStore, sensors: SensorStore, events: EventLogStore, repository: any TemperatureHistoryRepositoryProtocol) {
        self.settings = settings
        self.sensors = sensors
        self.events = events
        self.repository = repository
        observeLifecycle()
        settings.setTemperatureHistoryObserver { [weak self] in self?.temperatureHistorySettingChanged() }
    }

    func setWriteRevisionObserver(_ observer: @escaping (UInt64) -> Void) {
        writeRevisionObserver = observer
    }

    func consume(_ tick: Tick) {
        guard !isClosed else { return }
        guard settings.temperatureHistoryEnabled else { discardPending(); return }
        accumulator.record(values(from: tick), at: tick.date)
        pendingBuckets.append(contentsOf: accumulator.takeCompletedBuckets(before: tick.date))
        boundPendingIfNeeded()
        submitPending()
    }

    func flush() {
        guard !isClosed else { return }
        send(.flush(generation: lifecycle.current))
    }

    func retryWriting() {
        guard !isClosed else { return }
        lastError = nil
        writeSuspended = false
        send(.retry)
        submitPending()
    }

    func usage() async -> Int? {
        guard !isClosed else { return nil }
        return await withCheckedContinuation { continuation in send(.usage(continuation)) }
    }

    func deleteSavedHistory() async -> TemperatureHistoryDeletionResult? {
        guard !isClosed else { return nil }
        discardPending()
        return await withCheckedContinuation { continuation in send(.delete(continuation)) }
    }

    func closeBlocking(timeout: TimeInterval) {
        guard !isClosed else { return }
        submitPending()
        isClosed = true
        guard let commands else { lifecycle.close(); return }
        let done = DispatchSemaphore(value: 0)
        commands.yield(.close(.semaphore(done)))
        commands.finish()
        let result = done.wait(timeout: .now() + timeout)
        lifecycle.close()
        if result == .timedOut { log.error("Temperature history: close timed out") }
    }

    private func values(from tick: Tick) -> [SeriesID: Double] {
        var values: [SeriesID: Double] = [:]
        for id in tick.sensors.values.keys {
            guard let value = sensors.sensor(id)?.value else { continue }
            values[.sensor(id)] = value
        }
        for (kind, value) in sensors.aggregates.values { values[.aggregate(kind)] = value }
        return values
    }

    private func temperatureHistorySettingChanged() {
        guard !settings.temperatureHistoryEnabled else { return }
        discardPending()
    }

    private func discardPending() {
        lifecycle.invalidate()
        accumulator.reset()
        pendingBuckets.removeAll()
    }

    private func submitPending() {
        guard !pendingBuckets.isEmpty, !writeSuspended, !isClosed else { return }
        send(.append(pendingBuckets, generation: lifecycle.current))
        pendingBuckets.removeAll()
    }

    private func observeLifecycle() {
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.flush() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeBlocking(timeout: 1) }
        })
    }

    private func send(_ command: Command) {
        if commands == nil { startPump() }
        commands?.yield(command)
    }

    private func startPump() {
        let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
        commands = continuation
        let report: @Sendable (Report) -> Void = { [weak self] report in
            Task { @MainActor in self?.handle(report) }
        }
        let repository = self.repository, lifecycle = self.lifecycle
        Task.detached(priority: .utility) {
            await Self.pump(stream, repository: repository, lifecycle: lifecycle, report: report)
        }
    }

    nonisolated private static func pump(_ stream: AsyncStream<Command>, repository: any TemperatureHistoryRepositoryProtocol,
                                         lifecycle: TemperatureHistoryLifecycle,
                                         report: @Sendable (Report) -> Void) async {
        var state = PumpState()
        for await command in stream {
            await process(command, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        }
    }

    nonisolated private static func process(_ command: Command, repository: any TemperatureHistoryRepositoryProtocol,
                                            lifecycle: TemperatureHistoryLifecycle,
                                            state: inout PumpState, report: @Sendable (Report) -> Void) async {
        switch command {
        case .append(let buckets, let generation):
            await append(buckets, generation: generation, repository: repository, lifecycle: lifecycle,
                         state: &state, report: report)
        case .flush(let generation): await flush(generation: generation, repository: repository, state: &state, report: report)
        case .retry: state.writeSuspended = false
        case .close(let ack): await close(repository: repository, ack: ack, report: report)
        case .usage(let continuation): await readUsage(repository: repository, continuation: continuation, report: report)
        case .delete(let continuation): await delete(repository: repository, continuation: continuation, report: report)
        }
    }

    nonisolated private static func append(_ buckets: [TemperatureBucket], generation: UInt64,
                                           repository: any TemperatureHistoryRepositoryProtocol,
                                           lifecycle: TemperatureHistoryLifecycle, state: inout PumpState,
                                           report: @Sendable (Report) -> Void) async {
        guard lifecycle.isCurrent(generation) else { return }
        guard !state.writeSuspended else { report(.restored(buckets, generation: generation)); return }
        do {
            let written = try await repository.append(buckets)
            report(.wrote(written))
        } catch {
            state.writeSuspended = true
            report(.writeFailed(error.localizedDescription, buckets, generation: generation))
        }
    }

    nonisolated private static func flush(generation: UInt64, repository: any TemperatureHistoryRepositoryProtocol,
                                          state: inout PumpState, report: @Sendable (Report) -> Void) async {
        guard !state.writeSuspended else { return }
        do { try await repository.flush() } catch {
            state.writeSuspended = true
            report(.writeFailed(error.localizedDescription, [], generation: generation))
        }
    }

    nonisolated private static func close(repository: any TemperatureHistoryRepositoryProtocol, ack: Ack,
                                          report: @Sendable (Report) -> Void) async {
        defer { ack.signal() }
        do { try await repository.flush() } catch { report(.failed(error.localizedDescription)) }
    }

    nonisolated private static func readUsage(repository: any TemperatureHistoryRepositoryProtocol,
                                              continuation: CheckedContinuation<Int?, Never>,
                                              report: @Sendable (Report) -> Void) async {
        do { continuation.resume(returning: try await repository.usage()) } catch {
            report(.failed(error.localizedDescription))
            continuation.resume(returning: nil)
        }
    }

    nonisolated private static func delete(repository: any TemperatureHistoryRepositoryProtocol,
                                           continuation: CheckedContinuation<TemperatureHistoryDeletionResult, Never>,
                                           report: @Sendable (Report) -> Void) async {
        var before: Int?
        do {
            before = try await repository.usage()
            try await repository.deleteAll()
        } catch {
            await finishDelete(repository: repository, before: before, error: error, continuation: continuation, report: report)
            return
        }
        await finishDelete(repository: repository, before: before, error: nil, continuation: continuation, report: report)
    }

    nonisolated private static func finishDelete(repository: any TemperatureHistoryRepositoryProtocol, before: Int?,
                                                 error: (any Error)?,
                                                 continuation: CheckedContinuation<TemperatureHistoryDeletionResult, Never>,
                                                 report: @Sendable (Report) -> Void) async {
        let after = try? await repository.usage()
        let message = error?.localizedDescription
        let result = TemperatureHistoryDeletionResult(before: before, after: after, errorMessage: message)
        if let message { report(.deleteFailed(message)) } else { report(.deleted) }
        continuation.resume(returning: result)
    }

    private func handle(_ report: Report) {
        switch report {
        case .wrote(let bytes): noteWrite(bytes: bytes)
        case .restored(let buckets, let generation): restore(buckets, generation: generation)
        case .writeFailed(let message, let buckets, let generation):
            handleWriteFailure(message, buckets: buckets, generation: generation)
        case .failed(let message): reportFailure(message)
        case .deleted: noteWriteRevision()
        case .deleteFailed(let message): reportFailure(message); noteWriteRevision()
        }
    }

    private func noteWrite(bytes: Int) {
        guard bytes > 0 else { return }
        writeCounters.batches &+= 1
        writeCounters.bytes &+= UInt64(clamping: bytes)
        noteWriteRevision()
    }

    private func noteWriteRevision() {
        writeRevision &+= 1
        writeRevisionObserver?(writeRevision)
    }

    private func handleWriteFailure(_ message: String, buckets: [TemperatureBucket], generation: UInt64) {
        writeCounters.errors &+= 1
        writeSuspended = true
        restore(buckets, generation: generation)
        reportFailure(message)
    }

    private func restore(_ buckets: [TemperatureBucket], generation: UInt64) {
        guard settings.temperatureHistoryEnabled, !isClosed, lifecycle.isCurrent(generation) else { return }
        pendingBuckets.append(contentsOf: buckets)
        pendingBuckets.sort { ($0.start, $0.series.exportKey) < ($1.start, $1.series.exportKey) }
        boundPendingIfNeeded()
    }

    private func boundPendingIfNeeded() {
        guard writeSuspended, let latest = pendingBuckets.map(\.start).max() else { return }
        let cutoff = latest.addingTimeInterval(-Self.pendingBucketAge)
        pendingBuckets.removeAll { $0.start < cutoff }
        if pendingBuckets.count > Self.pendingBucketLimit { pendingBuckets.removeFirst(pendingBuckets.count - Self.pendingBucketLimit) }
    }

    private func reportFailure(_ message: String) {
        guard message != lastError else { return }
        lastError = message
        log.error("Temperature history: \(message, privacy: .public)")
        events.record(.error("Temperature history: \(message)"))
    }
}
