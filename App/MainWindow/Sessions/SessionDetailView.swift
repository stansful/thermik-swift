import SwiftUI
import ThermikCore

struct SessionDetailView: View {
    let session: ThermalSession
    let onDelete: () -> Void
    @Environment(SettingsStore.self) private var settings
    @State private var exporter = SessionExportController()

    var body: some View {
        content(SessionDetailReadModel(session: session, unit: settings.effectiveUnit))
    }

    private func content(_ model: SessionDetailReadModel) -> some View {
        VStack(alignment: .leading, spacing: ThermikMetrics.gutter) {
            header(model)
            notices(model)
            metadata(model)
            timeline(model.timeline)
            events(model.events)
            processes(model.processSamples)
            Button(role: .destructive, action: onDelete) { Text("Delete Session…") }
                .disabled(model.metadata.state == .active)
        }
    }

    private func header(_ model: SessionDetailReadModel) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Session Detail").font(.system(size: 15, weight: .semibold))
                Text(verbatim: WindowFormat.dateTime(model.metadata.start))
                    .font(ThermikFont.caption).foregroundStyle(.secondary)
            }
            Spacer()
            exportMenu
        }
    }

    private var exportMenu: some View {
        Menu {
            Button("Export as CSV…") { export(.csv) }
            Button("Export as JSON…") { export(.json) }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .disabled(exporter.isExporting)
    }

    private func export(_ format: SessionExportFormat) {
        Task { @MainActor in await exporter.perform(session: session, format: format) }
    }

    @ViewBuilder private func notices(_ model: SessionDetailReadModel) -> some View {
        if let notice = model.incompleteNotice {
            StatusBanner(kind: .warning, symbol: "exclamationmark.triangle", text: notice)
        }
        if model.metadata.state == .active {
            StatusBanner(kind: .info, symbol: "record.circle", text: String(localized: "This session is still recording; the saved timeline may be incomplete."))
        }
    }

    private func metadata(_ model: SessionDetailReadModel) -> some View {
        PageCard(title: String(localized: "Session Details")) {
            DetailRow(label: String(localized: "Trigger"), value: model.metadata.trigger.title)
            DetailRow(label: String(localized: "State"), value: model.metadata.state.title)
            DetailRow(label: String(localized: "Duration"), value: model.summary.durationText)
            DetailRow(label: String(localized: "Peak temperature"), value: model.summary.peakText)
            DetailRow(label: String(localized: "Machine"), value: model.metadata.machine)
            DetailRow(label: String(localized: "Chip"), value: model.metadata.chip)
            DetailRow(label: String(localized: "Fan mode"), value: model.metadata.fanMode.title)
            DetailRow(label: String(localized: "Curve preset"), value: curveTitle(model))
        }
    }

    private func curveTitle(_ model: SessionDetailReadModel) -> String {
        model.metadata.fanConfig.curveAC.presetID?.title ?? String(localized: "Custom")
    }

    private func timeline(_ model: SessionTimelinePresentation) -> some View {
        PageCard(title: String(localized: "Aligned Timeline")) {
            Text("Time is relative to the session start. Gaps and unavailable metrics are left empty; interrupted data is not reconstructed.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
            ForEach(model.charts) { SessionTimelineChartView(chart: $0) }
        }
    }

    private func events(_ events: [ThermalSessionEvent]) -> some View {
        PageCard(title: String(localized: "Events")) { eventContent(events) }
    }

    @ViewBuilder private func eventContent(_ events: [ThermalSessionEvent]) -> some View {
        if events.isEmpty {
            Text("No events were recorded.").font(ThermikFont.caption).foregroundStyle(.secondary)
        } else {
            ForEach(Array(events.enumerated()), id: \.offset) { eventRow($0.element) }
        }
    }

    private func eventRow(_ event: ThermalSessionEvent) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: WindowFormat.dateTime(event.date)).font(ThermikFont.mono)
            Text(verbatim: event.kind)
            Spacer()
            Text(verbatim: event.detail ?? "—").foregroundStyle(.secondary)
        }
    }

    private func processes(_ snapshots: [SessionProcessSnapshot]) -> some View {
        PageCard(title: String(localized: "Top Processes")) {
            Text(verbatim: SessionDetailReadModel.processCorrelationDisclaimer)
                .font(ThermikFont.caption).foregroundStyle(.secondary)
            processContent(snapshots)
        }
    }

    @ViewBuilder private func processContent(_ snapshots: [SessionProcessSnapshot]) -> some View {
        if snapshots.isEmpty {
            Text("No process samples were recorded. Process pre-roll is unavailable.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        }
        ForEach(snapshots) { processSnapshot($0) }
    }

    private func processSnapshot(_ snapshot: SessionProcessSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: WindowFormat.dateTime(snapshot.date)).font(ThermikFont.caption).foregroundStyle(.secondary)
            ForEach(Array(snapshot.processes.enumerated()), id: \.offset) { processRow($0.element) }
        }
    }

    private func processRow(_ process: ProcessCPU) -> some View {
        HStack {
            Text(verbatim: process.name).lineLimit(1)
            Text(verbatim: "pid \(process.pid)").font(ThermikFont.mono).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: WindowFormat.percent(process.cpuPercent, decimals: 1)).font(ThermikFont.valueSmall)
        }
    }
}

