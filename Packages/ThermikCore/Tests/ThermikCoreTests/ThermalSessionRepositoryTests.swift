import Foundation
import Testing
@testable import ThermikCore

private final class SessionTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }
    var value: Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(by interval: TimeInterval) { lock.lock(); date += interval; lock.unlock() }
}

private func sessionDate(_ second: TimeInterval) -> Date {
    Date(timeIntervalSince1970: second)
}

private func sessionRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func sessionDirectory(_ root: URL) -> URL {
    root.appendingPathComponent("ThermalSessions", isDirectory: true)
}

private func sessionRepository(_ root: URL, clock: SessionTestClock? = nil) -> ThermalSessionRepository {
    ThermalSessionRepository(directory: sessionDirectory(root), now: { clock?.value ?? sessionDate(1_000) })
}

private final class SessionDamageCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var values: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    func record(_ id: UUID, _ diagnostic: BinarySegmentDiagnostic) {
        lock.lock(); entries.append("\(id.uuidString):\(diagnostic.rawValue)"); lock.unlock()
    }
}

private func sessionPolicy(maxBytes: Int = 20_000_000, maxAge: TimeInterval? = 30 * 24 * 60 * 60) -> SegmentPolicy {
    SegmentPolicy(storeKind: 0x54534553, formatVersion: 1, maxBytes: maxBytes,
                  targetSegmentBytes: 1_000_000, maxAge: maxAge)
}

private func scaledSessionRepository(_ root: URL, maxBytes: Int, maxAge: TimeInterval? = nil,
                                     clock: SessionTestClock) -> ThermalSessionRepository {
    ThermalSessionRepository(directory: sessionDirectory(root), policy: sessionPolicy(maxBytes: maxBytes, maxAge: maxAge),
                             now: { clock.value })
}

private func sessionConfig() -> FanUserConfig {
    var config = FanUserConfig()
    config.mode = .curve
    config.fixedPercentPerFan = [0: 35, 1: 45]
    config.curveAC = FanCurve(input: .sensor(.smc("Tp01")), points: [CurvePoint(50, 20), CurvePoint(80, 90)])
    return config
}

private enum SessionGateError: Error {
    case timedOut, injected
}

private actor SessionUsageFailure {
    private var armed = false
    private var committed = false

    func arm() { armed = true; committed = false }

    func noteCommit() {
        if armed { committed = true }
    }

    func failIfArmed() throws {
        guard armed && committed else { return }
        armed = false; committed = false
        throw SessionGateError.injected
    }
}

private actor PostCommitSessionStore: ThermalSessionSegmentStore {
    private let store: BinarySegmentStore
    private let failure: SessionUsageFailure

    init(directory: URL, policy: SegmentPolicy, failure: SessionUsageFailure) {
        store = BinarySegmentStore(directory: directory, policy: policy, now: { sessionDate(1_000) })
        self.failure = failure
    }

    @discardableResult func append(_ records: [BinarySegmentRecord]) async throws -> Int {
        let written = try await store.append(records)
        await failure.noteCommit()
        return written
    }

    func read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord] {
        try await store.read(from: from, to: to)
    }

    func flush() async throws { try await store.flush() }

    func usage() async throws -> Int {
        try await failure.failIfArmed()
        return try await store.usage()
    }

    func deleteAll() async throws { try await store.deleteAll() }
}

private func postCommitRepository(_ root: URL, failure: SessionUsageFailure) -> ThermalSessionRepository {
    ThermalSessionRepository(directory: sessionDirectory(root), policy: sessionPolicy(), now: { sessionDate(1_000) },
        storeFactory: { PostCommitSessionStore(directory: $0, policy: $1, failure: failure) })
}

private actor SessionIOCounter {
    private(set) var reads = 0, appends = 0, usages = 0, emptyAppends = 0

    func noteRead() { reads += 1 }
    func noteUsage() { usages += 1 }
    func noteAppend(count: Int) { appends += 1; if count == 0 { emptyAppends += 1 } }
    func reset() { reads = 0; appends = 0; usages = 0; emptyAppends = 0 }
}

