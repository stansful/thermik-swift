import Foundation
import Observation
import os
import ThermikCore

struct ThermalSessionDamageReporter: Sendable {
    private let recordEvent: @Sendable (UUID, BinarySegmentDiagnostic) -> Void
    private let unifiedLog: @Sendable (String) -> Void

    init(events: EventLogStore) {
        let log = Logger(subsystem: "app.thermik.Thermik", category: "thermal-sessions")
        self.init(events: events, unifiedLog: { log.error("Thermal session damage: \($0, privacy: .public)") })
    }

    init(events: EventLogStore, unifiedLog: @escaping @Sendable (String) -> Void) {
        self.unifiedLog = unifiedLog
        recordEvent = { _, diagnostic in
            Task { @MainActor in events.record(.error("thermal_session_\(diagnostic.rawValue)")) }
        }
    }

    func report(_ id: UUID, _ diagnostic: BinarySegmentDiagnostic) {
        unifiedLog("\(id.uuidString):\(diagnostic.rawValue)")
        recordEvent(id, diagnostic)
    }
}

protocol ThermalSessionRepositoryProtocol: Sendable {
    @discardableResult func create(trigger: ThermalSessionTrigger, at start: Date?, machine: String, chip: String,
                                   fanMode: FanMode, fanConfig: FanUserConfig) async throws -> ThermalSessionMetadata
    func append(samples: [ThermalSessionSample], events: [ThermalSessionEvent], to id: UUID) async throws
    func finish(id: UUID, at end: Date, state: ThermalSessionState) async throws
    func summaries() async throws -> [ThermalSessionSummary]
    func session(id: UUID) async throws -> ThermalSession?
    func delete(id: UUID) async throws
    func deleteAll() async throws
    func flush() async throws
    func usage() async throws -> Int
}

extension ThermalSessionRepository: ThermalSessionRepositoryProtocol {}

struct ThermalSessionCaptureMetadata: Sendable {
    let machine: String
    let chip: String
    let fanMode: FanMode
    let fanConfig: FanUserConfig

    init(machine: String, chip: String, fanMode: FanMode, fanConfig: FanUserConfig) {
        self.machine = machine
        self.chip = chip
        self.fanMode = fanMode
        self.fanConfig = fanConfig
    }
}

@MainActor struct ThermalSessionCaptureSource {
    let metadata: () -> ThermalSessionCaptureMetadata
    let preRoll: ([SeriesID], Date) -> [ThermalSessionSample]
    let values: (Tick) -> [SeriesID: Double]
    let events: () -> [AppEvent]
    let alertRaised: () -> Bool

    init(metadata: @escaping () -> ThermalSessionCaptureMetadata,
         preRoll: @escaping ([SeriesID], Date) -> [ThermalSessionSample],
         values: @escaping (Tick) -> [SeriesID: Double], events: @escaping () -> [AppEvent],
         alertRaised: @escaping () -> Bool) {
        self.metadata = metadata
        self.preRoll = preRoll
        self.values = values
        self.events = events
        self.alertRaised = alertRaised
    }
}

enum ThermalSessionCaptureValues {
    static func values(tick: Tick, smoothed: [SensorID: Double], aggregates: [AggregateKind: Double]) -> [SeriesID: Double] {
        var values: [SeriesID: Double] = [:]
        addSensors(tick, smoothed: smoothed, to: &values)
        addAggregates(aggregates, to: &values)
        addFansAndPower(tick.sensors, to: &values)
        addSystem(tick.system, to: &values)
        return values
    }

    private static func addSensors(_ tick: Tick, smoothed: [SensorID: Double], to values: inout [SeriesID: Double]) {
        for id in tick.sensors.values.keys {
            guard let value = smoothed[id], value.isFinite else { continue }
            values[.sensor(id)] = value
        }
    }

    private static func addAggregates(_ aggregates: [AggregateKind: Double], to values: inout [SeriesID: Double]) {
        for (kind, value) in aggregates where value.isFinite { values[.aggregate(kind)] = value }
    }

    private static func addFansAndPower(_ frame: SensorFrame, to values: inout [SeriesID: Double]) {
        for fan in frame.fans?.fans ?? [] {
            values[.fanRPM(fan.index)] = fan.actualRPM
            values[.fanTarget(fan.index)] = fan.targetRPM
        }
        addPower(frame.power, to: &values)
    }

