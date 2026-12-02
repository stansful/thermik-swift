import SwiftUI
import ThermikCore

struct SessionsPage: View {
    @Environment(ThermalSessionStore.self) private var sessions
    @Environment(SettingsStore.self) private var settings
    @State private var detailLoader = SessionDetailRequestCoordinator()
    @State private var selectedID: UUID?
    @State private var pageError: String?
    @State private var isDeleting = false
    @State private var deletionID: UUID?

    var body: some View {
        PageScroll {
            captureCard
            messages
            if SessionComparisonPresentation.firstOptions(sessions.summaries).count > 1 {
                SessionComparisonView(summaries: sessions.summaries)
            }
            sessionContent
            PageCard(title: String(localized: "Session Storage")) { SessionStorageControls() }
        }
        .task { await reload() }
        .task(id: selectedID) { await loadDetail() }
        .onChange(of: sessions.summaries) { _, _ in summariesChanged() }
        .onChange(of: sessions.writeRevision) { _, _ in refreshActiveDetail() }
        .confirmationDialog(Text("Delete this thermal session?"), isPresented: showsDeletion) {
            Button(role: .destructive) { Task { await deleteSelected() } } label: { Text("Delete Session") }
            Button(role: .cancel) {} label: { Text("Cancel") }
        } message: {
            Text("This permanently deletes the saved samples, events and process snapshots for this session.")
        }
    }

    private var showsDeletion: Binding<Bool> {
        Binding(get: { deletionID != nil }, set: { if !$0 { deletionID = nil } })
    }

    private var detail: ThermalSession? { detailLoader.detail }
    private var detailError: String? { detailLoader.detailError }
    private var isLoadingDetail: Bool { detailLoader.isLoadingDetail }