private actor InstrumentedSessionStore: ThermalSessionSegmentStore {
    private let store: BinarySegmentStore
    private let counter: SessionIOCounter

    init(directory: URL, policy: SegmentPolicy, counter: SessionIOCounter) {
        store = BinarySegmentStore(directory: directory, policy: policy, now: { sessionDate(1_000) })
        self.counter = counter
    }

    @discardableResult func append(_ records: [BinarySegmentRecord]) async throws -> Int {
        await counter.noteAppend(count: records.count)
        return try await store.append(records)
    }

    func read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord] {
        await counter.noteRead()
        return try await store.read(from: from, to: to)
    }

    func flush() async throws { try await store.flush() }
    func usage() async throws -> Int { await counter.noteUsage(); return try await store.usage() }
    func deleteAll() async throws { try await store.deleteAll() }
}

private func instrumentedRepository(_ root: URL, counter: SessionIOCounter, maxBytes: Int) -> ThermalSessionRepository {
    ThermalSessionRepository(directory: sessionDirectory(root), policy: sessionPolicy(maxBytes: maxBytes, maxAge: nil),
        now: { sessionDate(1_000) }, storeFactory: { InstrumentedSessionStore(directory: $0, policy: $1, counter: counter) })
}

private actor SessionAppendGate {
    private var isArmed = false
    private var hasEntered = false
    private var enteredContinuation: CheckedContinuation<Void, Error>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func arm() {
        isArmed = true
        hasEntered = false
    }

    func afterAppend() async {
        guard isArmed else { return }
        isArmed = false
        hasEntered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        await waitForRelease()
    }

    func waitUntilEntered() async throws {
        guard !hasEntered else { return }
        try await withCheckedThrowingContinuation { continuation in
            enteredContinuation = continuation
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { Task { await self.expireWait() } }
        }
    }

    func resume() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    private func waitForRelease() async {
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { Task { await self.resume() } }
        }
    }

    private func expireWait() {
        guard let continuation = enteredContinuation else { return }
        enteredContinuation = nil
        continuation.resume(throwing: SessionGateError.timedOut)
    }
}

private actor GatedSessionStore: ThermalSessionSegmentStore {
    private let store: BinarySegmentStore
    private let gate: SessionAppendGate
    private let kind: UInt32

    init(directory: URL, policy: SegmentPolicy, gate: SessionAppendGate, kind: UInt32) {
        store = BinarySegmentStore(directory: directory, policy: policy, now: { sessionDate(1_000) })
        self.gate = gate
        self.kind = kind
    }

    @discardableResult func append(_ records: [BinarySegmentRecord]) async throws -> Int {
        let written = try await store.append(records)
        if records.contains(where: { $0.kind == kind }) { await gate.afterAppend() }
        return written
    }

    func read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord] { try await store.read(from: from, to: to) }
    func flush() async throws { try await store.flush() }
    func usage() async throws -> Int { try await store.usage() }
    func deleteAll() async throws { try await store.deleteAll() }
}

private func gatedRepository(_ root: URL, gate: SessionAppendGate, kind: UInt32) -> ThermalSessionRepository {
    ThermalSessionRepository(directory: sessionDirectory(root), policy: sessionPolicy(), now: { sessionDate(1_000) },
                             storeFactory: { directory, policy in
                                 GatedSessionStore(directory: directory, policy: policy, gate: gate, kind: kind)
                             })
}

private func firstSessionID(_ root: URL) throws -> UUID {
    let names = try FileManager.default.contentsOfDirectory(atPath: sessionDirectory(root).path)
    return try #require(names.compactMap { UUID(uuidString: $0) }.first)
}

private func finishCreate(_ create: Task<ThermalSessionMetadata, Error>, deletion: Task<Void, Error>,
                          gate: SessionAppendGate) async throws -> ThermalSessionMetadata {
    let release = Task {
        _ = await deletion.result
        await gate.resume()
    }
    let metadata = try await create.value
    await release.value
    return metadata
}

private func finishAppend(_ append: Task<Void, Error>, finish: Task<Void, Error>, gate: SessionAppendGate,
                          repository: ThermalSessionRepository) async throws -> ThermalSessionSummary {
    let release = Task {
        _ = await finish.result
        await gate.resume()
    }
    try await append.value
    try await finish.value
    await release.value
    return try #require(await repository.summaries().first)
}

private func finishCreateWithDelete(_ create: Task<ThermalSessionMetadata, Error>, deletion: Task<Void, Error>,
                                    gate: SessionAppendGate) async throws -> ThermalSessionMetadata {
    let metadata = try await finishCreate(create, deletion: deletion, gate: gate)
    await #expect(throws: ThermalSessionError.sessionActive) { try await deletion.value }
    return metadata
}

