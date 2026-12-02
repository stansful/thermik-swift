import Foundation

protocol ThermalSessionSegmentStore: Sendable {
    @discardableResult func append(_ records: [BinarySegmentRecord]) async throws -> Int
    func read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord]
    func flush() async throws
    func usage() async throws -> Int
    func deleteAll() async throws
}

extension BinarySegmentStore: ThermalSessionSegmentStore {}

typealias ThermalSessionStoreFactory = @Sendable (URL, SegmentPolicy) -> any ThermalSessionSegmentStore

private final class ThermalSessionDamageMonitor: @unchecked Sendable {
    private struct Key: Hashable {
        let id: UUID
        let diagnostic: BinarySegmentDiagnostic
    }

    private let lock = NSLock()
    private let reporter: ThermalSessionDiagnostics?
    private var reported: Set<Key> = []
    private var damagedIDs: Set<UUID> = []

    init(reporter: ThermalSessionDiagnostics? = nil) { self.reporter = reporter }

    func report(_ id: UUID, _ diagnostic: BinarySegmentDiagnostic) {
        lock.lock()
        damagedIDs.insert(id)
        let inserted = reported.insert(Key(id: id, diagnostic: diagnostic)).inserted
        lock.unlock()
        if inserted { reporter?(id, diagnostic) }
    }

    func contains(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return damagedIDs.contains(id)
    }
}

private actor ThermalSessionOperationGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        guard !waiters.isEmpty else { busy = false; return }
        waiters.removeFirst().resume()
    }
}

