import Foundation
import Observation
import ThermikCore

struct SessionSummaryPresentation: Identifiable, Equatable {
    let summary: ThermalSessionSummary
    let unit: UnitTemperature
    let now: Date

    init(summary: ThermalSessionSummary, unit: UnitTemperature = .celsius, now: Date = Date()) {
        self.summary = summary; self.unit = unit; self.now = now
    }

    var id: UUID { summary.metadata.id }
    var date: Date { summary.metadata.start }
    var trigger: ThermalSessionTrigger { summary.metadata.trigger }
    var state: ThermalSessionState { summary.metadata.state }
    var isIncomplete: Bool { summary.metadata.isDamaged || state == .interrupted }
    var duration: TimeInterval { max(0, (summary.metadata.end ?? now).timeIntervalSince(summary.metadata.start)) }
    var durationText: String { Duration.seconds(duration).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)) }
    var peakText: String { peakText { ThermikFormat.temp($0, unit: unit) } }
    func peakText(format: (Double) -> String) -> String { summary.peakTemperature.map(format) ?? String(localized: "Not available") }
}

enum SessionsPageState: Equatable {
    case empty, list, detail(UUID)
}

enum SessionsPagePresentation {
    static func state(summaries: [ThermalSessionSummary], selectedID: UUID?) -> SessionsPageState {
        guard !summaries.isEmpty else { return .empty }
        guard let selectedID, summaries.contains(where: { $0.metadata.id == selectedID }) else { return .list }
        return .detail(selectedID)
    }
}

struct SessionListPresentation {
    let rows: [SessionSummaryPresentation]
    var isEmpty: Bool { rows.isEmpty }
    var emptyTitle: String { String(localized: "No thermal sessions yet") }

    init(summaries: [ThermalSessionSummary], unit: UnitTemperature = .celsius, now: Date) {
        rows = summaries.sorted(by: Self.newestFirst).map { SessionSummaryPresentation(summary: $0, unit: unit, now: now) }
    }

    private static func newestFirst(_ lhs: ThermalSessionSummary, _ rhs: ThermalSessionSummary) -> Bool {
        lhs.metadata.start == rhs.metadata.start ? lhs.metadata.id.uuidString > rhs.metadata.id.uuidString : lhs.metadata.start > rhs.metadata.start
    }
}

enum SessionMetric: String, CaseIterable, Equatable, Sendable {
    case temperature, fanRPM, load, pressure

    var title: String {
        switch self {
        case .temperature: String(localized: "Temperature")
        case .fanRPM: String(localized: "Fan RPM")
        case .load: String(localized: "CPU and GPU load")
        case .pressure: String(localized: "Thermal pressure")
        }
    }

    var emptyText: String {
        switch self {
        case .temperature: String(localized: "No recorded temperature data")
        case .fanRPM: String(localized: "No recorded fan data")
        case .load: String(localized: "No recorded CPU or GPU load data")
        case .pressure: String(localized: "No recorded thermal pressure data")
        }
    }

    func includes(_ series: SeriesID) -> Bool {
        switch (self, series) {
        case (.temperature, .sensor), (.temperature, .aggregate), (.fanRPM, .fanRPM), (.fanRPM, .fanTarget): true
        case (.load, .cpuUsage), (.load, .gpuUsage), (.pressure, .pressure): true
        default: false
        }
    }

    func value(_ value: Double, unit: UnitTemperature) -> Double {
        self == .temperature ? ThermikFormat.convert(value, to: unit) : value
    }

    func domain(_ values: [Double]) -> ClosedRange<Double> {
        switch self {
        case .temperature: temperatureDomain(values)
        case .fanRPM: 0...max(1_000, ceil((values.max() ?? 0) / 1_000) * 1_000)
        case .load: 0...100
        case .pressure: 0...4
        }
    }

    private func temperatureDomain(_ values: [Double]) -> ClosedRange<Double> {
        guard let minimum = values.min(), let maximum = values.max() else { return 20...110 }
        let lower = floor((minimum - 5) / 10) * 10
        let upper = ceil((maximum + 5) / 10) * 10
        return lower...max(upper, lower + 10)
    }
}

struct SessionTimelinePoint: Equatable, Sendable {
    let seconds: Double
    let value: Double
}

struct SessionTimelineEventMarker: Equatable, Sendable {
    let seconds: Double
    let event: ThermalSessionEvent
}

struct SessionTimelineReadModel: Sendable {
    let session: ThermalSession
    let xDomain: ClosedRange<Double>
    let eventMarkers: [SessionTimelineEventMarker]

    init(session: ThermalSession) {
        self.session = session
        xDomain = Self.domain(session)
        eventMarkers = session.events.map { SessionTimelineEventMarker(seconds: Self.seconds($0.date, session: session), event: $0) }
    }

