import Foundation
import ThermikCore

struct SessionComparisonRow: Identifiable, Equatable {
    let id: String
    let label: String
    let first: String
    let second: String
}

struct SessionComparisonLoaded {
    let firstID: UUID, secondID: UUID
    let first: ThermalSession, second: ThermalSession

    func presentation(firstID: UUID?, secondID: UUID?, thresholdC: Double) -> SessionComparisonPresentation? {
        guard self.firstID == firstID, self.secondID == secondID else { return nil }
        return try? SessionComparisonPresentation(first: first, second: second, thresholdC: thresholdC)
    }

    func showsError(firstID: UUID?, secondID: UUID?, thresholdC: Double) -> Bool {
        guard self.firstID == firstID, self.secondID == secondID else { return false }
        return presentation(firstID: firstID, secondID: secondID, thresholdC: thresholdC) == nil
    }
}

struct SessionComparisonPresentation {
    static var caveat: String {
        String(localized: "Indicative only: workloads and ambient conditions differ. No automatic tuning or causal conclusion is applied.")
    }

    let first: ThermalSession
    let second: ThermalSession
    let comparison: ThermalSessionComparison

    init(first: ThermalSession, second: ThermalSession, thresholdC: Double) throws {
        self.first = first; self.second = second
        comparison = try ThermalSessionComparison.compare(first, second, thresholdC: thresholdC)
    }

    static func firstOptions(_ summaries: [ThermalSessionSummary]) -> [ThermalSessionSummary] {
        summaries.filter { $0.metadata.state == .completed && !$0.metadata.isDamaged }
    }

    static func secondOptions(_ summaries: [ThermalSessionSummary], first: UUID) -> [ThermalSessionSummary] {
        guard let selected = firstOptions(summaries).first(where: { $0.metadata.id == first }) else { return [] }
        return firstOptions(summaries).filter { $0.metadata.id != first && matches($0, selected) }
    }

    var configurationLabels: [String] {
        [configurationLabel(first.metadata), configurationLabel(second.metadata)]
    }

    func rows(unit: UnitTemperature = .celsius) -> [SessionComparisonRow] {
        temperatureRows(unit: unit) + fanRows + usageRows + powerRows + pressureRows
    }

    func temperatureChart(unit: UnitTemperature = .celsius) -> SessionTimelineChart? {
        guard comparison.first.temperature != nil, comparison.second.temperature != nil else { return nil }
        return chart(metric: .temperature, ids: [.aggregate(.socHottest)], unit: unit)
    }

    func fanChart() -> SessionTimelineChart? {
        chart(metric: .fanRPM, ids: fanIDs, unit: .celsius)
    }

    private static func matches(_ candidate: ThermalSessionSummary, _ selected: ThermalSessionSummary) -> Bool {
        candidate.metadata.machine == selected.metadata.machine && candidate.metadata.chip == selected.metadata.chip
    }

    private func configurationLabel(_ metadata: ThermalSessionMetadata) -> String {
        let preset = metadata.fanConfig.curveAC.presetID?.title ?? String(localized: "Custom")
        return "\(metadata.fanMode.title) · \(preset)"
    }

    private func temperatureRows(unit: UnitTemperature) -> [SessionComparisonRow] {
        let format: (Double) -> String = { ThermikFormat.temp($0, unit: unit) }
        let threshold = format(comparison.thresholdC)
        return [row("temperature.peak", String(localized: "Peak temperature"),
            comparison.first.temperature?.peakC, comparison.second.temperature?.peakC, format),
            row("temperature.average", String(localized: "Average temperature"),
            comparison.first.temperature?.averageC, comparison.second.temperature?.averageC, format),
            row("temperature.above", String(localized: "Time above \(threshold)"),
            comparison.first.temperature?.timeAboveThreshold, comparison.second.temperature?.timeAboveThreshold,
            comparisonDuration)]
    }

    private var fanRows: [SessionComparisonRow] {
        [row("fan.average", String(localized: "Average fan RPM"),
             comparison.first.fan?.averageRPM, comparison.second.fan?.averageRPM, ThermikFormat.rpmWithUnit),
         row("fan.peak", String(localized: "Peak fan RPM"),
             comparison.first.fan?.peakRPM, comparison.second.fan?.peakRPM, ThermikFormat.rpmWithUnit),
         row("fan.maximum", String(localized: "Time at maximum RPM"),
             comparison.first.fan?.timeAtMaximum, comparison.second.fan?.timeAtMaximum, comparisonDuration)]
    }

    private var usageRows: [SessionComparisonRow] {
        [summaryRow("usage.cpu", String(localized: "CPU load (average / peak)"),
                    comparison.first.cpuUsage, comparison.second.cpuUsage, ThermikFormat.percentValue),
         summaryRow("usage.gpu", String(localized: "GPU load (average / peak)"),
                    comparison.first.gpuUsage, comparison.second.gpuUsage, ThermikFormat.percentValue)]
    }