    private static func addPower(_ power: PowerValues, to values: inout [SeriesID: Double]) {
        if let value = power.systemTotalW { values[.power(.systemTotal)] = value }
        if let value = power.dcInW { values[.power(.dcIn)] = value }
        if let value = power.batteryW { values[.power(.battery)] = value }
        if let value = power.socW { values[.power(.soc)] = value }
    }

    private static func addSystem(_ frame: SystemFrame?, to values: inout [SeriesID: Double]) {
        guard let frame else { return }
        if let value = frame.cpuTotalPercent { values[.cpuUsage] = value }
        if let value = frame.gpu?.devicePercent { values[.gpuUsage] = Double(value) }
        if let value = frame.soc?.power.cpuW { values[.power(.cpu)] = value }
        if let value = frame.soc?.power.gpuW { values[.power(.gpu)] = value }
        values[.pressure] = Double(frame.pressure.rawValue)
    }
}

struct ThermalSessionProcessRequest: Equatable, Sendable {
    let limit: Int
}

enum ThermalSessionSamplingPolicy {
    static func systemReaders(capturing: Bool) -> SystemSampleRequest {
        capturing ? [.cpuLoad, .gpuUsage, .soc] : []
    }

    static func processRequest(capturing: Bool, elapsed: TimeInterval?) -> ThermalSessionProcessRequest? {
        guard capturing else { return nil }
        guard let elapsed else { return ThermalSessionProcessRequest(limit: 5) }
        return elapsed >= 9.75 ? ThermalSessionProcessRequest(limit: 5) : nil
    }
}

private final class ThermalSessionLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var closed = false
    private var lastSessionID: UUID?

    var mostRecentSessionID: UUID? { lock.lock(); defer { lock.unlock() }; return lastSessionID }

    func noteSession(_ id: UUID) {
        lock.lock()
        lastSessionID = id
        lock.unlock()
    }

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

    func isGeneration(_ candidate: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == candidate
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed && generation == candidate
    }
}

@MainActor @Observable final class ThermalSessionStore: TickConsumer {
    static let genericErrorMessage = "Thermal session recording is unavailable."

    struct Configuration: Sendable {
        let batchInterval: TimeInterval
        let preRollInterval: TimeInterval
        let pendingSampleLimit: Int

        init(batchInterval: TimeInterval = 10, preRollInterval: TimeInterval = 120, pendingSampleLimit: Int = 720) {
            self.batchInterval = batchInterval
            self.preRollInterval = preRollInterval
            self.pendingSampleLimit = max(1, pendingSampleLimit)
        }
    }

    private enum Ack: Sendable {
        case semaphore(DispatchSemaphore)
        func signal() {
            switch self { case .semaphore(let semaphore): semaphore.signal() }
        }
    }

    private struct Batch: Sendable {
        let id: UInt64
        let generation: UInt64
        var samples: [ThermalSessionSample]
        var events: [ThermalSessionEvent]
    }

    private enum Command: Sendable {
        case start(ThermalSessionTrigger, Date, ThermalSessionCaptureMetadata, generation: UInt64)
        case append(Batch)
        case flush([Batch], generation: UInt64)
        case sleep([Batch], Ack, generation: UInt64)
        case finish([Batch], at: Date, generation: UInt64)
        case retry(generation: UInt64)
        case close(Ack, generation: UInt64)
    }

    private enum Report: Sendable {
        case started(ThermalSessionMetadata, generation: UInt64)
        case wrote(UInt64, generation: UInt64)
        case startFailed(generation: UInt64)
        case writeFailed(generation: UInt64)
        case finishFailed(generation: UInt64)
        case finished(UUID, generation: UInt64)
    }