    func lineSegments(for series: SeriesID) -> [[SessionTimelinePoint]] {
        var builder = SessionTimelineSegmentBuilder(series: series, start: session.metadata.start, maximumGap: Self.gapLimit(session.samples))
        for sample in session.samples.sorted(by: { $0.date < $1.date }) { builder.record(sample) }
        return builder.finish()
    }

    func areaSegments(for series: SeriesID) -> [[SessionTimelinePoint]] { lineSegments(for: series) }

    private static func domain(_ session: ThermalSession) -> ClosedRange<Double> {
        let values = allSeconds(session)
        let lower = values.min() ?? 0, upper = values.max() ?? 0
        return lower...max(upper, lower + 1)
    }

    private static func allSeconds(_ session: ThermalSession) -> [Double] {
        let end = [session.metadata.end].compactMap { $0 }.map { seconds($0, session: session) }
        return [0] + end + session.samples.map { seconds($0.date, session: session) } + session.events.map { seconds($0.date, session: session) }
    }

    private static func seconds(_ date: Date, session: ThermalSession) -> Double { date.timeIntervalSince(session.metadata.start) }

    private static func gapLimit(_ samples: [ThermalSessionSample]) -> TimeInterval {
        let dates = samples.map(\.date).sorted()
        let gaps = zip(dates, dates.dropFirst()).map { $1.timeIntervalSince($0) }.filter { $0 > 0 }.sorted()
        guard !gaps.isEmpty else { return 30 }
        return min(180, max(30, gaps[(gaps.count - 1) / 2] * 3))
    }
}

private struct SessionTimelineSegmentBuilder {
    let series: SeriesID
    let start: Date
    let maximumGap: TimeInterval
    var segments: [[SessionTimelinePoint]] = []
    var current: [SessionTimelinePoint] = []
    var previousDate: Date?

    mutating func record(_ sample: ThermalSessionSample) {
        guard let value = sample.values[series], value.isFinite else { endSegment(); previousDate = sample.date; return }
        if crossesGap(sample.date) { endSegment() }
        current.append(SessionTimelinePoint(seconds: sample.date.timeIntervalSince(start), value: value))
        previousDate = sample.date
    }

    mutating func finish() -> [[SessionTimelinePoint]] {
        endSegment()
        return segments
    }

    private func crossesGap(_ date: Date) -> Bool {
        previousDate.map { date.timeIntervalSince($0) > maximumGap } ?? false
    }

    private mutating func endSegment() {
        guard !current.isEmpty else { return }
        segments.append(current)
        current.removeAll()
    }
}

struct SessionTimelineSeries: Identifiable, Equatable, Sendable {
    let id: String
    let seriesID: SeriesID
    let name: String
    let segments: [[SessionTimelinePoint]]
    var points: [SessionTimelinePoint] { segments.flatMap { $0 } }
    var singletonPoints: [SessionTimelinePoint] { segments.filter { $0.count == 1 }.flatMap { $0 } }
}

struct SessionEventMarker: Identifiable, Equatable, Sendable {
    let id: Int
    let event: ThermalSessionEvent
    let seconds: Double
    let fraction: Double
}

struct SessionTimelineChart: Identifiable, Equatable, Sendable {
    let metric: SessionMetric
    let series: [SessionTimelineSeries]
    let xDomain: ClosedRange<Double>
    let yDomain: ClosedRange<Double>
    let events: [SessionEventMarker]

    var id: SessionMetric { metric }
    var title: String { metric.title }
    var emptyText: String { metric.emptyText }
    var isEmpty: Bool { series.allSatisfy { $0.points.isEmpty } }
}

struct SessionTimelinePresentation: Equatable, Sendable {
    let xDomain: ClosedRange<Double>
    let charts: [SessionTimelineChart]
    let events: [SessionEventMarker]

    init(session: ThermalSession, unit: UnitTemperature = .celsius) {
        let model = SessionTimelineReadModel(session: session)
        let markers = Self.makeEvents(model)
        xDomain = model.xDomain
        events = markers
        charts = SessionMetric.allCases.map { Self.chart($0, model: model, unit: unit, events: markers) }
    }

    private static func makeEvents(_ model: SessionTimelineReadModel) -> [SessionEventMarker] {
        model.eventMarkers.enumerated().map { SessionEventMarker(id: $0.offset, event: $0.element.event,
            seconds: $0.element.seconds, fraction: fraction($0.element.seconds, domain: model.xDomain)) }
    }

    private static func fraction(_ seconds: Double, domain: ClosedRange<Double>) -> Double {
        let value = (seconds - domain.lowerBound) / max(domain.upperBound - domain.lowerBound, .ulpOfOne)
        return min(max(value, 0), 1)
    }

