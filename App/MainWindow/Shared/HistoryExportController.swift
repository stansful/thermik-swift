import AppKit
import Observation

@MainActor @Observable final class HistoryExportController {
    private(set) var isExporting = false
    private let presentError: (any Error) -> Void

    init(presentError: @escaping (any Error) -> Void = { NSAlert(error: $0).runModal() }) {
        self.presentError = presentError
    }

    func perform(_ operation: () async throws -> Void) async {
        guard !isExporting else { return }
        isExporting = true
        defer { isExporting = false }
        do { try await operation() } catch { presentError(error) }
    }

    nonisolated static func write(_ data: Data, to url: URL) async throws {
        try await Task.detached(priority: .utility) { try data.write(to: url, options: .atomic) }.value
    }
}