public actor ThermalSessionRepository {
    public static let defaultPolicy = SegmentPolicy(storeKind: 0x54534553, formatVersion: 1,
                                                    maxBytes: 20_000_000, targetSegmentBytes: 1_000_000,
                                                    maxAge: 30 * 24 * 60 * 60)
    static let storePolicy = SegmentPolicy(storeKind: defaultPolicy.storeKind, formatVersion: defaultPolicy.formatVersion,
                                           maxBytes: Int.max, targetSegmentBytes: defaultPolicy.targetSegmentBytes, maxAge: nil)

    private struct Statistics {
        var sampleCount = 0
        var eventCount = 0
        var peakTemperature: Double?

        mutating func record(_ samples: [ThermalSessionSample]) {
            sampleCount += samples.count
            for sample in samples { record(sample) }
        }

        private mutating func record(_ sample: ThermalSessionSample) {
            let temperatures = sample.values.filter { $0.key.isTemperatureHistorySeries }
            for value in temperatures.values { peakTemperature = max(peakTemperature ?? -.infinity, value) }
        }
    }

    private struct Location {
        let id: UUID
        let url: URL
    }

    private struct Snapshot {
        let initialMetadata: ThermalSessionMetadata
        let finish: ThermalSessionFinish?
        let records: [BinarySegmentRecord]
        let damaged: Bool

        init(initialMetadata: ThermalSessionMetadata, finish: ThermalSessionFinish?,
             records: [BinarySegmentRecord], damaged: Bool = false) {
            self.initialMetadata = initialMetadata
            self.finish = finish
            self.records = records
            self.damaged = damaged
        }

        var metadata: ThermalSessionMetadata {
            ThermalSessionMetadata(id: initialMetadata.id, start: initialMetadata.start, end: finish?.end,
                trigger: initialMetadata.trigger, state: finish?.state ?? .active,
                machine: initialMetadata.machine, chip: initialMetadata.chip,
                fanMode: initialMetadata.fanMode, fanConfig: initialMetadata.fanConfig, isDamaged: damaged)
        }
    }

    private struct MeasuredSession {
        let snapshot: Snapshot
        let bytes: Int
    }

    private let directory: URL
    private let policy: SegmentPolicy
    private let now: @Sendable () -> Date
    private let storeFactory: ThermalSessionStoreFactory
    private let damage: ThermalSessionDamageMonitor
    private let operationGate = ThermalSessionOperationGate()
    private var stores: [UUID: any ThermalSessionSegmentStore] = [:]
    private var snapshots: [UUID: Snapshot] = [:]
    private var measuredBytes: [UUID: Int] = [:]
    private var activeIDs: Set<UUID> = []
    private var statistics: [UUID: Statistics] = [:]
    private var recovered = false

    public init(directory: URL, now: @escaping @Sendable () -> Date = Date.init,
                diagnostics: ThermalSessionDiagnostics? = nil) {
        let damage = ThermalSessionDamageMonitor(reporter: diagnostics)
        self.init(directory: directory, policy: Self.defaultPolicy, now: now, damage: damage,
                  storeFactory: Self.defaultStoreFactory(now: now, damage: damage))
    }

    init(directory: URL, policy: SegmentPolicy, now: @escaping @Sendable () -> Date) {
        let damage = ThermalSessionDamageMonitor()
        self.init(directory: directory, policy: policy, now: now, damage: damage,
                  storeFactory: Self.defaultStoreFactory(now: now, damage: damage))
    }

    init(directory: URL, policy: SegmentPolicy, now: @escaping @Sendable () -> Date,
         storeFactory: @escaping ThermalSessionStoreFactory) {
        self.directory = directory
        self.policy = policy
        self.now = now
        self.storeFactory = storeFactory
        damage = ThermalSessionDamageMonitor()
    }

    private init(directory: URL, policy: SegmentPolicy, now: @escaping @Sendable () -> Date,
                 damage: ThermalSessionDamageMonitor, storeFactory: @escaping ThermalSessionStoreFactory) {
        self.directory = directory
        self.policy = policy
        self.now = now
        self.damage = damage
        self.storeFactory = storeFactory
    }

    private static func defaultStoreFactory(now: @escaping @Sendable () -> Date,
                                            damage: ThermalSessionDamageMonitor) -> ThermalSessionStoreFactory {
        { url, policy in
            let diagnostics: BinarySegmentDiagnostics = { diagnostic in
                guard let id = UUID(uuidString: url.lastPathComponent) else { return }
                damage.report(id, diagnostic)
            }
            return BinarySegmentStore(directory: url, policy: policy, now: now, diagnostics: diagnostics)
        }
    }

    @discardableResult
    public func create(trigger: ThermalSessionTrigger, at start: Date? = nil, machine: String, chip: String,
                       fanMode: FanMode, fanConfig: FanUserConfig) async throws -> ThermalSessionMetadata {
        try await serialized { try await self.performCreate(trigger: trigger, at: start, machine: machine, chip: chip,
                                                            fanMode: fanMode, fanConfig: fanConfig) }
    }

    private func performCreate(trigger: ThermalSessionTrigger, at start: Date?, machine: String, chip: String,
                               fanMode: FanMode, fanConfig: FanUserConfig) async throws -> ThermalSessionMetadata {
        let metadata = ThermalSessionMetadata(start: start ?? now(), trigger: trigger, machine: machine,
                                              chip: chip, fanMode: fanMode, fanConfig: fanConfig)
        try ThermalSessionValidation.validateInitialMetadata(metadata)
        try await recoverIfNeeded()
        if let existing = matchingActive(metadata) { return try await resumeCreate(existing) }
        try ensureRootDirectory()
        try requireUnused(metadata.id)
        try await writeCreate(metadata)
        try await enforceRetention()
        return metadata
    }

    private func writeCreate(_ metadata: ThermalSessionMetadata) async throws {
        let record = try ThermalSessionCodec.encode(metadata: metadata)
        try await appendRecords([record], to: metadata.id)
        registerActive(metadata.id)
        let snapshot = Snapshot(initialMetadata: metadata, finish: nil, records: [record])
        try await storeSnapshot(snapshot)
    }

    private func resumeCreate(_ snapshot: Snapshot) async throws -> ThermalSessionMetadata {
        try await measure(snapshot.initialMetadata.id)
        try await enforceRetention()
        return snapshot.initialMetadata
    }

    private func registerActive(_ id: UUID) {
        activeIDs.insert(id)
        statistics[id] = Statistics()
    }

    private func matchingActive(_ metadata: ThermalSessionMetadata) -> Snapshot? {
        snapshots.values.first { activeIDs.contains($0.initialMetadata.id) && equivalent($0.initialMetadata, metadata) }
    }

    private func equivalent(_ lhs: ThermalSessionMetadata, _ rhs: ThermalSessionMetadata) -> Bool {
        lhs.start == rhs.start && lhs.trigger == rhs.trigger && lhs.machine == rhs.machine && lhs.chip == rhs.chip &&
            lhs.fanMode == rhs.fanMode && lhs.fanConfig == rhs.fanConfig
    }

    public func append(samples: [ThermalSessionSample], to id: UUID) async throws {
        try await serialized { try await self.performAppend(samples: samples, events: [], to: id) }
    }

    public func append(events: [ThermalSessionEvent], to id: UUID) async throws {
        try await serialized { try await self.performAppend(samples: [], events: events, to: id) }
    }

    public func append(samples: [ThermalSessionSample], events: [ThermalSessionEvent], to id: UUID) async throws {
        try await serialized { try await self.performAppend(samples: samples, events: events, to: id) }
    }

    private func performAppend(samples: [ThermalSessionSample], events: [ThermalSessionEvent], to id: UUID) async throws {
        try await recoverIfNeeded()
        let snapshot = try activeSnapshot(id)
        let encoded = try ThermalSessionCodec.encode(samples: samples) + ThermalSessionCodec.encode(events: events)
        let records = novelRecords(encoded, existing: snapshot.records)
        guard !records.isEmpty else { try await resumeAppend(id); return }
        try await appendRecords(records, to: id)
        try await commit(snapshot, adding: records)
        try await enforceRetention()
    }

    private func activeSnapshot(_ id: UUID) throws -> Snapshot {
        guard let snapshot = snapshots[id] else { throw ThermalSessionError.sessionNotFound }
        guard activeIDs.contains(id), snapshot.metadata.state == .active else { throw ThermalSessionError.sessionNotActive }
        return snapshot
    }

    private func resumeAppend(_ id: UUID) async throws {
        try await measure(id)
        try await enforceRetention()
    }

    private func commit(_ snapshot: Snapshot, adding records: [BinarySegmentRecord]) async throws {
        let allRecords = snapshot.records + records, initial = snapshot.initialMetadata
        let finish = allRecords.compactMap(ThermalSessionCodec.decodeFinish).last { $0.end >= initial.start }
        let candidate = Snapshot(initialMetadata: initial, finish: finish, records: allRecords, damaged: snapshot.damaged)
        let updated = try await persistDamageIfNeeded(assessDamage(candidate))
        snapshots[initial.id] = updated
        statistics[initial.id] = recoveredStatistics(updated)
        try await measure(initial.id)
    }

    private func novelRecords(_ records: [BinarySegmentRecord], existing: [BinarySegmentRecord]) -> [BinarySegmentRecord] {
        var seen = existing
        return records.filter { record in
            guard !seen.contains(record) else { return false }
            seen.append(record)
            return true
        }
    }

    public func finish(id: UUID, at end: Date, state: ThermalSessionState) async throws {
        try await serialized { try await self.performFinish(id: id, at: end, state: state) }
    }

    private func performFinish(id: UUID, at end: Date, state: ThermalSessionState) async throws {
        try await recoverIfNeeded()
        guard state != .active else { throw ThermalSessionError.invalidState }
        guard let snapshot = snapshots[id] else { throw ThermalSessionError.sessionNotFound }
        if snapshot.finish != nil { return try await resumeFinish(snapshot, at: end, state: state) }
        guard activeIDs.contains(id) else { throw ThermalSessionError.sessionNotActive }
        try await writeFinish(snapshot, at: end, state: state)
        try await completeFinish(id)
        try await enforceRetention()
    }

    private func writeFinish(_ snapshot: Snapshot, at end: Date, state: ThermalSessionState) async throws {
        let id = snapshot.initialMetadata.id, finish = makeFinish(id: id, end: end, state: state)
        let record = try ThermalSessionCodec.encode(finish: finish, metadata: snapshot.initialMetadata)
        try await appendRecords([record], to: id)
        try await commit(snapshot, adding: [record])
    }

    private func resumeFinish(_ snapshot: Snapshot, at end: Date, state: ThermalSessionState) async throws {
        guard snapshot.finish?.end == end, snapshot.finish?.state == state else { throw ThermalSessionError.sessionNotActive }
        let id = snapshot.initialMetadata.id
        try await measure(id)
        try await completeFinish(id)
        try await enforceRetention()
    }

    private func completeFinish(_ id: UUID) async throws {
        try await store(for: id).flush()
        activeIDs.remove(id)
        statistics[id] = nil
    }

    private func makeFinish(id: UUID, end: Date, state: ThermalSessionState) -> ThermalSessionFinish {
        let stats = statistics[id] ?? Statistics()
        return ThermalSessionFinish(end: end, state: state, sampleCount: stats.sampleCount,
                                    eventCount: stats.eventCount, peakTemperature: stats.peakTemperature)
    }

    public func summaries() async throws -> [ThermalSessionSummary] {
        try await serialized { try await self.performSummaries() }
    }

    private func performSummaries() async throws -> [ThermalSessionSummary] {
        try await prepareRead()
        return snapshots.values.map(makeSummary).sorted(by: Self.precedes)
    }

    public func session(id: UUID) async throws -> ThermalSession? {
        try await serialized { try await self.performSession(id: id) }
    }

    private func performSession(id: UUID) async throws -> ThermalSession? {
        try await prepareRead()
        guard let snapshot = snapshots[id] else { return nil }
        let samples = ThermalSessionCodec.decodeSamples(snapshot.records)
        let events = ThermalSessionCodec.decodeEvents(snapshot.records)
        return ThermalSession(metadata: snapshot.metadata, samples: stableSorted(samples), events: stableSorted(events))
    }

    public func delete(id: UUID) async throws {
        try await serialized { try await self.performDelete(id: id) }
    }

    private func performDelete(id: UUID) async throws {
        try await recoverIfNeeded()
        guard !activeIDs.contains(id) else { throw ThermalSessionError.sessionActive }
        guard let snapshot = snapshots[id] else { return }
        try await remove(snapshot)
    }

    public func deleteAll() async throws {
        try await serialized { try await self.performDeleteAll() }
    }

    private func performDeleteAll() async throws {
        try await recoverIfNeeded()
        for snapshot in snapshots.values where !activeIDs.contains(snapshot.initialMetadata.id) {
            try await remove(snapshot)
        }
    }

    public func flush() async throws {
        try await serialized { try await self.performFlush() }
    }

    private func performFlush() async throws {
        try await prepareRead()
        for store in stores.values { try await store.flush() }
    }

    public func usage() async throws -> Int {
        try await serialized { try await self.performUsage() }
    }

    private func performUsage() async throws -> Int {
        try await prepareRead()
        return measuredBytes.values.reduce(0, +)
    }

    private func serialized<T>(_ operation: () async throws -> T) async rethrows -> T {
        await operationGate.acquire()
        do {
            let result = try await operation()
            await operationGate.release()
            return result
        } catch {
            await operationGate.release()
            throw error
        }
    }

    private var segmentPolicy: SegmentPolicy {
        SegmentPolicy(storeKind: policy.storeKind, formatVersion: policy.formatVersion, maxBytes: Int.max,
                      targetSegmentBytes: policy.targetSegmentBytes, maxAge: nil)
    }

    private func prepareRead() async throws {
        try await recoverIfNeeded()
        try await enforceRetention()
    }

    private func recoverIfNeeded() async throws {
        guard !recovered else { return }
        let loaded = try await loadSnapshots()
        for snapshot in loaded { try await recover(snapshot) }
        recovered = true
    }

    private func recover(_ snapshot: Snapshot) async throws {
        guard snapshot.finish == nil else { try await storeSnapshot(snapshot); return }
        let stats = recoveredStatistics(snapshot), initial = snapshot.initialMetadata
        let end = max(now(), initial.start)
        let finish = ThermalSessionFinish(end: end, state: .interrupted, sampleCount: stats.sampleCount,
                                          eventCount: stats.eventCount, peakTemperature: stats.peakTemperature)
        let record = try ThermalSessionCodec.encode(finish: finish, metadata: initial)
        try await appendRecords([record], to: initial.id)
        try await commit(snapshot, adding: [record])
    }

    private func storeSnapshot(_ snapshot: Snapshot) async throws {
        snapshots[snapshot.initialMetadata.id] = snapshot
        try await measure(snapshot.initialMetadata.id)
    }

    private func appendRecords(_ records: [BinarySegmentRecord], to id: UUID) async throws {
        do { try await store(for: id).append(records) }
        catch {
            try? await reconcile(id)
            throw error
        }
    }

    private func reconcile(_ id: UUID) async throws {
        guard let loaded = try await loadSnapshot(at: Location(id: id, url: sessionURL(id))) else { return }
        let wasKnown = snapshots[id] != nil
        snapshots[id] = loaded
        statistics[id] = recoveredStatistics(loaded)
        if !wasKnown && loaded.finish == nil { activeIDs.insert(id) }
        try await measure(id)
    }

    private func recoveredStatistics(_ snapshot: Snapshot) -> Statistics {
        var stats = Statistics()
        stats.record(ThermalSessionCodec.decodeSamples(snapshot.records))
        stats.eventCount = ThermalSessionCodec.decodeEvents(snapshot.records).count
        return stats
    }

    private func makeSummary(_ snapshot: Snapshot) -> ThermalSessionSummary {
        let id = snapshot.initialMetadata.id, stats = statistics[id] ?? Statistics()
        let count = snapshot.finish?.sampleCount ?? stats.sampleCount
        let events = snapshot.finish?.eventCount ?? stats.eventCount
        let peak = snapshot.finish?.peakTemperature ?? stats.peakTemperature
        return ThermalSessionSummary(metadata: snapshot.metadata, sampleCount: count, eventCount: events, peakTemperature: peak)
    }

    private func stableSorted(_ samples: [ThermalSessionSample]) -> [ThermalSessionSample] {
        samples.enumerated().sorted {
            $0.element.date == $1.element.date ? $0.offset < $1.offset : $0.element.date < $1.element.date
        }.map(\.element)
    }

    private func stableSorted(_ events: [ThermalSessionEvent]) -> [ThermalSessionEvent] {
        events.enumerated().sorted {
            $0.element.date == $1.element.date ? $0.offset < $1.offset : $0.element.date < $1.element.date
        }.map(\.element)
    }

    private static func precedes(_ lhs: ThermalSessionSummary, _ rhs: ThermalSessionSummary) -> Bool {
        lhs.metadata.start == rhs.metadata.start
            ? lhs.metadata.id.uuidString < rhs.metadata.id.uuidString : lhs.metadata.start < rhs.metadata.start
    }

    private func enforceRetention() async throws {
        var sessions = measuredSessions()
        try await enforceAgeLimit(&sessions)
        try await enforceByteLimit(&sessions)
    }

    private func measuredSessions() -> [MeasuredSession] {
        snapshots.values.compactMap { snapshot in
            guard let bytes = measuredBytes[snapshot.initialMetadata.id] else { return nil }
            return MeasuredSession(snapshot: snapshot, bytes: bytes)
        }
    }

    private func enforceAgeLimit(_ sessions: inout [MeasuredSession]) async throws {
        guard let maxAge = policy.maxAge else { return }
        let cutoff = now().addingTimeInterval(-maxAge)
        for session in sessions where isExpired(session.snapshot, cutoff: cutoff) { try await remove(session.snapshot) }
        sessions.removeAll { isExpired($0.snapshot, cutoff: cutoff) }
    }

    private func isExpired(_ snapshot: Snapshot, cutoff: Date) -> Bool {
        guard snapshot.metadata.state != .active, !activeIDs.contains(snapshot.initialMetadata.id) else { return false }
        return (snapshot.metadata.end ?? snapshot.metadata.start) < cutoff
    }

    private func enforceByteLimit(_ sessions: inout [MeasuredSession]) async throws {
        sessions.sort(by: Self.oldestFirst)
        var remaining = sessions.reduce(0) { $0 + $1.bytes }
        while let session = sessions.first, remaining > max(0, policy.maxBytes) {
            sessions.removeFirst()
            guard session.snapshot.metadata.state != .active,
                  !activeIDs.contains(session.snapshot.initialMetadata.id) else { continue }
            try await remove(session.snapshot)
            remaining -= session.bytes
        }
    }

    private static func oldestFirst(_ lhs: MeasuredSession, _ rhs: MeasuredSession) -> Bool {
        let left = lhs.snapshot.metadata.end ?? lhs.snapshot.metadata.start
        let right = rhs.snapshot.metadata.end ?? rhs.snapshot.metadata.start
        return left == right ? lhs.snapshot.metadata.id.uuidString < rhs.snapshot.metadata.id.uuidString : left < right
    }

    private func measure(_ id: UUID) async throws {
        measuredBytes[id] = try await store(for: id).usage()
    }

    private func remove(_ snapshot: Snapshot) async throws {
        let id = snapshot.initialMetadata.id
        try await store(for: id).deleteAll()
        try removeEmptySessionDirectory(id)
        stores[id] = nil
        snapshots[id] = nil
        measuredBytes[id] = nil
        statistics[id] = nil
    }

    private func removeEmptySessionDirectory(_ id: UUID) throws {
        let url = sessionURL(id)
        guard isRealDirectory(url), try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func loadSnapshots() async throws -> [Snapshot] {
        var snapshots: [Snapshot] = []
        for location in try candidateLocations() {
            if let snapshot = try await loadSnapshot(at: location) { snapshots.append(snapshot) }
        }
        return snapshots
    }

    private func loadSnapshot(at location: Location) async throws -> Snapshot? {
        guard isRealDirectory(location.url) else { return nil }
        let records = try await store(for: location.id).read(from: nil, to: nil)
        let metadata = records.compactMap(ThermalSessionCodec.decodeMetadata).first { $0.id == location.id }
        guard let metadata else { return nil }
        let finish = records.compactMap(ThermalSessionCodec.decodeFinish).last { $0.end >= metadata.start }
        let snapshot = Snapshot(initialMetadata: metadata, finish: finish, records: records)
        return try await persistDamageIfNeeded(assessDamage(snapshot))
    }

    private func assessDamage(_ snapshot: Snapshot) -> Snapshot {
        let id = snapshot.initialMetadata.id
        if hasKnownRecordLoss(snapshot.records) { damage.report(id, .invalidRecord) }
        let marked = snapshot.records.contains(where: ThermalSessionCodec.isDamage)
        let damaged = snapshot.damaged || marked || damage.contains(id)
        return Snapshot(initialMetadata: snapshot.initialMetadata, finish: snapshot.finish,
                        records: snapshot.records, damaged: damaged)
    }

    private func hasKnownRecordLoss(_ records: [BinarySegmentRecord]) -> Bool {
        let kinds: Set<UInt32> = [ThermalSessionCodec.metadataKind, ThermalSessionCodec.sampleKind,
                                  ThermalSessionCodec.eventKind, ThermalSessionCodec.summaryKind]
        let known = records.filter { kinds.contains($0.kind) }
        let decoded = records.compactMap(ThermalSessionCodec.decodeMetadata).count +
            ThermalSessionCodec.decodeSamples(records).count + ThermalSessionCodec.decodeEvents(records).count +
            records.compactMap(ThermalSessionCodec.decodeFinish).count
        return known.count != decoded
    }

    private func persistDamageIfNeeded(_ snapshot: Snapshot) async throws -> Snapshot {
        guard snapshot.damaged, !snapshot.records.contains(where: ThermalSessionCodec.isDamage) else { return snapshot }
        let marker = try ThermalSessionCodec.encodeDamage(at: now())
        _ = try? await store(for: snapshot.initialMetadata.id).append([marker])
        return Snapshot(initialMetadata: snapshot.initialMetadata, finish: snapshot.finish,
                        records: snapshot.records + [marker], damaged: true)
    }

    private func candidateLocations() throws -> [Location] {
        guard isRealDirectory(directory) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names.compactMap { location(named: $0) }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func location(named name: String) -> Location? {
        guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
        return Location(id: id, url: directory.appendingPathComponent(name, isDirectory: true))
    }

    private func store(for id: UUID) -> any ThermalSessionSegmentStore {
        if let store = stores[id] { return store }
        let store = storeFactory(sessionURL(id), segmentPolicy)
        stores[id] = store
        return store
    }

    private func sessionURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func requireUnused(_ id: UUID) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard !names.contains(id.uuidString) else { throw ThermalSessionError.sessionAlreadyExists }
    }

    private func ensureRootDirectory() throws {
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        guard isRealDirectory(directory) else { throw ThermalSessionError.invalidDirectory }
    }

    private func isRealDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }
}