    private struct PumpState: Sendable {
        var activeID: UUID?
        var writeSuspended = false
        var needsFlush = false
        var writtenBatches: Set<UInt64> = []
    }

    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let source: ThermalSessionCaptureSource
    @ObservationIgnored private let repository: any ThermalSessionRepositoryProtocol
    @ObservationIgnored private let configuration: Configuration
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let lifecycle = ThermalSessionLifecycle()
    @ObservationIgnored private let log = Logger(subsystem: "app.thermik.Thermik", category: "thermal-sessions")
    @ObservationIgnored private var machine = ThermalSessionStateMachine()
    @ObservationIgnored private var commands: AsyncStream<Command>.Continuation?
    @ObservationIgnored private var lastTick: Tick?
    @ObservationIgnored private var knownEventIDs: Set<UUID> = []
    @ObservationIgnored private var currentSamples: [ThermalSessionSample] = []
    @ObservationIgnored private var currentEvents: [ThermalSessionEvent] = []
    @ObservationIgnored private var pendingBatches: [Batch] = []
    @ObservationIgnored private var submittedBatchID: UInt64?
    @ObservationIgnored private var nextBatchID: UInt64 = 0
    @ObservationIgnored private var lastBatchDate: Date?
    @ObservationIgnored private var captureStart: Date?
    @ObservationIgnored private var captureInProgress = false
    @ObservationIgnored private var pendingStart: Command?
    @ObservationIgnored private var startInFlight = false
    @ObservationIgnored private var pendingFinish: Date?
    @ObservationIgnored private var finishSubmitted = false
    @ObservationIgnored private var isClosed = false

    private(set) var summaries: [ThermalSessionSummary] = []
    private(set) var captureRevision: UInt64 = 0
    private(set) var activeSessionID: UUID?
    private(set) var lastSessionID: UUID?
    private(set) var lastError: String?
    private(set) var writeSuspended = false
    private(set) var writeRevision: UInt64 = 0

    var currentState: ThermalSessionStateMachine.Phase { machine.phase }
    var isCapturing: Bool { machine.isCapturing }
    var needsSessionSampling: Bool { isCapturing && !writeSuspended && !isClosed }
    var pendingSampleCount: Int { currentSamples.count + pendingBatches.reduce(0) { $0 + $1.samples.count } }
    var sessionReaderCount: Int { ThermalSessionSamplingPolicy.systemReaders(capturing: needsSessionSampling).rawValue.nonzeroBitCount }

    init(repository: any ThermalSessionRepositoryProtocol, settings: SettingsStore, source: ThermalSessionCaptureSource,
         now: @escaping () -> Date = Date.init, configuration: Configuration = Configuration()) {
        self.repository = repository
        self.settings = settings
        self.source = source
        self.now = now
        self.configuration = configuration
        settings.setThermalSessionObserver { [weak self] in self?.automaticSettingChanged() }
    }

    func startManual() {
        guard !isClosed, !captureInProgress, let transition = machine.startManual(at: now()) else { return }
        begin(transition: transition, tick: lastTick)
    }

    func stop() {
        guard !isClosed, let transition = machine.stop(at: now()) else { return }
        finishCapture(at: transition.at)
    }

    func consume(_ tick: Tick) {
        guard !isClosed else { return }
        lastTick = tick
        guard !captureInProgress || machine.isCapturing else { return }
        let transition = machine.update(input(for: tick))
        apply(transition, tick: tick)
    }

    func flush() {
        guard captureInProgress, pendingFinish == nil, !isClosed else { return }
        sealCurrentBatch()
        guard !writeSuspended else { return }
        submitPending()
        send(.flush(pendingBatches, generation: lifecycle.current))
    }

    func sleepBlocking(timeout: TimeInterval) {
        guard captureInProgress, pendingFinish == nil, !isClosed else { return }
        sealCurrentBatch()
        let done = DispatchSemaphore(value: 0)
        send(.sleep(pendingBatches, .semaphore(done), generation: lifecycle.current))
        waitForSleep(done, timeout: timeout)
    }

    private func waitForSleep(_ done: DispatchSemaphore, timeout: TimeInterval) {
        let result = done.wait(timeout: .now() + timeout)
        guard result == .timedOut else { return }
        lifecycle.invalidate()
        refreshPendingCommands()
        noteWriteFailure()
    }

    private func refreshPendingCommands() {
        let generation = lifecycle.current
        pendingBatches = pendingBatches.map { Batch(id: $0.id, generation: generation, samples: $0.samples, events: $0.events) }
        submittedBatchID = nil
        startInFlight = false
        if case .start(let trigger, let date, let metadata, _)? = pendingStart {
            pendingStart = .start(trigger, date, metadata, generation: generation)
        }
    }