    private var captureCard: some View {
        PageCard(title: String(localized: "Thermal Sessions"), symbol: "chart.xyaxis.line") {
            HStack(spacing: 12) {
                captureButton
                Toggle(isOn: automaticBinding) { Text("Automatically capture thermal incidents") }
                Spacer()
                Text(verbatim: captureStatus).font(ThermikFont.caption).foregroundStyle(.secondary)
            }
            Text("Starting a session authorizes additional local metric and top-process sampling. Automatic capture is off by default.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        }
    }

    private var captureButton: some View {
        Button(action: toggleCapture) {
            Label(sessions.isCapturing ? "Stop Thermal Session" : "Start Thermal Session",
                  systemImage: sessions.isCapturing ? "stop.circle.fill" : "play.circle.fill")
        }
        .buttonStyle(.borderedProminent)
    }

    private var automaticBinding: Binding<Bool> {
        @Bindable var current = settings
        return $current.automaticThermalSessionsEnabled
    }

    private var captureStatus: String {
        sessions.isCapturing ? String(localized: "Recording") : String(localized: "Not recording")
    }

    @ViewBuilder private var messages: some View {
        if sessions.lastError != nil {
            StatusBanner(kind: .warning, symbol: "exclamationmark.triangle",
                         text: String(localized: "Thermal session recording is unavailable.")) {
                Button("Retry Session Writes") { sessions.retryWriting() }
            }
        }
        if let pageError {
            StatusBanner(kind: .warning, symbol: "exclamationmark.triangle", text: pageError)
        }
    }

    @ViewBuilder private var sessionContent: some View {
        switch SessionsPagePresentation.state(summaries: sessions.summaries, selectedID: selectedID) {
        case .empty: emptyState
        case .list: sessionList
        case .detail(let id): sessionList; detailContent(id: id)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No thermal sessions yet", systemImage: "chart.xyaxis.line")
        } description: {
            Text("Start a thermal session to save a local timeline. Nothing is recorded automatically unless you enable incident capture.")
        }
        .frame(maxWidth: .infinity, minHeight: 180)
    }

    private var sessionList: some View {
        let list = SessionListPresentation(summaries: sessions.summaries, unit: settings.effectiveUnit, now: Date())
        return PageCard(title: String(localized: "Saved Sessions")) {
            ForEach(list.rows) { row in
                SessionSummaryRow(row: row, selected: row.id == selectedID,
                                  select: { selectedID = row.id }, delete: { deletionID = row.id })
            }
        }
    }

    @ViewBuilder private func detailContent(id: UUID) -> some View {
        if isLoadingDetail { ProgressView().controlSize(.small) }
        if !isLoadingDetail { loadedDetail(id: id) }
    }

    @ViewBuilder private func loadedDetail(id: UUID) -> some View {
        if let detail, detail.metadata.id == id {
            SessionDetailView(session: detail, onDelete: { deletionID = id })
        } else {
            Text(verbatim: detailError ?? String(localized: "Session not found."))
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        }
    }

    private func toggleCapture() {
        if sessions.isCapturing { sessions.stop(); return }
        sessions.startManual()
    }

    private func reload() async {
        do { try await sessions.reloadSummaries(); pageError = nil }
        catch { pageError = String(localized: "Could not load thermal sessions. Try again.") }
    }

    private func loadDetail() async {
        await detailLoader.load(id: selectedID, using: { try await sessions.detail(id: $0) })
    }

    private func summariesChanged() {
        reconcileSelection()
        guard selectedID != nil, detail != nil else { return }
        Task { await loadDetail() }
    }

    private func reconcileSelection() {
        guard let selectedID, !sessions.summaries.contains(where: { $0.metadata.id == selectedID }) else { return }
        self.selectedID = nil
        detailLoader.clear()
    }

    private func refreshActiveDetail() {
        guard selectedID != nil, selectedID == sessions.activeSessionID else { return }
        Task { await loadDetail() }
    }

    private func deleteSelected() async {
        guard let deletionID, !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false; self.deletionID = nil }
        do { try await sessions.delete(id: deletionID); finishDeletion(deletionID) }
        catch { pageError = String(localized: "Could not delete the thermal session. Try again.") }
    }

    private func finishDeletion(_ id: UUID) {
        if selectedID == id { selectedID = nil; detailLoader.clear() }
        pageError = nil
    }
}

private struct SessionSummaryRow: View {
    let row: SessionSummaryPresentation
    let selected: Bool
    let select: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: select) { rowContent }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: delete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help(Text("Delete Session…"))
                .accessibilityLabel(Text("Delete Session…"))
                .disabled(row.state == .active)
        }
        .padding(8)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private var rowContent: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: WindowFormat.dateTime(row.date)).font(.system(size: 12, weight: .semibold))
                Text(verbatim: row.trigger.title).font(ThermikFont.caption).foregroundStyle(.secondary)
            }
            Spacer()
            LabeledContent(String(localized: "Duration"), value: row.durationText)
            LabeledContent(String(localized: "Peak"), value: row.peakText)
            Text(verbatim: row.state.title)
                .font(ThermikFont.caption)
                .foregroundStyle(row.isIncomplete ? Color.orange : .secondary)
        }
        .contentShape(Rectangle())
    }
}

struct SessionStorageControls: View {
    @Environment(ThermalSessionStore.self) private var sessions
    @State private var usage: Int?
    @State private var confirmsDeletion = false
    @State private var isDeleting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent(String(localized: "Disk usage"),
                           value: SessionStoragePresentation.usageLabel(bytes: usage))
            Text(verbatim: SessionStoragePresentation.policy).font(ThermikFont.caption).foregroundStyle(.secondary)
            Button(role: .destructive) { confirmsDeletion = true } label: { Text("Delete All Sessions…") }
                .disabled(isDeleting || sessions.summaries.isEmpty)
            if let errorMessage { Text(verbatim: errorMessage).font(ThermikFont.caption).foregroundStyle(.secondary) }
        }
        .task { await refreshUsage() }
        .onChange(of: sessions.writeRevision) { _, _ in Task { await refreshUsage() } }
        .onChange(of: sessions.summaries) { _, _ in Task { await refreshUsage() } }
        .confirmationDialog(Text("Delete all saved thermal sessions?"), isPresented: $confirmsDeletion) {
            Button(role: .destructive) { Task { await deleteAll() } } label: { Text("Delete All") }
            Button(role: .cancel) {} label: { Text("Cancel") }
        } message: {
            Text("Completed and interrupted sessions are permanently deleted. An active session is preserved.")
        }
    }

    private func refreshUsage() async {
        do { usage = try await sessions.usage(); errorMessage = nil }
        catch { errorMessage = String(localized: "Could not measure thermal session storage.") }
    }

    private func deleteAll() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        do { try await sessions.deleteAll(); await refreshUsage() }
        catch { errorMessage = String(localized: "Could not delete thermal sessions. Try again.") }
    }
}
