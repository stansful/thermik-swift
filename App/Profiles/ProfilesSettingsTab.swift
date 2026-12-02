import SwiftUI
import ThermikCore

struct ProfileActivityPresentation: Equatable {
    let isPerforming: Bool
    var actionsDisabled: Bool { isPerforming }
    var showsProgress: Bool { isPerforming }
}

enum ProfileNameEditor: Equatable, Identifiable {
    case create
    case rename(UUID)

    var id: String {
        switch self {
        case .create: "create"
        case .rename(let id): "rename-\(id.uuidString)"
        }
    }

    var title: String {
        switch self {
        case .create: String(localized: "Create Profile")
        case .rename: String(localized: "Rename Profile")
        }
    }

    var submitTitle: String {
        switch self {
        case .create: String(localized: "Create")
        case .rename: String(localized: "Rename")
        }
    }
}

struct ProfileConfirmation: Equatable, Identifiable {
    enum Kind: String { case apply, delete }
    enum DefaultAction { case cancel }

    let kind: Kind
    let profile: ThermikProfile
    var id: String { "\(kind.rawValue)-\(profile.id.uuidString)" }
    var defaultAction: DefaultAction { .cancel }

    var title: String {
        switch kind {
        case .apply: String(localized: "Apply “\(profile.name)”?")
        case .delete: String(localized: "Delete “\(profile.name)”?")
        }
    }

    var message: String {
        switch kind {
        case .apply: String(localized: "Fan mode: \(profile.fans.mode.title). Menu bar and alert settings will also be applied.")
        case .delete: String(localized: "The saved profile is deleted. Current fan, menu bar and alert settings are unchanged.")
        }
    }

    var submitTitle: String {
        switch kind {
        case .apply: String(localized: "Apply Profile")
        case .delete: String(localized: "Delete Profile")
        }
    }
}

@MainActor @Observable final class ProfilesSettingsPresentation {
    nonisolated static let tabSymbol = "rectangle.stack"
    @ObservationIgnored private let store: ProfileStore
    private(set) var isPerforming = false
    private(set) var errorMessage: String?
    var editor: ProfileNameEditor?
    var confirmation: ProfileConfirmation?
    var nameDraft = ""
    var profiles: [ThermikProfile] { store.profiles }
    var activity: ProfileActivityPresentation { ProfileActivityPresentation(isPerforming: isPerforming) }

    init(store: ProfileStore) { self.store = store }

    func beginCreate() {
        guard !isPerforming else { return }
        editor = .create; nameDraft = ""; errorMessage = nil
    }

    func beginRename(id: UUID) {
        guard !isPerforming, let profile = store.profile(id: id) else { return }
        editor = .rename(id); nameDraft = profile.name; errorMessage = nil
    }

    func cancelEditing() {
        editor = nil; nameDraft = ""; errorMessage = nil
    }

    func submitName() async {
        guard let editor, !isPerforming else { return }
        let succeeded = await perform { try self.performNameEdit(editor) }
        guard succeeded else { return }
        self.editor = nil; nameDraft = ""
    }

    func update(id: UUID) async {
        _ = await perform { _ = try self.store.updateFromCurrent(id: id) }
    }

    func requestApply(id: UUID) {
        guard !isPerforming, let profile = store.profile(id: id) else { return }
        confirmation = ProfileConfirmation(kind: .apply, profile: profile)
    }

    func requestDelete(id: UUID) {
        guard !isPerforming, let profile = store.profile(id: id) else { return }
        confirmation = ProfileConfirmation(kind: .delete, profile: profile)
    }

    func cancelConfirmation() { confirmation = nil }

    func confirm() async {
        guard let confirmation, !isPerforming else { return }
        self.confirmation = nil
        switch confirmation.kind {
        case .apply: await apply(id: confirmation.profile.id)
        case .delete: await delete(id: confirmation.profile.id)
        }
    }

    private func apply(id: UUID) async {
        _ = await perform { try self.store.apply(id: id) }
    }

    private func delete(id: UUID) async {
        _ = await perform { try self.store.delete(id: id) }
    }

    private func performNameEdit(_ editor: ProfileNameEditor) throws {
        switch editor {
        case .create: _ = try store.createFromCurrent(name: nameDraft)
        case .rename(let id): _ = try store.rename(id: id, to: nameDraft)
        }
    }

    private func perform(_ operation: () throws -> Void) async -> Bool {
        guard !isPerforming else { return false }
        isPerforming = true; errorMessage = nil
        await Task.yield()
        let succeeded = run(operation)
        isPerforming = false
        return succeeded
    }