    private static func chart(_ metric: SessionMetric, model: SessionTimelineReadModel,
                              unit: UnitTemperature, events: [SessionEventMarker]) -> SessionTimelineChart {
        let ids = seriesIDs(metric, samples: model.session.samples)
        let series = ids.map { makeSeries($0, metric: metric, model: model, unit: unit) }.filter { !$0.points.isEmpty }
        let values = series.flatMap(\.points).map(\.value)
        return SessionTimelineChart(metric: metric, series: series, xDomain: model.xDomain, yDomain: metric.domain(values), events: events)
    }

    private static func seriesIDs(_ metric: SessionMetric, samples: [ThermalSessionSample]) -> [SeriesID] {
        Set(samples.flatMap { $0.values.keys }).filter { metric.includes($0) }.sorted { $0.exportKey < $1.exportKey }
    }

    private static func makeSeries(_ id: SeriesID, metric: SessionMetric, model: SessionTimelineReadModel,
                                   unit: UnitTemperature) -> SessionTimelineSeries {
        let segments = model.lineSegments(for: id).map { segment in
            segment.map { SessionTimelinePoint(seconds: $0.seconds, value: metric.value($0.value, unit: unit)) }
        }
        return SessionTimelineSeries(id: id.exportKey, seriesID: id, name: id.sessionTitle, segments: segments)
    }
}

struct SessionProcessSnapshot: Identifiable, Equatable, Sendable {
    let id: Int
    let date: Date
    let processes: [ProcessCPU]
}

struct SessionDetailReadModel {
    let metadata: ThermalSessionMetadata
    let summary: SessionSummaryPresentation
    let timeline: SessionTimelinePresentation
    let processSamples: [SessionProcessSnapshot]
    let events: [ThermalSessionEvent]

    var isIncomplete: Bool { metadata.isDamaged || metadata.state == .interrupted }
    var incompleteNotice: String? {
        switch (metadata.isDamaged, metadata.state) {
        case (true, _): String(localized: "Damaged session: some recorded data is incomplete.")
        case (false, .interrupted): String(localized: "Interrupted session: the timeline is incomplete.")
        default: nil
        }
    }
    static var processCorrelationDisclaimer: String { String(localized: "Process activity is correlated with this timeline; it does not prove that a process caused thermal pressure.") }

    init(session: ThermalSession, unit: UnitTemperature = .celsius, now: Date = Date()) {
        metadata = session.metadata
        summary = SessionSummaryPresentation(summary: Self.summary(session), unit: unit, now: now)
        timeline = SessionTimelinePresentation(session: session, unit: unit)
        processSamples = Self.processes(session.samples)
        events = session.events
    }

    private static func summary(_ session: ThermalSession) -> ThermalSessionSummary {
        ThermalSessionSummary(metadata: session.metadata, sampleCount: session.samples.count, eventCount: session.events.count,
                              peakTemperature: peakTemperature(session.samples))
    }

    private static func peakTemperature(_ samples: [ThermalSessionSample]) -> Double? {
        samples.flatMap { $0.values.filter { SessionMetric.temperature.includes($0.key) }.values }.max()
    }

    private static func processes(_ samples: [ThermalSessionSample]) -> [SessionProcessSnapshot] {
        samples.enumerated().compactMap { offset, sample in
            guard !sample.processes.isEmpty else { return nil }
            return SessionProcessSnapshot(id: offset, date: sample.date, processes: Array(sample.processes.prefix(5)))
        }
    }
}

@MainActor @Observable final class SessionDetailRequestCoordinator {
    private(set) var detail: ThermalSession?
    private(set) var detailError: String?
    private(set) var isLoadingDetail = false
    private var latestToken: UInt64 = 0

    func load(id: UUID?, using load: (UUID) async throws -> ThermalSession?) async {
        guard let id else { clear(); return }
        latestToken += 1
        let token = latestToken
        isLoadingDetail = true
        detailError = nil
        do { publish(try await load(id), token: token) }
        catch { fail(token) }
    }

    func clear() {
        latestToken += 1
        detail = nil
        detailError = nil
        isLoadingDetail = false
    }

    private func publish(_ loaded: ThermalSession?, token: UInt64) {
        guard token == latestToken else { return }
        detail = loaded
        detailError = nil
        isLoadingDetail = false
    }

    private func fail(_ token: UInt64) {
        guard token == latestToken else { return }
        detail = nil
        detailError = String(localized: "Could not load this thermal session.")
        isLoadingDetail = false
    }
}

struct SessionStoragePresentation {
    static let maximumBytes = 20_000_000
    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    static var policy: String { String(localized: "Sessions are kept for at most 30 days and 20 MB. Oldest completed sessions are deleted first; active sessions are preserved.") }

    static func usageLabel(bytes: Int?) -> String {
        guard let bytes else { return String(localized: "Calculating…") }
        let actual = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
        return String(localized: "\(actual) of 20 MB")
    }
}