struct SessionTimelineChartView: View {
    let chart: SessionTimelineChart

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: chart.title).font(.system(size: 12, weight: .semibold))
            content
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var content: some View {
        if chart.isEmpty {
            Text(verbatim: chart.emptyText).font(ThermikFont.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 70, alignment: .leading)
        } else {
            plot
        }
    }

    private var plot: some View {
        ChartFrame(x: chart.xDomain, y: chart.yDomain, xTicks: xTicks, yTicks: yTicks) { scale in
            marks(scale).chartPlot(scale)
        }
        .frame(height: 180)
        .transaction { $0.animation = nil }
        .accessibilityLabel(Text(verbatim: chart.title))
        .accessibilityValue(Text(verbatim: accessibilityValue))
    }

    private func marks(_ scale: ChartScale) -> some View {
        ZStack {
            areas
            lines
            pointMarks(scale)
            eventMarkers
        }
    }

    @ViewBuilder private var areas: some View {
        if let first = chart.series.first {
            ForEach(first.segments.indices, id: \.self) { index in
                path(first.segments[index], baseline: chart.yDomain.lowerBound)
                    .fill(Color.accentColor.opacity(0.16))
            }
        }
    }

    private var lines: some View {
        ForEach(chart.series) { series in
            ForEach(series.segments.indices, id: \.self) { index in
                path(series.segments[index])
                    .stroke(color(for: series), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private func pointMarks(_ scale: ChartScale) -> some View {
        ForEach(chart.series) { series in
            ForEach(series.singletonPoints.indices, id: \.self) { index in
                pointMark(series.singletonPoints[index], scale: scale, color: color(for: series))
            }
        }
    }

    private func pointMark(_ point: SessionTimelinePoint, scale: ChartScale, color: Color) -> some View {
        Circle().fill(color).frame(width: 6, height: 6)
            .position(x: scale.px(point.seconds) - scale.plot.minX, y: scale.py(point.value) - scale.plot.minY)
    }

    private var eventMarkers: some View {
        ForEach(chart.events) { marker in
            ChartPath(x: [marker.seconds, marker.seconds], y: [chart.yDomain.lowerBound, chart.yDomain.upperBound],
                      xDomain: chart.xDomain, yDomain: chart.yDomain)
                .stroke(Color.orange.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }

    private func path(_ points: [SessionTimelinePoint], baseline: Double? = nil) -> ChartPath {
        ChartPath(x: points.map(\.seconds), y: points.map(\.value), xDomain: chart.xDomain, yDomain: chart.yDomain,
                  interpolation: chart.metric == .pressure ? .stepEnd : .monotone, baseline: baseline)
    }

    private func color(for series: SessionTimelineSeries) -> Color {
        let colors: [Color] = [.accentColor, .orange, .pink, .purple, .cyan, .green]
        let index = chart.series.firstIndex(where: { $0.id == series.id }) ?? 0
        return colors[index % colors.count]
    }

    private var xTicks: [ChartTick] {
        ChartTick.automatic(chart.xDomain, count: 5, label: Self.timeLabel)
    }

    private var yTicks: [ChartTick] {
        ChartTick.automatic(chart.yDomain, count: 4, label: axisLabel)
    }

    private static func timeLabel(_ seconds: Double) -> String {
        let value = WindowFormat.duration(abs(seconds), maxUnits: 1)
        if seconds < 0 { return "−\(value)" }
        if seconds > 0 { return "+\(value)" }
        return String(localized: "0 s")
    }

    private func axisLabel(_ value: Double) -> String {
        switch chart.metric {
        case .temperature: WindowFormat.number(value) + "°"
        case .fanRPM: ThermikFormat.rpm(value)
        case .load: WindowFormat.percent(value)
        case .pressure: WindowFormat.number(value)
        }
    }

    private var accessibilityValue: String {
        String(localized: "\(chart.series.count) series, \(chart.events.count) event markers")
    }
}