private func startGatedAppend(_ repository: ThermalSessionRepository, gate: SessionAppendGate,
                              id: UUID) async -> Task<Void, Error> {
    await gate.arm()
    return Task { try await repository.append(samples: [sessionSample(105)], to: id) }
}

private func expectCannotAppend(_ repository: ThermalSessionRepository, id: UUID) async {
    await #expect(throws: ThermalSessionError.sessionNotActive) {
        try await repository.append(samples: [sessionSample(130)], to: id)
    }
}

@discardableResult
private func startSession(_ repository: ThermalSessionRepository, at start: TimeInterval = 100,
                          trigger: ThermalSessionTrigger = .manual) async throws -> ThermalSessionMetadata {
    try await repository.create(trigger: trigger, at: sessionDate(start), machine: "Mac16,5", chip: "Apple M4 Max",
                                fanMode: .curve, fanConfig: sessionConfig())
}

private func sessionSample(_ second: TimeInterval, temperature: Double = 55.5) -> ThermalSessionSample {
    let process = ProcessCPU(pid: 123, name: "Build", cpuPercent: 98.5)
    return ThermalSessionSample(date: sessionDate(second), values: sessionValues(temperature), processes: [process])
}

private func sessionValues(_ temperature: Double) -> [SeriesID: Double] {
    [.sensor(.smc("Tp01")): temperature, .aggregate(.socHottest): temperature + 2,
     .fanRPM(0): 1_234, .fanTarget(0): 1_300, .power(.systemTotal): 20,
     .cpuUsage: 75, .gpuUsage: 25, .pressure: ThermalPressure.heavy.rawValue == 2 ? 2 : 0]
}

private func oversizedSessionSample() -> ThermalSessionSample {
    var values: [SeriesID: Double] = [:]
    for index in 0..<2_500 {
        values[.sensor(.smc("\(index)-" + String(repeating: "x", count: 900)))] = 50
    }
    return ThermalSessionSample(date: sessionDate(105), values: values)
}

private func sessionEvent(_ second: TimeInterval, kind: String = "fanModeChanged") -> ThermalSessionEvent {
    ThermalSessionEvent(date: sessionDate(second), kind: kind, detail: "curve")
}

private func completeSession(_ repository: ThermalSessionRepository, at start: TimeInterval) async throws -> UUID {
    let metadata = try await startSession(repository, at: start)
    try await repository.append(samples: [sessionSample(start + 5)], to: metadata.id)
    try await repository.append(events: [sessionEvent(start + 6)], to: metadata.id)
    try await repository.finish(id: metadata.id, at: sessionDate(start + 10), state: .completed)
    return metadata.id
}

private func onlySegment(in directory: URL) throws -> URL {
    let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    let segments = urls.filter { $0.lastPathComponent.hasPrefix("segment-") && $0.pathExtension == "thermik" }
    try #require(segments.count == 1)
    return segments[0]
}

private func truncateLastByte(in directory: URL) throws {
    let url = try onlySegment(in: directory)
    var data = try Data(contentsOf: url)
    data.removeLast()
    try data.write(to: url)
}

private func appendMalformedSessionSample(_ root: URL, id: UUID) async throws {
    let malformed = BinarySegmentRecord(timestamp: sessionDate(115), kind: ThermalSessionCodec.sampleKind, payload: Data([1]))
    let directory = sessionDirectory(root).appendingPathComponent(id.uuidString)
    let store = BinarySegmentStore(directory: directory, policy: ThermalSessionRepository.storePolicy, now: Date.init)
    try await store.append([malformed])
}

private func recoverValidPrefix(_ root: URL) async throws -> (ThermalSessionRepository, UUID) {
    let repository = sessionRepository(root), metadata = try await startSession(repository)
    try await repository.append(events: [sessionEvent(104)], to: metadata.id)
    try await repository.append(samples: [sessionSample(105)], to: metadata.id)
    try await repository.append(samples: [sessionSample(110)], to: metadata.id)
    let directory = sessionDirectory(root).appendingPathComponent(metadata.id.uuidString)
    try truncateLastByte(in: directory)
    return (sessionRepository(root), metadata.id)
}

private func expectCannotResume(_ root: URL, id: UUID) async throws {
    await #expect(throws: ThermalSessionError.sessionNotActive) {
        try await sessionRepository(root).append(samples: [sessionSample(115)], to: id)
    }
}