    func retryWriting() {
        guard !isClosed, captureInProgress else { return }
        lastError = nil
        writeSuspended = false
        submittedBatchID = nil
        send(.retry(generation: lifecycle.current))
        if activeSessionID == nil { submitStart(); return }
        retryPendingOperations()
    }

    func closeBlocking(timeout: TimeInterval) {
        guard !isClosed else { return }
        stop()
        isClosed = true
        guard let commands else { lifecycle.close(); return }
        let done = DispatchSemaphore(value: 0)
        commands.yield(.close(.semaphore(done), generation: lifecycle.current))
        commands.finish()
        waitForClose(done, timeout: timeout)
    }

    private func waitForClose(_ done: DispatchSemaphore, timeout: TimeInterval) {
        let result = done.wait(timeout: .now() + timeout)
        lastSessionID = lifecycle.mostRecentSessionID ?? lastSessionID
        lifecycle.close()
        if result == .timedOut { lifecycle.invalidate(); log.error("Thermal session close timed out") }
    }

    func reloadSummaries() async throws {
        summaries = try await repository.summaries()
    }

    func detail(id: UUID) async throws -> ThermalSession? {
        try await repository.session(id: id)
    }

    func usage() async throws -> Int {
        try await repository.usage()
    }

    func delete(id: UUID) async throws {
        try await repository.delete(id: id)
        try await reloadSummaries()
    }

    func deleteAll() async throws {
        try await repository.deleteAll()
        try await reloadSummaries()
    }

    private func input(for tick: Tick) -> ThermalSessionStateMachine.Input {
        ThermalSessionStateMachine.Input(date: tick.date, automaticEnabled: settings.automaticThermalSessionsEnabled,
                                         alertRaised: source.alertRaised(), pressure: tick.system?.pressure ?? .nominal)
    }

    private func apply(_ transition: ThermalSessionStateMachine.Transition?, tick: Tick) {
        switch transition {
        case .started: begin(transition: transition, tick: tick); record(tick)
        case .ended(_, let date): record(tick); finishCapture(at: date)
        case nil: if machine.isCapturing { record(tick) }
        }
    }

    private func begin(transition: ThermalSessionStateMachine.Transition?, tick: Tick?) {
        guard case .started(let trigger, let date)? = transition else { return }
        resetCaptureState()
        captureInProgress = true
        captureRevision &+= 1
        knownEventIDs = Set(source.events().filter { $0.date < date }.map(\.id))
        captureStart = date
        lastBatchDate = date
        enqueuePreRoll(before: date, tick: tick)
        pendingStart = .start(trigger, date, source.metadata(), generation: lifecycle.current)
        submitStart()
    }

    private func submitStart() {
        guard !startInFlight, let command = pendingStart else { return }
        startInFlight = true
        send(command)
    }

    private func resetCaptureState() {
        lifecycle.invalidate()
        currentSamples.removeAll(); currentEvents.removeAll(); pendingBatches.removeAll()
        submittedBatchID = nil; nextBatchID = 0; pendingFinish = nil; finishSubmitted = false
        captureStart = nil; pendingStart = nil; startInFlight = false
        activeSessionID = nil; writeSuspended = false; lastError = nil
    }

    private func enqueuePreRoll(before start: Date, tick: Tick?) {
        guard let tick else { return }
        let ids = source.values(tick).keys.sorted { $0.exportKey < $1.exportKey }
        let samples = source.preRoll(ids, start).compactMap { preRollSample($0, start: start) }
        guard !samples.isEmpty else { return }
        pendingBatches.append(makeBatch(samples: samples, events: []))
        boundPendingSamples()
    }

    private func preRollSample(_ sample: ThermalSessionSample, start: Date) -> ThermalSessionSample? {
        guard sample.date >= start.addingTimeInterval(-configuration.preRollInterval), sample.date < start else { return nil }
        return ThermalSessionSample(date: sample.date, values: sample.values)
    }

    private func record(_ tick: Tick) {
        appendLiveSample(tick)
        captureEvents()
        boundPendingSamples()
        sealBatchIfNeeded(at: tick.date)
        submitPending()
    }

    private func appendLiveSample(_ tick: Tick) {
        guard let start = captureStart, tick.date >= start else { return }
        let values = source.values(tick)
        let processes = Array((tick.topProcesses ?? []).prefix(5))
        currentSamples.append(ThermalSessionSample(date: tick.date, values: values, processes: processes))
    }

