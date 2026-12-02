import Foundation
import ThermikCore

protocol PersistentHistoryQuerying: Sendable {
    func buckets(for ids: [SeriesID], from: Date, to: Date) async throws -> [TemperatureBucket]
}

extension TemperatureHistoryRepository: PersistentHistoryQuerying {}

@MainActor final class PersistentHistoryQueryCache {
    typealias Result = [SeriesID: [TemperatureBucket]]
    private struct Key: Hashable { let id: SeriesID; let window: HistoryWindow }
    private struct InFlightKey: Hashable { let ids: [SeriesID]; let window: HistoryWindow; let revision: UInt64 }
    private static let capacity = 8

    private let repository: any PersistentHistoryQuerying
    private let now: @Sendable () -> Date
    private var entries: [Key: [TemperatureBucket]] = [:]
    private var order: [Key] = []
    private var inFlight: [InFlightKey: Task<Result, Error>] = [:]
    private var revision: UInt64 = 0

    var count: Int { entries.count }
    var byteCount: Int {
        let buckets = entries.values.reduce(0) { $0 + $1.count * MemoryLayout<TemperatureBucket>.stride }
        return buckets + order.count * MemoryLayout<Key>.stride
    }

    init(repository: any PersistentHistoryQuerying, now: @escaping @Sendable () -> Date = Date.init) {
        self.repository = repository
        self.now = now
    }

    func load(ids: [SeriesID], window: HistoryWindow) async throws -> Result {
        try await load(ids: ids, window: window, through: now())
    }

    func load(ids: [SeriesID], window: HistoryWindow, through end: Date) async throws -> Result {
        let key = InFlightKey(ids: ids, window: window, revision: revision)
        if let task = inFlight[key] { return try await task.value }
        let task = queryTask(key, through: end)
        inFlight[key] = task
        return try await task.value
    }

    private func queryTask(_ key: InFlightKey, through end: Date) -> Task<Result, Error> {
        Task { @MainActor in
            defer { self.inFlight[key] = nil }
            let result = try await self.fresh(ids: key.ids, window: key.window, through: end)
            self.store(result, window: key.window, revision: key.revision)
            return result
        }
    }

    func fresh(ids: [SeriesID], window: HistoryWindow, through end: Date) async throws -> Result {
        let ids = Array(Set(ids))
        guard !ids.isEmpty else { return [:] }
        let buckets = try await repository.buckets(for: ids, from: end - window.rawValue, to: end)
        return grouped(buckets, ids: ids)
    }

    func buckets(for id: SeriesID, window: HistoryWindow) -> [TemperatureBucket]? {
        entries[Key(id: id, window: window)]
    }

    func invalidate(revision: UInt64) {
        guard revision != self.revision else { return }
        self.revision = revision
        entries.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
    }

    private func grouped(_ buckets: [TemperatureBucket], ids: [SeriesID]) -> Result {
        let grouped = Dictionary(grouping: buckets, by: \.series)
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, grouped[$0] ?? []) })
    }

    private func store(_ result: Result, window: HistoryWindow, revision: UInt64) {
        guard revision == self.revision else { return }
        for (id, buckets) in result { store(buckets, id: id, window: window) }
    }

    private func store(_ buckets: [TemperatureBucket], id: SeriesID, window: HistoryWindow) {
        let key = Key(id: id, window: window)
        entries[key] = buckets
        order.removeAll { $0 == key }
        order.append(key)
        evictBeyondCapacity()
    }

    private func evictBeyondCapacity() {
        while order.count > Self.capacity { entries.removeValue(forKey: order.removeFirst()) }
    }
}