    private func run(_ operation: () throws -> Void) -> Bool {
        do { try operation(); return true }
        catch let error as ProfileError { errorMessage = error.settingsMessage; return false }
        catch { errorMessage = error.localizedDescription; return false }
    }
}

struct ProfilesSettingsTab: View {
    @Environment(ProfileStore.self) private var store
    @State private var model: ProfilesSettingsPresentation?

    var body: some View {
        Group { content }.task { prepareModel() }
    }

    @ViewBuilder private var content: some View {
        if let model { ProfilesSettingsContent(model: model) }
        else { ProgressView() }
    }

    private func prepareModel() {
        guard model == nil else { return }
        model = ProfilesSettingsPresentation(store: store)
    }
}

private struct ProfilesSettingsContent: View {
    @Bindable var model: ProfilesSettingsPresentation

    var body: some View {
        Form { sections }
            .formStyle(.grouped)
            .sheet(item: $model.editor) { editor in ProfileNameEditorSheet(model: model, editor: editor) }
            .confirmationDialog(model.confirmation?.title ?? "", isPresented: confirmationPresented) {
                if let confirmation = model.confirmation { confirmationButtons(for: confirmation) }
            } message: { Text(model.confirmation?.message ?? "") }
    }

    private var confirmationPresented: Binding<Bool> {
        Binding(get: { model.confirmation != nil }, set: { if !$0 { model.cancelConfirmation() } })
    }

    @ViewBuilder private var sections: some View {
        if let message = model.errorMessage { Section { Text(verbatim: message).foregroundStyle(.red) } }
        Section { profileRows } header: { Text("Saved Profiles") } footer: { Text("Profiles contain fan, menu bar and alert settings. They never change logging or history switches.") }
        Section { createControls }
    }

    @ViewBuilder private var profileRows: some View {
        if model.profiles.isEmpty { Text("No profiles yet.").foregroundStyle(.secondary) }
        ForEach(model.profiles) { ProfileRow(model: model, profile: $0) }
    }

    private var createControls: some View {
        HStack {
            Button("Create from Current…") { model.beginCreate() }.disabled(model.activity.actionsDisabled)
            Spacer()
            if model.activity.showsProgress { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder private func confirmationButtons(for confirmation: ProfileConfirmation) -> some View {
        Button(role: confirmation.kind == .delete ? .destructive : nil) { Task { await model.confirm() } } label: { Text(confirmation.submitTitle) }
        Button(role: .cancel) { model.cancelConfirmation() } label: { Text("Cancel") }.keyboardShortcut(.defaultAction)
    }
}

private struct ProfileRow: View {
    let model: ProfilesSettingsPresentation
    let profile: ThermikProfile

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) { Text(profile.name); Text(profile.settingsSummary).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            Button("Apply…") { model.requestApply(id: profile.id) }
            Menu("Edit") { editActions }
        }
        .disabled(model.activity.actionsDisabled)
    }

    @ViewBuilder private var editActions: some View {
        Button("Rename…") { model.beginRename(id: profile.id) }
        Button("Update from Current") { Task { await model.update(id: profile.id) } }
        Divider()
        Button("Delete…", role: .destructive) { model.requestDelete(id: profile.id) }
    }
}

private struct ProfileNameEditorSheet: View {
    @Bindable var model: ProfilesSettingsPresentation
    let editor: ProfileNameEditor

    var body: some View {
        VStack(spacing: 16) { title; nameField; error; buttons }.padding(20)
    }

    private var title: some View { Text(editor.title).font(.headline) }

    private var nameField: some View {
        TextField("Profile name", text: $model.nameDraft)
            .textFieldStyle(.roundedBorder).frame(width: 320).onSubmit(submit)
    }

    @ViewBuilder private var error: some View {
        if let message = model.errorMessage { Text(verbatim: message).foregroundStyle(.red).multilineTextAlignment(.center) }
    }

    private var buttons: some View {
        HStack {
            Button("Cancel", role: .cancel) { model.cancelEditing() }.keyboardShortcut(.cancelAction)
            Button(editor.submitTitle, action: submit).keyboardShortcut(.defaultAction).disabled(!canSubmit)
        }
    }

    private var canSubmit: Bool {
        !model.activity.actionsDisabled && !model.nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() { Task { await model.submitName() } }
}

private extension ThermikProfile {
    var settingsSummary: String {
        "\(fans.mode.title) · \(menuBar.style.title) · \(alertSummary)"
    }

    var alertSummary: String {
        guard alertsEnabled else { return String(localized: "Alerts off") }
        return String(localized: "Alerts on (\(alertRules.count) rules)")
    }
}
