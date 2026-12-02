import Foundation
import Observation

@MainActor @Observable final class ProfileStore {
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var applicator: ProfileApplicator?
    private(set) var profiles: [ThermikProfile]

    init(settings: SettingsStore, now: @escaping () -> Date = Date.init) {
        self.settings = settings
        self.now = now
        profiles = Self.ordered(settings.profiles)
        settings.setProfilesResetObserver { [weak self] in self?.reloadFromSettings() }
    }

    func profile(id: UUID) -> ThermikProfile? {
        profiles.first { $0.id == id }
    }

    func createFromCurrent(name proposedName: String) throws -> ThermikProfile {
        let name = try validatedName(proposedName), date = now()
        let profile = ThermikProfile(id: UUID(), name: name, createdAt: date, updatedAt: date,
                                     fans: settings.fans, menuBar: settings.menuBar,
                                     alertsEnabled: settings.alertsEnabled, alertRules: settings.alertRules)
        insert(profile)
        return profile
    }

    func rename(id: UUID, to proposedName: String) throws -> ThermikProfile {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw ProfileError.profileNotFound(id) }
        let name = try validatedName(proposedName, excluding: id)
        var profile = profiles[index]
        profile.name = name
        profile.updatedAt = now()
        profiles[index] = profile
        persist()
        return profile
    }

    func updateFromCurrent(id: UUID) throws -> ThermikProfile {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw ProfileError.profileNotFound(id) }
        var profile = profiles[index]
        profile.fans = settings.fans
        profile.menuBar = settings.menuBar
        profile.alertsEnabled = settings.alertsEnabled
        profile.alertRules = settings.alertRules
        profile.updatedAt = now()
        profiles[index] = profile
        persist()
        return profile
    }

    func delete(id: UUID) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw ProfileError.profileNotFound(id) }
        profiles.remove(at: index)
        persist()
    }

    func attach(_ applicator: ProfileApplicator) {
        self.applicator = applicator
    }

    func apply(id: UUID) throws {
        guard let profile = profile(id: id) else { throw ProfileError.profileNotFound(id) }
        guard let applicator else { throw ProfileError.applicatorUnavailable }
        try applicator.apply(profile)
    }

    private func validatedName(_ proposedName: String, excluding id: UUID? = nil) throws -> String {
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= ThermikProfile.nameLimit else { throw ProfileError.invalidName }
        let duplicate = profiles.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard !duplicate else { throw ProfileError.duplicateName }
        return name
    }

    private func insert(_ profile: ThermikProfile) {
        profiles = Self.ordered(profiles + [profile])
        settings.profiles = profiles
    }

    private func reloadFromSettings() {
        profiles = Self.ordered(settings.profiles)
    }

    private func persist() {
        profiles = Self.ordered(profiles)
        settings.profiles = profiles
    }

    private static func ordered(_ profiles: [ThermikProfile]) -> [ThermikProfile] {
        profiles.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}