    private var powerRows: [SessionComparisonRow] {
        PowerChannel.allCases.map { channel in
            summaryRow("power.\(channel.rawValue)", String(localized: "\(channel.comparisonTitle) (average / peak)"),
                       comparison.first.power[channel], comparison.second.power[channel], ThermikFormat.watts)
        }
    }

    private var pressureRows: [SessionComparisonRow] {
        ThermalPressure.allCases.map { pressure in
            row("pressure.\(pressure.rawValue)", String(localized: "\(pressure.title) duration"),
                duration(pressure, comparison.first.pressureDurations),
                duration(pressure, comparison.second.pressureDurations), comparisonDuration)
        }
    }

    private func duration(_ pressure: ThermalPressure, _ values: [ThermalPressure: TimeInterval]?) -> TimeInterval? {
        guard let values else { return nil }
        return values[pressure] ?? 0
    }

    private func row(_ id: String, _ label: String, _ first: Double?, _ second: Double?,
                     _ format: (Double) -> String) -> SessionComparisonRow {
        SessionComparisonRow(id: id, label: label, first: first.map(format) ?? Self.unavailable,
                             second: second.map(format) ?? Self.unavailable)
    }

    private func summaryRow(_ id: String, _ label: String, _ first: ThermalSessionComparison.ValueSummary?,
                            _ second: ThermalSessionComparison.ValueSummary?,
                            _ format: (Double) -> String) -> SessionComparisonRow {
        SessionComparisonRow(id: id, label: label, first: summaryText(first, format: format),
                             second: summaryText(second, format: format))
    }

    private func summaryText(_ summary: ThermalSessionComparison.ValueSummary?,
                             format: (Double) -> String) -> String {
        guard let summary else { return Self.unavailable }
        let average = summary.average.map(format) ?? Self.unavailable
        return "\(average) / \(format(summary.peak))"
    }

    private static var unavailable: String { String(localized: "Not available") }

    private var fanIDs: [SeriesID] {
        let ids = (first.samples + second.samples).flatMap { $0.values.keys }
        return Set(ids.filter(Self.isActualFan)).sorted { $0.exportKey < $1.exportKey }
    }

    private static func isActualFan(_ id: SeriesID) -> Bool {
        guard case .fanRPM = id else { return false }
        return true
    }

    private func chart(metric: SessionMetric, ids: [SeriesID], unit: UnitTemperature) -> SessionTimelineChart? {
        let series = ids.flatMap { overlaySeries($0, metric: metric, unit: unit) }.filter { !$0.points.isEmpty }
        guard !series.isEmpty else { return nil }
        let values = series.flatMap(\.points).map(\.value)
        return SessionTimelineChart(metric: metric, series: series, xDomain: 0...maximumDuration,
                                    yDomain: metric.domain(values), events: [])
    }

    private var maximumDuration: TimeInterval {
        let firstEnd = first.metadata.end ?? first.metadata.start, secondEnd = second.metadata.end ?? second.metadata.start
        return max(firstEnd.timeIntervalSince(first.metadata.start), secondEnd.timeIntervalSince(second.metadata.start))
    }

    private func overlaySeries(_ id: SeriesID, metric: SessionMetric, unit: UnitTemperature) -> [SessionTimelineSeries] {
        [overlaySeries(first, id: id, label: "A", metric: metric, unit: unit),
         overlaySeries(second, id: id, label: "B", metric: metric, unit: unit)]
    }

    private func overlaySeries(_ session: ThermalSession, id: SeriesID, label: String,
                               metric: SessionMetric, unit: UnitTemperature) -> SessionTimelineSeries {
        let clipped = Self.clip(session)
        let segments = SessionTimelineReadModel(session: clipped).lineSegments(for: id)
        let converted = segments.map { $0.map { SessionTimelinePoint(seconds: $0.seconds, value: metric.value($0.value, unit: unit)) } }
        let name = String(localized: "Session \(label)") + " · \(id.sessionTitle)"
        return SessionTimelineSeries(id: "\(label):\(id.exportKey)", seriesID: id, name: name, segments: converted)
    }

    private static func clip(_ session: ThermalSession) -> ThermalSession {
        let start = session.metadata.start, end = session.metadata.end ?? start
        let samples = session.samples.filter { $0.date >= start && $0.date <= end }
        return ThermalSession(metadata: session.metadata, samples: samples, events: [])
    }
}

private func comparisonDuration(_ seconds: TimeInterval) -> String {
    Duration.seconds(seconds.rounded()).formatted(
        .units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
}

private extension PowerChannel {
    var comparisonTitle: String {
        switch self {
        case .systemTotal: String(localized: "Whole Mac power")
        case .dcIn: String(localized: "Power input")
        case .battery: String(localized: "Battery power")
        case .soc: String(localized: "SoC power")
        case .cpu: String(localized: "CPU power")
        case .gpu: String(localized: "GPU power")
        }
    }
}