private func foreignSessionPaths(_ root: URL) throws -> (outside: URL, unrelated: URL, link: URL) {
    let unrelated = sessionDirectory(root).appendingPathComponent("notes.txt"), outside = root.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data([7]).write(to: unrelated)
    let link = sessionDirectory(root).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    return (outside, unrelated, link)
}

private func sessionForeignFixtures(_ root: URL, directory: URL) throws -> (outside: URL, link: URL, notes: URL) {
    let outside = root.appendingPathComponent("outside.bin")
    try Data([0xaa]).write(to: outside)
    let link = directory.appendingPathComponent("segment-link.thermik"), notes = directory.appendingPathComponent("notes.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    try Data([0xbb]).write(to: notes)
    return (outside, link, notes)
}

private func changingPayloadVersion(_ record: BinarySegmentRecord, to version: Int) throws -> BinarySegmentRecord {
    let object = try PropertyListSerialization.propertyList(from: record.payload, options: [], format: nil)
    var dictionary = try #require(object as? [String: Any])
    dictionary["version"] = version
    let payload = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
    return BinarySegmentRecord(timestamp: record.timestamp, kind: record.kind, payload: payload)
}

private func addingInvalidProcessName(_ record: BinarySegmentRecord) throws -> BinarySegmentRecord {
    let object = try PropertyListSerialization.propertyList(from: record.payload, options: [], format: nil)
    var dictionary = try #require(object as? [String: Any])
    var processes = try #require(dictionary["processes"] as? [[String: Any]])
    processes[0]["name"] = String(repeating: "x", count: 1_025)
    dictionary["processes"] = processes
    let payload = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
    return BinarySegmentRecord(timestamp: record.timestamp, kind: record.kind, payload: payload)
}

private func expectRoundTrip(_ session: ThermalSession?, metadata: ThermalSessionMetadata) throws {
    let restored = try #require(session)
    #expect(restored.metadata.id == metadata.id && restored.metadata.state == .completed)
    #expect(restored.metadata.end == sessionDate(120) && restored.metadata.fanConfig == sessionConfig())
    #expect(restored.samples.map(\.date) == [sessionDate(105), sessionDate(110)])
    #expect(restored.samples[0].values == sessionValues(55.5) && restored.samples[0].processes[0].name == "Build")
    #expect(restored.events.map(\.date) == [sessionDate(103), sessionDate(108)])
}

private func expectComparisonRejected(_ first: ThermalSession?, _ second: ThermalSession?) {
    #expect(throws: ThermalSessionComparisonError.self) {
        _ = try ThermalSessionComparison.compare(try #require(first), try #require(second), thresholdC: 50)
    }
}

@Suite("ThermalSessionRepositoryTests") struct ThermalSessionRepositoryTests {
    @Test func roundTripReopenPreservesAllSessionData() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        try await repository.append(samples: [sessionSample(110), sessionSample(105)], to: metadata.id)
        try await repository.append(events: [sessionEvent(108), sessionEvent(103, kind: "thermalPressureChanged")], to: metadata.id)
        try await repository.finish(id: metadata.id, at: sessionDate(120), state: .completed)
        try await repository.flush()
        try await expectRoundTrip(sessionRepository(root).session(id: metadata.id), metadata: metadata)
    }

    @Test func finishSummaryContainsCountsAndPeakWithoutSamplePayloads() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), id = try await completeSession(repository, at: 100)
        try await appendMalformedSessionSample(root, id: id)
        let summary = try #require(await repository.summaries().first)
        #expect(summary.sampleCount == 1 && summary.eventCount == 1 && summary.peakTemperature == 57.5)
    }

    @Test func summariesAndSamplesAreChronologicalAcrossSessions() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root)
        let later = try await completeSession(repository, at: 200), earlier = try await completeSession(repository, at: 100)
        let summaries = try await repository.summaries()
        #expect(summaries.map { $0.metadata.id } == [earlier, later])
    }

    @Test func readsAndMaintenanceDoNotCreateSessionRoot() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), summaries = try await repository.summaries()
        let usage = try await repository.usage()
        #expect(summaries.isEmpty && usage == 0)
        try await repository.flush()
        try await repository.deleteAll()
        #expect(!FileManager.default.fileExists(atPath: sessionDirectory(root).path))
    }

    @Test func defaultPolicyHasExactRootLimits() {
        let policy = ThermalSessionRepository.defaultPolicy
        #expect(policy.maxBytes == 20_000_000)
        #expect(policy.targetSegmentBytes == 1_000_000)
        #expect(policy.maxAge == 30 * 24 * 60 * 60 && policy.formatVersion == 1)
    }

    @Test func payloadIsBinaryPlistWithStableSeriesKeys() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        try await repository.append(samples: [sessionSample(105)], to: metadata.id)
        let data = try Data(contentsOf: onlySegment(in: sessionDirectory(root).appendingPathComponent(metadata.id.uuidString)))
        #expect(data.range(of: Data("bplist00".utf8)) != nil)
        #expect(data.range(of: Data("smc:Tp01".utf8)) != nil && data.range(of: Data("aggregate:socHottest".utf8)) != nil)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFiniteSampleValuesAreRejectedWithoutPartialAppend(_ value: Double) async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        var values = sessionValues(50)
        values[.sensor(.smc("Tp01"))] = value
        let invalid = ThermalSessionSample(date: sessionDate(105), values: values)
        await #expect(throws: ThermalSessionError.invalidSample) { try await repository.append(samples: [invalid], to: metadata.id) }
        #expect(try await repository.session(id: metadata.id)?.samples.isEmpty == true)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFiniteDatesAreRejected(_ value: Double) async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root)
        let date = Date(timeIntervalSince1970: value)
        await #expect(throws: ThermalSessionError.invalidMetadata) {
            _ = try await repository.create(trigger: .manual, at: date, machine: "Mac", chip: "Chip", fanMode: .system, fanConfig: FanUserConfig())
        }
        #expect(!FileManager.default.fileExists(atPath: sessionDirectory(root).path))
    }

    @Test func invalidEventsAndFinishTransitionsAreRejected() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        let event = ThermalSessionEvent(date: sessionDate(105), kind: String(repeating: "k", count: 257))
        await #expect(throws: ThermalSessionError.invalidEvent) { try await repository.append(events: [event], to: metadata.id) }
        await #expect(throws: ThermalSessionError.invalidState) { try await repository.finish(id: metadata.id, at: sessionDate(110), state: .active) }
        await #expect(throws: ThermalSessionError.invalidMetadata) { try await repository.finish(id: metadata.id, at: sessionDate(90), state: .completed) }
    }

    @Test func oversizedEncodedSampleIsRejectedBeforeWriting() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        await #expect(throws: ThermalSessionError.invalidSample) {
            try await repository.append(samples: [oversizedSessionSample()], to: metadata.id)
        }
        #expect(try await repository.session(id: metadata.id)?.samples.isEmpty == true)
    }

    @Test(arguments: [SeriesID.fanRPM(-1), .fanTarget(-1)])
    func negativeFanSeriesAreRejected(_ series: SeriesID) async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        let sample = ThermalSessionSample(date: sessionDate(105), values: [series: 1_000])
        await #expect(throws: ThermalSessionError.invalidSample) { try await repository.append(samples: [sample], to: metadata.id) }
        #expect(try await repository.session(id: metadata.id)?.samples.isEmpty == true)
    }

    @Test func processCountAndNonFiniteProcessCPUAreValidated() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        let processes = (0..<6).map { ProcessCPU(pid: Int32($0), name: "P\($0)", cpuPercent: 1) }
        let sample = ThermalSessionSample(date: sessionDate(105), values: [:], processes: processes)
        await #expect(throws: ThermalSessionError.invalidSample) { try await repository.append(samples: [sample], to: metadata.id) }
        let badCPU = ProcessCPU(pid: 1, name: "P", cpuPercent: .nan)
        let invalid = ThermalSessionSample(date: sessionDate(105), values: [:], processes: [badCPU])
        await #expect(throws: ThermalSessionError.invalidSample) { try await repository.append(samples: [invalid], to: metadata.id) }
    }

    @Test func codecIgnoresUnknownRecordKinds() throws {
        let sample = sessionSample(105), records = try ThermalSessionCodec.encode(samples: [sample])
        let unknown = BinarySegmentRecord(timestamp: sessionDate(106), kind: 999, payload: Data([9]))
        #expect(ThermalSessionCodec.decodeSamples([records[0], unknown]) == [sample])
        #expect(ThermalSessionCodec.decodeSamples([unknown]).isEmpty)
    }

    @Test func codecRejectsUnsupportedPayloadVersions() throws {
        let records = try ThermalSessionCodec.encode(samples: [sessionSample(105)])
        let future = try changingPayloadVersion(records[0], to: 2)
        #expect(ThermalSessionCodec.decodeSamples([future]).isEmpty)
    }

    @Test func codecRejectsOversizedDecodedStrings() throws {
        let records = try ThermalSessionCodec.encode(samples: [sessionSample(105)])
        let oversized = try addingInvalidProcessName(records[0])
        #expect(ThermalSessionCodec.decodeSamples([oversized]).isEmpty)
    }

    @Test func validPrefixRecoveryPersistsAccurateSummaryAndDoesNotResume() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (reopened, id) = try await recoverValidPrefix(root)
        let recovered = try #require(await reopened.session(id: id))
        try await appendMalformedSessionSample(root, id: id)
        let summary = try #require(await sessionRepository(root).summaries().first)
        #expect(recovered.metadata.state == .interrupted && recovered.samples.map(\.date) == [sessionDate(105)])
        #expect(summary.sampleCount == 1 && summary.eventCount == 1 && summary.peakTemperature == 57.5)
        try await expectCannotResume(root, id: id)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentCreateAndDeleteCannotDeleteActiveSession() async throws {
        let root = sessionRoot(), gate = SessionAppendGate()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = gatedRepository(root, gate: gate, kind: ThermalSessionCodec.metadataKind)
        await gate.arm()
        let create = Task { try await startSession(repository) }
        try await gate.waitUntilEntered()
        let id = try firstSessionID(root)
        let deletion = Task { try await repository.delete(id: id) }
        let metadata = try await finishCreateWithDelete(create, deletion: deletion, gate: gate)
        #expect(try await repository.session(id: metadata.id)?.metadata.state == .active)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentCreateAndDeleteAllCannotDeleteActiveSession() async throws {
        let root = sessionRoot(), gate = SessionAppendGate()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = gatedRepository(root, gate: gate, kind: ThermalSessionCodec.metadataKind)
        await gate.arm()
        let create = Task { try await startSession(repository) }
        try await gate.waitUntilEntered()
        let deletion = Task { try await repository.deleteAll() }
        let metadata = try await finishCreate(create, deletion: deletion, gate: gate)
        try await deletion.value
        #expect(try await repository.session(id: metadata.id)?.metadata.state == .active)
    }

    @Test(.timeLimit(.minutes(1))) func appendFinishSerializationPersistsCurrentStatistics() async throws {
        let root = sessionRoot(), gate = SessionAppendGate()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = gatedRepository(root, gate: gate, kind: ThermalSessionCodec.sampleKind)
        let metadata = try await startSession(repository)
        let append = await startGatedAppend(repository, gate: gate, id: metadata.id)
        try await gate.waitUntilEntered()
        let finish = Task { try await repository.finish(id: metadata.id, at: sessionDate(120), state: .completed) }
        let summary = try await finishAppend(append, finish: finish, gate: gate, repository: repository)
        #expect(summary.sampleCount == 1 && summary.peakTemperature == 57.5 && summary.metadata.state == .completed)
        await expectCannotAppend(repository, id: metadata.id)
    }

    @Test func perSessionDeletionLeavesOtherSessions() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root)
        let first = try await completeSession(repository, at: 100), second = try await completeSession(repository, at: 200)
        try await repository.delete(id: first)
        #expect(try await repository.summaries().map { $0.metadata.id } == [second])
        #expect(try await repository.session(id: first) == nil)
    }

    @Test func usageMeasuresOnlyOwnedRegularSegmentBytes() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), id = try await completeSession(repository, at: 100)
        let directory = sessionDirectory(root).appendingPathComponent(id.uuidString)
        let segment = try onlySegment(in: directory), attributes = try FileManager.default.attributesOfItem(atPath: segment.path)
        try Data(repeating: 0xaa, count: 500).write(to: sessionDirectory(root).appendingPathComponent("unrelated.bin"))
        #expect(try await repository.usage() == (attributes[.size] as? NSNumber)?.intValue)
    }

    @Test func ageRetentionDeletesExpiredCompletedSession() async throws {
        let root = sessionRoot(), clock = SessionTestClock(sessionDate(100))
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = scaledSessionRepository(root, maxBytes: 20_000_000, maxAge: 100, clock: clock)
        let expired = try await completeSession(repository, at: 100)
        clock.advance(by: 111)
        _ = try await startSession(repository, at: clock.value.timeIntervalSince1970)
        #expect(try await repository.session(id: expired) == nil)
    }

    @Test func activeSessionSurvivesAgeAndByteRetention() async throws {
        let root = sessionRoot(), clock = SessionTestClock(sessionDate(100))
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = scaledSessionRepository(root, maxBytes: 1, maxAge: 1, clock: clock)
        let active = try await startSession(repository)
        clock.advance(by: 100)
        let summaries = try await repository.summaries()
        #expect(summaries.map { $0.metadata.id } == [active.id] && summaries[0].metadata.state == .active)
        #expect(try await repository.usage() > 1)
    }

    @Test func scaledRootCapDeletesOldestCompletedSession() async throws {
        let referenceRoot = sessionRoot(), root = sessionRoot(), clock = SessionTestClock(sessionDate(100))
        defer { try? FileManager.default.removeItem(at: referenceRoot); try? FileManager.default.removeItem(at: root) }
        let reference = scaledSessionRepository(referenceRoot, maxBytes: 20_000_000, clock: clock)
        _ = try await completeSession(reference, at: 100)
        let size = try await reference.usage(), cap = size + size / 2
        let repository = scaledSessionRepository(root, maxBytes: cap, clock: clock)
        let oldest = try await completeSession(repository, at: 100), newest = try await completeSession(repository, at: 200)
        #expect(try await repository.summaries().map { $0.metadata.id } == [newest] && oldest != newest)
        #expect(try await repository.usage() <= cap)
    }

    @Test func deleteAllSkipsActiveAndForeignPaths() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), active = try await startSession(repository)
        _ = try await completeSession(repository, at: 200)
        let fixtures = try foreignSessionPaths(root)
        try await repository.deleteAll()
        #expect(try await repository.summaries().map { $0.metadata.id } == [active.id])
        #expect(FileManager.default.fileExists(atPath: fixtures.unrelated.path))
        #expect(FileManager.default.fileExists(atPath: fixtures.link.path) && FileManager.default.fileExists(atPath: fixtures.outside.path))
    }

    @Test func deletingSessionDoesNotFollowSymlinksOrRemoveUnrelatedFiles() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), id = try await completeSession(repository, at: 100)
        let directory = sessionDirectory(root).appendingPathComponent(id.uuidString)
        let fixtures = try sessionForeignFixtures(root, directory: directory)
        try await repository.delete(id: id)
        #expect(try Data(contentsOf: fixtures.outside) == Data([0xaa]) && FileManager.default.fileExists(atPath: fixtures.link.path))
        #expect(FileManager.default.fileExists(atPath: fixtures.notes.path) && FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func activeDeletionIsRejected() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), active = try await startSession(repository)
        await #expect(throws: ThermalSessionError.sessionActive) { try await repository.delete(id: active.id) }
        #expect(try await repository.session(id: active.id)?.metadata.state == .active)
    }

    @Test func reopenMarksActiveInterruptedWithoutInventingSamples() async throws {
        let root = sessionRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root), metadata = try await startSession(repository)
        try await repository.append(events: [sessionEvent(104)], to: metadata.id)
        try await repository.append(samples: [sessionSample(105)], to: metadata.id)
        let reopened = sessionRepository(root), recovered = try #require(await reopened.session(id: metadata.id))
        let summaries = try await reopened.summaries()
        #expect(recovered.metadata.state == .interrupted && recovered.samples == [sessionSample(105)])
        #expect(summaries.first?.metadata.state == .interrupted && summaries.first?.metadata.end != nil)
        #expect(summaries.first?.sampleCount == 1 && summaries.first?.eventCount == 1 && summaries.first?.peakTemperature == 57.5)
    }

    @Test func appendAtScaledCapDoesNotRereadRepositoryOrRemeasureEverySession() async throws {
        let root = sessionRoot(), counter = SessionIOCounter()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = instrumentedRepository(root, counter: counter, maxBytes: 100_000)
        _ = try await completeSession(repository, at: 100); _ = try await completeSession(repository, at: 200)
        let active = try await startSession(repository, at: 300)
        await counter.reset()
        try await repository.append(samples: [sessionSample(305)], to: active.id)
        let reads = await counter.reads, appends = await counter.appends, usages = await counter.usages
        #expect(reads == 0 && appends == 1 && usages <= 1)
        #expect(try await repository.usage() <= 100_000)
    }

    @Test func segmentDamageIsReportedAndPersistsAcrossReopens() async throws {
        let root = sessionRoot(), collector = SessionDamageCollector()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = ThermalSessionRepository(directory: sessionDirectory(root), now: { sessionDate(1_000) }, diagnostics: collector.record)
        let id = try await completeSession(repository, at: 100)
        try truncateLastByte(in: sessionDirectory(root).appendingPathComponent(id.uuidString))
        let reopened = ThermalSessionRepository(directory: sessionDirectory(root), now: { sessionDate(1_000) }, diagnostics: collector.record)
        let damaged = try await reopened.session(id: id)
        let restored = try await sessionRepository(root).session(id: id)
        #expect(damaged?.metadata.isDamaged == true && restored?.metadata.isDamaged == true)
        #expect(collector.values.contains("\(id.uuidString):incompleteSegment"))
    }

    @Test func malformedCompletedSessionIsNotComparisonEligibleAfterReopen() async throws {
        let root = sessionRoot(), collector = SessionDamageCollector()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = sessionRepository(root)
        let damaged = try await completeSession(repository, at: 100), valid = try await completeSession(repository, at: 200)
        try await appendMalformedSessionSample(root, id: damaged)
        let reopened = ThermalSessionRepository(directory: sessionDirectory(root), now: { sessionDate(1_000) }, diagnostics: collector.record)
        let first = try await reopened.session(id: damaged), second = try await reopened.session(id: valid)
        #expect(first?.metadata.isDamaged == true && collector.values.contains("\(damaged.uuidString):invalidRecord"))
        expectComparisonRejected(first, second)
    }

    @Test func createRetryAfterCommittedWriteReusesOriginalMetadata() async throws {
        let root = sessionRoot(), failure = SessionUsageFailure()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = postCommitRepository(root, failure: failure)
        await failure.arm()
        await #expect(throws: SessionGateError.injected) { _ = try await startSession(repository) }
        let originalID = try firstSessionID(root), retried = try await startSession(repository)
        let summaries = try await repository.summaries()
        #expect(retried.id == originalID && summaries.map(\.metadata.id) == [originalID])
    }

    @Test func sampleRetryAfterCommittedWritePreservesPrefixWithoutDuplicates() async throws {
        let root = sessionRoot(), failure = SessionUsageFailure()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = postCommitRepository(root, failure: failure), metadata = try await startSession(repository)
        try await repository.append(samples: [sessionSample(105)], to: metadata.id)
        await failure.arm()
        await #expect(throws: SessionGateError.injected) { try await repository.append(samples: [sessionSample(110)], to: metadata.id) }
        try await repository.append(samples: [sessionSample(110)], to: metadata.id)
        let restored = try await repository.session(id: metadata.id), summary = try await repository.summaries().first
        #expect(restored?.samples.map(\.date) == [sessionDate(105), sessionDate(110)] && summary?.sampleCount == 2)
    }

    @Test func eventRetryAfterCommittedWritePreservesPrefixWithoutDuplicates() async throws {
        let root = sessionRoot(), failure = SessionUsageFailure()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = postCommitRepository(root, failure: failure), metadata = try await startSession(repository)
        try await repository.append(events: [sessionEvent(104)], to: metadata.id)
        await failure.arm()
        await #expect(throws: SessionGateError.injected) { try await repository.append(events: [sessionEvent(108)], to: metadata.id) }
        try await repository.append(events: [sessionEvent(108)], to: metadata.id)
        let restored = try await repository.session(id: metadata.id), summary = try await repository.summaries().first
        #expect(restored?.events.map(\.date) == [sessionDate(104), sessionDate(108)] && summary?.eventCount == 2)
    }

    @Test func finishRetryAfterCommittedWriteIsIdempotentAndRetainsPrefix() async throws {
        let root = sessionRoot(), failure = SessionUsageFailure()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = postCommitRepository(root, failure: failure), metadata = try await startSession(repository)
        try await repository.append(samples: [sessionSample(105)], to: metadata.id)
        await failure.arm()
        await #expect(throws: SessionGateError.injected) { try await repository.finish(id: metadata.id, at: sessionDate(120), state: .completed) }
        try await repository.finish(id: metadata.id, at: sessionDate(120), state: .completed)
        let restored = try await repository.session(id: metadata.id), summary = try await repository.summaries().first
        #expect(restored?.samples.count == 1 && summary?.metadata.state == .completed && summary?.sampleCount == 1)
    }
}