    private func captureEvents() {
        for event in source.events() where !knownEventIDs.contains(event.id) {
            knownEventIDs.insert(event.id)
            if case .error = event.payload { continue }
            currentEvents.append(ThermalSessionEvent(date: event.date, kind: event.payload.csvToken))
        }
    }

    private func sealBatchIfNeeded(at date: Date) {
        guard let last = lastBatchDate else { return }
        let elapsed = date.timeIntervalSince(last)
        guard elapsed >= configuration.batchInterval || elapsed < 0 else { return }
        sealCurrentBatch()
    }

    private func sealCurrentBatch() {
        guard !currentSamples.isEmpty || !currentEvents.isEmpty else { return }
        pendingBatches.append(makeBatch(samples: currentSamples, events: currentEvents))
        currentSamples.removeAll(); currentEvents.removeAll()
        lastBatchDate = pendingBatches.last?.samples.last?.date ?? now()
        boundPendingSamples()
    }

    private func makeBatch(samples: [ThermalSessionSample], events: [ThermalSessionEvent]) -> Batch {
        defer { nextBatchID &+= 1 }
        return Batch(id: nextBatchID, generation: lifecycle.current, samples: samples, events: events)
    }

    private func boundPendingSamples() {
        let overflow = pendingSampleCount - configuration.pendingSampleLimit
        guard overflow > 0 else { return }
        dropOldestSamples(overflow)
        pendingBatches.removeAll { $0.samples.isEmpty && $0.events.isEmpty }
    }

    private func dropOldestSamples(_ count: Int) {
        var remaining = count
        while remaining > 0, let index = pendingBatches.firstIndex(where: { !$0.samples.isEmpty }) {
            let removed = min(remaining, pendingBatches[index].samples.count)
            pendingBatches[index].samples.removeFirst(removed)
            remaining -= removed
        }
        guard remaining > 0 else { return }
        currentSamples.removeFirst(min(remaining, currentSamples.count))
    }

    private func submitPending() {
        guard pendingFinish == nil, activeSessionID != nil, !writeSuspended, submittedBatchID == nil,
              let batch = pendingBatches.first else { return }
        submittedBatchID = batch.id
        send(.append(batch))
    }

    private func finishCapture(at date: Date) {
        captureRevision &+= 1
        sealCurrentBatch()
        pendingFinish = date
        submitFinish()
    }

    private func submitFinish() {
        guard !finishSubmitted, let end = pendingFinish else { return }
        finishSubmitted = true
        send(.finish(pendingBatches, at: end, generation: lifecycle.current))
    }

    private func retryPendingOperations() {
        if pendingFinish != nil { submitFinish(); return }
        submitPending()
    }

    private func automaticSettingChanged() {
        guard !settings.automaticThermalSessionsEnabled, machine.captureTrigger != .manual else { return }
        stop()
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
        Task.detached(priority: .userInitiated) {
            await Self.pump(stream, repository: repository, lifecycle: lifecycle, report: report)
        }
    }

