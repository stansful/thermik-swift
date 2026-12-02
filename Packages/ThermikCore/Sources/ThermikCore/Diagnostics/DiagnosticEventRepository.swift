import Foundation

public actor DiagnosticEventRepository {
    public static let defaultPolicy = SegmentPolicy(storeKind: 0x44494147, formatVersion: 1,
                                                    maxBytes: 5_000_000, targetSegmentBytes: 1_000_000,
                                                    maxAge: 72 * 60 * 60)
    private let store: BinarySegmentStore

    public init(directory: URL, now: @escaping @Sendable () -> Date) {
        store = BinarySegmentStore(directory: directory, policy: Self.defaultPolicy, now: now)
    }

    init(directory: URL, policy: SegmentPolicy, now: @escaping @Sendable () -> Date) {
        store = BinarySegmentStore(directory: directory, policy: policy, now: now)
    }

    public func append(_ events: [AppEvent]) async throws {
        try await store.append(DiagnosticEventCodec.encode(events))
    }

    public func events() async throws -> [PersistentDiagnosticEvent] {
        let records = try await store.read(from: nil, to: nil)
        let decoded = DiagnosticEventCodec.decode(records)
        return decoded.enumerated().sorted {
            $0.element.date == $1.element.date ? $0.offset < $1.offset : $0.element.date < $1.element.date
        }.map(\.element)
    }

    public func flush() async throws {
        try await store.flush()
    }

    public func usage() async throws -> Int {
        try await store.usage()
    }

    public func deleteAll() async throws {
        try await store.deleteAll()
    }
}
