import SwiftUI
import ThermikCore

struct SessionComparisonView: View {
    @Environment(ThermalSessionStore.self) private var sessions
    @Environment(SettingsStore.self) private var settings
    let summaries: [ThermalSessionSummary]
    @State private var firstID: UUID?
    @State private var secondID: UUID?
    @State private var thresholdC = 80.0
    @State private var loaded: SessionComparisonLoaded?
    @State private var isLoading = false
    @State private var errorMessage: String?

    private struct Request: Equatable {
        let first: UUID
        let second: UUID
    }

    var body: some View {
        PageCard(title: String(localized: "Curve Comparison"), symbol: "chart.line.uptrend.xyaxis") {
            Text(verbatim: SessionComparisonPresentation.caveat).font(ThermikFont.caption).foregroundStyle(.secondary)
            selectors
            threshold
            content
        }
        .task { reconcileSelection() }
        .onChange(of: summaries) { _, _ in reconcileSelection() }
        .onChange(of: firstID) { _, _ in reconcileSecond() }
        .task(id: request) { await reload(request) }
    }

    private var request: Request? {
        guard let firstID, let secondID, firstID != secondID else { return nil }
        return Request(first: firstID, second: secondID)
    }

    private var firstOptions: [ThermalSessionSummary] {
        SessionComparisonPresentation.firstOptions(summaries)
    }

    private var secondOptions: [ThermalSessionSummary] {
        guard let firstID else { return [] }
        return SessionComparisonPresentation.secondOptions(summaries, first: firstID)
    }

    @ViewBuilder private var selectors: some View {
        if firstOptions.isEmpty {
            Text("Complete two sessions on the same Mac and chip to compare them.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        } else {
            Picker("Session A", selection: $firstID) { options(firstOptions) }
            Picker("Session B", selection: $secondID) { options(secondOptions) }
        }
    }

    private func options(_ summaries: [ThermalSessionSummary]) -> some View {
        ForEach(summaries, id: \.metadata.id) { summary in
            Text(verbatim: sessionLabel(summary)).tag(Optional(summary.metadata.id))
        }
    }

    private func sessionLabel(_ summary: ThermalSessionSummary) -> String {
        let metadata = summary.metadata
        let preset = metadata.fanConfig.curveAC.presetID?.title ?? String(localized: "Custom")
        return "\(WindowFormat.dateTime(metadata.start)) · \(metadata.fanMode.title) · \(preset)"
    }

    private var threshold: some View {
        Stepper(value: $thresholdC, in: 40...110, step: 1) {
            LabeledContent(String(localized: "Temperature threshold"),
                           value: ThermikFormat.temp(thresholdC, unit: settings.effectiveUnit))
        }
        .disabled(firstOptions.isEmpty)
    }

    @ViewBuilder private var content: some View {
        if isLoading { ProgressView().controlSize(.small) }
        if let errorMessage { Text(verbatim: errorMessage).font(ThermikFont.caption).foregroundStyle(.secondary) }
        if let presentation { SessionComparisonResultView(model: presentation, unit: settings.effectiveUnit) }
        if loaded?.showsError(firstID: firstID, secondID: secondID, thresholdC: thresholdC) == true {
            Text("Could not compare these thermal sessions.")
        }
        if request == nil && !firstOptions.isEmpty { selectionPrompt }
    }

    private var selectionPrompt: some View {
        Text("Select two completed sessions from the same Mac and chip.")
            .font(ThermikFont.caption).foregroundStyle(.secondary)
    }

    private var presentation: SessionComparisonPresentation? {
        loaded?.presentation(firstID: firstID, secondID: secondID, thresholdC: thresholdC)
    }

    private func reconcileSelection() {
        if !firstOptions.contains(where: { $0.metadata.id == firstID }) { firstID = firstOptions.first?.metadata.id }
        reconcileSecond()
    }

    private func reconcileSecond() {
        guard !secondOptions.contains(where: { $0.metadata.id == secondID }) else { return }
        secondID = secondOptions.first?.metadata.id
    }

    private func reload(_ request: Request?) async {
        guard let request else { clearResult(); return }
        isLoading = true; errorMessage = nil
        do { try await load(request) }
        catch { guard !Task.isCancelled else { return }; showError() }
    }

    private func load(_ request: Request) async throws {
        async let first = sessions.detail(id: request.first), second = sessions.detail(id: request.second)
        let loaded = try await (first, second)
        guard !Task.isCancelled else { return }
        publish(loaded, request: request)
    }

    private func publish(_ result: (ThermalSession?, ThermalSession?), request: Request) {
        guard let first = result.0, let second = result.1 else { showError(); return }
        loaded = SessionComparisonLoaded(firstID: request.first, secondID: request.second, first: first, second: second)
        isLoading = false
    }

    private func clearResult() {
        loaded = nil
        isLoading = false; errorMessage = nil
    }

    private func showError() {
        loaded = nil; isLoading = false
        errorMessage = String(localized: "Could not compare these thermal sessions.")
    }
}

private struct SessionComparisonResultView: View {
    let model: SessionComparisonPresentation
    let unit: UnitTemperature

    var body: some View {
        VStack(alignment: .leading, spacing: ThermikMetrics.gutter) {
            table
            overlays
        }
    }

    private var table: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            header
            ForEach(model.rows(unit: unit)) { row in comparisonRow(row) }
        }
    }

    private var header: some View {
        GridRow {
            Text("Metric").foregroundStyle(.secondary)
            configurationColumn(0)
            configurationColumn(1)
        }
        .font(ThermikFont.caption)
    }

    private func configurationColumn(_ index: Int) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: index == 0 ? String(localized: "Session A") : String(localized: "Session B"))
            Text(verbatim: model.configurationLabels[index]).foregroundStyle(.secondary)
        }
    }

    private func comparisonRow(_ row: SessionComparisonRow) -> some View {
        GridRow {
            Text(verbatim: row.label).foregroundStyle(.secondary)
            Text(verbatim: row.first)
            Text(verbatim: row.second)
        }
        .font(ThermikFont.caption)
    }

    @ViewBuilder private var overlays: some View {
        if let chart = model.temperatureChart(unit: unit) { overlay(chart) }
        if let chart = model.fanChart() { overlay(chart) }
    }

    private func overlay(_ chart: SessionTimelineChart) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SessionTimelineChartView(chart: chart)
            ForEach(Array(chart.series.enumerated()), id: \.offset) { entry in
                Label(entry.element.name, systemImage: "circle.fill").foregroundStyle(color(entry.offset))
                    .font(ThermikFont.caption).labelStyle(.titleAndIcon)
            }
        }
    }

    private func color(_ index: Int) -> Color {
        [.accentColor, .orange, .pink, .purple, .cyan, .green][index % 6]
    }
}