    nonisolated private static func pump(_ stream: AsyncStream<Command>, repository: any ThermalSessionRepositoryProtocol,
                                         lifecycle: ThermalSessionLifecycle, report: @Sendable (Report) -> Void) async {
        var state = PumpState()
        for await command in stream {
            await process(command, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        }
    }

    nonisolated private static func process(_ command: Command, repository: any ThermalSessionRepositoryProtocol,
                                            lifecycle: ThermalSessionLifecycle, state: inout PumpState,
                                            report: @Sendable (Report) -> Void) async {
        switch command {
        case .start(let trigger, let date, let metadata, let generation): await start(trigger, at: date, metadata: metadata, generation: generation, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        case .append(let batch): await append(batch, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        case .flush(let batches, let generation): await flush(batches, generation: generation, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        case .sleep(let batches, let ack, let generation): await drainForSleep(batches, ack: ack, generation: generation, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        case .finish(let batches, let date, let generation): await finish(batches, at: date, generation: generation, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        case .retry(let generation): await retry(generation: generation, repository: repository, lifecycle: lifecycle, state: &state, report: report)
        case .close(let ack, let generation): await close(repository: repository, lifecycle: lifecycle, ack: ack, generation: generation)
        }
    }

    nonisolated private static func start(_ trigger: ThermalSessionTrigger, at date: Date,
                                          metadata: ThermalSessionCaptureMetadata, generation: UInt64,
                                          repository: any ThermalSessionRepositoryProtocol, lifecycle: ThermalSessionLifecycle,
                                          state: inout PumpState, report: @Sendable (Report) -> Void) async {
        guard lifecycle.isCurrent(generation) else { return }
        state = PumpState()
        do {
            let created = try await repository.create(trigger: trigger, at: date, machine: metadata.machine, chip: metadata.chip, fanMode: metadata.fanMode, fanConfig: metadata.fanConfig)
            guard lifecycle.isCurrent(generation) else { return }
            state.activeID = created.id; lifecycle.noteSession(created.id)
            report(.started(created, generation: generation))
        } catch { state.writeSuspended = true; report(.startFailed(generation: generation)) }
    }

    nonisolated private static func append(_ batch: Batch, repository: any ThermalSessionRepositoryProtocol,
                                           lifecycle: ThermalSessionLifecycle, state: inout PumpState,
                                           report: @Sendable (Report) -> Void) async {
        guard lifecycle.isCurrent(batch.generation), !state.writeSuspended else { return }
        do {
            try await write(batch, repository: repository, lifecycle: lifecycle, state: &state)
            report(.wrote(batch.id, generation: batch.generation))
        } catch {
            state.writeSuspended = true
            report(.writeFailed(generation: batch.generation))
        }
    }

    nonisolated private static func write(_ batch: Batch, repository: any ThermalSessionRepositoryProtocol,
                                          lifecycle: ThermalSessionLifecycle, state: inout PumpState) async throws {
        guard lifecycle.isCurrent(batch.generation), let id = state.activeID else { throw CancellationError() }
        guard !state.writtenBatches.contains(batch.id) else { return }
        if !batch.samples.isEmpty || !batch.events.isEmpty {
            try await repository.append(samples: batch.samples, events: batch.events, to: id)
        }
        state.writtenBatches.insert(batch.id)
    }

    nonisolated private static func flush(_ batches: [Batch], generation: UInt64,
                                          repository: any ThermalSessionRepositoryProtocol, lifecycle: ThermalSessionLifecycle,
                                          state: inout PumpState, report: @Sendable (Report) -> Void) async {
        guard lifecycle.isCurrent(generation), !state.writeSuspended else { return }
        do { try await drain(batches, generation: generation, repository: repository, lifecycle: lifecycle, state: &state, report: report) }
        catch { state.writeSuspended = true; report(.writeFailed(generation: generation)) }
    }

    nonisolated private static func drainForSleep(_ batches: [Batch], ack: Ack, generation: UInt64,
                                                  repository: any ThermalSessionRepositoryProtocol,
                                                  lifecycle: ThermalSessionLifecycle, state: inout PumpState,
                                                  report: @Sendable (Report) -> Void) async {
        defer { ack.signal() }
        guard lifecycle.isCurrent(generation), !state.writeSuspended else { return }
        do { try await drain(batches, generation: generation, repository: repository, lifecycle: lifecycle, state: &state, report: report) }
        catch { state.writeSuspended = true; report(.writeFailed(generation: generation)) }
    }

    nonisolated private static func drain(_ batches: [Batch], generation: UInt64,
                                          repository: any ThermalSessionRepositoryProtocol,
                                          lifecycle: ThermalSessionLifecycle, state: inout PumpState,
                                          report: @Sendable (Report) -> Void) async throws {
        for batch in batches { try await writeAndReport(batch, repository: repository, lifecycle: lifecycle,
                                                        state: &state, report: report) }
        guard lifecycle.isCurrent(generation) else { throw CancellationError() }
        state.needsFlush = true
        try await repository.flush()
        state.needsFlush = false
    }

    nonisolated private static func writeAndReport(_ batch: Batch, repository: any ThermalSessionRepositoryProtocol,
                                                   lifecycle: ThermalSessionLifecycle, state: inout PumpState,
                                                   report: @Sendable (Report) -> Void) async throws {
        guard !state.writtenBatches.contains(batch.id) else { return }
        try await write(batch, repository: repository, lifecycle: lifecycle, state: &state)
        report(.wrote(batch.id, generation: batch.generation))
    }

    nonisolated private static func finish(_ batches: [Batch], at date: Date, generation: UInt64,
                                           repository: any ThermalSessionRepositoryProtocol, lifecycle: ThermalSessionLifecycle,
                                           state: inout PumpState, report: @Sendable (Report) -> Void) async {
        guard lifecycle.isCurrent(generation), !state.writeSuspended else { report(.finishFailed(generation: generation)); return }
        do {
            for batch in batches { try await writeAndReport(batch, repository: repository, lifecycle: lifecycle, state: &state, report: report) }
            guard lifecycle.isCurrent(generation), let id = state.activeID else { throw CancellationError() }
            try await repository.finish(id: id, at: date, state: .completed)
            state.activeID = nil; report(.finished(id, generation: generation))
        } catch {
            state.writeSuspended = true
            report(.finishFailed(generation: generation))
        }
    }

    nonisolated private static func retry(generation: UInt64, repository: any ThermalSessionRepositoryProtocol,
                                          lifecycle: ThermalSessionLifecycle, state: inout PumpState,
                                          report: @Sendable (Report) -> Void) async {
        state.writeSuspended = false
        guard state.needsFlush, lifecycle.isCurrent(generation) else { return }
        do {
            try await repository.flush()
            state.needsFlush = false
        } catch {
            state.writeSuspended = true
            report(.writeFailed(generation: generation))
        }
    }

    nonisolated private static func close(repository: any ThermalSessionRepositoryProtocol,
                                          lifecycle: ThermalSessionLifecycle, ack: Ack, generation: UInt64) async {
        defer { ack.signal() }
        guard lifecycle.isCurrent(generation) else { return }
        try? await repository.flush()
    }

    private func handle(_ report: Report) {
        switch report {
        case .started(let metadata, let generation): handleStarted(metadata, generation: generation)
        case .wrote(let id, let generation): handleWrote(id, generation: generation)
        case .startFailed(let generation): handleStartFailed(generation)
        case .writeFailed(let generation): handleWriteFailed(generation)
        case .finishFailed(let generation): handleFinishFailed(generation)
        case .finished(let id, let generation): handleFinished(id, generation: generation)
        }
    }

    private func handleStarted(_ metadata: ThermalSessionMetadata, generation: UInt64) {
        guard lifecycle.isGeneration(generation) else { return }
        activeSessionID = metadata.id
        lastSessionID = metadata.id
        pendingStart = nil
        startInFlight = false
        retryPendingOperations()
        Task { @MainActor [weak self] in try? await self?.reloadSummaries() }
    }

    private func handleWrote(_ id: UInt64, generation: UInt64) {
        guard lifecycle.isGeneration(generation) else { return }
        pendingBatches.removeAll { $0.id == id }
        if submittedBatchID == id { submittedBatchID = nil }
        writeRevision &+= 1
        if pendingFinish == nil { submitPending() }
    }

    private func handleStartFailed(_ generation: UInt64) {
        guard lifecycle.isGeneration(generation) else { return }
        startInFlight = false
        noteWriteFailure()
    }

    private func handleWriteFailed(_ generation: UInt64) {
        guard lifecycle.isCurrent(generation), !isClosed else { return }
        noteWriteFailure()
    }

    private func handleFinishFailed(_ generation: UInt64) {
        guard lifecycle.isCurrent(generation), !isClosed else { return }
        finishSubmitted = false
        noteWriteFailure()
    }

    private func handleFinished(_ id: UUID, generation: UInt64) {
        guard lifecycle.isGeneration(generation) else { return }
        lastSessionID = id
        discardCaptureState()
        Task { @MainActor [weak self] in try? await self?.reloadSummaries() }
    }

    private func discardCaptureState() {
        captureInProgress = false
        activeSessionID = nil
        captureStart = nil; pendingStart = nil; startInFlight = false
        currentSamples.removeAll(); currentEvents.removeAll(); pendingBatches.removeAll()
        submittedBatchID = nil; pendingFinish = nil; finishSubmitted = false
    }

    private func noteWriteFailure() {
        writeSuspended = true
        guard lastError == nil else { return }
        lastError = Self.genericErrorMessage
        log.error("Thermal session recording failed")
    }
}
