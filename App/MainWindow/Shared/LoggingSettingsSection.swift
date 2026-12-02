// LoggingSettingsSection.swift — Thermik (MIT). Temperature history, diagnostic event history and CSV options,
// shared by the Logs page and Settings › Logging. Each persistent store has independent consent and deletion controls;
// CSVLoggingService observes `settings.log`.
import AppKit
import SwiftUI
import ThermikCore

/// Form rows (place inside a `Form`).
struct LoggingSettingsSection: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(HistoryStore.self) private var history
    @State private var usage: Int?
    @State private var isDeleting = false
    @State private var confirmsDeletion = false
    @State private var deletionResult: String?

    static let intervals: [Double] = [0, 1, 2, 5, 10, 30, 60, 300]
    static let rotations: [LogRotation] = [.daily, .weekly, .sizeMB(10), .sizeMB(50), .sizeMB(100), .never]
    static let retentions: [Int] = [0, 7, 30, 90, 365]

    var body: some View {
        temperatureHistorySection
        thermalSessionSection
        DiagnosticHistorySettingsSection()
        csvLogSection
        columnsSection
    }

    @ViewBuilder private var temperatureHistorySection: some View {
        @Bindable var s = settings
        Section {
            Toggle(isOn: $s.temperatureHistoryEnabled) { Text("Save temperature history on disk") }
            LabeledContent { Text(verbatim: usageLabel) } label: { Text("Disk usage") }
            Button(role: .destructive) { confirmsDeletion = true } label: { Text("Delete Saved Temperature History…") }
                .disabled(isDeleting)
            if let deletionResult {
                Text(verbatim: deletionResult).font(ThermikFont.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Temperature History")
        } footer: {
            Text("One-minute minimum, average and maximum per temperature series are kept for at most 30 days and 100 MB. Turning this off stops new writes but keeps saved data. Resetting settings does not delete it.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        }
        .task { await refreshUsage() }
        .onChange(of: history.persistentRequestRevision) { _, _ in Task { await refreshUsage() } }
        .confirmationDialog(Text("Delete saved temperature history?"), isPresented: $confirmsDeletion) {
            Button(role: .destructive) { Task { await deleteSavedHistory() } } label: { Text("Delete") }
            Button(role: .cancel) {} label: { Text("Cancel") }
        } message: {
            Text("This permanently deletes the saved temperature history on this Mac. Live monitoring and CSV logs are not affected.")
        }
    }

    private var thermalSessionSection: some View {
        Section { SessionStorageControls() } header: { Text("Thermal Sessions") }
    }

    @ViewBuilder private var csvLogSection: some View {
        @Bindable var s = settings
        Section {
            Toggle(isOn: $s.log.enabled) { Text("Write a CSV log") }
            LabeledContent {
                HStack(spacing: 6) {
                    Text(verbatim: (settings.log.folderPath as NSString).abbreviatingWithTildeInPath)
                        .font(ThermikFont.mono).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Button { chooseFolder() } label: { Text("Choose…") }
                    Button { reveal() } label: { Text("Reveal in Finder") }
                }
            } label: { Text("Folder") }
            // Each list also offers the stored value when it is not a preset (e.g. edited by `defaults write`).
            Picker(selection: $s.log.intervalSeconds) {
                ForEach(Self.withCurrent(Self.intervals, settings.log.intervalSeconds).sorted(), id: \.self) { v in
                    if v == 0 { Text("Every update").tag(v) } else { Text(verbatim: WindowFormat.duration(v)).tag(v) }
                }
            } label: { Text("Write a row every") }
            Picker(selection: $s.log.rotation) {
                ForEach(Self.withCurrent(Self.rotations, settings.log.rotation), id: \.self) { Text(verbatim: $0.title).tag($0) }
            } label: { Text("Start a new file") }
            Picker(selection: Binding(get: { settings.log.retentionDays ?? 0 },
                                      set: { settings.log.retentionDays = $0 == 0 ? nil : $0 })) {
                ForEach(Self.withCurrent(Self.retentions, settings.log.retentionDays ?? 0).sorted(), id: \.self) { d in
                    if d == 0 { Text("Keep all files").tag(d) } else { Text("Delete after \(d) days").tag(d) }
                }
            } label: { Text("Old files") }
        } header: {
            Text("CSV log")
        } footer: {
            Text("Temperatures are always written in °C with a “.” decimal separator. Thermik never deletes log files unless you choose a limit above, and then only its own Thermik-*.csv files in this folder.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var columnsSection: some View {
        Section {
            ForEach(LogColumnGroup.allCases, id: \.self) { g in
                Toggle(isOn: Binding(get: { settings.log.include.contains(g) },
                                     set: { on in if on { settings.log.include.insert(g) } else { settings.log.include.remove(g) } })) {
                    Text(verbatim: g.title)
                }
            }
        } header: {
            Text("Columns")
        } footer: {
            if settings.log.include.contains(.sensors) {
                Text("Individual sensors: every visible sensor gets its own column.")
                    .font(ThermikFont.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var usageLabel: String {
        let actual = usage.map(Self.bytes) ?? String(localized: "Calculating…")
        return String(localized: "\(actual) of 100 MB")
    }

    private static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    private func refreshUsage() async {
        usage = await history.persistentUsage()
    }

    private func deleteSavedHistory() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        let result = await history.deleteSavedTemperatureHistory()
        usage = result?.remainingBytes
        deletionResult = deletionMessage(result)
    }

    private func deletionMessage(_ result: TemperatureHistoryDeletionResult?) -> String {
        guard let result, result.errorMessage == nil else { return String(localized: "Could not delete saved temperature history. Try again.") }
        return String(localized: "Deleted saved temperature history. Freed \(Self.bytes(result.bytesRemoved)).")
    }

    private static func withCurrent<T: Equatable>(_ options: [T], _ current: T) -> [T] {
        options.contains(current) ? options : options + [current]
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: settings.log.folderPath)
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.log.folderPath = url.path
    }

    /// Opens the folder in Finder; if it does not exist yet (created when logging starts), shows its parent.
    private func reveal() {
        var url = URL(fileURLWithPath: settings.log.folderPath)
        var isDir: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        NSWorkspace.shared.open(url)
    }
}


private struct DiagnosticHistorySettingsSection: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(DiagnosticEventService.self) private var diagnosticEvents
    @State private var usage: Int?
    @State private var isDeleting = false
    @State private var confirmsDeletion = false
    @State private var deletionResult: String?

    var body: some View {
        @Bindable var s = settings
        Section {
            Toggle(isOn: $s.diagnosticHistoryEnabled) { Text("Record diagnostic event history") }
            LabeledContent { Text(verbatim: usageLabel) } label: { Text("Disk usage") }
            Button(role: .destructive) { confirmsDeletion = true } label: { Text("Delete Saved Event History…") }
                .disabled(isDeleting)
            if diagnosticEvents.writeSuspended {
                Text("Writing is paused after a disk error. Retry or relaunch Thermik.")
                    .font(ThermikFont.caption).foregroundStyle(.secondary)
                Button("Retry Diagnostic History Writes") { diagnosticEvents.retryAfterWriteFailure() }
                    .disabled(!settings.diagnosticHistoryEnabled)
            }
            if let deletionResult {
                Text(verbatim: deletionResult).font(ThermikFont.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Diagnostic Event History")
        } footer: {
            Text("Structured event codes are kept for at most 72 hours and 5 MB. Turning this off stops new writes but keeps saved data. Error text, paths, process names, serials, host names and user names are not recorded. Resetting settings does not delete saved events.")
                .font(ThermikFont.caption).foregroundStyle(.secondary)
        }
        .task { await refreshUsage() }
        .onChange(of: diagnosticEvents.writeRevision) { _, _ in Task { await refreshUsage() } }
        .confirmationDialog(Text("Delete saved diagnostic event history?"), isPresented: $confirmsDeletion) {
            Button(role: .destructive) { Task { await deleteSavedEvents() } } label: { Text("Delete") }
            Button(role: .cancel) {} label: { Text("Cancel") }
        } message: {
            Text("This permanently deletes saved diagnostic events on this Mac. In-memory events and CSV logs are not affected.")
        }
    }

    private var usageLabel: String {
        let actual = usage.map(Self.bytes) ?? String(localized: "Calculating…")
        return String(localized: "\(actual) of 5 MB")
    }

    private static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    private func refreshUsage() async {
        usage = await diagnosticEvents.usage()
    }

    private func deleteSavedEvents() async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        let result = await diagnosticEvents.deleteSavedEvents()
        usage = result?.remainingBytes
        deletionResult = deletionMessage(result)
    }

    private func deletionMessage(_ result: DiagnosticEventDeletionResult?) -> String {
        guard let result, result.errorMessage == nil else { return String(localized: "Could not delete saved diagnostic event history. Try again.") }
        return String(localized: "Deleted saved diagnostic event history. Freed \(Self.bytes(result.bytesRemoved)).")
    }
}
