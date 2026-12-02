import AppKit
import Foundation
import Observation
import ThermikCore
import UniformTypeIdentifiers

enum SessionExportFormat: String, Equatable, Sendable {
    case csv, json
    var fileExtension: String { rawValue }
    var contentType: UTType { self == .csv ? .commaSeparatedText : .json }
}

@MainActor @Observable final class SessionExportController {
    typealias PresentError = (any Error) -> Void
    typealias ChooseURL = @MainActor (ThermalSession, SessionExportFormat) -> URL?
    typealias Generate = (ThermalSession, SessionExportFormat) async throws -> Data
    typealias Write = (Data, URL) async throws -> Void

    private(set) var isExporting = false
    @ObservationIgnored private let presentError: PresentError
    @ObservationIgnored private let chooseURL: ChooseURL
    @ObservationIgnored private let generate: Generate
    @ObservationIgnored private let write: Write

    init(presentError: @escaping PresentError = { NSAlert(error: $0).runModal() },
         chooseURL: @escaping ChooseURL = SessionExport.chooseURL,
         generate: @escaping Generate = SessionExport.generate,
         write: @escaping Write = HistoryExportController.write) {
        self.presentError = presentError; self.chooseURL = chooseURL; self.generate = generate; self.write = write
    }

    func perform(session: ThermalSession, format: SessionExportFormat) async {
        guard !isExporting else { return }
        isExporting = true
        defer { isExporting = false }
        guard let url = chooseURL(session, format) else { return }
        do { try await generateAndWrite(session: session, format: format, url: url) }
        catch { presentError(error) }
    }

    private func generateAndWrite(session: ThermalSession, format: SessionExportFormat, url: URL) async throws {
        let data = try await generate(session, format)
        try await write(data, url)
    }
}

enum SessionExport {
    static func generate(_ session: ThermalSession, as format: SessionExportFormat) async throws -> Data {
        try await Task.detached(priority: .utility) { try data(session, as: format) }.value
    }

    @MainActor static func chooseURL(_ session: ThermalSession, format: SessionExportFormat) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName(session, format: format)
        panel.allowedContentTypes = [format.contentType]
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func data(_ session: ThermalSession, as format: SessionExportFormat) throws -> Data {
        switch format {
        case .csv: csv(session)
        case .json: try json(session)
        }
    }

    static func csv(_ session: ThermalSession) -> Data {
        let columns = Set(session.samples.flatMap { $0.values.keys }).sorted { $0.exportKey < $1.exportKey }
        let timestamps = ISO8601DateFormatter()
        let header = (["timestamp"] + columns.map(\.exportKey)).map(escape).joined(separator: ",") + "\n"
        let body = session.samples.map { csvRow($0, columns: columns, timestamps: timestamps) }.joined()
        return Data((header + body).utf8)
    }

    static func json(_ session: ThermalSession) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(SessionJSONFile(session: session))
    }

    private static func csvRow(_ sample: ThermalSessionSample, columns: [SeriesID],
                               timestamps: ISO8601DateFormatter) -> String {
        let cells = [timestamps.string(from: sample.date)] + columns.map { number(sample.values[$0]) }
        return cells.map(escape).joined(separator: ",") + "\n"
    }

    private static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "" }
        return String(format: "%.17g", locale: Locale(identifier: "en_US_POSIX"), value == 0 ? 0 : value)
    }

    private static func escape(_ cell: String) -> String {
        guard cell.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return cell }
        return "\"" + cell.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func fileName(_ session: ThermalSession, format: SessionExportFormat) -> String {
        let stamp = session.metadata.start.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        return "Thermik-session-\(stamp)-\(session.metadata.id.uuidString.prefix(8)).\(format.fileExtension)"
    }
}

private struct SessionJSONFile: Encodable {
    let app = "Thermik"
    let formatVersion = 1
    let metadata: SessionJSONMetadata
    let samples: [SessionJSONSample]
    let events: [SessionJSONEvent]

    init(session: ThermalSession) {
        metadata = SessionJSONMetadata(metadata: session.metadata)
        samples = session.samples.map(SessionJSONSample.init)
        events = session.events.map(SessionJSONEvent.init)
    }
}

private struct SessionJSONMetadata: Encodable {
    let id: UUID
    let start: Date
    let end: Date?
    let trigger: ThermalSessionTrigger
    let state: ThermalSessionState
    let machine: String
    let chip: String
    let fanMode: FanMode
    let fanConfig: FanUserConfig
    let isDamaged: Bool

    init(metadata: ThermalSessionMetadata) {
        id = metadata.id; start = metadata.start; end = metadata.end; trigger = metadata.trigger; state = metadata.state
        machine = metadata.machine; chip = metadata.chip; fanMode = metadata.fanMode; fanConfig = metadata.fanConfig
        isDamaged = metadata.isDamaged
    }
}

private struct SessionJSONSample: Encodable {
    let timestamp: Date
    let values: [SessionJSONValue]
    let processes: [SessionJSONProcess]

    init(sample: ThermalSessionSample) {
        timestamp = sample.date
        values = sample.values.map { SessionJSONValue(key: $0.key.exportKey, value: $0.value) }.sorted { $0.key < $1.key }
        processes = sample.processes.map(SessionJSONProcess.init)
    }
}

private struct SessionJSONNumber: Encodable {
    let value: Double?

    init(_ value: Double) {
        self.value = value.isFinite ? value : nil
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        guard let value else { try container.encodeNil(); return }
        try container.encode(value)
    }
}

private struct SessionJSONValue: Encodable {
    let key: String
    let value: SessionJSONNumber

    init(key: String, value: Double) {
        self.key = key
        self.value = SessionJSONNumber(value)
    }
}

private struct SessionJSONProcess: Encodable {
    let pid: Int32
    let name: String
    let cpuPercent: SessionJSONNumber

    init(process: ProcessCPU) {
        pid = process.pid; name = process.name; cpuPercent = SessionJSONNumber(process.cpuPercent)
    }
}

private struct SessionJSONEvent: Encodable {
    let timestamp: Date
    let kind: String
    let detail: String?

    init(event: ThermalSessionEvent) {
        timestamp = event.date; kind = event.kind; detail = event.detail
    }
}
