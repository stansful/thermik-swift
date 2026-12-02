import Foundation
import ThermikCore

@MainActor final class ProfileApplicator {
    typealias FanApplication = (FanUserConfig) throws -> Void

    private let settings: SettingsStore
    private let sensors: SensorStore
    private let fans: FanStore
    private let applyFanConfiguration: FanApplication

    init(settings: SettingsStore, sensors: SensorStore, fans: FanStore,
         applyFanConfiguration: FanApplication? = nil) {
        self.settings = settings
        self.sensors = sensors
        self.fans = fans
        self.applyFanConfiguration = applyFanConfiguration ?? { try fans.applyProfileConfiguration($0) }
    }

    func apply(_ profile: ThermikProfile) throws {
        try validate(profile)
        let previous = ProfileConfigurationSnapshot(settings: settings)
        do { try applyChanges(profile) }
        catch { restore(previous); throw error }
    }

    private func validate(_ profile: ThermikProfile) throws {
        try ProfileValidation.validateSensors(profile, in: sensors)
        try fans.validateProfileConfiguration(profile.fans)
    }

    private func applyChanges(_ profile: ThermikProfile) throws {
        settings.menuBar = profile.menuBar
        settings.alertsEnabled = profile.alertsEnabled
        settings.alertRules = profile.alertRules
        try applyFanConfiguration(profile.fans)
    }

    private func restore(_ previous: ProfileConfigurationSnapshot) {
        settings.fans = previous.fans
        settings.menuBar = previous.menuBar
        settings.alertsEnabled = previous.alertsEnabled
        settings.alertRules = previous.alertRules
    }
}

@MainActor
private struct ProfileConfigurationSnapshot {
    let fans: FanUserConfig
    let menuBar: MenuBarConfig
    let alertsEnabled: Bool
    let alertRules: [AlertRule]

    init(settings: SettingsStore) {
        fans = settings.fans
        menuBar = settings.menuBar
        alertsEnabled = settings.alertsEnabled
        alertRules = settings.alertRules
    }
}
