import Foundation
import ThermikCore
import ThermikSMC
import XCTest

struct FanStoreFanStub {
    var id: Int
    var displayName: String
}

@MainActor final class FanStore {
    var fans: [FanStoreFanStub] = []
    var hasFans = false
    var isOverriding = false
    var needsFastTicks = false
    var canControl = false
    var mode: FanMode = .system
    var status: FanControlStatus = .system
    var requiredSensorIDs: Set<SensorID> = []
    func load(profile: FanHardwareProfile, names: [String]?) {}
    func setMode(_ mode: FanMode, reason: FanModeChangeReason) {}
    func applyPreset(_ preset: FanPresetID) {}
    func setLinked(_ linked: Bool) {}
    func setFixedPercent(_ percent: Double, fan: Int?) {}
}

@MainActor final class SystemStore {
    func setMachine(_ machine: MachineInfo) {}
    func apply(slow: SlowSystemData) {}
}

private let storeSeries = SeriesID.sensor(.smc("Tp01"))

private func storeDate(_ second: TimeInterval) -> Date { Date(timeIntervalSince1970: second) }

private final class StoreClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ second: TimeInterval) { date = storeDate(second) }
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func set(_ second: TimeInterval) { lock.lock(); date = storeDate(second); lock.unlock() }
}

private actor StoreExportQuery: PersistentHistoryQuerying {
    private var waiting = false
    private var continuation: CheckedContinuation<Void, Never>?

    func buckets(for ids: [SeriesID], from: Date, to: Date) async throws -> [TemperatureBucket] {
        waiting = true
        await withCheckedContinuation { continuation = $0 }
        return [storeBucket()]
    }

    func isWaiting() -> Bool { waiting }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private func storeBucket(start: TimeInterval = 600, series: SeriesID = storeSeries, value: Float = 42) -> TemperatureBucket {
    TemperatureBucket(series: series, start: storeDate(start), min: value - 2, avg: value, max: value + 2, count: 3)
}

@MainActor private func storeFixture(now: @escaping @Sendable () -> Date = { storeDate(1_000) }, root: URL? = nil,
                                     settings: SettingsStore = SettingsStore())
        -> (URL, TemperatureHistoryRepository, HistoryStore, TemperatureHistoryService) {
    let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let repository = TemperatureHistoryRepository(directory: root, now: now)
    let sensors = SensorStore(), service = TemperatureHistoryService(settings: settings, sensors: sensors,
                                                                    events: EventLogStore(), repository: repository)
    let history = HistoryStore(sensors: sensors, now: now)
    history.attachPersistentHistory(repository: repository, recorder: service, now: now)
    return (root, repository, history, service)
}

@MainActor private func liveStoreFixture() -> (URL, TemperatureHistoryRepository, HistoryStore, SensorStore) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let repository = TemperatureHistoryRepository(directory: root, now: { storeDate(1_000) })
    let sensors = SensorStore(), events = EventLogStore(), settings = SettingsStore()
    let service = TemperatureHistoryService(settings: settings, sensors: sensors, events: events, repository: repository)
    let history = HistoryStore(sensors: sensors, now: { storeDate(1_000) })
    history.attachPersistentHistory(repository: repository, recorder: service, now: { storeDate(1_000) })
    return (root, repository, history, sensors)
}

@MainActor private func storeExportFixture(clock: StoreClock, query: StoreExportQuery) -> (URL, HistoryStore, SensorStore) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let repository = TemperatureHistoryRepository(directory: root, now: { clock.now() })
    let sensors = SensorStore(), service = TemperatureHistoryService(settings: SettingsStore(), sensors: sensors,
                                                                    events: EventLogStore(), repository: repository)
    let history = HistoryStore(sensors: sensors, now: { clock.now() })
    history.attachPersistentHistory(repository: query, recorder: service, now: { clock.now() })
    return (root, history, sensors)
}

@MainActor private func storeLiveSample(_ second: TimeInterval, value: Double, history: HistoryStore, sensors: SensorStore) {
    let date = storeDate(second), id = SensorID.smc("Tp01")
    sensors.smoothed = [id: value]
    let frame = SensorFrame(date: date, values: [id: value], raw: [:], gated: [], fans: nil, power: .empty, isPostWake: false)
    history.consume(Tick(sequence: UInt64(second), date: date, dt: 1, sensors: frame, system: nil, isFirstAfterWake: false))
}

@MainActor private func storeServiceSample(_ second: TimeInterval, service: TemperatureHistoryService) {
    let date = storeDate(second), values = [SensorID.smc("Tp01"): 42.0]
    let frame = SensorFrame(date: date, values: values, raw: [:], gated: [], fans: nil, power: .empty, isPostWake: false)
    service.consume(Tick(sequence: UInt64(second), date: date, dt: 1, sensors: frame, system: nil, isFirstAfterWake: false))
}

