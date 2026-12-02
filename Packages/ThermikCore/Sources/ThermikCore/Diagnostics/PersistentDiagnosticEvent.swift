import Foundation

public struct PersistentDiagnosticEvent: Equatable, Sendable {
    public let date: Date
    public let token: String

    public init(date: Date, token: String) {
        self.date = date
        self.token = token
    }
}

enum DiagnosticEventCodec {
    static let recordKind: UInt32 = 1

    static func encode(_ events: [AppEvent]) -> [BinarySegmentRecord] {
        events.compactMap { record(for: $0) }
    }

    static func decode(_ records: [BinarySegmentRecord]) -> [PersistentDiagnosticEvent] {
        records.compactMap { decode($0) }
    }

    private static func record(for event: AppEvent) -> BinarySegmentRecord? {
        guard let token = DiagnosticEventSanitizer.token(for: event.payload) else { return nil }
        return BinarySegmentRecord(timestamp: event.date, kind: recordKind, payload: Data(token.utf8))
    }

    private static func decode(_ record: BinarySegmentRecord) -> PersistentDiagnosticEvent? {
        guard record.kind == recordKind, record.timestamp.timeIntervalSince1970.isFinite,
              let token = String(data: record.payload, encoding: .utf8),
              DiagnosticEventSanitizer.isValidToken(token) else { return nil }
        return PersistentDiagnosticEvent(date: record.timestamp, token: token)
    }
}