private func storeWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private struct StoreExportProbe: Decodable {
    struct Series: Decodable { let samples: [Point] }
    struct Point: Decodable { let t: String; let v: Double }
    let series: [Series]
}

private func storeExportTimes(_ points: [StoreExportProbe.Point]) -> [TimeInterval] {
    let formatter = ISO8601DateFormatter()
    return points.compactMap { formatter.date(from: $0.t)?.timeIntervalSince1970 }
}

@MainActor final class PersistentHistoryStoreTests: XCTestCase {
    func testCompletedPersistentQueryFeedsSynchronousReadModel() async throws {
        let (root, repository, history, _) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()]); XCTAssertTrue(history.samples(storeSeries, window: .h1, maxPoints: 10).isEmpty)
        await history.loadPersistent(ids: [storeSeries], window: .h1)
        XCTAssertEqual(history.samples(storeSeries, window: .h1, maxPoints: 10), [Sample(time: storeDate(630), value: 42)])
        XCTAssertEqual(history.buckets(storeSeries, window: .h1, columns: 60).map(\.count), [3])
        XCTAssertEqual(history.stats(storeSeries, window: .h1), SeriesStats(min: 40, avg: 42, max: 44, count: 3))
    }

    func testRecorderWriteInvalidatesStoreCacheUntilReload() async throws {
        let (root, repository, history, service) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()]); await history.loadPersistent(ids: [storeSeries], window: .h1)
        let revision = history.persistentRevision
        storeServiceSample(665, service: service); storeServiceSample(720, service: service)
        let wrote = await storeWaitUntil { @MainActor in service.writeRevision == 1 }; XCTAssertTrue(wrote)
        XCTAssertGreaterThan(history.persistentRevision, revision); XCTAssertTrue(history.samples(storeSeries, window: .h1, maxPoints: 10).isEmpty)
        await history.loadPersistent(ids: [storeSeries], window: .h1)
        XCTAssertEqual(history.samples(storeSeries, window: .h1, maxPoints: 10).count, 2)
    }

    func testColdAsynchronousExportsIncludeRestoredSamples() async throws {
        let (root, repository, history, _) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()])
        let csv = String(decoding: try await history.exportCSV([storeSeries], window: .h1), as: UTF8.self)
        XCTAssertTrue(csv.contains(",42\n"))
        let json = try JSONDecoder().decode(StoreExportProbe.self, from: try await history.exportJSON([storeSeries], window: .h1))
        XCTAssertEqual(json.series.first?.samples.map(\.v), [42])
    }

    func testCachedRangeIsClippedAsWindowAdvances() async throws {
        let clock = StoreClock(1_000)
        let (root, repository, history, _) = storeFixture(now: { clock.now() })
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()]); await history.loadPersistent(ids: [storeSeries], window: .h1)
        XCTAssertEqual(history.stats(storeSeries, window: .h1)?.count, 3)
        clock.set(5_000)
        XCTAssertNil(history.stats(storeSeries, window: .h1))
        XCTAssertTrue(history.samples(storeSeries, window: .h1, maxPoints: 10).isEmpty)
    }

    func testExportUsesOneRangeWhenClockAdvancesDuringQuery() async throws {
        let clock = StoreClock(1_000), query = StoreExportQuery()
        let (root, history, sensors) = storeExportFixture(clock: clock, query: query)
        defer { try? FileManager.default.removeItem(at: root) }
        storeLiveSample(900, value: 10, history: history, sensors: sensors); storeLiveSample(4_500, value: 20, history: history, sensors: sensors)
        let export = Task { @MainActor in try await history.exportJSON([storeSeries], window: .h1) }
        let started = await storeWaitUntil { await query.isWaiting() }; XCTAssertTrue(started)
        clock.set(5_000); await query.release()
        let json = try JSONDecoder().decode(StoreExportProbe.self, from: try await export.value)
        XCTAssertEqual(json.series.first?.samples.map(\.v), [42, 10])
        XCTAssertEqual(json.series.first.map { storeExportTimes($0.samples) }, [630, 900])
    }

    func testNonTemperatureLiveSamplesPassThroughCompletedQuery() async throws {
        let (root, _, history, _) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = storeDate(700), frame = SensorFrame(date: date, values: [:], raw: [:], gated: [], fans: nil,
                                                       power: PowerValues(systemTotalW: 12), isPostWake: false)
        history.consume(Tick(sequence: 1, date: date, dt: 1, sensors: frame, system: nil, isFirstAfterWake: false))
        await history.loadPersistent(ids: [.power(.systemTotal)], window: .h1)
        XCTAssertEqual(history.samples(.power(.systemTotal), window: .h1, maxPoints: 10), [Sample(time: date, value: 12)])
    }

    func testPersistentRequestRevisionChangesOnWritesButNotQueryCompletion() async throws {
        let (root, repository, history, service) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()]); await history.loadPersistent(ids: [storeSeries], window: .h1)
        XCTAssertEqual(history.persistentRequestRevision, 0)
        storeServiceSample(665, service: service); storeServiceSample(720, service: service)
        let wrote = await storeWaitUntil { @MainActor in history.persistentRequestRevision == 1 }
        XCTAssertTrue(wrote)
    }

    func testDebugSummaryBreaksDownLivePersistentAndCachedBytes() async throws {
        let (root, repository, history, service) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()])
        await history.loadPersistent(ids: [storeSeries], window: .h1)
        let persistent = await history.persistentUsage()
        let summary = history.debugSummary()
        XCTAssertTrue(summary.contains("persistentBytes=\(persistent ?? -1)"))
        XCTAssertTrue(summary.contains("liveMemoryBytes=0"))
        XCTAssertFalse(summary.contains("cachedQueryBytes=0"))
        _ = service
    }

    func testDisabledReadStillEnforcesStartupRetention() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = TemperatureHistoryRepository(directory: root, now: { storeDate(1_000) })
        try await original.append([storeBucket()])
        let settings = SettingsStore(); settings.temperatureHistoryEnabled = false
        let (_, _, history, service) = storeFixture(now: { storeDate(2_679_400) }, root: root, settings: settings)
        await history.loadPersistent(ids: [storeSeries], window: .d30)
        let usage = await history.persistentUsage()
        XCTAssertEqual(usage, 18)
        _ = service
    }

    func testDeletionReportsActualFreedBytesAndInvalidatesCachedRange() async throws {
        let (root, repository, history, service) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()]); await history.loadPersistent(ids: [storeSeries], window: .h1)
        let before = await history.persistentUsage(); XCTAssertNotNil(before); XCTAssertGreaterThan(before ?? 0, 0)
        let result = await history.deleteSavedTemperatureHistory()
        XCTAssertEqual(result?.bytesRemoved, before)
        XCTAssertEqual(result?.remainingBytes, 0)
        let after = await history.persistentUsage(); XCTAssertEqual(after, 0)
        let invalidated = await storeWaitUntil { @MainActor in history.samples(storeSeries, window: .h1, maxPoints: 10).isEmpty }
        XCTAssertTrue(invalidated)
        _ = service
    }

    func testSessionPreRollUsesOnlyLiveRawHistory() async throws {
        let (root, repository, history, sensors) = liveStoreFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()])
        await history.loadPersistent(ids: [storeSeries], window: .h1)
        storeLiveSample(900, value: 42, history: history, sensors: sensors)
        let samples = history.sessionPreRoll(ids: [storeSeries], start: storeDate(1_000))
        XCTAssertEqual(samples.map(\.date), [storeDate(900)])
        XCTAssertEqual(samples.first?.values, [storeSeries: 42])
    }

    func testCSVExportKeepsNonTemperatureLiveOnlyAndMissingValuesEmpty() async throws {
        let (root, repository, history, _) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await repository.append([storeBucket()])
        let frame = SensorFrame(date: storeDate(700), values: [:], raw: [:], gated: [], fans: nil,
                                power: PowerValues(systemTotalW: 12), isPostWake: false)
        history.consume(Tick(sequence: 1, date: storeDate(700), dt: 1, sensors: frame, system: nil, isFirstAfterWake: false))
        let csv = String(decoding: try await history.exportCSV([storeSeries, .power(.systemTotal), .fanRPM(0)], window: .h1), as: UTF8.self)
        XCTAssertTrue(csv.contains(",42,,\n")); XCTAssertTrue(csv.contains(",,12,\n"))
    }

    func testExportBeyondCacheCapacityDoesNotEvictVisibleRestoredRange() async throws {
        let (root, repository, history, _) = storeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let exportIDs = (2...10).map { SeriesID.sensor(.smc("Tp\($0)")) }
        let restored = [storeBucket(series: storeSeries, value: 41)] + exportIDs.enumerated().map { storeBucket(series: $1, value: Float(42 + $0)) }
        try await repository.append(restored); await history.loadPersistent(ids: [storeSeries], window: .h1)
        let json = try JSONDecoder().decode(StoreExportProbe.self, from: try await history.exportJSON(exportIDs, window: .h1))
        XCTAssertEqual(json.series.map { $0.samples.count }, Array(repeating: 1, count: 9))
        XCTAssertEqual(history.samples(storeSeries, window: .h1, maxPoints: 10), [Sample(time: storeDate(630), value: 41)])
        XCTAssertEqual(history.stats(storeSeries, window: .h1), SeriesStats(min: 39, avg: 41, max: 43, count: 3))
    }
}
